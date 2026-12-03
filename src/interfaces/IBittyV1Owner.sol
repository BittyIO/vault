// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

import {AutoYield, IBittyV1Vault} from "./IBittyV1Vault.sol";

/**
 * @title IBittyV1Owner
 * @notice The owner-only vault surface: configuration, the locks, sub-account guardrails, payment
 *         creation, and the whitelisted-recipient payout. Implemented by {BittyV1Vault}. Reads and
 *         permissionless calls live in {IBittyV1Vault}; trading and yield in {IBittyV1DeFi}.
 */
interface IBittyV1Owner {
    /**
     * The whole risk surface, in three numbers. `type(uint256).max` in any means "leave it alone",
     * so the owner can set one without restating the others.
     *
     * Four numbers stood here: a protection window for new payees, a send cap, the period that cap
     * ran over, and a timelock on changing any of it. Owners only ever had two questions, and the
     * rest was one of them asked twice — a protection window and a change timelock are both "how
     * long do I get to notice", and with one cap over a fixed day there is nothing for a separate
     * period to vary.
     *
     * A vault created from 1.1.1 on starts open: no timelock, and no limit on either allowance
     * (`type(uint64).max - 1`), so regular sends take any asset and amount and trades and bridges are
     * not priced. The owner protects it by setting numbers, each a tightening, so at once. One never
     * set reads, on a vault created before 1.1.1, as 1 day and, from 1.0.10, sends off and 1,000 for
     * losses; before 1.0.10, 10,000 for each allowance.
     *
     * `timelock` is the single wait in front of everything deferred: a new whitelisted recipient, the
     * removal of one the owner can already pay, an asset-manager grant, a handover of the
     * vault, and any loosening of these numbers. Any number of seconds from 0 to 30 days, the
     * owner's choice: a short one leaves little time to notice a stolen key and lock the vault
     * before what it deferred takes effect. Above 0, both allowances must be
     * numbers, not no limit ({TimelockNeedsLimits}), so going back to no limit means lowering the
     * timelock to 0 first, which waits out the timelock in force.
     * `sendDailyAllowance` is the ceiling on what may leave through regular sends, in whole USD per
     * day, from 0 to 1,000,000, or no limit; 0 turns regular sends off. Under a ceiling, regular sends
     * are held to stablecoins, the only assets that can be metered without reading a price. More than
     * this, and any other asset, leaves through a whitelisted recipient.
     *
     * `dailyLossAllowance` bounds what market trades and bridges lose, from 0 to 1,000,000 whole USD
     * per day, or no limit; 0 turns both off. A trade is a way out of the vault too: a leaked key that
     * sells into a pool it set up itself takes value without sending anything. So under a ceiling every
     * market trade, the owner's or an asset manager's, is valued at oracle price (a stablecoin counts
     * as a dollar), must come out within 5% of what it gave up, and what it came out short — price
     * impact and fees included — is charged against this ceiling. Only assets with a price feed can be
     * traded at market. A bridge is charged the same way for what does not arrive on the other side:
     * the bridge's cost and Bitty's fee.
     * The two ceilings are kept apart so that trading and bridging never use up what may be sent, and
     * sending never uses up what they may lose.
     *
     * All three move under the ratchet: tightening applies at once, loosening waits out the timelock
     * in force when it was asked for.
     */
    struct RiskSettings {
        uint256 timelock;
        uint256 sendDailyAllowance;
        uint256 dailyLossAllowance;
    }

    event WhitelistedRecipientSet(uint256 indexed id, address recipient);
    /**
     * @notice A whitelisted recipient on another chain, paid only by a bridge. See
     *         {IBittyV1DeFi-addWhitelistedRecipientOn}.
     */
    event WhitelistedRecipientSetOn(uint256 indexed id, uint256 chainId, bytes32 recipient);
    event WhitelistedRecipientsRemoved(uint256[] ids);
    event WhitelistedRecipientRemovalQueued(uint256 indexed id, uint64 effectiveAt);

