// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Ownable} from '@openzeppelin-4/contracts/access/Ownable.sol';
import {Ownable2Step} from '@openzeppelin-4/contracts/access/Ownable2Step.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin-4/contracts/token/ERC20/utils/SafeERC20.sol';
import {EnumerableSet} from '@openzeppelin-4/contracts/utils/structs/EnumerableSet.sol';
import {IValueInterpreter} from '../interfaces/frosty/IValueInterpreter.sol';
import {ISlipstreamSwapRouter} from '../interfaces/aerodrome/ISlipstreamSwapRouter.sol';
import {IWarpRoute} from '../interfaces/hyperlane/IWarpRoute.sol';

/// @title KalyYieldPayout
/// @notice FrostyFi 2026-12-03 (Kaly yield, PLAN_KALY_YIELD_CONTRACTS_2026-12-03.md). Kaly's vaults
///         (FrostyClmStrategyPartner) pay their 20% here, in both pool tokens. Once a day the keeper calls `distribute`:
///         every token with a sell route is sold for USDC on its Aero pool, at no less than the oracle's value minus
///         `maxSlippageBps`; then the USDC is split, Kaly's share sent to KalyChain over the bridge's Base USDC route and
///         FrostyFi's paid on Base. A token whose price can't be read or whose sale fails waits for the next run.
///         Settings are the owner's (founder 2026-12-03: nothing hardcoded); there is no way to take tokens out other
///         than `distribute`.
contract KalyYieldPayout is Ownable2Step {
	using SafeERC20 for IERC20;
	using EnumerableSet for EnumerableSet.AddressSet;

	uint256 private constant BPS = 10_000;
	/// @notice The most a sale may fall short of the oracle's value (FrostyFi's liquidation cap is 3%).
	uint256 public constant MAX_SLIPPAGE_BPS = 1000;

	IERC20 public immutable usdc;
	/// @notice KalyChain's Hyperlane domain (3890).
	uint32 public immutable kalyDomain;

	IWarpRoute public bridge;
	ISlipstreamSwapRouter public swapRouter;
	IValueInterpreter public valueInterpreter;
	/// @notice Kaly's address on KalyChain, paid Kaly's share of the USDC.
	address public kalyRecipient;
	/// @notice FrostyFi's address on Base, paid the rest.
	address public frostyRecipient;
	/// @notice Kaly's share of the USDC, in basis points (founder 2026-12-03: 50/50).
	uint256 public kalyShareBps;
	uint256 public maxSlippageBps;
	/// @notice Calls `distribute` with the owner (funds-keeper).
	address public keeper;

	/// @notice The tick spacing of each token's Aero pool against USDC.
	mapping(address token => int24 tickSpacing) public sellRoute;
	EnumerableSet.AddressSet private sellTokens;

	event Sold(address indexed token, uint256 amountIn, uint256 usdcOut);
	event SaleSkipped(address indexed token, uint256 amount, bytes reason);
	event Distributed(uint256 kalyAmount, uint256 frostyAmount, bytes32 messageId);
	event SetSellRoute(address indexed token, int24 tickSpacing);
	event SetRecipients(address kalyRecipient, address frostyRecipient);
	event SetKalyShareBps(uint256 bps);
	event SetMaxSlippageBps(uint256 bps);
	event SetKeeper(address keeper);
	event SetBridge(address bridge);
	event SetSwapRouter(address swapRouter);
	event SetValueInterpreter(address valueInterpreter);

	error NotKeeperOrOwner();
	error InvalidInput();
	error NoPrice();
	error GasShort(uint256 quote);

	struct Config {
		address usdc;
		uint32 kalyDomain;
		address bridge;
		address swapRouter;
		address valueInterpreter;
		address kalyRecipient;
		address frostyRecipient;
		uint256 kalyShareBps;
		uint256 maxSlippageBps;
		address keeper;
		address owner;
	}

	constructor(Config memory cfg) Ownable(cfg.owner) {
		if (cfg.usdc == address(0) || cfg.kalyDomain == 0) revert InvalidInput();
		usdc = IERC20(cfg.usdc);
		kalyDomain = cfg.kalyDomain;
		_setBridge(cfg.bridge);
		_setSwapRouter(cfg.swapRouter);
		_setValueInterpreter(cfg.valueInterpreter);
		_setRecipients(cfg.kalyRecipient, cfg.frostyRecipient);
		_setKalyShareBps(cfg.kalyShareBps);
		_setMaxSlippageBps(cfg.maxSlippageBps);
		_setKeeper(cfg.keeper);
	}

	// ─── the daily run ──────────────────────────────────────────────────────────────────────────────────────────────

	/// @notice Sells every routed token for USDC, then splits the USDC: Kaly's share over the bridge to KalyChain,
	///         FrostyFi's on Base. Keeper or owner only, as harvests (final review I2, 2026-10-13: a public call could be
	///         timed for a sandwich; the oracle minimum bounds it either way). Payable for the bridge's gas quote, should
	///         the route ever charge one (KalyChain's Base USDC route quotes 0); what's sent beyond it is returned.
	function distribute() external payable {
		if (msg.sender != keeper && msg.sender != owner()) revert NotKeeperOrOwner();
		uint256 count = sellTokens.length();
		for (uint256 i; i < count; ++i) _sell(sellTokens.at(i));

		uint256 total = usdc.balanceOf(address(this));
		if (total == 0) {
			_refund(msg.value);
			return;
		}
		uint256 kalyAmount = total * kalyShareBps / BPS;
		uint256 frostyAmount = total - kalyAmount;

		bytes32 messageId;
		uint256 quote;
		if (kalyAmount > 0) {
			quote = bridge.quoteGasPayment(kalyDomain);
			if (msg.value < quote) revert GasShort(quote);
			usdc.forceApprove(address(bridge), kalyAmount);
			messageId = bridge.transferRemote{value: quote}(kalyDomain, bytes32(uint256(uint160(kalyRecipient))), kalyAmount);
		}
		if (frostyAmount > 0) usdc.safeTransfer(frostyRecipient, frostyAmount);
		emit Distributed(kalyAmount, frostyAmount, messageId);
		_refund(msg.value - quote);
	}

	function _refund(uint256 amount) private {
		if (amount == 0) return;
		(bool ok,) = msg.sender.call{value: amount}('');
		if (!ok) revert InvalidInput();
	}

	/// @notice What `token` would sell for at the least (the oracle's value less `maxSlippageBps`). Reverts NoPrice
	///         when the oracle can't price it now (a stock's feed out of hours is the usual case).
	function minUsdcOut(address token, uint256 amount) public view returns (uint256) {
		uint256 value = valueInterpreter.calcCanonicalAssetValue(token, amount, address(usdc));
		if (value == 0) revert NoPrice();
		return value * (BPS - maxSlippageBps) / BPS;
	}

	/// @dev Never reverts: a token it can't sell now stays for the next run.
	function _sell(address token) private {
		uint256 amount = IERC20(token).balanceOf(address(this));
		if (amount == 0) return;
		uint256 minOut;
		try this.minUsdcOut(token, amount) returns (uint256 m) {
			minOut = m;
		} catch (bytes memory reason) {
			emit SaleSkipped(token, amount, reason);
			return;
		}
		IERC20(token).forceApprove(address(swapRouter), amount);
		try swapRouter.exactInputSingle(
			ISlipstreamSwapRouter.ExactInputSingleParams({
				tokenIn: token,
				tokenOut: address(usdc),
				tickSpacing: sellRoute[token],
				recipient: address(this),
				deadline: block.timestamp,
				amountIn: amount,
				amountOutMinimum: minOut,
				sqrtPriceLimitX96: 0
			})
		) returns (uint256 out) {
			emit Sold(token, amount, out);
		} catch (bytes memory reason) {
			IERC20(token).forceApprove(address(swapRouter), 0);
			emit SaleSkipped(token, amount, reason);
		}
	}

	// ─── views ──────────────────────────────────────────────────────────────────────────────────────────────────────

	function sellTokenList() external view returns (address[] memory) {
		return sellTokens.values();
	}

	// ─── owner settings ─────────────────────────────────────────────────────────────────────────────────────────────

	/// @notice Sells `token` on its Aero pool with USDC of `tickSpacing`; 0 stops selling it.
	function setSellRoute(address token, int24 tickSpacing) external onlyOwner {
		if (token == address(0) || token == address(usdc) || tickSpacing < 0) revert InvalidInput();
		sellRoute[token] = tickSpacing;
		if (tickSpacing == 0) sellTokens.remove(token);
		else sellTokens.add(token);
		emit SetSellRoute(token, tickSpacing);
	}

	function setRecipients(address _kalyRecipient, address _frostyRecipient) external onlyOwner {
		_setRecipients(_kalyRecipient, _frostyRecipient);
	}

	function setKalyShareBps(uint256 bps) external onlyOwner {
		_setKalyShareBps(bps);
	}

	function setMaxSlippageBps(uint256 bps) external onlyOwner {
		_setMaxSlippageBps(bps);
	}

	function setKeeper(address _keeper) external onlyOwner {
		_setKeeper(_keeper);
	}

	function setBridge(address _bridge) external onlyOwner {
		_setBridge(_bridge);
	}

	function setSwapRouter(address _swapRouter) external onlyOwner {
		_setSwapRouter(_swapRouter);
	}

	function setValueInterpreter(address _valueInterpreter) external onlyOwner {
		_setValueInterpreter(_valueInterpreter);
	}

	function _setRecipients(address _kalyRecipient, address _frostyRecipient) private {
		if (_kalyRecipient == address(0) || _frostyRecipient == address(0)) revert InvalidInput();
		kalyRecipient = _kalyRecipient;
		frostyRecipient = _frostyRecipient;
		emit SetRecipients(_kalyRecipient, _frostyRecipient);
	}

	function _setKalyShareBps(uint256 bps) private {
		if (bps > BPS) revert InvalidInput();
		kalyShareBps = bps;
		emit SetKalyShareBps(bps);
	}

	function _setMaxSlippageBps(uint256 bps) private {
		if (bps > MAX_SLIPPAGE_BPS) revert InvalidInput();
		maxSlippageBps = bps;
		emit SetMaxSlippageBps(bps);
	}

	function _setKeeper(address _keeper) private {
		if (_keeper == address(0)) revert InvalidInput();
		keeper = _keeper;
		emit SetKeeper(_keeper);
	}

	function _setBridge(address _bridge) private {
		if (_bridge == address(0)) revert InvalidInput();
		bridge = IWarpRoute(_bridge);
		emit SetBridge(_bridge);
	}

	function _setSwapRouter(address _swapRouter) private {
		if (_swapRouter == address(0)) revert InvalidInput();
		swapRouter = ISlipstreamSwapRouter(_swapRouter);
		emit SetSwapRouter(_swapRouter);
	}

	function _setValueInterpreter(address _valueInterpreter) private {
		if (_valueInterpreter == address(0)) revert InvalidInput();
		valueInterpreter = IValueInterpreter(_valueInterpreter);
		emit SetValueInterpreter(_valueInterpreter);
	}
}
