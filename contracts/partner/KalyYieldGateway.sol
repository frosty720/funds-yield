// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Router} from '@hyperlane-xyz/core/contracts/client/Router.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {SafeERC20} from '@openzeppelin-4/contracts/token/ERC20/utils/SafeERC20.sol';
import {ReentrancyGuardUpgradeable} from '@openzeppelin/contracts-upgradeable/security/ReentrancyGuardUpgradeable.sol';
import {KalyYieldMessages as Msg} from './KalyYieldMessages.sol';
import {IWarpRoute} from '../interfaces/hyperlane/IWarpRoute.sol';
import {IVaultNft} from '../interfaces/kaly/IVaultNft.sol';

/// @title KalyYieldGateway
/// @notice Kaly yield on KalyChain (2026-12-03, FrostyFunds/PLAN_KALY_YIELD_CONTRACTS_2026-12-03.md). Customers deposit
///         USDC here and hold a record of their Kaly Fund shares; the fund itself is on Base, where KalyFundAgent is its
///         only investor. A deposit sends its USDC to the agent over the bridge's USDC route with a DEPOSIT message;
///         CREDIT tells this gateway how many fund shares a batch of deposits bought. A withdrawal sends WITHDRAW, and
///         PAY brings each part of its USDC back as the fund pays it (the fund pays when its manager frees cash, so a
///         withdrawal can take days). REFUND returns deposits the fund didn't take (its deposits were paused).
///         Behind a proxy owned by the founder; the agent on Base is its one enrolled router.
contract KalyYieldGateway is Router, ReentrancyGuardUpgradeable {
	using SafeERC20 for IERC20;

	enum Status {
		None,
		Pending,
		Done,
		Refunded
	}

	struct Deposit {
		address user;
		Status status;
		uint256 amount;
		uint256 shares;
	}

	struct Withdrawal {
		address user;
		Status status;
		uint256 shares;
		uint256 paid;
	}

	/// @notice Base's Hyperlane domain, where the agent is.
	uint32 public immutable baseDomain;

	/// @notice KalyChain's bridged USDC: the token and its warp route are one contract (HypERC20).
	IERC20 public usdc;
	IVaultNft public vaultNft;
	/// @notice The least a depositor's Vault NFT must have cost, in whole USD (founder 2026-11-30: $100).
	uint256 public minNftUsd;

	uint256 public depositCount;
	uint256 public withdrawalCount;
	mapping(uint256 id => Deposit) public deposits;
	mapping(uint256 id => Withdrawal) public withdrawals;

	/// @notice Fund shares credited to `user` and not asked back.
	mapping(address user => uint256) public sharesOf;
	/// @notice USDC `user` has sent to the fund that isn't invested yet.
	mapping(address user => uint256) public pendingDepositOf;
	/// @notice Shares `user` has asked to withdraw that aren't fully paid yet.
	mapping(address user => uint256) public pendingWithdrawSharesOf;

	uint256[43] private __gap;

	event Deposited(uint256 indexed id, address indexed user, uint256 amount, uint256 nftId);
	event WithdrawRequested(uint256 indexed id, address indexed user, uint256 shares);
	event Credited(uint256 indexed id, address indexed user, uint256 shares);
	event Refunded(uint256 indexed id, address indexed user, uint256 amount);
	event WithdrawalPaid(uint256 indexed id, address indexed user, uint256 amount, bool done);
	event SetVaultNft(address vaultNft, uint256 minNftUsd);

	error ZeroAmount();
	error NotNftOwner();
	error NftTooSmall(uint256 priceUsd);
	error NotEnoughShares();
	error GasShort(uint256 quote);
	error WrongStatus(uint256 id);
	error AmountsDiffer();
	error UsdcNotArrived(uint256 needed, uint256 held);
	error UnknownMessage(uint8 kind);
	error RefundFailed();

	/// @custom:oz-upgrades-unsafe-allow constructor
	constructor(address _mailbox, uint32 _baseDomain) Router(_mailbox) {
		baseDomain = _baseDomain;
		_disableInitializers();
	}

	/// @param _hook 0: the Mailbox's default hook (as KalyChain's USDC route).
	/// @param _ism 0: the Mailbox's default security module (as KalyChain's USDC route).
	function initialize(
		address _usdc,
		address _vaultNft,
		uint256 _minNftUsd,
		address _hook,
		address _ism,
		address _owner
	) external initializer {
		_MailboxClient_initialize(_hook, _ism, _owner);
		__ReentrancyGuard_init();
		usdc = IERC20(_usdc);
		_setVaultNft(_vaultNft, _minNftUsd);
	}

	// ─── customers ──────────────────────────────────────────────────────────────────────────────────────────────────

	/// @notice Sends `amount` USDC to Kaly Fund. Needs the caller's Vault NFT `nftId` of at least `minNftUsd`, and
	///         `quoteDeposit()` in KMT for the bridge (anything above it is returned).
	function deposit(uint256 amount, uint256 nftId) external payable nonReentrant returns (uint256 id) {
		if (amount == 0) revert ZeroAmount();
		_checkNft(nftId);
		usdc.safeTransferFrom(msg.sender, address(this), amount);

		id = ++depositCount;
		deposits[id] = Deposit({user: msg.sender, status: Status.Pending, amount: amount, shares: 0});
		pendingDepositOf[msg.sender] += amount;

		bytes memory body = Msg.deposit(id, amount);
		(uint256 routeFee, uint256 messageFee) = _depositFees(body);
		if (msg.value < routeFee + messageFee) revert GasShort(routeFee + messageFee);
		IWarpRoute(address(usdc)).transferRemote{value: routeFee}(baseDomain, _mustHaveRemoteRouter(baseDomain), amount);
		_Router_dispatch(baseDomain, messageFee, body, '', address(hook));
		_refund(msg.value - routeFee - messageFee);
		emit Deposited(id, msg.sender, amount, nftId);
	}

	/// @notice Asks for `shares` of the caller's fund shares back as USDC. Paid when the fund pays (see the contract's
	///         notice); can't be cancelled. Needs `quoteWithdraw()` in KMT.
	function requestWithdraw(uint256 shares) external payable nonReentrant returns (uint256 id) {
		if (shares == 0) revert ZeroAmount();
		if (sharesOf[msg.sender] < shares) revert NotEnoughShares();
		sharesOf[msg.sender] -= shares;
		pendingWithdrawSharesOf[msg.sender] += shares;

		id = ++withdrawalCount;
		withdrawals[id] = Withdrawal({user: msg.sender, status: Status.Pending, shares: shares, paid: 0});

		bytes memory body = Msg.withdraw(id, shares);
		uint256 fee = _Router_quoteDispatch(baseDomain, body, '', address(hook));
		if (msg.value < fee) revert GasShort(fee);
		_Router_dispatch(baseDomain, fee, body, '', address(hook));
		_refund(msg.value - fee);
		emit WithdrawRequested(id, msg.sender, shares);
	}

	// ─── views ──────────────────────────────────────────────────────────────────────────────────────────────────────

	/// @notice The KMT a deposit needs for the bridge.
	function quoteDeposit() external view returns (uint256) {
		(uint256 routeFee, uint256 messageFee) = _depositFees(Msg.deposit(type(uint256).max, type(uint256).max));
		return routeFee + messageFee;
	}

	/// @notice The KMT a withdrawal request needs for the bridge.
	function quoteWithdraw() external view returns (uint256) {
		return _Router_quoteDispatch(baseDomain, Msg.withdraw(type(uint256).max, type(uint256).max), '', address(hook));
	}

	/// @notice What Yasukey shows as "my position": fund shares held, USDC on its way in, shares on their way out.
	function positionOf(address user) external view returns (uint256 shares, uint256 pendingDeposit, uint256 pendingWithdrawShares) {
		return (sharesOf[user], pendingDepositOf[user], pendingWithdrawSharesOf[user]);
	}

	// ─── messages from the agent ────────────────────────────────────────────────────────────────────────────────────

	/// @dev Router.handle has checked the sender is the enrolled agent on Base.
	function _handle(uint32, bytes32, bytes calldata message) internal override {
		(uint8 kind, bytes memory payload) = Msg.kind(message);
		if (kind == Msg.CREDIT) {
			(uint256[] memory ids, uint256 usdcIn, uint256 shares) = abi.decode(payload, (uint256[], uint256, uint256));
			_credit(ids, usdcIn, shares);
		} else if (kind == Msg.REFUND) {
			(uint256[] memory ids, uint256 amount) = abi.decode(payload, (uint256[], uint256));
			_refundDeposits(ids, amount);
		} else if (kind == Msg.PAY) {
			(uint256[] memory ids, uint256 totalShares, uint256 settled, uint256 amount, bool done) =
				abi.decode(payload, (uint256[], uint256, uint256, uint256, bool));
			_pay(ids, totalShares, settled, amount, done);
		} else {
			revert UnknownMessage(kind);
		}
	}

	/// @dev Each deposit's part of the shares, by its USDC; the last takes the rounding, so all `shares` are credited.
	function _credit(uint256[] memory ids, uint256 usdcIn, uint256 shares) private {
		if (_depositTotal(ids) != usdcIn) revert AmountsDiffer();
		uint256 left = shares;
		for (uint256 i; i < ids.length; ++i) {
			Deposit storage d = deposits[ids[i]];
			uint256 part = i == ids.length - 1 ? left : shares * d.amount / usdcIn;
			left -= part;
			d.status = Status.Done;
			d.shares = part;
			sharesOf[d.user] += part;
			pendingDepositOf[d.user] -= d.amount;
			emit Credited(ids[i], d.user, part);
		}
	}

	function _refundDeposits(uint256[] memory ids, uint256 amount) private {
		if (_depositTotal(ids) != amount) revert AmountsDiffer();
		_requireArrived(amount);
		for (uint256 i; i < ids.length; ++i) {
			Deposit storage d = deposits[ids[i]];
			d.status = Status.Refunded;
			pendingDepositOf[d.user] -= d.amount;
			usdc.safeTransfer(d.user, d.amount);
			emit Refunded(ids[i], d.user, d.amount);
		}
	}

	/// @dev Each withdrawal's part of this payment, by its shares; the last takes the rounding. The bridge doesn't keep
	///      the agent's order, and a PAY that arrives before its USDC is retried later, so an earlier part can land after
	///      the `done` one: it is paid all the same (review 2026-12-03: refused, its USDC stayed here for good).
	function _pay(uint256[] memory ids, uint256 totalShares, uint256 settled, uint256 amount, bool done) private {
		uint256 sum;
		for (uint256 i; i < ids.length; ++i) {
			Withdrawal storage w = withdrawals[ids[i]];
			if (w.status != Status.Pending && w.status != Status.Done) revert WrongStatus(ids[i]);
			sum += w.shares;
		}
		if (sum != totalShares || settled > totalShares) revert AmountsDiffer();
		_requireArrived(amount);
		uint256 left = amount;
		for (uint256 i; i < ids.length; ++i) {
			Withdrawal storage w = withdrawals[ids[i]];
			uint256 part = i == ids.length - 1 ? left : amount * w.shares / totalShares;
			left -= part;
			w.paid += part;
			if (done && w.status == Status.Pending) {
				w.status = Status.Done;
				pendingWithdrawSharesOf[w.user] -= w.shares;
			}
			if (part > 0) usdc.safeTransfer(w.user, part);
			emit WithdrawalPaid(ids[i], w.user, part, w.status == Status.Done);
		}
	}

	function _depositTotal(uint256[] memory ids) private view returns (uint256 sum) {
		for (uint256 i; i < ids.length; ++i) {
			Deposit storage d = deposits[ids[i]];
			if (d.status != Status.Pending) revert WrongStatus(ids[i]);
			sum += d.amount;
		}
	}

	/// @dev The USDC travels as its own message: until it's here, revert so the relayer retries this one.
	function _requireArrived(uint256 amount) private view {
		uint256 held = usdc.balanceOf(address(this));
		if (held < amount) revert UsdcNotArrived(amount, held);
	}

	// ─── internals ──────────────────────────────────────────────────────────────────────────────────────────────────

	function _checkNft(uint256 nftId) private view {
		if (vaultNft.ownerOf(nftId) != msg.sender) revert NotNftOwner();
		(uint256 priceUsd,,,,) = vaultNft.tiers(vaultNft.tierOf(nftId));
		if (priceUsd < minNftUsd) revert NftTooSmall(priceUsd);
	}

	function _depositFees(bytes memory body) private view returns (uint256 routeFee, uint256 messageFee) {
		routeFee = IWarpRoute(address(usdc)).quoteGasPayment(baseDomain);
		messageFee = _Router_quoteDispatch(baseDomain, body, '', address(hook));
	}

	function _refund(uint256 amount) private {
		if (amount == 0) return;
		(bool ok,) = msg.sender.call{value: amount}('');
		if (!ok) revert RefundFailed();
	}

	// ─── owner ──────────────────────────────────────────────────────────────────────────────────────────────────────

	function setVaultNft(address _vaultNft, uint256 _minNftUsd) external onlyOwner {
		_setVaultNft(_vaultNft, _minNftUsd);
	}

	function _setVaultNft(address _vaultNft, uint256 _minNftUsd) private {
		vaultNft = IVaultNft(_vaultNft);
		minNftUsd = _minNftUsd;
		emit SetVaultNft(_vaultNft, _minNftUsd);
	}
}
