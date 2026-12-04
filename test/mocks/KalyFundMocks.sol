// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {ERC20} from '@openzeppelin-4/contracts/token/ERC20/ERC20.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {IRedemptionQueue} from '../../contracts/interfaces/frosty/IRedemptionQueue.sol';

contract MockUsdc is ERC20 {
	constructor() ERC20('USD Coin', 'USDC') {}

	function decimals() public pure override returns (uint8) {
		return 6;
	}

	function mint(address to, uint256 amount) external {
		_mint(to, amount);
	}
}

/// @notice The Kaly Vault NFT's reads the gateway makes (vaults-core VaultManager): tiers priced in whole USD.
contract MockVaultNft {
	mapping(uint256 => address) public ownerOf;
	mapping(uint256 => uint8) public tierOf;
	uint256[] internal prices;

	constructor() {
		prices.push(50); // tier 0, as on KalyChain 2026-12-03
		prices.push(100);
		prices.push(1000);
	}

	function mint(address to, uint256 id, uint8 tier) external {
		ownerOf[id] = to;
		tierOf[id] = tier;
	}

	function tiers(uint256 index) external view returns (uint256, uint16, uint256, string memory, bool) {
		return (prices[index], 0, 0, '', true);
	}
}

/// @notice A fund's shares, moved only as funds-core's Shares: the comptroller mints and burns, and every transfer is
///         checked by the comptroller (the shares-action timelock).
contract MockShares is ERC20 {
	MockComptroller internal immutable comptroller;

	constructor() ERC20('Kaly Fund', 'KALYF') {
		comptroller = MockComptroller(msg.sender);
	}

	function mint(address to, uint256 amount) external {
		require(msg.sender == address(comptroller), 'only comptroller');
		_mint(to, amount);
	}

	function burn(address from, uint256 amount) external {
		require(msg.sender == address(comptroller), 'only comptroller');
		_burn(from, amount);
	}

	function _update(address from, address to, uint256 amount) internal override {
		if (from != address(0) && to != address(0)) comptroller.validateSharesTransfer(from, to, amount);
		super._update(from, to, amount);
	}
}

/// @notice funds-core Comptroller's deposit requests (src/core/Comptroller.sol 278-331, read 2026-12-03): one open request
///         per address, executed by anyone once `minRequestDuration` has passed and within `executionWindow`, refused
///         while deposits are paused; cancel is always allowed. Shares are minted at `sharePrice` (USDC per 1e18 shares).
contract MockComptroller {
	struct DepositRequest {
		uint256 assets;
		uint64 requestedAt;
		uint256 maxSharePrice;
	}

	IERC20 public immutable denominationAsset;
	MockShares public immutable shares;
	MockRedemptionQueue public immutable redemptionQueue;
	uint256 public minRequestDuration = 5 minutes;
	uint256 public executionWindow = 1 days;
	uint256 public sharesActionTimelock;
	uint256 public sharePrice = 1e6; // 1 USDC a share
	bool public shutDown;
	bool public ownerDepositsPaused;
	bool public guardianDepositsPaused;
	/// @dev The PostDepositRequest policies (AllowedDepositorsPolicy) refuse this depositor.
	mapping(address => bool) public policyRefuses;
	mapping(address => DepositRequest) public depositRequests;
	mapping(address => uint256) public lastDepositTimestamp;

	error DepositsSuspended();
	error RequestExists();
	error NoRequest();
	error RequestTooYoung();
	error RequestExpired();
	error SharesActionTimelocked(address holder);
	error ZeroAmount();
	error PolicyRefused(address depositor);

	constructor(IERC20 usdc) {
		denominationAsset = usdc;
		shares = new MockShares();
		redemptionQueue = new MockRedemptionQueue(this);
	}

	modifier whenDepositsAllowed() {
		if (shutDown || ownerDepositsPaused || guardianDepositsPaused) revert DepositsSuspended();
		_;
	}

	function setPaused(bool paused) external {
		ownerDepositsPaused = paused;
	}

	function setPolicyRefuses(address depositor, bool refuses) external {
		policyRefuses[depositor] = refuses;
	}

	function setSharePrice(uint256 price) external {
		sharePrice = price;
	}

	function setSharesActionTimelock(uint256 timelock) external {
		sharesActionTimelock = timelock;
	}

	function requestDeposit(uint256 assets, uint256 maxSharePrice) external whenDepositsAllowed {
		if (depositRequests[msg.sender].requestedAt != 0) revert RequestExists();
		depositRequests[msg.sender] = DepositRequest(assets, uint64(block.timestamp), maxSharePrice);
		denominationAsset.transferFrom(msg.sender, address(this), assets);
		if (policyRefuses[msg.sender]) revert PolicyRefused(msg.sender);
	}

	function cancelDepositRequest() external {
		DepositRequest memory request = depositRequests[msg.sender];
		if (request.requestedAt == 0) revert NoRequest();
		delete depositRequests[msg.sender];
		denominationAsset.transfer(msg.sender, request.assets);
	}

	function executeDepositRequest(address depositor) external whenDepositsAllowed {
		DepositRequest memory request = depositRequests[depositor];
		if (request.requestedAt == 0) revert NoRequest();
		if (block.timestamp < request.requestedAt + minRequestDuration) revert RequestTooYoung();
		if (block.timestamp > request.requestedAt + minRequestDuration + executionWindow) revert RequestExpired();
		delete depositRequests[depositor];
		uint256 sharesToMint = request.assets * 1e18 / sharePrice;
		if (sharesToMint == 0) revert ZeroAmount();
		shares.mint(depositor, sharesToMint);
		lastDepositTimestamp[depositor] = block.timestamp;
	}

	function validateSharesTransfer(address from, address, uint256) external view {
		if (block.timestamp < lastDepositTimestamp[from] + sharesActionTimelock) revert SharesActionTimelocked(from);
	}

	/// @dev The queue's payout (Comptroller.payOutRedemption): burns the queue's shares, pays from the fund's USDC.
	function payOutRedemption(address to, uint256 sharesToBurn, uint256 amount) external {
		require(msg.sender == address(redemptionQueue), 'only queue');
		shares.burn(address(redemptionQueue), sharesToBurn);
		denominationAsset.transfer(to, amount);
	}

	/// @dev The manager taking cash out to invest it (what `settle` can't then pay).
	function invest(address to, uint256 amount) external {
		denominationAsset.transfer(to, amount);
	}
}

