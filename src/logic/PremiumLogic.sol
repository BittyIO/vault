// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {IBittyV1Guard, ASSET_STABLE_COIN, PriceFeed} from "guard-contracts/src/interfaces/IBittyV1Guard.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {ECDSA} from "openzeppelin-contracts/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "openzeppelin-contracts/contracts/utils/cryptography/MessageHashUtils.sol";
import {
    InsufficientBalance,
    InvalidAsset,
    PremiumPassInvalid,
    PremiumPassNotNewer,
    VaultLocked
} from "../interfaces/IBittyV1Vault.sol";
import {IBittyV1Owner} from "../interfaces/IBittyV1Owner.sol";
import {BittyStorage, VaultStorage} from "./BittyStorage.sol";
import {PriceLib} from "./PriceLib.sol";
import {LockLib} from "./LockLib.sol";
import {
    BITTY_GUARD,
    BITTY_FEE_COLLECTOR,
    PREMIUM_YEARLY_PRICE_KEY,
    DEFAULT_PREMIUM_YEARLY_PRICE,
    PREMIUM_YEAR,
    PREMIUM_PASS_SIGNER_KEY
} from "./Constants.sol";

/**
 * @title PremiumLogic
 * @notice Premium is bought a year at a time, from the vault's own balance or by anyone from their
 *         wallet, in a stablecoin or in the chain's native coin (as {VaultStorage-gasWrapped}). The vault only keeps when it ends:
 *         each adapter that charges a fee asks the vault and picks its premium rate.
 *
 * @dev External, so the vault links this rather than carrying its code, which it has no room for.
 *      The read the adapters make, {BittyV1Vault-isPremium}, stays in the vault, as it is on every
 *      fee-charging call.
 */
library PremiumLogic {
    using SafeERC20 for IERC20;

    // EIP-712 with no chainId and no verifyingContract in the domain, on purpose: one pass is good for
    // every vault the owner has, on every chain, TRON included (the owner's key is the same 20 bytes
    // there). Replaying it is harmless, as a pass only ever extends premium to the end it names.
    bytes32 private constant PASS_DOMAIN_SEPARATOR = keccak256(
        abi.encode(keccak256("EIP712Domain(string name,string version)"), keccak256("Bitty Premium"), keccak256("1"))
    );
    bytes32 private constant PASS_TYPEHASH = keccak256("PremiumPass(address owner,uint64 since,uint64 until)");

    /**
     * Bought while still premium, the year adds after the current end, so renewing early loses
     * nothing.
     */
    function buy(address asset) external returns (uint64 until) {
        uint256 amount;
        (amount, until) = _extend(asset);
        if (IERC20(asset).balanceOf(address(this)) < amount) revert InsufficientBalance();
        IERC20(asset).safeTransfer(BITTY_FEE_COLLECTOR, amount);
        emit IBittyV1Owner.PremiumBought(asset, amount, until);
    }

    /**
     * The same year at the same price, paid by the caller from their own wallet (they must have
     * approved the vault for the price) instead of from the vault's balance. A library is reached by
     * delegatecall, so `msg.sender` is the vault's caller. The vault's own money is never touched, so
     * whoever pays can only lower this vault's fees: accepted under a lock, refused once locked
     * forever, where it could buy nothing. Same event as {buy}: Bitty's pass cron carries either kind
     * to the owner's other vaults.
     */
    function buyFrom(address asset) external returns (uint64 until) {
        if (LockLib.lockedForever()) revert VaultLocked();
        uint256 amount;
        (amount, until) = _extend(asset);
        IERC20(asset).safeTransferFrom(msg.sender, BITTY_FEE_COLLECTOR, amount);
        emit IBittyV1Owner.PremiumBought(asset, amount, until);
    }

    /**
     * The price of a year in `asset`, and the vault's premium moved a year on. Written before the
     * payment moves, which then reverts it all if it fails.
     */
    function _extend(address asset) private returns (uint256 amount, uint64 until) {
        IBittyV1Guard guard = IBittyV1Guard(BITTY_GUARD);
        uint256 price = guard.getUint(PREMIUM_YEARLY_PRICE_KEY);
        if (price == 0) price = DEFAULT_PREMIUM_YEARLY_PRICE;

        VaultStorage storage $ = BittyStorage.vault();
        if ((guard.assetCategory(asset) & ASSET_STABLE_COIN) != 0) {
            amount = price * 10 ** IERC20Metadata(asset).decimals();
        } else if (asset == $.gasWrapped) {
            amount = _nativeAmount(guard, asset, price);
        } else {
            revert InvalidAsset();
        }

        uint256 from = $.premiumUntil;
        if (from < block.timestamp) {
            from = block.timestamp;
            $.premiumSince = uint64(block.timestamp);
        }
        until = uint64(from + PREMIUM_YEAR);
        $.premiumUntil = until;
    }

    /**
     * The native coin worth `price` dollars on the guard's feed, rounded up so the collector is never
     * paid less than the price. The feed is checked as for a trade: stale or missing, the buy reverts.
     */
    function _nativeAmount(IBittyV1Guard guard, address asset, uint256 price) private view returns (uint256) {
        PriceLib.requireSequencerUp(guard.sequencerUptimeFeed());
        PriceFeed memory feed = guard.priceFeed(asset);
        PriceFeed memory quoteFeed;
        if (feed.hasQuote) quoteFeed = guard.priceFeed(feed.quote);
        uint256 unit = 10 ** IERC20Metadata(asset).decimals();
        uint256 unitUsd = PriceLib.usdValue(asset, 0, unit, Math.Rounding.Floor, feed, quoteFeed);
        return Math.mulDiv(price * 1e18, unit, unitUsd, Math.Rounding.Ceil);
    }

    /**
     * Premium bought on another chain, signed by the guard's pass signer. The signer can only lower
     * this vault's fees, never move its money; a leaked key costs Bitty fees until the guard swaps it.
     *
     * `since` is when the owner's run began where they paid. Adopting it keeps the time-split yield
     * fee honest across chains: the owner paid for premium from then, but never earlier. A run that
     * meets or overlaps this vault's own stays one run; one after a gap starts afresh, as a buy does.
     */
    function applyPass(address vaultOwner, uint64 since, uint64 until, bytes calldata signature) external {
        if (since >= until || since > block.timestamp) revert PremiumPassInvalid();
        address signer = IBittyV1Guard(BITTY_GUARD).getAddress(PREMIUM_PASS_SIGNER_KEY);
        bytes32 digest = MessageHashUtils.toTypedDataHash(
            PASS_DOMAIN_SEPARATOR, keccak256(abi.encode(PASS_TYPEHASH, vaultOwner, since, until))
        );
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, signature);
        if (signer == address(0) || err != ECDSA.RecoverError.NoError || recovered != signer) {
            revert PremiumPassInvalid();
        }

        VaultStorage storage $ = BittyStorage.vault();
        uint64 current = $.premiumUntil;
        if (until <= current) revert PremiumPassNotNewer();
        if (current < since) $.premiumSince = since;
        else if (since < $.premiumSince) $.premiumSince = since;
        $.premiumUntil = until;
        emit IBittyV1Owner.PremiumPassApplied($.premiumSince, until);
    }
}
