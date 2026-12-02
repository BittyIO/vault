// SPDX-License-Identifier: AGPL-3.0-only
pragma solidity ^0.8.34;

/**
 * The premium half of an adapter (protocol-store's IBittyV1Premium), declared here so the vault does
 * not wait on a protocol-contracts bump. The vault asks {supportsPremium} once per clone version and
 * keeps the answer in {ProtocolInstance-premium}; the rest it calls only on a clone that said yes.
 */
interface IBittyV1PremiumAdapter {
    function supportsPremium() external view returns (bool);

    function premiumWithdraw(address asset, uint256 amount, address recipient, uint64 premiumSince, uint64 premiumUntil)
        external
        returns (uint256 delivered);

    function premiumBridge(address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        payable
        returns (uint256 received);

    function premiumBridgeTo(
        address token,
        uint256 amount,
        uint256 fee,
        uint256 destinationChainId,
        bytes32 recipient,
        bytes calldata data
    ) external returns (uint256 received);
}
