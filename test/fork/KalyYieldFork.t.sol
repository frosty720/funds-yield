// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test} from 'forge-std/Test.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {ProxyAdmin} from '@openzeppelin-4/contracts/proxy/transparent/ProxyAdmin.sol';
import {TypeCasts} from '@hyperlane-xyz/core/contracts/libs/TypeCasts.sol';
import {DeployKalyYield} from '../../script/DeployKalyYield.s.sol';
import {KalyYieldGateway} from '../../contracts/partner/KalyYieldGateway.sol';
import {KalyFundAgent} from '../../contracts/partner/KalyFundAgent.sol';
import {IComptroller} from '../../contracts/interfaces/frosty/IComptroller.sol';
import {IRedemptionQueue} from '../../contracts/interfaces/frosty/IRedemptionQueue.sol';
import {MockComptroller} from '../mocks/KalyFundMocks.sol';

interface IMailboxNonce {
	function nonce() external view returns (uint32);
}

/// @dev funds-core FundFactory.createFund and RedemptionQueue.settle (src/core/FundFactory.sol, src/redemption/RedemptionQueue.sol).
interface IFundFactoryCreate {
	struct FundConfig {
		string name;
		string symbol;
		address denominationAsset;
		address fundOwner;
		uint128 mgmtScaledPerSecondRate;
		uint16 perfFeeBps;
		uint64 sharesActionTimelock;
		uint64 minRequestDuration;
		uint64 executionWindow;
		bool allowRiskyAssets;
	}

	function createFund(FundConfig calldata config) external returns (address comptroller);
}

interface IQueueSettle {
	function settle(address comptroller, uint256 maxRequests) external returns (uint256 settled);
}