    event AssetsUpdated(address[] addAssets, address[] removeAssets);
    event ProtocolsUpdated(address[] addProtocols, address[] removeProtocols);
    /**
     * @notice The vault switched which allow list gates it: Bitty's catalogue (`ownAllowList` false) or
     *         its own list on top of it (true). Takes effect at once.
     */
    event OwnAllowListSet(bool ownAllowList);
    /**
     * @notice The auto-yield route for `asset` now deposits into `protocol`; zero clears it.
     */
    event AutoYieldingSet(address indexed asset, address protocol);
    event RiskSettingsUpdated(RiskSettings riskSettings);
    event WhitelistedRecipientPaid(uint256 indexed id, address recipient, address asset, uint256 amount);
    event Retrieved721(address indexed contractAddress, uint256 indexed tokenId, address indexed to);
    event TokenAsGasSet(bool enabled, address[] assets, uint64 dailyLimit);
    event ActivationFeePaid(address indexed asset, uint256 amount);
    event PremiumBought(address indexed asset, uint256 amount, uint64 premiumUntil);
    event PremiumPassApplied(uint64 premiumSince, uint64 premiumUntil);
    event RelayerFeePaid(address indexed asset, uint256 amount, uint256 spentToday, uint256 remainingToday);

    event LockLevelSet(uint8 level, uint64 closedEpoch);

    event OwnershipTransferQueued(address indexed newOwner, uint64 readyAt);
    event OwnershipTransferCancelled(address indexed newOwner);

    /**
     * @notice Update the assets.
     * @param addAssets The assets to add.
     * @param removeAssets The assets to remove.
     */
    function updateAssets(address[] memory addAssets, address[] memory removeAssets) external;

    /**
     * @notice Update the protocols.
     * @param addProtocols The protocols to add.
     * @param removeProtocols The protocols to remove.
     */
    function updateProtocols(address[] memory addProtocols, address[] memory removeProtocols) external;

    /**
     * @notice Set the token-as-gas settings.
     * @param assets The assets that may pay for relayed gas: stablecoins and/or the vault's WETH.
     * @param dailyLimit The daily limit for token-as-gas operations, in whole USD.
     */
    function setTokenAsGas(address[] calldata assets, uint64 dailyLimit) external;

    /**
     * @notice Disable token-as-gas operations.
     */
    function disableTokenAsGas() external;

    /**
     * @notice Set the auto yieldings.
     * @param routes The auto yieldings to set.
     */
    function setAutoYieldings(AutoYield[] calldata routes) external;

    /**
     * @notice Set any of the vault's wait, its regular-send daily allowance and its daily loss
     *         allowance.
     * @dev Reverts {RiskTimelockTooLong} for a timelock above 30 days, and
     *      {RiskAllowanceOutOfRange} for an allowance above its ceiling. An allowance of
     *      `type(uint64).max - 1` is no limit: for sends, any asset, uncapped; for losses, trades and
     *      bridges unpriced. Under either lock only the
     *      daily loss allowance may change, and only downward; anything else
     *      reverts {VaultLocked}.
     * @param riskSettings The three numbers, with `type(uint256).max` in any to leave it alone.
     */
    function updateRisk(RiskSettings calldata riskSettings) external;

    /**
     * @notice Send an ERC-721 token to a whitelisted recipient. An NFT cannot be valued, so it cannot
     *         be metered by the send allowance; it leaves only the way unmetered value does. Allowed
     *         under either lock.
     * @dev Reverts as a payout to the recipient would: {WhitelistedRecipientNotFound},
     *      {ProtectionPeriodNotEnded} before it matures, {VaultLocked} for one a lock voided.
     * @param contractAddress The address of the ERC-721 contract.
     * @param tokenId The token ID to send.
     * @param recipientId The id of the whitelisted recipient to send it to.
     */
    function retrieve721(address contractAddress, uint256 tokenId, uint256 recipientId) external;

    /**
     * @notice Send to a whitelisted recipient.
     * @param id The id of the whitelisted recipient.
     * @param asset The asset to send.
     * @param amount The amount to send.
     * @param withdrawProtocols The withdrawable protocols to use.
     * @param withdrawAmounts The amounts to withdraw from the withdrawable protocols.
     */
    function sendToWhitelistedRecipient(
        uint256 id,
        address asset,
        uint256 amount,
        address[] calldata withdrawProtocols,
        uint256[] calldata withdrawAmounts
    ) external;

    /**
     * @notice Set the auto yielding for an asset.
     * @param route The auto yielding route.
     */
    function setAutoYielding(AutoYield calldata route) external;
}
