// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {ASSET_STABLE_COIN, ASSET_CRYPTO, ASSET_AMM_LIQUID} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {WETH} from "solmate/tokens/WETH.sol";
import {MockGuard} from "../helpers/MockGuard.sol";
import {MockLendingProtocol} from "../helpers/MockLendingProtocol.sol";
import {LENDING_ID, MARKET_TRADE_ID} from "../helpers/CategoryIds.sol";
import {MockFeed, ITrade} from "./MarketTradeGuard.t.sol";
import {MockMarketProtocol} from "../helpers/MockMarketProtocol.sol";
import {MockBridge} from "./Bridge.t.sol";
import {UpgradeableLendingV1} from "./ProtocolUpgrade.t.sol";
import {BittyV1VaultDeFiFacet} from "../../src/BittyV1VaultDeFiFacet.sol";
import {BittyV1Vault} from "../../src/BittyV1Vault.sol";
import {IBittyV1DeFi} from "../../src/interfaces/IBittyV1DeFi.sol";
import {IBittyV1Owner} from "../../src/interfaces/IBittyV1Owner.sol";
import {IBittyV1PremiumAdapter} from "../../src/interfaces/IBittyV1PremiumAdapter.sol";
import {ASSET_BRIDGEABLE, PROTOCOL_BRIDGE} from "./BridgeTestConstants.sol";
import {BITTY_GUARD, MAX_DAILY_ALLOWANCE, PREMIUM_YEAR} from "../../src/logic/Constants.sol";

interface IYieldFacet {
    function deposit(address protocol, address asset, uint256 amount) external;
    function withdraw(address protocol, address asset, uint256 amount) external;
    function getClone(address protocol) external view returns (address);
    function upgradeProtocol(address protocol, address newImplementation) external;
}

/// A lending adapter with the premium half: it records the period the vault hands it.
contract PremiumLending is MockLendingProtocol {
    uint64 public lastSince;
    uint64 public lastUntil;

    function protocolLineage() external pure virtual override returns (bytes32) {
        return keccak256("bitty.mock.premium-lending");
    }

    function supportsPremium() external pure virtual returns (bool) {
        return true;
    }

    function premiumWithdraw(address asset, uint256 amount, address recipient, uint64 since, uint64 until)
        external
        onlyOwner
        returns (uint256)
    {
        lastSince = since;
        lastUntil = until;
        IERC20(asset).transfer(recipient, amount);
        return amount;
    }
}

/// Has the premium half but says no: the vault goes by the answer, not by what it could call.
contract SaysNoLending is PremiumLending {
    function protocolLineage() external pure override returns (bytes32) {
        return keccak256("bitty.mock.says-no-lending");
    }

    function supportsPremium() external pure override returns (bool) {
        return false;
    }
}

/// Answers {supportsPremium} with a word that is not a bool; a bool decode of it would revert.
contract OddAnswerLending is MockLendingProtocol {
    function protocolLineage() external pure override returns (bytes32) {
        return keccak256("bitty.mock.odd-answer-lending");
    }

    function supportsPremium() external pure returns (uint256) {
        return 2;
    }
}

/// {supportsPremium} reverts.
contract RevertingAnswerLending is MockLendingProtocol {
    function protocolLineage() external pure override returns (bytes32) {
        return keccak256("bitty.mock.reverting-answer-lending");
    }

    function supportsPremium() external pure returns (bool) {
        revert("no");
    }
}

/// The same code line as {UpgradeableLendingV1}, a version on, with the premium half.
contract PremiumUpgradeLending is UpgradeableLendingV1 {
    uint256 public premiumCalls;

    function protocolVersion() external pure override returns (uint256) {
        return 1_001_000;
    }

    function supportsPremium() external pure returns (bool) {
        return true;
    }

    function premiumWithdraw(address asset, uint256 amount, address recipient, uint64, uint64)
        external
        onlyOwner
        returns (uint256)
    {
        ++premiumCalls;
        IERC20(asset).transfer(recipient, amount);
        return amount;
    }
}

/// A version on again, without the premium half: calling it would revert.
contract PlainUpgradeLending is UpgradeableLendingV1 {
    function protocolVersion() external pure override returns (uint256) {
        return 1_002_000;
    }
}

