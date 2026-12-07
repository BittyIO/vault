// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {ASSET_STABLE_COIN} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Ownable} from "openzeppelin-contracts/contracts/access/Ownable.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {MockGuard} from "../helpers/MockGuard.sol";
import {MockFeed} from "./MarketTradeGuard.t.sol";
import {BittyV1VaultDeFiFacet} from "../../src/BittyV1VaultDeFiFacet.sol";
import {BittyV1Vault} from "../../src/BittyV1Vault.sol";
import {IBittyV1Vault, InsufficientBalance, InvalidAsset, VaultLocked} from "../../src/interfaces/IBittyV1Vault.sol";
import {PriceStale} from "../../src/interfaces/IBittyV1DeFi.sol";
import {IBittyV1Owner} from "../../src/interfaces/IBittyV1Owner.sol";
import {BITTY_GUARD, BITTY_FEE_COLLECTOR, PREMIUM_YEARLY_PRICE_KEY, PREMIUM_YEAR} from "../../src/logic/Constants.sol";

/**
 * Premium bought a year at a time, from the vault's own balance or by anyone from their wallet, and
 * the answer the adapters read.
 */
contract PremiumTest is Test {
    bytes32 constant VAULT_SLOT = 0x17e3e73c9899a2a21e7ae5b2fc286a77d4903c0979f27baf0730ce5db138e400;
    uint256 constant PRICE = 120; // dollars a year

    BittyV1Vault vault;
    MockGuard guard;
    MockERC20 usdc;
    MockERC20 weth;
    MockFeed wethFeed;

    address owner = makeAddr("owner");

    function setUp() public {
        vm.etch(BITTY_GUARD, address(new MockGuard()).code);
        guard = MockGuard(BITTY_GUARD);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);

        BittyV1Vault impl = new BittyV1Vault(address(new BittyV1VaultDeFiFacet()));
        bytes memory init =
            abi.encodeCall(BittyV1Vault.initialize, (owner, address(weth), false, address(0), 0, new bytes[](0)));
        vault = BittyV1Vault(payable(new ERC1967Proxy(address(impl), init)));

        guard.setAsset(address(usdc), ASSET_STABLE_COIN);
        guard.setAsset(address(weth), 2);
        guard.setConfigUint(PREMIUM_YEARLY_PRICE_KEY, PRICE);
        wethFeed = new MockFeed();
        wethFeed.set(3_000e8, block.timestamp, block.timestamp);
        guard.setPriceFeed(address(weth), address(wethFeed), 1 hours, address(0));

        usdc.mint(address(vault), 10_000e6);
        weth.mint(address(vault), 10e18);
    }

    function _buy() internal returns (uint64) {
        vm.prank(owner);
        return vault.buyPremium(address(usdc));
    }

    function test_aNewVaultIsNotPremium() public view {
        assertFalse(vault.isPremium());
        assertEq(vault.premiumUntil(), 0);
    }

    function test_buyingAYearInAStablecoin() public {
        vm.expectEmit(address(vault));
        emit IBittyV1Owner.PremiumBought(address(usdc), PRICE * 1e6, uint64(block.timestamp + PREMIUM_YEAR));
        uint64 until = _buy();

        assertEq(until, block.timestamp + PREMIUM_YEAR);
        assertTrue(vault.isPremium());
        assertEq(usdc.balanceOf(BITTY_FEE_COLLECTOR), PRICE * 1e6);
    }

    function test_buyingAYearInTheNativeCoinAtItsPrice() public {
        vm.prank(owner);
        vault.buyPremium(address(weth));
        // $120 at $3,000 = 0.04 WETH
        assertEq(weth.balanceOf(BITTY_FEE_COLLECTOR), 0.04e18);
        assertTrue(vault.isPremium());
    }

    function test_theNativeCoinRoundsUpForTheCollector() public {
        wethFeed.set(7_000e8, block.timestamp, block.timestamp);
        vm.prank(owner);
        vault.buyPremium(address(weth));
        uint256 paid = weth.balanceOf(BITTY_FEE_COLLECTOR);
        assertGe(paid * 7_000, PRICE * 1e18, "never less than the price");
        assertLe((paid - 1) * 7_000, PRICE * 1e18, "and not a wei more than needed");
    }

    function test_aStaleNativePriceRefusesTheBuy() public {
        vm.warp(block.timestamp + 2 hours);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PriceStale.selector, address(weth)));
        vault.buyPremium(address(weth));
    }

    function test_premiumEndsAtItsEnd() public {
        uint64 until = _buy();
        vm.warp(until - 1);
        assertTrue(vault.isPremium());
        vm.warp(until);
        assertFalse(vault.isPremium());
    }

    function test_renewingEarlyAddsAfterTheCurrentEnd() public {
        uint64 first = _buy();
        vm.warp(block.timestamp + 100 days);
        assertEq(_buy(), first + PREMIUM_YEAR);
    }

    function test_buyingAfterItEndedRunsFromNow() public {
        uint64 first = _buy();
        vm.warp(first + 30 days);
        assertEq(_buy(), block.timestamp + PREMIUM_YEAR);
    }

    function test_thePriceFollowsTheStablecoinsDecimals() public {
        MockERC20 dai = new MockERC20("Dai", "DAI", 18);
        guard.setAsset(address(dai), ASSET_STABLE_COIN);
        dai.mint(address(vault), 1_000e18);
        vm.prank(owner);
        vault.buyPremium(address(dai));
        assertEq(dai.balanceOf(BITTY_FEE_COLLECTOR), PRICE * 1e18);
    }

    function test_onlyAStablecoinOrTheNativeCoin() public {
        MockERC20 meme = new MockERC20("Meme", "MEME", 18);
        guard.setAsset(address(meme), 2);
        meme.mint(address(vault), 1e30);
        vm.prank(owner);
        vm.expectRevert(InvalidAsset.selector);
        vault.buyPremium(address(meme));
    }

    function test_withoutAGuardPriceItCosts99Dollars() public {
        guard.setConfigUint(PREMIUM_YEARLY_PRICE_KEY, 0);
        vm.prank(owner);
        vault.buyPremium(address(usdc));
        assertEq(usdc.balanceOf(BITTY_FEE_COLLECTOR), 99e6);
        assertTrue(vault.isPremium());
    }

    function test_insufficientBalance() public {
        uint256 all = usdc.balanceOf(address(vault));
        vm.prank(address(vault));
        usdc.transfer(address(1), all);
        vm.prank(owner);
        vm.expectRevert(InsufficientBalance.selector);
        vault.buyPremium(address(usdc));
    }

    function test_onlyTheOwnerBuys() public {
        address stranger = makeAddr("stranger");
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        vault.buyPremium(address(usdc));
    }

    function test_aLockedVaultDoesNotBuy() public {
        vm.startPrank(owner);
        vault.emergencyLock();
        vm.expectRevert(VaultLocked.selector);
        vault.buyPremium(address(usdc));
        vm.stopPrank();
    }

    function test_thePeriodStartsAtTheFirstBuyAndARenewalKeepsIt() public {
        (uint64 since, uint64 until) = vault.premiumPeriod();
        assertEq(since, 0);
        assertEq(until, 0);

        _buy();
        (uint64 start,) = vault.premiumPeriod();
        vm.warp(block.timestamp + 200 days);
        uint64 end = _buy();
        (since, until) = vault.premiumPeriod();
        assertEq(since, start, "a renewal keeps the run going");
        assertEq(until, end);
    }

    function test_buyingAfterALapseStartsANewPeriod() public {
        uint64 first = _buy();
        vm.warp(first + 10 days);
        _buy();
        (uint64 since,) = vault.premiumPeriod();
        assertEq(since, block.timestamp);
    }

    /**
     * The end must share the word holding `gasWrapped` and `isInitialized`: that is what keeps the
     * adapters' {isPremium} read off a cold slot of its own.
     */
    function test_theEndSharesTheVaultsFirstWord() public {
        _buy();
        uint256 w = uint256(vm.load(address(vault), VAULT_SLOT));
        assertEq(address(uint160(w)), address(weth), "gasWrapped");
        assertEq(uint8(w >> 160), 1, "isInitialized");
        assertEq(uint64(w >> 192), vault.premiumUntil(), "premiumUntil");
    }

    // ── payPremium: anyone pays from their own wallet, by the vault's address ──────────────────

    address payer = makeAddr("payer");

    function _pay(address asset) internal returns (uint64) {
        vm.prank(payer);
        return IBittyV1Vault(address(vault)).payPremium(asset);
    }

    function _fund(MockERC20 token, uint256 amount) internal {
        token.mint(payer, amount);
        vm.prank(payer);
        token.approve(address(vault), type(uint256).max);
    }

    function test_anyoneCanPayFromTheirOwnWallet() public {
        _fund(usdc, 1_000e6);
        uint256 vaultBalance = usdc.balanceOf(address(vault));

        vm.expectEmit(address(vault));
        emit IBittyV1Owner.PremiumBought(address(usdc), PRICE * 1e6, uint64(block.timestamp + PREMIUM_YEAR));
        uint64 until = _pay(address(usdc));

        assertEq(until, block.timestamp + PREMIUM_YEAR);
        assertTrue(vault.isPremium());
        assertEq(usdc.balanceOf(BITTY_FEE_COLLECTOR), PRICE * 1e6);
        assertEq(usdc.balanceOf(payer), 1_000e6 - PRICE * 1e6, "the payer paid");
        assertEq(usdc.balanceOf(address(vault)), vaultBalance, "the vault's money is untouched");
        (uint64 since,) = vault.premiumPeriod();
        assertEq(since, block.timestamp);
    }

    function test_theOwnerCanPayFromAWalletOutsideTheVault() public {
        usdc.mint(owner, 500e6);
        vm.startPrank(owner);
        usdc.approve(address(vault), PRICE * 1e6);
        IBittyV1Vault(address(vault)).payPremium(address(usdc));
        vm.stopPrank();
        assertTrue(vault.isPremium());
        assertEq(usdc.balanceOf(owner), 500e6 - PRICE * 1e6);
    }

    function test_payingWorksWithAnEmptyVault() public {
        uint256 all = usdc.balanceOf(address(vault));
        vm.prank(address(vault));
        usdc.transfer(address(1), all);
        _fund(usdc, PRICE * 1e6);
        _pay(address(usdc));
        assertTrue(vault.isPremium());
    }

    function test_payingNeedsTheApproval() public {
        usdc.mint(payer, 1_000e6);
        vm.prank(payer);
        vm.expectRevert(); // the token refuses the transferFrom
        IBittyV1Vault(address(vault)).payPremium(address(usdc));
        assertFalse(vault.isPremium(), "nothing written when the payment fails");
        assertEq(vault.premiumUntil(), 0);
    }

    function test_payingInTheWrappedNativeCoinAtItsPrice() public {
        _fund(weth, 1e18);
        _pay(address(weth));
        assertEq(weth.balanceOf(BITTY_FEE_COLLECTOR), 0.04e18); // $120 at $3,000
        assertEq(weth.balanceOf(address(vault)), 10e18, "the vault's WETH is untouched");
    }

    function test_payingOnlyAStablecoinOrTheNativeCoin() public {
        MockERC20 meme = new MockERC20("Meme", "MEME", 18);
        guard.setAsset(address(meme), 2);
        _fund(meme, 1e30);
        vm.prank(payer);
        vm.expectRevert(InvalidAsset.selector);
        IBittyV1Vault(address(vault)).payPremium(address(meme));
    }

    function test_payingAddsAfterABoughtYear() public {
        uint64 first = _buy();
        _fund(usdc, 1_000e6);
        vm.warp(block.timestamp + 50 days);
        assertEq(_pay(address(usdc)), first + PREMIUM_YEAR, "a paid year follows a bought one");
        (uint64 since,) = vault.premiumPeriod();
        assertEq(since, first - PREMIUM_YEAR, "one run");
    }

    /**
     * It never spends the vault's money, so an emergency lock does not stop it: someone else can
     * still renew a locked vault's premium.
     */
    function test_aLockedVaultCanStillBePaidFor() public {
        vm.prank(owner);
        vault.emergencyLock();
        _fund(usdc, 1_000e6);
        _pay(address(usdc));
        assertTrue(vault.isPremium());
    }

    function test_aVaultLockedForeverCannotBePaidFor() public {
        vm.prank(owner);
        uint256 escape = vault.addWhitelistedRecipient(makeAddr("escape"));
        vm.warp(block.timestamp + 31 days);
        wethFeed.set(3_000e8, block.timestamp, block.timestamp);
        vm.prank(owner);
        vault.foreverLock(escape);

        _fund(usdc, 1_000e6);
        vm.prank(payer);
        vm.expectRevert(VaultLocked.selector);
        IBittyV1Vault(address(vault)).payPremium(address(usdc));
        assertEq(usdc.balanceOf(payer), 1_000e6, "the payer keeps their money");
    }
}
