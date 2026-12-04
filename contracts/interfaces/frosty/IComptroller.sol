// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice The parts of a FrostyFi fund the agent uses (funds-core src/core/Comptroller.sol, read 2026-12-03).
interface IComptroller {
	function requestDeposit(uint256 assets, uint256 maxSharePrice) external;
	function cancelDepositRequest() external;
	function executeDepositRequest(address depositor) external;
	function depositRequests(address depositor) external view returns (uint256 assets, uint64 requestedAt, uint256 maxSharePrice);
	function minRequestDuration() external view returns (uint256);
	function executionWindow() external view returns (uint256);
	function shutDown() external view returns (bool);
	function ownerDepositsPaused() external view returns (bool);
	function guardianDepositsPaused() external view returns (bool);
	function shares() external view returns (address);
	function denominationAsset() external view returns (address);
	function redemptionQueue() external view returns (address);
}
