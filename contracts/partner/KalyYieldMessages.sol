// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice The messages KalyYieldGateway (KalyChain) and KalyFundAgent (Base) send each other over KalyChain's
///         Hyperlane bridge (Kaly yield, 2026-12-03). USDC travels separately, over the bridge's USDC route; a message
///         that pays out USDC waits (reverts, and the relayer retries it) until that USDC has arrived.
library KalyYieldMessages {
	/// @notice Gateway → agent: deposit `id` sent `amount` USDC to the agent.
	uint8 internal constant DEPOSIT = 1;
	/// @notice Gateway → agent: withdrawal `id` asks for `shares` of the fund.
	uint8 internal constant WITHDRAW = 2;
	/// @notice Agent → gateway: deposits `ids` (`usdc` in all) were invested for `shares`.
	uint8 internal constant CREDIT = 3;
	/// @notice Agent → gateway: deposits `ids` (`usdc` in all) were not invested and their USDC is on its way back.
	uint8 internal constant REFUND = 4;
	/// @notice Agent → gateway: of withdrawals `ids` (`totalShares` in all), `settledShares` more were paid `usdc`;
	///         `done` when the last of them is paid.
	uint8 internal constant PAY = 5;

	function deposit(uint256 id, uint256 amount) internal pure returns (bytes memory) {
		return abi.encode(DEPOSIT, abi.encode(id, amount));
	}

	function withdraw(uint256 id, uint256 shares) internal pure returns (bytes memory) {
		return abi.encode(WITHDRAW, abi.encode(id, shares));
	}

	function credit(uint256[] memory ids, uint256 usdc, uint256 shares) internal pure returns (bytes memory) {
		return abi.encode(CREDIT, abi.encode(ids, usdc, shares));
	}

	function refund(uint256[] memory ids, uint256 usdc) internal pure returns (bytes memory) {
		return abi.encode(REFUND, abi.encode(ids, usdc));
	}

	function pay(uint256[] memory ids, uint256 totalShares, uint256 settledShares, uint256 usdc, bool done)
		internal
		pure
		returns (bytes memory)
	{
		return abi.encode(PAY, abi.encode(ids, totalShares, settledShares, usdc, done));
	}

	function kind(bytes calldata message) internal pure returns (uint8 kind_, bytes memory payload) {
		return abi.decode(message, (uint8, bytes));
	}
}
