// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Router} from '@hyperlane-xyz/core/contracts/client/Router.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin-4/contracts/token/ERC20/utils/SafeERC20.sol';
import {ReentrancyGuardUpgradeable} from '@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol';
import {KalyYieldMessages as Msg} from './KalyYieldMessages.sol';
import {KalyFundRedeemer} from './KalyFundRedeemer.sol';
import {IWarpRoute} from '../interfaces/hyperlane/IWarpRoute.sol';
import {IComptroller} from '../interfaces/frosty/IComptroller.sol';
import {IRedemptionQueue} from '../interfaces/frosty/IRedemptionQueue.sol';
import {IKalyFundRedeemer} from '../interfaces/kaly/IKalyFundRedeemer.sol';

/// @title KalyFundAgent
/// @notice Kaly Fund's only investor on Base (Kaly yield, 2026-12-03, FrostyFunds/PLAN_KALY_YIELD_CONTRACTS_2026-12-03.md),
///         for the customers of KalyYieldGateway on KalyChain, its one enrolled router.
///         - Deposits: each DEPOSIT waits here with its USDC; up to MAX_BATCH of them go into the fund as one request
///           (the fund takes one open request per address). Once it's executed (funds-keeper executes deposits, and
///           `finish` does when it's due), CREDIT tells the gateway the shares it bought. While the fund takes no
///           deposits, waiting ones go back with REFUND.
///         - Withdrawals: WITHDRAWs wait, then up to MAX_BATCH go to the fund's redemption queue as one request, held by
///           KalyFundRedeemer. Whatever the queue pays, in part or in full and whenever the manager frees cash, goes back
///           with PAY.
///         - `finish` moves everything on that is due; anyone may call it, every incoming message runs it, and
///           funds-keeper calls it every few minutes. A step that can't run now is skipped and logged, never blocking the
///           others.
///         USDC goes back over KalyChain's Base USDC route. Behind a proxy owned by the founder.
///         Deployed before the fund (founder 2026-12-04): the owner names the fund once with `setFund`, and it never
///         changes. Until then incoming messages revert (the relayer retries them) and `finish` does nothing.
contract KalyFundAgent is Router, ReentrancyGuardUpgradeable {
	using SafeERC20 for IERC20;

	struct Item {
		uint256 id;
		uint256 amount; // USDC for a deposit, fund shares for a withdrawal
	}

	/// @notice The most deposits or withdrawals in one batch: each message's loop on KalyChain stays bounded.
	uint256 public constant MAX_BATCH = 50;

	/// @notice KalyChain's Hyperlane domain, where the gateway is.
	uint32 public immutable kalyDomain;

	IComptroller public fund;
	IRedemptionQueue public queue;
	IERC20 public usdc;
	IERC20 public shares;
	/// @notice The Base USDC route of KalyChain's bridge.
	IWarpRoute public usdcRoute;
	IKalyFundRedeemer public redeemer;

	mapping(uint256 => Item) private depositQueue;
	uint256 public depositHead;
	uint256 public depositTail;
	/// @notice USDC of the deposits waiting in the queue.
	uint256 public waitingUsdc;

	/// @notice The deposit batch: in the fund when `depositRequested`, else here.
	uint256[] private depositBatchIds;
	uint256 public depositBatchUsdc;
	bool public depositRequested;

	/// @notice Fund shares held here for the gateway's customers (not in the redemption queue).
	uint256 public sharesHeld;

	mapping(uint256 => Item) private withdrawQueue;
	uint256 public withdrawHead;
	uint256 public withdrawTail;

	/// @notice The withdrawal batch: `redeemTotal` shares, of which `redeemInQueue` are in the fund's queue,
	///         `redeemToRequeue` came back (a bounced payout) and are queued again, and `redeemSettled` are paid.
	uint256[] private redeemIds;
	uint256 public redeemTotal;
	uint256 public redeemInQueue;
	uint256 public redeemToRequeue;
	uint256 public redeemSettled;

	uint256[30] private __gap;

	event DepositQueued(uint256 indexed id, uint256 amount);
	event DepositRequested(uint256 usdc, uint256 count);
	event DepositCancelled(uint256 usdc);
	event DepositCredited(uint256 usdc, uint256 shares, uint256 count);
	event DepositRefunded(uint256 usdc, uint256 count);
	event WithdrawQueued(uint256 indexed id, uint256 shares);
	event RedeemRequested(uint256 shares, uint256 count);
	event RedeemPaid(uint256 settledShares, uint256 usdc, bool done);
	event StepFailed(string step, bytes reason);
	event FundSet(address fund, address redeemer);

	error UsdcNotArrived(uint256 needed, uint256 held);
	error UnknownMessage(uint8 kind);
	error OnlySelf();
	error FundAlreadySet();
	error FundNotSet();
	error ZeroAddress();

	/// @custom:oz-upgrades-unsafe-allow constructor
	constructor(address _mailbox, uint32 _kalyDomain) Router(_mailbox) {
		kalyDomain = _kalyDomain;
		_disableInitializers();
	}

	/// @param _usdcRoute The Base USDC route of KalyChain's bridge (HypERC20Collateral 0x2fa0…0fEB).
	/// @param _hook The route's hook (MerkleTreeHook 0x19dc…0117, as the USDC route).
	/// @param _ism The route's security module (KalyChain's validator, 0xCe28…BE3C, as the USDC route).
	function initialize(address _usdcRoute, address _hook, address _ism, address _owner) external initializer {
		_MailboxClient_initialize(_hook, _ism, _owner);
		__ReentrancyGuard_init();
		usdcRoute = IWarpRoute(_usdcRoute);
	}

	/// @notice Names Kaly Fund's comptroller, once: the customers' shares live in that fund, so it can never change.
	function setFund(address _fund) external onlyOwner {
		if (address(fund) != address(0)) revert FundAlreadySet();
		if (_fund == address(0)) revert ZeroAddress();
		fund = IComptroller(_fund);
		queue = IRedemptionQueue(fund.redemptionQueue());
		usdc = IERC20(fund.denominationAsset());
		shares = IERC20(fund.shares());
		redeemer = IKalyFundRedeemer(address(new KalyFundRedeemer()));
		emit FundSet(_fund, address(redeemer));
	}

	/// @notice Pays the bridge's fees for messages to KalyChain, should the routes charge any (both quote 0 today).
	receive() external payable {}

	// ─── moving things on ───────────────────────────────────────────────────────────────────────────────────────────

	/// @notice Does every step that is due: reports executed deposits, refunds them while the fund takes none,
	///         requests the next batch, reports withdrawal payments and sends their USDC home, queues the next batch.
	function finish() external nonReentrant {
		if (address(fund) == address(0)) return;
		_deposits();
		_withdrawals();
	}

	/// @notice Whether the fund takes deposits now (Comptroller.whenDepositsAllowed).
	function depositsOpen() public view returns (bool) {
		return !fund.shutDown() && !fund.ownerDepositsPaused() && !fund.guardianDepositsPaused();
	}

	function _deposits() private {
		bool open = depositsOpen();
		if (depositRequested) {
			(, uint64 requestedAt,) = fund.depositRequests(address(this));
			uint256 due = requestedAt + fund.minRequestDuration();
			if (requestedAt == 0) {
				_credit(); // executed (by funds-keeper)
			} else if (!open || block.timestamp > due + fund.executionWindow()) {
				fund.cancelDepositRequest(); // the USDC comes back here
				depositRequested = false;
				emit DepositCancelled(depositBatchUsdc);
			} else if (block.timestamp >= due) {
				try fund.executeDepositRequest(address(this)) {
					_credit();
				} catch (bytes memory reason) {
					emit StepFailed('executeDeposit', reason);
				}
			}
		}
		if (depositRequested) return;
		if (depositBatchUsdc == 0) _formDepositBatch();
		if (depositBatchUsdc == 0) return;
		if (open) _requestDeposit();
		else _refundDepositBatch();
	}

	function _formDepositBatch() private {
		uint256 head = depositHead;
		uint256 end = depositTail;
		if (end - head > MAX_BATCH) end = head + MAX_BATCH;
		uint256 total;
		for (uint256 i = head; i < end; ++i) {
			Item memory item = depositQueue[i];
			depositBatchIds.push(item.id);
			total += item.amount;
			delete depositQueue[i];
		}
		depositHead = end;
		waitingUsdc -= total;
		depositBatchUsdc = total;
	}

	function _requestDeposit() private {
		uint256 amount = depositBatchUsdc;
		usdc.forceApprove(address(fund), amount);
		try fund.requestDeposit(amount, type(uint256).max) {
			depositRequested = true;
			emit DepositRequested(amount, depositBatchIds.length);
		} catch (bytes memory reason) {
			usdc.forceApprove(address(fund), 0);
			emit StepFailed('requestDeposit', reason);
		}
	}

	/// @dev The shares the executed request minted: the only way shares reach this contract.
	function _credit() private {
		uint256 minted = shares.balanceOf(address(this)) - sharesHeld;
		sharesHeld += minted;
		uint256 amount = depositBatchUsdc;
		uint256[] memory ids = depositBatchIds;
		_clearDepositBatch();
		_message(Msg.credit(ids, amount, minted));
		emit DepositCredited(amount, minted, ids.length);
	}

	function _refundDepositBatch() private {
		uint256 amount = depositBatchUsdc;
		uint256[] memory ids = depositBatchIds;
		_clearDepositBatch();
		_sendUsdcHome(amount);
		_message(Msg.refund(ids, amount));
		emit DepositRefunded(amount, ids.length);
	}

	function _clearDepositBatch() private {
		delete depositBatchIds;
		depositBatchUsdc = 0;
		depositRequested = false;
	}

	function _withdrawals() private {
		if (redeemTotal > 0) _settleRedeemBatch();
		if (redeemTotal == 0 && withdrawTail > withdrawHead) {
			try this.startRedeemBatch() {} catch (bytes memory reason) {
				emit StepFailed('startRedeem', reason);
			}
		}
	}

	/// @dev What changed since the last look: the queue pays the redeemer USDC and burns the shares it paid for, and
	///      a bounced payout returns the request's shares to the redeemer. Anything sent to the redeemer by others is
	///      counted as the batch's too.
	function _settleRedeemBatch() private {
		(bool exists,, IRedemptionQueue.Request memory request) = queue.requestOf(address(fund), address(redeemer));
		uint256 remaining = exists ? request.shares : 0;
		uint256 back = shares.balanceOf(address(redeemer)) - redeemToRequeue;
		uint256 paid = usdc.balanceOf(address(redeemer));
		uint256 gone = redeemInQueue - remaining;
		uint256 settled = gone > back ? gone - back : 0;
		redeemInQueue = remaining;
		redeemToRequeue += back;
		redeemSettled += settled;
		if (redeemSettled > redeemTotal) redeemSettled = redeemTotal;

		if (paid > 0 || settled > 0) {
			bool done = redeemSettled == redeemTotal && redeemInQueue == 0 && redeemToRequeue == 0;
			uint256[] memory ids = redeemIds;
			uint256 total = redeemTotal;
			if (done) _clearRedeemBatch();
			if (paid > 0) {
				redeemer.send(usdc, address(this), paid);
				_sendUsdcHome(paid);
			}
			_message(Msg.pay(ids, total, settled, paid, done));
			emit RedeemPaid(settled, paid, done);
			if (done) return;
		}
		if (!exists && redeemToRequeue > 0) {
			try this.requeueRedeem() {} catch (bytes memory reason) {
				emit StepFailed('requeueRedeem', reason);
			}
		}
	}

	/// @notice Self-call only (a failure is caught and logged): moves the next batch's shares to the redeemer and
	///         queues them.
	function startRedeemBatch() external {
		if (msg.sender != address(this)) revert OnlySelf();
		uint256 head = withdrawHead;
		uint256 end = withdrawTail;
		if (end - head > MAX_BATCH) end = head + MAX_BATCH;
		uint256 total;
		for (uint256 i = head; i < end; ++i) {
			Item memory item = withdrawQueue[i];
			redeemIds.push(item.id);
			total += item.amount;
			delete withdrawQueue[i];
		}
		withdrawHead = end;
		sharesHeld -= total;
		redeemTotal = total;
		redeemInQueue = total;
		shares.safeTransfer(address(redeemer), total);
		redeemer.requestRedeem(queue, address(fund), shares, total);
		emit RedeemRequested(total, end - head);
	}

	/// @notice Self-call only: queues again the shares a bounced payout returned.
	function requeueRedeem() external {
		if (msg.sender != address(this)) revert OnlySelf();
		uint256 amount = redeemToRequeue;
		redeemToRequeue = 0;
		redeemInQueue += amount;
		redeemer.requestRedeem(queue, address(fund), shares, amount);
		emit RedeemRequested(amount, 0);
	}

	function _clearRedeemBatch() private {
		delete redeemIds;
		redeemTotal = 0;
		redeemInQueue = 0;
		redeemToRequeue = 0;
		redeemSettled = 0;
	}

	// ─── messages from the gateway ──────────────────────────────────────────────────────────────────────────────────

	/// @dev Router.handle has checked the sender is the enrolled gateway on KalyChain.
	function _handle(uint32, bytes32, bytes calldata message) internal override {
		if (address(fund) == address(0)) revert FundNotSet();
		(uint8 kind, bytes memory payload) = Msg.kind(message);
		if (kind == Msg.DEPOSIT) {
			(uint256 id, uint256 amount) = abi.decode(payload, (uint256, uint256));
			// the deposit's USDC is its own message: until it's here, revert so the relayer retries this one
			uint256 held = usdc.balanceOf(address(this));
			uint256 needed = waitingUsdc + (depositRequested ? 0 : depositBatchUsdc) + amount;
			if (held < needed) revert UsdcNotArrived(needed, held);
			depositQueue[depositTail++] = Item(id, amount);
			waitingUsdc += amount;
			emit DepositQueued(id, amount);
		} else if (kind == Msg.WITHDRAW) {
			(uint256 id, uint256 amount) = abi.decode(payload, (uint256, uint256));
			withdrawQueue[withdrawTail++] = Item(id, amount);
			emit WithdrawQueued(id, amount);
		} else {
			revert UnknownMessage(kind);
		}
		try this.finish() {} catch (bytes memory reason) {
			emit StepFailed('finish', reason);
		}
	}

	// ─── to KalyChain ───────────────────────────────────────────────────────────────────────────────────────────────

	function _sendUsdcHome(uint256 amount) private {
		if (amount == 0) return;
		usdc.forceApprove(address(usdcRoute), amount);
		uint256 fee = usdcRoute.quoteGasPayment(kalyDomain);
		usdcRoute.transferRemote{value: fee}(kalyDomain, _mustHaveRemoteRouter(kalyDomain), amount);
	}

	function _message(bytes memory body) private {
		uint256 fee = _Router_quoteDispatch(kalyDomain, body, '', address(hook));
		_Router_dispatch(kalyDomain, fee, body, '', address(hook));
	}

	// ─── views ──────────────────────────────────────────────────────────────────────────────────────────────────────

	function depositBatch() external view returns (uint256[] memory ids, uint256 amount, bool requested) {
		return (depositBatchIds, depositBatchUsdc, depositRequested);
	}

	function redeemBatch() external view returns (uint256[] memory ids, uint256 total, uint256 inQueue, uint256 settled) {
		return (redeemIds, redeemTotal, redeemInQueue, redeemSettled);
	}

	// ─── owner ──────────────────────────────────────────────────────────────────────────────────────────────────────

	/// @notice Takes back ETH sent for bridge fees. Only ETH: the fund's shares and USDC move only as above.
	function withdrawEth(address payable to, uint256 amount) external onlyOwner {
		(bool ok,) = to.call{value: amount}('');
		require(ok, 'ETH transfer failed');
	}
}
