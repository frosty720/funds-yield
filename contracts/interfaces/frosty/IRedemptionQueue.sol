// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice The parts of funds-core's redemption queue the agent uses (src/redemption/RedemptionQueue.sol, read 2026-12-03).
interface IRedemptionQueue {
	struct Request {
		address investor;
		uint64 requestedAt;
		bool open;
		uint256 shares; // still escrowed: a part-paid request keeps the rest
	}

	function requestRedeem(address comptroller, uint256 shares) external returns (uint256 id);
	function requestOf(address comptroller, address investor) external view returns (bool exists, uint256 id, Request memory request);
}
