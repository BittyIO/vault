// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {ASSET_STABLE_COIN} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {MockGuard} from "../helpers/MockGuard.sol";
import {BittyV1VaultDeFiFacet} from "../../src/BittyV1VaultDeFiFacet.sol";
import {BittyV1Vault} from "../../src/BittyV1Vault.sol";
import {IBittyV1Vault, PremiumPassInvalid, PremiumPassNotNewer} from "../../src/interfaces/IBittyV1Vault.sol";
import {IBittyV1Owner} from "../../src/interfaces/IBittyV1Owner.sol";
import {BITTY_GUARD, PREMIUM_PASS_SIGNER_KEY, PREMIUM_YEAR} from "../../src/logic/Constants.sol";

/**
 * Premium bought on one chain, carried to the owner's vault on another by a pass the guard's signer
 * made. The digest is built here from the EIP-712 spec, not from the vault, so these tests also pin
 * what the backend must sign.
 */
contract PremiumPassTest is Test {
    BittyV1Vault vault;
    MockGuard guard;
    MockERC20 usdc;

    address owner = makeAddr("owner");
    uint256 signerKey = 0xB177;
    address signer = vm.addr(0xB177);

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.etch(BITTY_GUARD, address(new MockGuard()).code);
        guard = MockGuard(BITTY_GUARD);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        MockERC20 weth = new MockERC20("Wrapped Ether", "WETH", 18);

        BittyV1Vault impl = new BittyV1Vault(address(new BittyV1VaultDeFiFacet()));
        bytes memory init =
            abi.encodeCall(BittyV1Vault.initialize, (owner, address(weth), false, address(0), 0, new bytes[](0)));
        vault = BittyV1Vault(payable(new ERC1967Proxy(address(impl), init)));

        guard.setAsset(address(usdc), ASSET_STABLE_COIN);
        guard.setConfigAddress(PREMIUM_PASS_SIGNER_KEY, signer);
        usdc.mint(address(vault), 10_000e6);
    }

    function _sign(uint256 key, address passOwner, uint64 since, uint64 until) internal pure returns (bytes memory) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version)"), keccak256("Bitty Premium"), keccak256("1")
            )
        );
        bytes32 structHash = keccak256(
            abi.encode(keccak256("PremiumPass(address owner,uint64 since,uint64 until)"), passOwner, since, until)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, s, v);
    }

    function _apply(uint64 since, uint64 until) internal {
        IBittyV1Vault(address(vault)).applyPremiumPass(since, until, _sign(signerKey, owner, since, until));
    }

    function _period() internal view returns (uint64 since, uint64 until) {
        return vault.premiumPeriod();
    }

    function test_aPassFromAnotherChainMakesTheVaultPremium() public {
        uint64 since = uint64(block.timestamp - 30 days);
        uint64 until = since + uint64(PREMIUM_YEAR);

        vm.expectEmit(address(vault));
        emit IBittyV1Owner.PremiumPassApplied(since, until);
        vm.prank(makeAddr("relayer")); // anyone may bring it
        _apply(since, until);

        assertTrue(vault.isPremium());
        (uint64 s, uint64 u) = _period();
        assertEq(s, since, "the run began when the owner paid, there");
        assertEq(u, until);
    }

    function test_aPassFromAnotherSignerIsRefused() public {
        uint64 since = uint64(block.timestamp);
        bytes memory sig = _sign(0xBAD, owner, since, since + 1 days);
        vm.expectRevert(PremiumPassInvalid.selector);
        IBittyV1Vault(address(vault)).applyPremiumPass(since, since + 1 days, sig);
    }

    /// A testnet guard names a different signer, so its passes never hold where this one is named.
    function test_aTestnetSignersPassIsRefusedOnMainnet() public {
        uint256 testnetKey = 0x7E57;
        uint64 since = uint64(block.timestamp);
        bytes memory sig = _sign(testnetKey, owner, since, since + uint64(PREMIUM_YEAR));
        vm.expectRevert(PremiumPassInvalid.selector);
        IBittyV1Vault(address(vault)).applyPremiumPass(since, since + uint64(PREMIUM_YEAR), sig);
    }

    function test_anotherOwnersPassIsRefused() public {
        uint64 since = uint64(block.timestamp);
        bytes memory sig = _sign(signerKey, makeAddr("someone else"), since, since + 1 days);
        vm.expectRevert(PremiumPassInvalid.selector);
        IBittyV1Vault(address(vault)).applyPremiumPass(since, since + 1 days, sig);
    }

    function test_aChangedEndBreaksTheSignature() public {
        uint64 since = uint64(block.timestamp);
        bytes memory sig = _sign(signerKey, owner, since, since + 1 days);
        vm.expectRevert(PremiumPassInvalid.selector);
        IBittyV1Vault(address(vault)).applyPremiumPass(since, since + 10 * uint64(PREMIUM_YEAR), sig);
    }

    function test_withoutASignerNoPassIsAccepted() public {
        guard.setConfigAddress(PREMIUM_PASS_SIGNER_KEY, address(0));
        uint64 since = uint64(block.timestamp);
        vm.expectRevert(PremiumPassInvalid.selector);
        _apply(since, since + 1 days);
    }

    function test_aRunStartingInTheFutureIsRefused() public {
        uint64 since = uint64(block.timestamp + 1);
        vm.expectRevert(PremiumPassInvalid.selector);
        _apply(since, since + 1 days);
    }

    function test_anEmptyRunIsRefused() public {
        uint64 since = uint64(block.timestamp);
        vm.expectRevert(PremiumPassInvalid.selector);
        _apply(since, since);
    }

    function test_aPassNeverShortensPremium() public {
        vm.prank(owner);
        uint64 bought = vault.buyPremium(address(usdc));
        uint64 since = uint64(block.timestamp - 1 days);
        vm.expectRevert(PremiumPassNotNewer.selector);
        _apply(since, bought);
    }

    function test_replayingThePassChangesNothing() public {
        uint64 since = uint64(block.timestamp);
        _apply(since, since + uint64(PREMIUM_YEAR));
        vm.expectRevert(PremiumPassNotNewer.selector);
        _apply(since, since + uint64(PREMIUM_YEAR));
    }

    /// Renewed early on the other chain: same run, so this vault's own start is kept.
    function test_aRenewalElsewhereExtendsTheRunItMeets() public {
        vm.prank(owner);
        uint64 bought = vault.buyPremium(address(usdc));
        (uint64 ownSince,) = _period();

        vm.warp(block.timestamp + 100 days);
        _apply(uint64(block.timestamp - 10 days), bought + uint64(PREMIUM_YEAR));

        (uint64 s, uint64 u) = _period();
        assertEq(s, ownSince, "the earlier start of one continuous run");
        assertEq(u, bought + uint64(PREMIUM_YEAR));
    }

    /// The owner paid earlier elsewhere than here: the overlapping run starts at the earlier payment.
    function test_anOverlappingPassMovesTheStartEarlier() public {
        vm.prank(owner);
        uint64 bought = vault.buyPremium(address(usdc));
        uint64 elsewhere = uint64(block.timestamp - 60 days);

        _apply(elsewhere, bought + 1 days);

        (uint64 s,) = _period();
        assertEq(s, elsewhere);
    }

    /// After a lapse here, the pass's run is a new one: the old start must not reach over the gap.
    function test_aPassAfterALapseStartsANewRun() public {
        vm.prank(owner);
        uint64 bought = vault.buyPremium(address(usdc));
        vm.warp(bought + 200 days);
        uint64 since = uint64(block.timestamp - 5 days);

        _apply(since, since + uint64(PREMIUM_YEAR));

        (uint64 s,) = _period();
        assertEq(s, since);
        assertTrue(vault.isPremium());
    }

    /// It only lowers fees, so a lock, which stops payments, does not stop it.
    function test_aLockedVaultStillTakesAPass() public {
        vm.prank(owner);
        vault.emergencyLock();
        uint64 since = uint64(block.timestamp);
        _apply(since, since + uint64(PREMIUM_YEAR));
        assertTrue(vault.isPremium());
    }

    function test_aMalformedSignatureIsRefusedNotPanicked() public {
        uint64 since = uint64(block.timestamp);
        vm.expectRevert(PremiumPassInvalid.selector);
        IBittyV1Vault(address(vault)).applyPremiumPass(since, since + 1 days, hex"1234");
    }

    /// What the web cron signs (viem signTypedData, web src/app/api/vaults/premiumPass.ts), pinned: if
    /// the domain or the type ever drifts on either side, this stops passing.
    function test_aPassSignedByTheWebIsAccepted() public {
        address webOwner = 0x1111111111111111111111111111111111111111;
        BittyV1Vault impl = new BittyV1Vault(address(new BittyV1VaultDeFiFacet()));
        bytes memory init =
            abi.encodeCall(BittyV1Vault.initialize, (webOwner, makeAddr("weth"), false, address(0), 0, new bytes[](0)));
        BittyV1Vault other = BittyV1Vault(payable(new ERC1967Proxy(address(impl), init)));
        assertEq(signer, 0xeb37AE4753C3eBC1d24fA09562a05A0F6bC9Da0e, "the key the web signed with");

        IBittyV1Vault(address(other))
            .applyPremiumPass(
                1_799_000_000,
                1_830_536_000,
                hex"a55b0098e010a95f04f773e80736ec1fd0c38c42808a5b5a25c241ce1747f8a37cebf6bc78c778b2becc0ebd0f8067d90c791612cc701eb903ccb5a41ec1dfe41b"
            );
        assertEq(other.premiumUntil(), 1_830_536_000);
    }
}
