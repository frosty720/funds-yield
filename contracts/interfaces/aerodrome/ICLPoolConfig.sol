// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice What a pool deployer checks on an Aero Slipstream pool: its two tokens and the factory that made it.
interface ICLPoolConfig {
	function token0() external view returns (address);
	function token1() external view returns (address);
	function factory() external view returns (address);
}