/// @notice funds-core RedemptionQueue (src/redemption/RedemptionQueue.sol 111-262, read 2026-12-03): one open request
///         per investor, shares escrowed; `settle` pays the oldest first at the share price from the fund's USDC, the
///         oldest it can't cover in full in part; a payout that fails returns the request's shares to its investor.
contract MockRedemptionQueue {
	MockComptroller internal immutable fund;
	IRedemptionQueue.Request[] internal requests;
	mapping(address => uint256) internal openIdPlusOne;
	uint256 internal head;
	bool public bounceNext;

	error RequestExists();
	error NothingSettled();

	constructor(MockComptroller fund_) {
		fund = fund_;
	}

	function setBounceNext(bool bounce) external {
		bounceNext = bounce;
	}

	function requestRedeem(address, uint256 shares) external returns (uint256 id) {
		if (openIdPlusOne[msg.sender] != 0) revert RequestExists();
		id = requests.length;
		requests.push(IRedemptionQueue.Request(msg.sender, uint64(block.timestamp), true, shares));
		openIdPlusOne[msg.sender] = id + 1;
		fund.shares().transferFrom(msg.sender, address(this), shares);
	}

	function requestOf(address, address investor)
		external
		view
		returns (bool exists, uint256 id, IRedemptionQueue.Request memory request)
	{
		uint256 idPlusOne = openIdPlusOne[investor];
		if (idPlusOne == 0) return (false, 0, request);
		return (true, idPlusOne - 1, requests[idPlusOne - 1]);
	}

	function settle(address, uint256 maxRequests) external returns (uint256 settled) {
		uint256 usdcLeft = fund.denominationAsset().balanceOf(address(fund));
		uint256 price = fund.sharePrice();
		for (uint256 id = head; id < requests.length && settled < maxRequests; ++id) {
			IRedemptionQueue.Request storage request = requests[id];
			if (!request.open) {
				if (id == head) ++head;
				continue;
			}
			uint256 shares = request.shares;
			uint256 owed = shares * price / 1e18;
			bool partPaid;
			if (owed > usdcLeft) {
				shares = usdcLeft * 1e18 / price;
				if (shares == 0) break;
				owed = shares * price / 1e18;
				partPaid = true;
			}
			uint256 escrow = request.shares;
			if (bounceNext) {
				bounceNext = false;
				_close(id);
				fund.shares().transfer(request.investor, escrow);
			} else {
				if (shares == escrow) _close(id);
				else request.shares = escrow - shares;
				fund.payOutRedemption(request.investor, shares, owed);
				usdcLeft -= owed;
			}
			++settled;
			if (partPaid) break;
		}
		if (settled == 0) revert NothingSettled();
	}

	function _close(uint256 id) internal {
		requests[id].open = false;
		openIdPlusOne[requests[id].investor] = 0;
	}
}
