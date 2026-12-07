// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice Aero's Slipstream SwapRouter (funds-core ISlipstreamSwapRouter, the interface its Aero adapter calls the live
///         router 0x9Ee3…D418 with).
interface ISlipstreamSwapRouter {
	struct ExactInputSingleParams {
		address tokenIn;
		address tokenOut;
		int24 tickSpacing;
		address recipient;
		uint256 deadline;
		uint256 amountIn;
		uint256 amountOutMinimum;
		uint160 sqrtPriceLimitX96;
	}

	function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}