/// A bridge adapter with the premium half; counts the premium calls it takes.
contract PremiumBridge is MockBridge {
    uint256 public premiumCalls;
    uint256 public premiumToCalls;

    constructor() MockBridge(0, 0) {}

    function supportsPremium() external pure returns (bool) {
        return true;
    }

    function premiumBridge(address token, uint256 amount, uint256 fee, bytes calldata)
        external
        payable
        returns (uint256)
    {
        ++premiumCalls;
        if (token != address(0)) IERC20(token).transferFrom(msg.sender, address(this), amount);
        return amount - fee;
    }

    function premiumBridgeTo(address token, uint256 amount, uint256 fee, uint256, bytes32, bytes calldata)
        external
        returns (uint256)
    {
        ++premiumToCalls;
        IERC20(token).transferFrom(msg.sender, address(this), amount);
        return amount - fee;
    }
}

/// A market that keeps the data the vault built, so the test can read the premium word on it.
contract RecordingMarket is MockMarketProtocol {
    bytes public lastData;

    function swap(bytes memory data, address recipient) external payable override {
        lastData = data;
        (address sellToken, uint256 sellAmount, address buyToken,, bytes memory path) =
            abi.decode(data, (address, uint256, address, uint256, bytes));
        IERC20(sellToken).transferFrom(msg.sender, address(this), sellAmount);
        MockERC20(buyToken).mint(recipient, abi.decode(path, (uint256)));
    }

    function swapExactOut(bytes memory data, address recipient) external override {
        lastData = data;
        (address sellToken,, address buyToken, uint256 buyAmount, bytes memory path) =
            abi.decode(data, (address, uint256, address, uint256, bytes));
        IERC20(sellToken).transferFrom(msg.sender, address(this), abi.decode(path, (uint256)));
        MockERC20(buyToken).mint(recipient, buyAmount);
    }
}

/**
 * The vault tells an adapter it is premium instead of the adapter asking: `premiumWithdraw` and
 * `premiumBridge`/`premiumBridgeTo` on a clone that has them, a word on the swap data. A vault that
 * is not premium calls what it always called, and reads nothing more to decide.
 */
