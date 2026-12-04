// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {IRedemptionQueue} from '../frosty/IRedemptionQueue.sol';

/// @notice KalyFundRedeemer as KalyFundAgent, its only caller, uses it.
interface IKalyFundRedeemer {
	/// @notice Queues `amount` of the fund shares held by the redeemer for redemption.
	function requestRedeem(IRedemptionQueue queue, address fund, IERC20 shares, uint256 amount) external;

	/// @notice Sends `amount` of `token` held by the redeemer to `to`.
	function send(IERC20 token, address to, uint256 amount) external;
}
