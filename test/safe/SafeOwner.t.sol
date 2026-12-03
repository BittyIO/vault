// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {BittyV1VaultBootstrap} from "../../src/BittyV1VaultBootstrap.sol";
import {
    ASSET_STABLE_COIN,
    IMPLEMENTATION_VAULT,
    CFG_GAS_WRAPPED,
    CFG_OWNER
} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "openzeppelin-contracts/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC2771Forwarder} from "openzeppelin-contracts/contracts/metatx/ERC2771Forwarder.sol";
import {MockERC20} from "solmate/test/utils/mocks/MockERC20.sol";
import {MockGuard} from "../helpers/MockGuard.sol";
import {BittyV1VaultDeFiFacet} from "../../src/BittyV1VaultDeFiFacet.sol";
import {BittyV1Vault} from "../../src/BittyV1Vault.sol";
import {BittyV1VaultFactory} from "../../src/BittyV1VaultFactory.sol";
import {BittyV1VaultForwarder} from "../../src/BittyV1VaultForwarder.sol";
import {InvalidActivationSignature} from "../../src/interfaces/IBittyV1VaultFactory.sol";
import {IBittyV1Owner} from "../../src/interfaces/IBittyV1Owner.sol";
import {
    BITTY_GUARD,
    BITTY_FORWARDER,
    BITTY_VAULT_BOOTSTRAP,
    LEGACY_RISK_TIMELOCK,
    MAX_DAILY_ALLOWANCE,
    PERM_YIELD,
    PERM_SUPPLY,
    PERM_INTENT
} from "../../src/logic/Constants.sol";

// The Safe (v1.4.1) is deployed by BYTECODE via vm.deployCode — never imported as source — so its
// pre-memory-safe assembly does not drag this test's vault compilation off via_ir. These minimal
// interfaces cover only what the test calls, and match Safe's selectors exactly (Operation ABI-encodes
// as uint8, like Safe's own Enum.Operation). See SafeArtifacts.sol and foundry.toml [profile.safe].
enum Operation {
    Call,
    DelegateCall
}

interface ISafe {
    function setup(
        address[] calldata owners,
        uint256 threshold,
        address to,
        bytes calldata data,
        address fallbackHandler,
        address paymentToken,
        uint256 payment,
        address payable paymentReceiver
    ) external;
    function getTransactionHash(
        address to,
        uint256 value,
        bytes calldata data,
        Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 _nonce
    ) external view returns (bytes32);
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        Operation operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address payable refundReceiver,
        bytes calldata signatures
    ) external payable returns (bool);
    function nonce() external view returns (uint256);
}

interface ISafeProxyFactory {
    function createProxyWithNonce(address singleton, bytes calldata initializer, uint256 saltNonce)
        external
        returns (address);
}

interface ISafeFallback {
    function getMessageHash(bytes calldata message) external view returns (bytes32);
}

/**
 * A Gnosis Safe as the vault owner.
 *
 * This is the real Safe (v1.4.1), not a stand-in, because the thing worth testing is exactly what a
 * stand-in would get wrong. Safe's ERC-1271 does NOT check the signature against the hash it is given:
 * {CompatibilityFallbackHandler} re-enters the Safe with `abi.encode(dataHash)`, wraps that in a
 * Safe-domain EIP-712 envelope, and runs `checkSignatures` against the wrapped hash — with owners
 * sorted ascending and a threshold to meet. A mock that verified the raw hash would pass every test
 * here and tell us nothing.
 *
 * What the vault needs from a Safe owner falls into two halves. Direct calls, where the Safe is just
 * `msg.sender` and nothing must assume an EOA; and signed authority — activation and ERC-2771 relaying
 * — which both run through {SignatureChecker} and so must fall back to ERC-1271 correctly.
 */
