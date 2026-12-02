// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {
    ASSET_STABLE_COIN,
    IMPLEMENTATION_VAULT,
    CFG_GAS_WRAPPED
} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {MockGuard} from "../helpers/MockGuard.sol";
import {InvalidActivationSignature, ActivationSignatureExpired} from "../../src/interfaces/IBittyV1VaultFactory.sol";
import {BittyV1VaultDeFiFacet} from "../../src/BittyV1VaultDeFiFacet.sol";
import {BittyV1Vault} from "../../src/BittyV1Vault.sol";
import {BittyV1VaultFactory} from "../../src/BittyV1VaultFactory.sol";
import {BITTY_GUARD, BITTY_FEE_COLLECTOR, BITTY_VAULT_BOOTSTRAP} from "../../src/logic/Constants.sol";

/**
 * Its own suite, not part of Factory.t.sol, so that `forge coverage` can run it: coverage builds without
 * the optimizer, which changes the proxy's creation code, and the factory constructor rejects exactly that
 * drift. Here the factory is deployed with its pinned init-code hash swapped for this build's, which is a
 * no-op in the production build and keeps the drift check itself untouched.
 */
contract FactoryReferralTest is Test {
    uint256 constant DEADLINE = type(uint256).max;
    // The TRON build's pin (BittyV1VaultFactory._VAULT_PROXY_INITCODE_HASH, written by tron/cli.mjs plan),
    // not develop's EVM one: the factory on this branch carries TRON's.
    bytes32 constant PINNED_PROXY_INITCODE_HASH = 0xa2268803d8f227cb4a2a12b068deee34869044ce8ceb1d3d6bbfdcca0a33a151;

    BittyV1VaultFactory factory;
    MockGuard guard;
    MockERC20 usdc;

    uint256 ownerPk = 0xA11CE;
    address owner;

    function setUp() public {
        owner = vm.addr(ownerPk);
        vm.etch(BITTY_GUARD, address(new MockGuard()).code);
        guard = MockGuard(BITTY_GUARD);
        deployCodeTo("BittyV1VaultBootstrap.sol:BittyV1VaultBootstrap", BITTY_VAULT_BOOTSTRAP);
        guard.setLatestImpl(IMPLEMENTATION_VAULT, address(new BittyV1Vault(address(new BittyV1VaultDeFiFacet()))));
        guard.setConfigAddress(CFG_GAS_WRAPPED, makeAddr("gasWrapped"));
        usdc = new MockERC20("USD Coin", "USDC", 6);
        guard.setAsset(address(usdc), ASSET_STABLE_COIN);
        factory = _deployFactoryForThisBuild();
    }

    function _deployFactoryForThisBuild() internal returns (BittyV1VaultFactory f) {
        bytes32 actual =
            keccak256(abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(BITTY_VAULT_BOOTSTRAP, bytes(""))));
        bytes memory code = type(BittyV1VaultFactory).creationCode;
        uint256 replaced;
        for (uint256 i; i + 32 <= code.length; ++i) {
            bytes32 word;
            assembly {
                word := mload(add(add(code, 0x20), i))
            }
            if (word != PINNED_PROXY_INITCODE_HASH) continue;
            assembly {
                mstore(add(add(code, 0x20), i), actual)
            }
            ++replaced;
            i += 31;
        }
        assertGt(replaced, 0, "pinned hash not found in the factory's creation code");
        assembly {
            f := create(0, add(code, 0x20), mload(code))
        }
        assertTrue(address(f) != address(0), "factory deployment failed");
    }

    function _noCalls() internal pure returns (bytes[] memory) {
        return new bytes[](0);
    }

    function _sign(address o, address asset, uint256 amount, uint256 pk) internal view returns (bytes memory) {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "Activation(address owner,address stableCoinAddress,uint256 feeAmount,bool restrictToOwnAllowList,bytes[] calls,uint256 deadline)"
                ),
                o,
                asset,
                amount,
                true,
                keccak256(""),
                DEADLINE
            )
        );
        return _signDigest(structHash, pk);
    }

    function _signDigest(bytes32 structHash, uint256 pk) internal view returns (bytes memory) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("BittyV1VaultFactory"),
                keccak256("1"),
                block.chainid,
                address(factory)
            )
        );
        (uint8 v, bytes32 r, bytes32 sg) = vm.sign(pk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        return abi.encodePacked(r, sg, v);
    }

    event VaultReferred(address indexed owner, address indexed vault, bytes referral);

    function _signReferred(address o, address asset, uint256 amount, bytes memory referral, uint256 pk)
        internal
        view
        returns (bytes memory)
    {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "ReferredActivation(address owner,address stableCoinAddress,uint256 feeAmount,bool restrictToOwnAllowList,bytes[] calls,bytes referral,uint256 deadline)"
                ),
                o,
                asset,
                amount,
                true,
                keccak256(""),
                keccak256(referral),
                DEADLINE
            )
        );
        return _signDigest(structHash, pk);
    }

    function test_activateVaultEmitsTheReferral() public {
        address predicted = factory.vaultAddress(owner);
        vm.expectEmit(true, true, false, true, address(factory));
        emit VaultReferred(owner, predicted, bytes("ALICE2026"));
        vm.prank(owner);
        address v = factory.activateVault(true, _noCalls(), bytes("ALICE2026"));
        assertEq(v, predicted);
        assertEq(BittyV1Vault(payable(v)).owner(), owner);
    }

    function test_referralOfExactly32BytesIsAccepted() public {
        bytes memory code = new bytes(32);
        vm.prank(owner);
        factory.activateVault(true, _noCalls(), code);
    }

    function test_referralLongerThan32BytesReverts() public {
        vm.prank(owner);
        vm.expectRevert(BittyV1VaultFactory.ReferralTooLong.selector);
        factory.activateVault(true, _noCalls(), new bytes(33));
    }

    function test_referralIsNotStored() public {
        vm.record();
        vm.prank(owner);
        factory.activateVault(true, _noCalls(), bytes("ALICE2026"));
        (, bytes32[] memory writes) = vm.accesses(address(factory));
        assertEq(writes.length, 0, "the factory writes nothing of its own");
    }

    function test_activationWithoutReferralEmitsNoReferral() public {
        vm.recordLogs();
        vm.prank(owner);
        factory.activateVault(true, _noCalls());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != VaultReferred.selector, "no referral event");
        }
    }

    function test_relayedActivationEmitsTheSignedReferral() public {
        address predicted = factory.vaultAddress(owner);
        usdc.mint(predicted, 100e6);
        bytes memory sig = _signReferred(owner, address(usdc), 2e6, bytes("ALICE2026"), ownerPk);

        vm.expectEmit(true, true, false, true, address(factory));
        emit VaultReferred(owner, predicted, bytes("ALICE2026"));
        factory.activateVaultByAsset(owner, address(usdc), 2e6, true, _noCalls(), bytes("ALICE2026"), DEADLINE, sig);
        assertEq(usdc.balanceOf(BITTY_FEE_COLLECTOR), 2e6);
    }

    function test_relayerCannotSwapTheReferral() public {
        usdc.mint(factory.vaultAddress(owner), 100e6);
        bytes memory sig = _signReferred(owner, address(usdc), 2e6, bytes("ALICE2026"), ownerPk);
        vm.expectRevert(InvalidActivationSignature.selector);
        factory.activateVaultByAsset(owner, address(usdc), 2e6, true, _noCalls(), bytes("RELAYER"), DEADLINE, sig);
    }

    function test_plainSignatureDoesNotPassAsAReferredOne() public {
        usdc.mint(factory.vaultAddress(owner), 100e6);
        bytes memory sig = _sign(owner, address(usdc), 2e6, ownerPk);
        vm.expectRevert(InvalidActivationSignature.selector);
        factory.activateVaultByAsset(owner, address(usdc), 2e6, true, _noCalls(), bytes(""), DEADLINE, sig);
    }

    function test_referredSignatureDoesNotPassAsAPlainOne() public {
        usdc.mint(factory.vaultAddress(owner), 100e6);
        bytes memory sig = _signReferred(owner, address(usdc), 2e6, bytes(""), ownerPk);
        vm.expectRevert(InvalidActivationSignature.selector);
        factory.activateVaultByAsset(owner, address(usdc), 2e6, true, _noCalls(), DEADLINE, sig);
    }

    function test_relayedReferralLongerThan32BytesReverts() public {
        bytes memory code = new bytes(33);
        bytes memory sig = _signReferred(owner, address(usdc), 2e6, code, ownerPk);
        vm.expectRevert(BittyV1VaultFactory.ReferralTooLong.selector);
        factory.activateVaultByAsset(owner, address(usdc), 2e6, true, _noCalls(), code, DEADLINE, sig);
    }

    function test_expiredReferredSignatureReverts() public {
        vm.warp(1000);
        bytes memory sig = _signReferred(owner, address(usdc), 2e6, bytes("A"), ownerPk);
        vm.expectRevert(ActivationSignatureExpired.selector);
        factory.activateVaultByAsset(owner, address(usdc), 2e6, true, _noCalls(), bytes("A"), 999, sig);
    }
}