contract PremiumRoutingTest is Test {
    bytes32 constant VAULT_SLOT = 0x17e3e73c9899a2a21e7ae5b2fc286a77d4903c0979f27baf0730ce5db138e400;
    bytes32 constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint256 constant BASE = 8453;

    BittyV1Vault vault;
    MockGuard guard;
    MockERC20 usdc;
    WETH weth;

    address owner = makeAddr("owner");
    address payee = makeAddr("payee");

    function setUp() public {
        vm.warp(1_000_000);
        vm.etch(BITTY_GUARD, address(new MockGuard()).code);
        guard = MockGuard(BITTY_GUARD);
        weth = new WETH();
        BittyV1Vault impl = new BittyV1Vault(address(new BittyV1VaultDeFiFacet()));
        bytes memory init =
            abi.encodeCall(BittyV1Vault.initialize, (owner, address(weth), false, address(0), 0, new bytes[](0)));
        vault = BittyV1Vault(payable(new ERC1967Proxy(address(impl), init)));

        usdc = new MockERC20("USD Coin", "USDC", 6);
        guard.setAsset(address(usdc), ASSET_STABLE_COIN | ASSET_AMM_LIQUID | ASSET_BRIDGEABLE);
        usdc.mint(address(vault), 1_000_000e6);
        vm.prank(owner);
        vault.updateRisk(IBittyV1Owner.RiskSettings(0, MAX_DAILY_ALLOWANCE, MAX_DAILY_ALLOWANCE));
    }

    function _f() internal view returns (IYieldFacet) {
        return IYieldFacet(address(vault));
    }

    function _buyPremium() internal returns (uint64 until) {
        vm.prank(owner);
        until = vault.buyPremium(address(usdc));
    }

    // ── withdraw ─────────────────────────────────────────────────────────────────────────────────

    function _deposited(MockLendingProtocol p) internal returns (address clone) {
        guard.setProtocol(address(p), LENDING_ID);
        vm.prank(owner);
        _f().deposit(address(p), address(usdc), 1_000e6);
        clone = _f().getClone(address(p));
    }

    function _withdraw(address p) internal {
        vm.prank(owner);
        _f().withdraw(p, address(usdc), 1e6);
    }

    function test_aVaultThatNeverBoughtPremiumCallsWithdraw() public {
        PremiumLending p = new PremiumLending();
        address clone = _deposited(p);
        vm.expectCall(clone, abi.encodeWithSelector(MockLendingProtocol.withdraw.selector), 1);
        vm.expectCall(clone, abi.encodeWithSelector(IBittyV1PremiumAdapter.premiumWithdraw.selector), 0);
        _withdraw(address(p));
    }

    function test_aPremiumVaultCallsPremiumWithdrawWithItsPeriod() public {
        PremiumLending p = new PremiumLending();
        address clone = _deposited(p);
        uint64 until = _buyPremium();
        (uint64 since,) = vault.premiumPeriod();

        vm.expectCall(clone, abi.encodeWithSelector(MockLendingProtocol.withdraw.selector), 0);
        _withdraw(address(p));
        assertEq(PremiumLending(clone).lastSince(), since);
        assertEq(PremiumLending(clone).lastUntil(), until);
        assertEq(usdc.balanceOf(address(vault)), 1_000_000e6 - 99e6 - 1_000e6 + 1e6, "the withdrawal arrived");
    }

    /// The gain earned while premium keeps its premium share after the premium ends.
    function test_anEndedPremiumStillCallsPremiumWithdraw() public {
        PremiumLending p = new PremiumLending();
        address clone = _deposited(p);
        uint64 until = _buyPremium();
        vm.warp(until + 30 days);

        _withdraw(address(p));
        assertEq(PremiumLending(clone).lastUntil(), until);
    }

    /// A renewal keeps the run's start and moves its end.
    function test_aRenewalHandsTheSameStartAndTheNewEnd() public {
        PremiumLending p = new PremiumLending();
        address clone = _deposited(p);
        _buyPremium();
        (uint64 start,) = vault.premiumPeriod();
        vm.warp(block.timestamp + 100 days);
        uint64 end = _buyPremium();

        _withdraw(address(p));
        assertEq(PremiumLending(clone).lastSince(), start);
        assertEq(PremiumLending(clone).lastUntil(), end);
        assertEq(end, start + 2 * PREMIUM_YEAR);
    }

    /// The flag is set when the clone is made, so premium bought first works on the first withdrawal.
    function test_premiumBoughtBeforeTheCloneExists() public {
        _buyPremium();
        PremiumLending p = new PremiumLending();
        address clone = _deposited(p);
        _withdraw(address(p));
        assertGt(PremiumLending(clone).lastUntil(), 0);
    }

    function test_anAdapterWithoutThePremiumHalfGetsWithdraw() public {
        MockLendingProtocol p = new MockLendingProtocol();
        address clone = _deposited(p);
        _buyPremium();
        vm.expectCall(clone, abi.encodeWithSelector(MockLendingProtocol.withdraw.selector), 1);
        _withdraw(address(p));
    }

    function test_anAdapterThatSaysNoGetsWithdraw() public {
        SaysNoLending p = new SaysNoLending();
        address clone = _deposited(p);
        _buyPremium();
        vm.expectCall(clone, abi.encodeWithSelector(IBittyV1PremiumAdapter.premiumWithdraw.selector), 0);
        _withdraw(address(p));
    }

    /// Neither an odd answer nor a revert stops the vault using the adapter; both count as no.
    function test_noAnswerStopsTheVaultUsingAnAdapter() public {
        _buyPremium();
        MockLendingProtocol[2] memory ps = [MockLendingProtocol(new OddAnswerLending()), new RevertingAnswerLending()];
        for (uint256 i; i < ps.length; ++i) {
            address clone = _deposited(ps[i]);
            assertFalse(_flag(address(ps[i])));
            vm.expectCall(clone, abi.encodeWithSelector(MockLendingProtocol.withdraw.selector), 1);
            _withdraw(address(ps[i]));
        }
    }

    // ── the flag on the clone's record ───────────────────────────────────────────────────────────

    /// The record's word: the one slot `getClone` reads whose low 20 bytes are the clone.
    function _record(address protocol) internal returns (uint256 word) {
        address clone = _f().getClone(protocol);
        vm.record();
        _f().getClone(protocol);
        (bytes32[] memory reads,) = vm.accesses(address(vault));
        for (uint256 i; i < reads.length; ++i) {
            uint256 w = uint256(vm.load(address(vault), reads[i]));
            if (address(uint160(w)) == clone) return w;
        }
        revert("no record");
    }

    function _flag(address protocol) internal returns (bool) {
        return uint8(_record(protocol) >> 192) == 1;
    }

    /// The flag shares the word holding the clone, so reading it costs nothing more than the clone.
    function test_theFlagSharesTheClonesWord() public {
        PremiumLending p = new PremiumLending();
        _deposited(p);
        uint256 w = _record(address(p));
        assertEq(uint32(w >> 160), 0, "version");
        assertEq(uint8(w >> 192), 1, "premium");

        MockLendingProtocol plain = new MockLendingProtocol();
        _deposited(plain);
        assertEq(uint8(_record(address(plain)) >> 192), 0);
    }

    // ── the flag across an upgrade ───────────────────────────────────────────────────────────────

    function _upgradeable() internal returns (UpgradeableLendingV1 v1, address clone) {
        v1 = new UpgradeableLendingV1();
        clone = _deposited(MockLendingProtocol(address(v1)));
    }

    function _upgrade(address protocol, address impl) internal {
        guard.setProtocol(impl, LENDING_ID);
        vm.prank(owner);
        _f().upgradeProtocol(protocol, impl);
    }

    function test_upgradingToThePremiumHalfTurnsTheFlagOn() public {
        (UpgradeableLendingV1 v1, address clone) = _upgradeable();
        _buyPremium();
        assertFalse(_flag(address(v1)));
        _withdraw(address(v1));

        _upgrade(address(v1), address(new PremiumUpgradeLending()));
        assertTrue(_flag(address(v1)));
        _withdraw(address(v1));
        assertEq(PremiumUpgradeLending(clone).premiumCalls(), 1);
    }

    /// An upgrade that drops the premium half turns the flag off, or every withdrawal would revert.
    function test_upgradingAwayFromThePremiumHalfTurnsTheFlagOff() public {
        PremiumUpgradeLending premium = new PremiumUpgradeLending();
        address clone = _deposited(MockLendingProtocol(address(premium)));
        _buyPremium();
        assertTrue(_flag(address(premium)), "on from the start");

        _upgrade(address(premium), address(new PlainUpgradeLending()));
        assertFalse(_flag(address(premium)));
        uint256 before = usdc.balanceOf(address(vault));
        vm.expectCall(clone, abi.encodeWithSelector(UpgradeableLendingV1.withdraw.selector), 1);
        _withdraw(address(premium));
        assertEq(usdc.balanceOf(address(vault)), before + 1e6);
    }

    // ── swap ─────────────────────────────────────────────────────────────────────────────────────

    function _market() internal returns (RecordingMarket market, MockERC20 token) {
        market = new RecordingMarket();
        guard.setProtocol(address(market), MARKET_TRADE_ID);
        token = new MockERC20("Wrapped Bitcoin", "WBTC", 18);
        guard.setAsset(address(token), ASSET_CRYPTO | ASSET_AMM_LIQUID);
        MockFeed feed = new MockFeed();
        feed.set(1e8, block.timestamp, block.timestamp);
        guard.setPriceFeed(address(token), address(feed), 1 hours, address(0));
    }

    function _sell(RecordingMarket market, MockERC20 token) internal returns (bytes memory) {
        vm.prank(owner);
        ITrade(address(vault)).marketSell(address(market), address(usdc), 100e6, address(token), 0, abi.encode(100e18));
        return RecordingMarket(payable(_f().getClone(address(market)))).lastData();
    }

    function _buy(RecordingMarket market, MockERC20 token) internal returns (bytes memory) {
        vm.prank(owner);
        ITrade(address(vault))
            .marketBuy(address(market), address(usdc), 101e6, address(token), 100e18, abi.encode(100e6));
        return RecordingMarket(payable(_f().getClone(address(market)))).lastData();
    }

    function _sellData(MockERC20 token) internal view returns (bytes memory) {
        return abi.encode(address(usdc), uint256(100e6), address(token), uint256(0), abi.encode(100e18));
    }

    function _buyData(MockERC20 token) internal view returns (bytes memory) {
        return abi.encode(address(usdc), uint256(101e6), address(token), uint256(100e18), abi.encode(100e6));
    }

    function test_aVaultThatIsNotPremiumSendsThePlainSwapData() public {
        (RecordingMarket market, MockERC20 token) = _market();
        assertEq(_sell(market, token), _sellData(token));
        assertEq(_buy(market, token), _buyData(token));
    }

    function test_aPremiumVaultAppendsItsWordToASell() public {
        (RecordingMarket market, MockERC20 token) = _market();
        _buyPremium();
        assertEq(_sell(market, token), bytes.concat(_sellData(token), bytes32(uint256(1))));
    }

    function test_aPremiumVaultAppendsItsWordToABuy() public {
        (RecordingMarket market, MockERC20 token) = _market();
        _buyPremium();
        assertEq(_buy(market, token), bytes.concat(_buyData(token), bytes32(uint256(1))));
    }

    function test_premiumAppendsUntilItsLastSecond() public {
        uint64 until = _buyPremium();
        vm.warp(until - 1);
        (RecordingMarket market, MockERC20 token) = _market();
        assertEq(_sell(market, token), bytes.concat(_sellData(token), bytes32(uint256(1))));
    }

    function test_anEndedPremiumAppendsNothing() public {
        vm.warp(_buyPremium());
        (RecordingMarket market, MockERC20 token) = _market(); // its feed must be fresh at the sale
        assertEq(_sell(market, token), _sellData(token));
        assertEq(_buy(market, token), _buyData(token));
    }

    // ── bridge ───────────────────────────────────────────────────────────────────────────────────

    function _bridgeWith(MockBridge b) internal {
        guard.setProtocol(address(b), PROTOCOL_BRIDGE);
        vm.prank(owner);
        IBittyV1DeFi(address(vault)).bridge(address(b), address(usdc), 1_000e6, 1e6, hex"01");
    }

    function _bridgeToWith(MockBridge b) internal {
        guard.setProtocol(address(b), PROTOCOL_BRIDGE);
        vm.prank(owner);
        IBittyV1DeFi(address(vault))
            .bridgeTo(address(b), address(usdc), 1_000e6, 1e6, BASE, bytes32(uint256(uint160(payee))), hex"01");
    }

    function _bridgeToWhitelistedWith(MockBridge b) internal {
        guard.setProtocol(address(b), PROTOCOL_BRIDGE);
        vm.startPrank(owner);
        uint256 id = IBittyV1DeFi(address(vault)).addWhitelistedRecipientOn(BASE, bytes32(uint256(uint160(payee))));
        IBittyV1DeFi(address(vault))
            .bridgeToWhitelistedRecipient(address(b), id, address(usdc), 1_000e6, 1e6, BASE, hex"01");
        vm.stopPrank();
    }

    function _clone(MockBridge b) internal view returns (PremiumBridge) {
        return PremiumBridge(payable(_f().getClone(address(b))));
    }

    function test_aPremiumVaultCallsPremiumBridge() public {
        PremiumBridge b = new PremiumBridge();
        _buyPremium();
        _bridgeWith(b);
        assertEq(_clone(b).premiumCalls(), 1);
        assertEq(usdc.balanceOf(address(_clone(b))), 1_000e6);
    }

    function test_aPremiumVaultCallsPremiumBridgeForTheNativeCoin() public {
        PremiumBridge b = new PremiumBridge();
        guard.setProtocol(address(b), PROTOCOL_BRIDGE);
        guard.setAsset(address(weth), ASSET_CRYPTO | ASSET_AMM_LIQUID | ASSET_BRIDGEABLE);
        MockFeed feed = new MockFeed();
        feed.set(3_000e8, block.timestamp, block.timestamp);
        guard.setPriceFeed(address(weth), address(feed), 1 hours, address(0));
        vm.deal(address(this), 1 ether);
        weth.deposit{value: 1 ether}();
        weth.transfer(address(vault), 1 ether);
        _buyPremium();

        vm.prank(owner);
        IBittyV1DeFi(address(vault)).bridge(address(b), address(0), 1 ether, 0.001 ether, hex"01");
        assertEq(_clone(b).premiumCalls(), 1);
        assertEq(address(_clone(b)).balance, 1 ether, "the value went with the call");
        assertEq(weth.balanceOf(address(vault)), 0);
    }

    function test_aVaultThatIsNotPremiumCallsBridge() public {
        PremiumBridge b = new PremiumBridge();
        _bridgeWith(b);
        assertEq(_clone(b).premiumCalls(), 0);
        assertEq(usdc.balanceOf(address(_clone(b))), 1_000e6, "the plain bridge took it");
    }

    function test_anEndedPremiumCallsBridge() public {
        PremiumBridge b = new PremiumBridge();
        vm.warp(_buyPremium());
        _bridgeWith(b);
        assertEq(_clone(b).premiumCalls(), 0);
    }

    function test_aBridgeWithoutThePremiumHalfGetsBridge() public {
        MockBridge b = new MockBridge(0, 0);
        _buyPremium();
        _bridgeWith(b);
        assertEq(usdc.balanceOf(_f().getClone(address(b))), 1_000e6);
    }

    function test_aPremiumVaultCallsPremiumBridgeTo() public {
        PremiumBridge b = new PremiumBridge();
        _buyPremium();
        _bridgeToWith(b);
        assertEq(_clone(b).premiumToCalls(), 1);
        assertEq(usdc.balanceOf(address(_clone(b))), 1_000e6);
    }

    function test_aVaultThatIsNotPremiumCallsBridgeTo() public {
        PremiumBridge b = new PremiumBridge();
        _bridgeToWith(b);
        assertEq(_clone(b).premiumToCalls(), 0);
        assertEq(usdc.balanceOf(address(_clone(b))), 1_000e6);
    }

    function test_aBridgeToWithoutThePremiumHalfGetsBridgeTo() public {
        MockBridge b = new MockBridge(0, 0);
        _buyPremium();
        _bridgeToWith(b);
        assertEq(usdc.balanceOf(_f().getClone(address(b))), 1_000e6);
    }

    function test_aPremiumVaultPaysAWhitelistedRecipientThroughPremiumBridgeTo() public {
        PremiumBridge b = new PremiumBridge();
        _buyPremium();
        _bridgeToWhitelistedWith(b);
        assertEq(_clone(b).premiumToCalls(), 1);
    }

    function test_aVaultThatIsNotPremiumPaysAWhitelistedRecipientThroughBridgeTo() public {
        PremiumBridge b = new PremiumBridge();
        _bridgeToWhitelistedWith(b);
        assertEq(_clone(b).premiumToCalls(), 0);
        assertEq(usdc.balanceOf(address(_clone(b))), 1_000e6);
    }

    // ── what each path reads ─────────────────────────────────────────────────────────────────────

    /// The slot holding the premium start: the one `premiumPeriod` reads besides the vault's first word.
    function _premiumSinceSlot() internal returns (bytes32 slot) {
        uint256 snap = vm.snapshotState();
        _buyPremium();
        vm.record();
        vault.premiumPeriod();
        (bytes32[] memory reads,) = vm.accesses(address(vault));
        for (uint256 i; i < reads.length; ++i) {
            if (reads[i] != VAULT_SLOT && reads[i] != IMPLEMENTATION_SLOT) slot = reads[i];
        }
        vm.revertToState(snap);
        assertTrue(slot != 0, "found");
    }

    function _reads(bytes32 slot) internal returns (bool) {
        (bytes32[] memory reads,) = vm.accesses(address(vault));
        for (uint256 i; i < reads.length; ++i) {
            if (reads[i] == slot) return true;
        }
        return false;
    }

    function _everyPath()
        internal
        returns (PremiumLending p, RecordingMarket market, MockERC20 token, PremiumBridge b)
    {
        p = new PremiumLending();
        _deposited(p);
        (market, token) = _market();
        b = new PremiumBridge();
        guard.setProtocol(address(b), PROTOCOL_BRIDGE);
    }

    /// The start is in a slot of its own, cold on most calls: a vault that is not premium never reads it.
    function test_aVaultThatIsNotPremiumNeverReadsItsPremiumStart() public {
        bytes32 since = _premiumSinceSlot();
        (PremiumLending p, RecordingMarket market, MockERC20 token, PremiumBridge b) = _everyPath();

        vm.record();
        _withdraw(address(p));
        assertFalse(_reads(since), "withdraw");
        vm.record();
        _sell(market, token);
        assertFalse(_reads(since), "swap");
        vm.record();
        _bridgeWith(b);
        assertFalse(_reads(since), "bridge");
    }

    /// A premium vault reads it only to withdraw, where the adapter needs it to split the gain.
    function test_aPremiumVaultReadsItsStartOnlyToWithdraw() public {
        bytes32 since = _premiumSinceSlot();
        (PremiumLending p, RecordingMarket market, MockERC20 token, PremiumBridge b) = _everyPath();
        _buyPremium();

        vm.record();
        _sell(market, token);
        assertFalse(_reads(since), "swap");
        vm.record();
        _bridgeWith(b);
        assertFalse(_reads(since), "bridge");
        vm.record();
        _withdraw(address(p));
        assertTrue(_reads(since), "withdraw");
    }
}
