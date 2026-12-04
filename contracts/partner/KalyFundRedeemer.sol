// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin-4/contracts/token/ERC20/utils/SafeERC20.sol';
import {IRedemptionQueue} from '../interfaces/frosty/IRedemptionQueue.sol';
import {IKalyFundRedeemer} from '../interfaces/kaly/IKalyFundRedeemer.sol';

/// @title KalyFundRedeemer
/// @notice Holds Kaly Fund's withdrawals for KalyFundAgent (2026-12-03). The fund's queue pays a withdrawal with a plain
///         USDC transfer and returns a bounced one's shares the same way, both at times the agent doesn't choose, and
///         deposits' USDC and shares reach the agent the same way. A holder of its own keeps them apart: what lands
///         here is withdrawal money, what lands on the agent is deposit money. Only the agent can move anything.
contract KalyFundRedeemer is IKalyFundRedeemer {
	using SafeERC20 for IERC20;

	address public immutable agent;

	error NotAgent();

	constructor() {
		agent = msg.sender;
	}

	modifier onlyAgent() {
		if (msg.sender != agent) revert NotAgent();
		_;
	}

	/// @inheritdoc IKalyFundRedeemer
	function requestRedeem(IRedemptionQueue queue, address fund, IERC20 shares, uint256 amount) external onlyAgent {
		shares.forceApprove(address(queue), amount);
		queue.requestRedeem(fund, amount);
	}

	/// @inheritdoc IKalyFundRedeemer
	function send(IERC20 token, address to, uint256 amount) external onlyAgent {
		token.safeTransfer(to, amount);
	}
}