/// @notice The deploy script against the live chains: the real Mailboxes, hooks and USDC routes of KalyChain's bridge.
///         No Kaly Fund exists yet: the refund test uses the mock fund, and the real-fund tests create a fund of their own
///         through the live FundFactory, so the agent runs against the real Comptroller, Shares and RedemptionQueue
///         (review 2026-12-03). RPCs: KALY_RPC (default mainrpc), BASE_MAINNET_RPC (default publicnode, free).
contract KalyYieldForkTest is Test, DeployKalyYield {
	using TypeCasts for address;

	address internal constant BASE_USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	/// @dev Holds Vault NFTs #1 ($50 tier) and #3 ($100 tier) on KalyChain at the fork block.
	address internal constant NFT_HOLDER = 0x12BA3F424d630A583BdBCa56b0c1A0a7C1d7D66e;
	/// @dev The release FundFactory (funds-core deployments/base-mainnet-release.json "factory").
	address internal constant FUND_FACTORY = 0x3dce6E26f2eA86Cc07620e82392841F5A5c40f30;
	uint256 internal constant BASE_BLOCK = 65_691_228;
	address internal founder = makeAddr('founder');
	address internal remote = makeAddr('remote router');
	address internal manager = makeAddr('kaly manager');

	function test_fork_gateway_sendsADepositOverTheRealRoute() public {
		vm.createSelectFork(vm.envOr('KALY_RPC', string('https://mainrpc.kalychain.io/rpc')), 4_499_322);
		KalyYieldGateway gw = deployGateway(founder);
		assertEq(ProxyAdmin(proxyAdmin(address(gw))).owner(), founder, 'the founder can upgrade');
		assertEq(gw.owner(), founder);
		vm.prank(founder);
		gw.enrollRemoteRouter(BASE_DOMAIN, remote.addressToBytes32());

		deal(KALY_USDC, NFT_HOLDER, 100e6, true);
		uint256 supply = IERC20(KALY_USDC).totalSupply();
		uint32 nonce = IMailboxNonce(KALY_MAILBOX).nonce();
		uint256 quote = gw.quoteDeposit();
		vm.deal(NFT_HOLDER, quote);
		vm.startPrank(NFT_HOLDER);
		IERC20(KALY_USDC).approve(address(gw), 100e6);
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.NftTooSmall.selector, 50));
		gw.deposit{value: quote}(100e6, 1);
		gw.deposit{value: quote}(100e6, 3);
		vm.stopPrank();

		assertEq(IERC20(KALY_USDC).totalSupply(), supply - 100e6, 'burned: on its way to Base');
		assertEq(IMailboxNonce(KALY_MAILBOX).nonce(), nonce + 2, 'the USDC and the DEPOSIT');
		(, uint256 pendingIn,) = gw.positionOf(NFT_HOLDER);
		assertEq(pendingIn, 100e6);
	}

	function test_fork_agent_refundsOverTheRealRoute() public {
		vm.createSelectFork(vm.envOr('BASE_MAINNET_RPC', string('https://base-rpc.publicnode.com')), BASE_BLOCK);
		MockComptroller fund = new MockComptroller(IERC20(BASE_USDC));
		KalyFundAgent ag = deployAgent(founder);
		assertEq(ProxyAdmin(proxyAdmin(address(ag))).owner(), founder, 'the founder can upgrade');
		assertEq(ag.owner(), founder);
		assertEq(address(ag.hook()), BASE_HOOK);
		assertEq(address(ag.interchainSecurityModule()), BASE_ISM);
		vm.startPrank(founder);
		ag.enrollRemoteRouter(KALY_DOMAIN, remote.addressToBytes32());
		ag.setFund(address(fund));
		vm.stopPrank();

		deal(BASE_USDC, address(ag), 100e6); // the deposit's USDC, released by the route
		vm.prank(BASE_MAILBOX);
		ag.handle(KALY_DOMAIN, remote.addressToBytes32(), abi.encode(uint8(1), abi.encode(uint256(1), uint256(100e6))));
		(uint256 assets,,) = fund.depositRequests(address(ag));
		assertEq(assets, 100e6, 'requested in the fund');

		fund.setPaused(true);
		uint256 locked = IERC20(BASE_USDC).balanceOf(BASE_USDC_ROUTE);
		uint32 nonce = IMailboxNonce(BASE_MAILBOX).nonce();
		ag.finish(); // cancelled, sent home with REFUND
		assertEq(IERC20(BASE_USDC).balanceOf(BASE_USDC_ROUTE), locked + 100e6, 'locked in the route');
		assertEq(IMailboxNonce(BASE_MAILBOX).nonce(), nonce + 2, 'the USDC and the REFUND');
		assertEq(IERC20(BASE_USDC).balanceOf(address(ag)), 0);
	}

	/// The whole path on the real fund contracts, with the settings the plan gives Kaly Fund (no shares timelock): a
	/// deposit is requested, executed and credited; a withdrawal goes through the redeemer into the real queue, the
	/// manager settles it, and the USDC goes home with PAY.
	function test_fork_agent_depositsAndWithdraws_throughARealFund() public {
		(KalyFundAgent ag, IComptroller fund) = _agentOnARealFund(0);
		IERC20 fundShares = IERC20(fund.shares());
		IRedemptionQueue queue = IRedemptionQueue(fund.redemptionQueue());
		address redeemer = address(ag.redeemer());

		deal(BASE_USDC, address(ag), 100e6); // the deposit's USDC, released by the route
		_deliver(ag, 1, 1, 100e6);
		(uint256 assets,,) = fund.depositRequests(address(ag));
		assertEq(assets, 100e6, 'requested in the real fund');
		assertEq(IERC20(BASE_USDC).balanceOf(address(ag)), 0, 'escrowed there');

		skip(61);
		uint32 nonce = IMailboxNonce(BASE_MAILBOX).nonce();
		ag.finish(); // due: executes it and sends CREDIT
		uint256 minted = fundShares.balanceOf(address(ag));
		// a new fund's first deposit locks one whole share ($1) for good (Comptroller.MIN_BOOTSTRAP_SHARES): Kaly Fund's
		// first batch of customers pays it between them unless the fund is seeded through the gateway first
		assertEq(minted, 99e18, 'the fund minted the shares to the agent, less the starter share');
		assertEq(ag.sharesHeld(), minted);
		assertEq(IMailboxNonce(BASE_MAILBOX).nonce(), nonce + 1, 'CREDIT');
		(assets,,) = fund.depositRequests(address(ag));
		assertEq(assets, 0);

		_deliver(ag, 2, 1, minted); // WITHDRAW all of it
		assertEq(fundShares.balanceOf(address(ag)), 0, 'the shares left the agent');
		assertEq(fundShares.balanceOf(redeemer), 0, 'through the redeemer');
		(bool exists,, IRedemptionQueue.Request memory request) = queue.requestOf(address(fund), redeemer);
		assertTrue(exists, 'into the real queue');
		assertEq(request.shares, minted);
		assertEq(ag.redeemInQueue(), minted);

		uint256 locked = IERC20(BASE_USDC).balanceOf(BASE_USDC_ROUTE);
		nonce = IMailboxNonce(BASE_MAILBOX).nonce();
		vm.prank(manager);
		IQueueSettle(address(queue)).settle(address(fund), 10);
		uint256 paid = IERC20(BASE_USDC).balanceOf(redeemer);
		assertApproxEqAbs(paid, 99e6, 1, 'paid to the redeemer: 99 of the fund\'s 100 shares');
		ag.finish(); // sends it home with PAY
		assertEq(IERC20(BASE_USDC).balanceOf(BASE_USDC_ROUTE), locked + paid, 'locked in the route');
		assertEq(IMailboxNonce(BASE_MAILBOX).nonce(), nonce + 2, 'the USDC and the PAY');
		assertEq(IERC20(BASE_USDC).balanceOf(redeemer), 0);
		assertEq(IERC20(BASE_USDC).balanceOf(address(ag)), 0);
		assertEq(ag.redeemTotal(), 0, 'the batch is done');
		(exists,,) = queue.requestOf(address(fund), redeemer);
		assertFalse(exists);
	}

	/// The plan's reason for no shares timelock, on the real fund: with one, the agent's own deposit locks its shares,
	/// so a withdrawal can't be queued until the timelock has passed.
	function test_fork_aRealFundsSharesTimelock_holdsWithdrawals() public {
		(KalyFundAgent ag, IComptroller fund) = _agentOnARealFund(1 days);
		IERC20 fundShares = IERC20(fund.shares());
		deal(BASE_USDC, address(ag), 100e6);
		_deliver(ag, 1, 1, 100e6);
		skip(61);
		ag.finish();
		uint256 minted = fundShares.balanceOf(address(ag));
		assertGt(minted, 0);

		_deliver(ag, 2, 1, minted);
		assertEq(fundShares.balanceOf(address(ag)), minted, 'still on the agent: the fund refused the move');
		assertEq(ag.redeemTotal(), 0);

		skip(1 days);
		ag.finish();
		assertEq(fundShares.balanceOf(address(ag)), 0, 'queued once the timelock passed');
		assertEq(ag.redeemInQueue(), minted);
	}

	function _agentOnARealFund(uint64 sharesActionTimelock) internal returns (KalyFundAgent ag, IComptroller fund) {
		vm.createSelectFork(vm.envOr('BASE_MAINNET_RPC', string('https://base-rpc.publicnode.com')), BASE_BLOCK);
		fund = IComptroller(
			IFundFactoryCreate(FUND_FACTORY).createFund(
				IFundFactoryCreate.FundConfig({
					name: 'Kaly Fund fork test',
					symbol: 'KFT',
					denominationAsset: BASE_USDC,
					fundOwner: manager,
					mgmtScaledPerSecondRate: 0,
					perfFeeBps: 0,
					sharesActionTimelock: sharesActionTimelock,
					minRequestDuration: 60,
					executionWindow: 1 days,
					allowRiskyAssets: false
				})
			)
		);
		ag = deployAgent(founder);
		vm.startPrank(founder);
		ag.enrollRemoteRouter(KALY_DOMAIN, remote.addressToBytes32());
		ag.setFund(address(fund));
		vm.stopPrank();
	}

	/// @dev A message from the gateway, as the Mailbox hands it over: kind 1 DEPOSIT (USDC), kind 2 WITHDRAW (shares).
	function _deliver(KalyFundAgent ag, uint8 kind, uint256 id, uint256 amount) internal {
		vm.prank(BASE_MAILBOX);
		ag.handle(KALY_DOMAIN, remote.addressToBytes32(), abi.encode(kind, abi.encode(id, amount)));
	}
}
