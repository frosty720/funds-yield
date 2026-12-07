// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice A Hyperlane warp route (TokenRouter, core 5.7.0): KalyChain's USDC (HypERC20) and Base's USDC route
///         (HypERC20Collateral 0x2fa0…0fEB). `recipient` is the address on `destination`, left-padded to 32 bytes.
interface IWarpRoute {
	function quoteGasPayment(uint32 destination) external view returns (uint256);
	function transferRemote(uint32 destination, bytes32 recipient, uint256 amount) external payable returns (bytes32);
}