contract SafeOwnerTest is Test {
    /**
     * Existing tests are not about expiry, so they sign a deadline that never passes.
     */
    uint256 constant DEADLINE = type(uint256).max;

    ISafe safe;
    BittyV1Vault vault;
    BittyV1VaultFactory factory;
    BittyV1VaultForwarder fwd;
    BittyV1VaultDeFiFacet facet;
    MockGuard guard;
    MockERC20 usdc;

    // Three owners, a threshold of two. Kept sorted ascending, which is what checkSignatures demands.
    uint256[3] pks;
    address[3] owners;

    address gasWrapped = makeAddr("gasWrapped");
    address relayer = makeAddr("relayer");
    address fwdOwner = makeAddr("fwdOwner");

    function setUp() public {
        vm.warp(1_000_000);
        vm.etch(BITTY_GUARD, address(new MockGuard()).code);
        guard = MockGuard(BITTY_GUARD);

        _makeSortedOwners();
        safe = _deploySafe();

        facet = new BittyV1VaultDeFiFacet();
        BittyV1Vault impl = new BittyV1Vault(address(facet));

        usdc = new MockERC20("USD Coin", "USDC", 6);
        guard.setAsset(address(usdc), ASSET_STABLE_COIN);

        vault = BittyV1Vault(
            payable(new ERC1967Proxy(
                    address(impl),
                    abi.encodeCall(
                        BittyV1Vault.initialize, (address(safe), gasWrapped, false, address(0), 0, new bytes[](0))
                    )
                ))
        );
        usdc.mint(address(vault), 1_000e6);

        factory = new BittyV1VaultFactory();
        // deployCodeTo (not etch) so the bootstrap's UUPS __self immutable resolves to this constant.
        deployCodeTo("BittyV1VaultBootstrap.sol:BittyV1VaultBootstrap", BITTY_VAULT_BOOTSTRAP);
        guard.setLatestImpl(IMPLEMENTATION_VAULT, address(impl));
        MockGuard(BITTY_GUARD).setConfigAddress(CFG_GAS_WRAPPED, gasWrapped);

        BittyV1VaultForwarder fwdImpl = new BittyV1VaultForwarder();
        vm.etch(BITTY_FORWARDER, address(fwdImpl).code);
        fwd = BittyV1VaultForwarder(payable(BITTY_FORWARDER));
        MockGuard(BITTY_GUARD).setConfigAddress(CFG_OWNER, fwdOwner);
        vm.prank(fwdOwner);
        fwd.setRelayerApproval(relayer, true);
    }

    // ── Safe plumbing ─────────────────────────────────────────────────────────

    function _makeSortedOwners() private {
        uint256[3] memory k = [uint256(0xA11CE), uint256(0xB0B), uint256(0xC0FFEE)];
        for (uint256 i; i < 3; i++) {
            for (uint256 j = i + 1; j < 3; j++) {
                if (vm.addr(k[j]) < vm.addr(k[i])) (k[i], k[j]) = (k[j], k[i]);
            }
        }
        for (uint256 i; i < 3; i++) {
            pks[i] = k[i];
            owners[i] = vm.addr(k[i]);
        }
    }

    function _deploySafe() private returns (ISafe s) {
        address singleton = deployCode("Safe.sol:Safe");
        address f = deployCode("SafeProxyFactory.sol:SafeProxyFactory");
        address handler = deployCode("CompatibilityFallbackHandler.sol:CompatibilityFallbackHandler");
        address[] memory o = new address[](3);
        for (uint256 i; i < 3; i++) {
            o[i] = owners[i];
        }
        bytes memory init =
            abi.encodeCall(ISafe.setup, (o, 2, address(0), "", handler, address(0), 0, payable(address(0))));
        s = ISafe(ISafeProxyFactory(f).createProxyWithNonce(singleton, init, 0));
    }

    /**
     * `count` owner signatures over `h`, concatenated in ascending owner order.
     */
    function _sign(bytes32 h, uint256 count) private view returns (bytes memory sigs) {
        for (uint256 i; i < count; i++) {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(pks[i], h);
            sigs = abi.encodePacked(sigs, r, s, v);
        }
    }

    /**
     * The Safe executing a call, the way a multisig actually does it.
     */
    function _exec(address to, bytes memory data) private {
        bytes32 txHash = safe.getTransactionHash(
            to, 0, data, Operation.Call, 0, 0, 0, address(0), payable(address(0)), safe.nonce()
        );
        safe.execTransaction(to, 0, data, Operation.Call, 0, 0, 0, address(0), payable(address(0)), _sign(txHash, 2));
    }

    /**
     * An ERC-1271 signature the Safe will accept for `dataHash`.
     * @dev The wrapped hash is asked of the Safe rather than recomputed here. Reimplementing the
     *      envelope would make this test agree with my reading of Safe instead of with Safe.
     */
    function _sign1271(bytes32 dataHash, uint256 count) private view returns (bytes memory) {
        bytes32 wrapped = ISafeFallback(address(safe)).getMessageHash(abi.encode(dataHash));
        return _sign(wrapped, count);
    }

    // ── the Safe as a plain caller ────────────────────────────────────────────

    function test_aSafeOperatesTheVaultItOwns() public {
        assertEq(vault.owner(), address(safe), "the Safe owns it");

        _exec(
            address(vault),
            abi.encodeCall(
                BittyV1VaultDeFiFacet.setAssetManager,
                (makeAddr("manager"), uint64(block.timestamp + 365 days), PERM_YIELD | PERM_SUPPLY | PERM_INTENT)
            )
        );
        // The first appointment waits out the vault's timelock, a day until the owner sets one.
        vm.warp(block.timestamp + LEGACY_RISK_TIMELOCK);
        (address manager,,,,,) = BittyV1VaultDeFiFacet(payable(address(vault))).getAssetManagerSettings();
        assertEq(manager, makeAddr("manager"), "and appointed an asset manager");
    }

    /**
     * Nothing in the ownership path assumes an EOA: a Safe can hold a vault like any address.
     */
    function test_ownershipCanBeHandedToASafe() public {
        address eoa = makeAddr("eoa");
        BittyV1Vault v = BittyV1Vault(
            payable(new ERC1967Proxy(
                    address(new BittyV1Vault(address(facet))),
                    abi.encodeCall(BittyV1Vault.initialize, (eoa, gasWrapped, false, address(0), 0, new bytes[](0)))
                ))
        );

        vm.startPrank(eoa);
        v.updateRisk(IBittyV1Owner.RiskSettings(LEGACY_RISK_TIMELOCK, MAX_DAILY_ALLOWANCE, MAX_DAILY_ALLOWANCE));
        v.transferOwnership(address(safe));
        vm.stopPrank();
        assertEq(v.owner(), eoa, "waits out the timelock");
        vm.warp(block.timestamp + LEGACY_RISK_TIMELOCK);
        assertEq(v.owner(), address(safe), "then the Safe holds it, with no second call");
    }

    // ── signed authority: ERC-1271 through SignatureChecker ───────────────────

    function test_aSafeCanActivateAVaultGaslessly() public {
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "Activation(address owner,address stableCoinAddress,uint256 feeAmount,bool restrictToOwnAllowList,bytes[] calls,uint256 deadline)"
                ),
                address(safe),
                address(0),
                uint256(0),
                true,
                keccak256(""),
                DEADLINE
            )
        );
        bytes32 digest = _domain712("BittyV1VaultFactory", address(factory), structHash);

        vm.prank(relayer);
        address created = factory.activateVaultByAsset(
            address(safe), address(0), 0, true, new bytes[](0), DEADLINE, _sign1271(digest, 2)
        );
        assertEq(BittyV1Vault(payable(created)).owner(), address(safe), "born under a multisig");
    }

    function test_aSafeSignedRelayIsExecuted() public {
        ERC2771Forwarder.ForwardRequestData memory r =
            _relay(address(safe), address(vault), abi.encodeCall(BittyV1VaultDeFiFacet.useBittyAllowList, (false)), 2);
        vm.prank(relayer);
        fwd.executeWithFee(r, address(usdc), 0);
        assertFalse(BittyV1VaultDeFiFacet(payable(address(vault))).usingBittyAllowList(), "relayed as the Safe");
    }

    /**
     * The threshold is the whole point of a multisig, so it has to survive the relay path intact.
     */
    function test_oneSignatureIsNotEnoughForATwoOfThree() public {
        ERC2771Forwarder.ForwardRequestData memory r =
            _relay(address(safe), address(vault), abi.encodeCall(BittyV1VaultDeFiFacet.useBittyAllowList, (false)), 1);
        vm.prank(relayer);
        vm.expectRevert();
        fwd.executeWithFee(r, address(usdc), 0);
        assertTrue(BittyV1VaultDeFiFacet(payable(address(vault))).usingBittyAllowList(), "nothing happened");
    }

    function test_anotherSafeSignatureDoesNotPassForThisOne() public {
        ISafe other = _deploySafe();
        ERC2771Forwarder.ForwardRequestData memory r =
            _relay(address(other), address(vault), abi.encodeCall(BittyV1VaultDeFiFacet.useBittyAllowList, (false)), 2);
        r.from = address(safe); // same signature, claimed for the wrong Safe

        vm.prank(relayer);
        vm.expectRevert();
        fwd.executeWithFee(r, address(usdc), 0);
    }

    /**
     * The test that keeps the rest of this file honest.
     *
     * Two valid owner signatures over the RAW digest — the bytes any EOA would sign, and exactly what
     * a hand-written ERC-1271 mock would accept — are refused. Safe checks against its own wrapped
     * message hash, so a signature has to be made for the Safe, not merely by its owners. If this ever
     * starts passing, every positive test here has stopped proving anything.
     */
    function test_rawDigestSignaturesAreRefusedBySafe() public {
        ERC2771Forwarder.ForwardRequestData memory r = ERC2771Forwarder.ForwardRequestData({
            from: address(safe),
            to: address(vault),
            value: 0,
            gas: 1_000_000,
            deadline: uint48(block.timestamp + 600),
            data: abi.encodeCall(BittyV1VaultDeFiFacet.useBittyAllowList, (false)),
            signature: ""
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "ForwardRequest(address from,address to,uint256 value,uint256 gas,uint256 nonce,uint48 deadline,bytes data)"
                ),
                r.from,
                r.to,
                r.value,
                r.gas,
                fwd.nonceFor(r.from, r.to),
                r.deadline,
                keccak256(r.data)
            )
        );
        bytes32 digest = _domain712("BittyV1VaultForwarder", address(fwd), structHash);

        r.signature = _sign(digest, 2); // signed directly, WITHOUT Safe's envelope
        vm.prank(relayer);
        vm.expectRevert();
        fwd.executeWithFee(r, address(usdc), 0);

        r.signature = _sign1271(digest, 2); // the same two owners, wrapped properly
        vm.prank(relayer);
        fwd.executeWithFee(r, address(usdc), 0);
        assertFalse(
            BittyV1VaultDeFiFacet(payable(address(vault))).usingBittyAllowList(),
            "same signers, same digest - only the envelope differed"
        );
    }

    // ── the intent path ───────────────────────────────────────────────────────

    /**
     * CoW orders are signed off chain and checked through this predicate, so a Safe-owned vault would
     * be unable to trade at all if it compared against anything EOA-shaped.
     */
    function test_aSafeOwnerMaySignIntentOrders() public view {
        assertTrue(
            BittyV1VaultDeFiFacet(payable(address(vault)))
                .isOffchainOrderAuthorized(address(safe), address(usdc), address(usdc), 100e6),
            "the Safe is an authorised order signer"
        );
        assertTrue(
            BittyV1VaultDeFiFacet(payable(address(vault))).isOffchainCancellationAuthorized(address(safe)),
            "and may cancel"
        );
    }

    // ── helpers ───────────────────────────────────────────────────────────────

    function _domain712(string memory name, address verifying, bytes32 structHash) private view returns (bytes32) {
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256("1"),
                block.chainid,
                verifying
            )
        );
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _relay(address from, address to, bytes memory data, uint256 count)
        private
        view
        returns (ERC2771Forwarder.ForwardRequestData memory r)
    {
        r = ERC2771Forwarder.ForwardRequestData({
            from: from,
            to: to,
            value: 0,
            gas: 1_000_000,
            deadline: uint48(block.timestamp + 600),
            data: data,
            signature: ""
        });
        bytes32 structHash = keccak256(
            abi.encode(
                keccak256(
                    "ForwardRequest(address from,address to,uint256 value,uint256 gas,uint256 nonce,uint48 deadline,bytes data)"
                ),
                r.from,
                r.to,
                r.value,
                r.gas,
                fwd.nonceFor(r.from, r.to),
                r.deadline,
                keccak256(r.data)
            )
        );
        r.signature = _sign1271(_domain712("BittyV1VaultForwarder", address(fwd), structHash), count);
    }
}
