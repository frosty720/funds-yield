// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test, Vm} from 'forge-std/Test.sol';
import {MockMailbox} from '@hyperlane-xyz/core/contracts/mock/MockMailbox.sol';
import {TestPostDispatchHook} from '@hyperlane-xyz/core/contracts/test/TestPostDispatchHook.sol';
import {HypERC20} from '@hyperlane-xyz/core/contracts/token/HypERC20.sol';
import {HypERC20Collateral} from '@hyperlane-xyz/core/contracts/token/HypERC20Collateral.sol';
import {TypeCasts} from '@hyperlane-xyz/core/contracts/libs/TypeCasts.sol';
import {ProxyAdmin} from '@openzeppelin-4/contracts/proxy/transparent/ProxyAdmin.sol';
import {
	TransparentUpgradeableProxy,
	ITransparentUpgradeableProxy
} from '@openzeppelin-4/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {KalyYieldGateway} from '../contracts/partner/KalyYieldGateway.sol';
import {KalyFundAgent} from '../contracts/partner/KalyFundAgent.sol';
import {KalyFundRedeemer} from '../contracts/partner/KalyFundRedeemer.sol';
import {MockUsdc, MockVaultNft, MockComptroller, MockRedemptionQueue, MockShares} from './mocks/KalyFundMocks.sol';

/// @notice The gateway (KalyChain) and the agent (Base) on two mock Mailboxes, with the real Hyperlane warp routes between
///         them (HypERC20 on KalyChain, HypERC20Collateral on Base, core 5.7.0) and a fund that follows funds-core's
///         request rules (test/mocks/KalyFundMocks.sol). Messages are delivered one by one, so each test controls the order.
contract KalyYieldTest is Test {
	using TypeCasts for address;

	uint32 internal constant KALY = 3890;
	uint32 internal constant BASE = 8453;

	MockMailbox internal kalyMailbox;
	MockMailbox internal baseMailbox;
	MockUsdc internal baseUsdc;
	HypERC20 internal kalyUsdc;
	HypERC20Collateral internal baseRoute;
	MockVaultNft internal nft;
	MockComptroller internal fund;
	MockRedemptionQueue internal queue;
	MockShares internal fundShares;
	ProxyAdmin internal gatewayAdmin;
	ProxyAdmin internal agentAdmin;
	KalyYieldGateway internal gateway;
	KalyFundAgent internal agent;

	address internal owner = makeAddr('founder');
	address internal alice = makeAddr('alice');
	address internal bob = makeAddr('bob');
	address internal carol = makeAddr('carol');
	address internal manager = makeAddr('manager');

	function setUp() public {
		kalyMailbox = new MockMailbox(KALY);
		baseMailbox = new MockMailbox(BASE);
		kalyMailbox.addRemoteMailbox(BASE, baseMailbox);
		baseMailbox.addRemoteMailbox(KALY, kalyMailbox);

		baseUsdc = new MockUsdc();
		kalyUsdc = new HypERC20(6, address(kalyMailbox));
		kalyUsdc.initialize(0, 'USDC', 'USDC', address(0), address(0), address(this));
		baseRoute = new HypERC20Collateral(address(baseUsdc), address(baseMailbox));
		baseRoute.initialize(address(0), address(0), address(this));
		kalyUsdc.enrollRemoteRouter(BASE, address(baseRoute).addressToBytes32());
		baseRoute.enrollRemoteRouter(KALY, address(kalyUsdc).addressToBytes32());

		nft = new MockVaultNft();
		fund = new MockComptroller(baseUsdc);
		queue = fund.redemptionQueue();
		fundShares = fund.shares();

		gateway = KalyYieldGateway(payable(_proxy(
			address(new KalyYieldGateway(address(kalyMailbox), BASE)),
			abi.encodeCall(KalyYieldGateway.initialize, (address(kalyUsdc), address(nft), 100, address(0), address(0), owner))
		)));
		agent = KalyFundAgent(payable(_proxy(
			address(new KalyFundAgent(address(baseMailbox), KALY)),
			abi.encodeCall(KalyFundAgent.initialize, (address(baseRoute), address(0), address(0), owner))
		)));
		gatewayAdmin = ProxyAdmin(_admin(address(gateway)));
		agentAdmin = ProxyAdmin(_admin(address(agent)));
		vm.startPrank(owner);
		agent.setFund(address(fund));
		gateway.enrollRemoteRouter(BASE, address(agent).addressToBytes32());
		agent.enrollRemoteRouter(KALY, address(gateway).addressToBytes32());
		vm.stopPrank();

		nft.mint(alice, 1, 1); // $100
		nft.mint(bob, 2, 2); // $1,000
		nft.mint(bob, 3, 0); // $50
		nft.mint(carol, 4, 1);
	}

	// ─── deposits ───────────────────────────────────────────────────────────────────────────────────────────────────

	function test_deposit_isInvested_andTheSharesItBoughtAreCredited() public {
		_deposit(alice, 1, 1_000e6);
		assertEq(baseUsdc.balanceOf(address(fund)), 1_000e6, 'the USDC crossed to the agent and into the fund request');
		(uint256 shares, uint256 pendingIn,) = gateway.positionOf(alice);
		assertEq(shares, 0);
		assertEq(pendingIn, 1_000e6);
		(uint256 assets,,) = fund.depositRequests(address(agent));
		assertEq(assets, 1_000e6, 'the agent asked the fund to take it');

		fund.setSharePrice(2e6); // the fund's NAV moved before execution: 2 USDC a share
		skip(5 minutes);
		fund.executeDepositRequest(address(agent)); // funds-keeper
		agent.finish();
		_deliverAll(kalyMailbox);

		(shares, pendingIn,) = gateway.positionOf(alice);
		assertEq(shares, 500e18, 'the shares the fund minted');
		assertEq(pendingIn, 0);
		assertEq(agent.sharesHeld(), 500e18);
		assertEq(fundShares.balanceOf(address(agent)), 500e18);
	}

	/// Deposits that arrive while a request is open wait and go in together; the shares are shared by USDC, and the
	/// last takes the rounding, so every minted share is credited.
	function test_aBatch_isSharedByUsdc_andEveryShareIsCredited() public {
		_deposit(alice, 1, 100e6); // requested at once
		_deposit(bob, 2, 100e6); // waits
		_deposit(carol, 4, 200e6); // waits
		assertEq(agent.waitingUsdc(), 300e6);
		fund.setSharePrice(3e6); // 300 USDC buys 1e20 shares: not divisible by 3
		skip(5 minutes);
		agent.finish(); // credits alice's, asks for bob's and carol's together
		(uint256[] memory ids, uint256 amount, bool requested) = agent.depositBatch();
		assertEq(ids.length, 2);
		assertEq(amount, 300e6);
		assertTrue(requested);
		uint256 before = fundShares.balanceOf(address(agent));
		skip(5 minutes);
		agent.finish();
		_deliverAll(kalyMailbox);
		uint256 minted = fundShares.balanceOf(address(agent)) - before;
		assertEq(gateway.sharesOf(bob), minted * 100e6 / 300e6, 'by USDC');
		assertEq(minted % 3, 1, 'there is a remainder to place');
		assertEq(gateway.sharesOf(carol), minted - gateway.sharesOf(bob), 'the last takes the rounding');
		assertEq(gateway.sharesOf(carol), 2 * gateway.sharesOf(bob) + 1);
		assertEq(gateway.sharesOf(alice) + gateway.sharesOf(bob) + gateway.sharesOf(carol), fundShares.balanceOf(address(agent)));
	}

	/// The DEPOSITs' USDC is here before their messages (the relayer's order isn't fixed): the first message asks the
	/// fund at once, the second waits for that request.
	function test_depositsThatWaitTogether_goInOneRequest() public {
		_queueDeposit(alice, 1, 100e6);
		_queueDeposit(bob, 2, 300e6);
		_deliverOnly(baseMailbox, 0); // alice's USDC
		_deliverOnly(baseMailbox, 2); // bob's USDC
		_deliverOnly(baseMailbox, 1); // alice's DEPOSIT: requests at once
		_deliverOnly(baseMailbox, 3); // bob's DEPOSIT: waits for the open request
		(uint256[] memory ids, uint256 amount,) = agent.depositBatch();
		assertEq(ids.length, 1);
		assertEq(amount, 100e6);
		assertEq(agent.waitingUsdc(), 300e6);
	}

	function test_theNftGate() public {
		_fundKaly(bob, 100e6);
		vm.startPrank(bob);
		kalyUsdc.approve(address(gateway), 100e6);
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.NftTooSmall.selector, 50));
		gateway.deposit(100e6, 3);
		vm.expectRevert(KalyYieldGateway.NotNftOwner.selector);
		gateway.deposit(100e6, 1); // alice's
		gateway.deposit(100e6, 2);
		vm.stopPrank();
		vm.expectRevert(KalyYieldGateway.ZeroAmount.selector);
		gateway.deposit(0, 1);
	}

	function test_aDepositMessageBeforeItsUsdc_waits_andRetriesFine() public {
		_queueDeposit(alice, 1, 100e6);
		vm.expectRevert(abi.encodeWithSelector(KalyFundAgent.UsdcNotArrived.selector, 100e6, 0));
		baseMailbox.processInboundMessage(1); // the DEPOSIT first
		baseMailbox.processInboundMessage(0); // then its USDC
		baseMailbox.processInboundMessage(1); // the relayer's retry
		assertEq(agent.depositTail(), 1);
	}

	function test_finish_executesADueRequestItself() public {
		_deposit(alice, 1, 100e6);
		agent.finish();
		(,, bool requested) = agent.depositBatch();
		assertTrue(requested, 'too young to execute');
		skip(5 minutes);
		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(gateway.sharesOf(alice), 100e18);
	}

	function test_anExpiredRequest_isCancelledAndMadeAgain() public {
		_deposit(alice, 1, 100e6);
		(, uint64 first,) = fund.depositRequests(address(agent));
		skip(5 minutes + 1 days + 1);
		agent.finish();
		(, uint64 again,) = fund.depositRequests(address(agent));
		assertGt(again, first, 'requested again');
		assertEq(baseUsdc.balanceOf(address(agent)), 0);
	}

	function test_whileTheFundTakesNoDeposits_theyGoBack_evenOnesAlreadyRequested() public {
		_deposit(alice, 1, 100e6); // requested
		_queueDeposit(bob, 2, 200e6);
		fund.setPaused(true);
		_deliverAll(baseMailbox); // bob's arrives; its message runs finish: alice's request is cancelled and refunded
		agent.finish(); // bob's
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 100e6, 'alice has her USDC back on KalyChain');
		assertEq(kalyUsdc.balanceOf(bob), 200e6);
		(, uint256 pendingIn,) = gateway.positionOf(alice);
		assertEq(pendingIn, 0);
		(KalyYieldGateway.Status status) = _depositStatus(1);
		assertEq(uint256(status), uint256(KalyYieldGateway.Status.Refunded));
	}

	function test_aRefundMessageBeforeItsUsdc_waits() public {
		_deposit(alice, 1, 100e6);
		fund.setPaused(true);
		agent.finish(); // cancelled; its USDC and REFUND go to KalyChain
		uint32 next = kalyMailbox.inboundProcessedNonce();
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.UsdcNotArrived.selector, 100e6, 0));
		kalyMailbox.processInboundMessage(next + 1); // REFUND first
		kalyMailbox.processInboundMessage(next); // its USDC
		kalyMailbox.processInboundMessage(next + 1);
		assertEq(kalyUsdc.balanceOf(alice), 100e6);
	}

	/// The fund's depositor policy doesn't list the agent (a fund set up wrong): logged, the USDC stays, and the next
	/// `finish` after it's fixed asks again.
	function test_aRefusedRequest_isLogged_andMadeAgainLater() public {
		fund.setPolicyRefuses(address(agent), true);
		vm.recordLogs();
		_deposit(alice, 1, 100e6);
		assertTrue(_stepFailed(vm.getRecordedLogs(), 'requestDeposit'));
		assertEq(baseUsdc.balanceOf(address(agent)), 100e6);
		assertEq(baseUsdc.allowance(address(agent), address(fund)), 0, 'no allowance left behind');
		fund.setPolicyRefuses(address(agent), false);
		agent.finish();
		(,, bool requested) = agent.depositBatch();
		assertTrue(requested);
	}

	function test_aFailedExecution_isLogged_andTriedAgain() public {
		_deposit(alice, 1, 100e6);
		fund.setSharePrice(1e40); // would mint no shares: funds-core reverts
		skip(5 minutes);
		vm.recordLogs();
		agent.finish();
		assertTrue(_stepFailed(vm.getRecordedLogs(), 'executeDeposit'));
		fund.setSharePrice(1e6);
		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(gateway.sharesOf(alice), 100e18);
	}

	function test_aBatch_holdsAtMostFifty() public {
		_deposit(alice, 1, 1e6); // requested; the next 51 wait
		for (uint256 i; i < 51; ++i) _queueDeposit(alice, 1, 1e6);
		_deliverAll(baseMailbox);
		skip(5 minutes);
		agent.finish();
		(uint256[] memory ids, uint256 amount,) = agent.depositBatch();
		assertEq(ids.length, 50);
		assertEq(amount, 50e6);
		assertEq(agent.waitingUsdc(), 1e6);
	}

	// ─── withdrawals ────────────────────────────────────────────────────────────────────────────────────────────────

	function test_withdraw_isPaidWhenTheFundPays_andTheUsdcReachesTheCustomer() public {
		_invested(alice, 1, 1_000e6); // 1,000 shares
		_withdraw(alice, 400e18);
		assertEq(fundShares.balanceOf(address(agent.redeemer())), 0, 'escrowed in the queue');
		(, uint256 inQueue,,) = _redeemBatch();
		assertEq(inQueue, 400e18);

		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 0, 'nothing until the fund pays');

		queue.settle(address(fund), 10); // the manager or funds-keeper
		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 400e6, 'paid on KalyChain');
		(uint256 shares,, uint256 pendingOut) = gateway.positionOf(alice);
		assertEq(shares, 600e18);
		assertEq(pendingOut, 0);
		(uint256 total,,,) = _redeemBatch();
		assertEq(total, 0, 'the batch is done');
	}

	/// The fund is fully invested: the manager frees part of the cash, the queue pays part, the rest follows later.
	function test_aWithdrawal_paidInParts() public {
		_invested(alice, 1, 1_000e6);
		_invested(bob, 2, 1_000e6);
		fund.invest(manager, 2_000e6); // all of it in positions
		_withdraw(alice, 300e18);
		vm.prank(bob);
		gateway.requestWithdraw(100e18);
		_deliverAll(baseMailbox); // bob's waits for the next batch

		vm.prank(manager);
		baseUsdc.transfer(address(fund), 120e6); // the manager unwinds 120
		queue.settle(address(fund), 10);
		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 120e6, 'the first part');
		(,, uint256 pendingOut) = gateway.positionOf(alice);
		assertEq(pendingOut, 300e18, 'still waiting for the rest');

		vm.prank(manager);
		baseUsdc.transfer(address(fund), 500e6);
		queue.settle(address(fund), 10);
		agent.finish(); // pays alice's rest, then queues bob's
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 300e6, 'all of it');
		(,, pendingOut) = gateway.positionOf(alice);
		assertEq(pendingOut, 0);
		(uint256 total, uint256 inQueue,,) = _redeemBatch();
		assertEq(total, 100e18, "bob's batch is in the queue now");
		assertEq(inQueue, 100e18);
	}

	function test_aBouncedPayout_isQueuedAgain_andPaidLater() public {
		_invested(alice, 1, 1_000e6);
		_withdraw(alice, 200e18);
		queue.setBounceNext(true);
		queue.settle(address(fund), 10); // the payout fails: the shares come back to the redeemer
		assertEq(fundShares.balanceOf(address(agent.redeemer())), 200e18);
		agent.finish(); // queued again
		assertEq(fundShares.balanceOf(address(agent.redeemer())), 0);
		(uint256 t, uint256 q, uint256 settledSoFar,) = _redeemBatch();
		assertEq(settledSoFar, 0, 'nothing was paid');
		assertEq(q, 200e18);
		assertEq(t, 200e18);
		assertEq(kalyMailbox.inboundUnprocessedNonce(), kalyMailbox.inboundProcessedNonce(), 'and nothing told KalyChain');
		queue.settle(address(fund), 10);
		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 200e6);
		(uint256 total,,,) = _redeemBatch();
		assertEq(total, 0);
	}

	/// Why the fund must be created with a shares-action timelock of 0: every executed deposit restarts the agent's.
	function test_aSharesTimelock_holdsWithdrawals_andTheAgentSaysWhy() public {
		fund.setSharesActionTimelock(1 days);
		_invested(alice, 1, 1_000e6);
		vm.prank(alice);
		gateway.requestWithdraw(100e18);
		vm.recordLogs();
		_deliverAll(baseMailbox);
		assertTrue(_stepFailed(vm.getRecordedLogs(), 'startRedeem'), 'logged, not silent');
		(uint256 total,,,) = _redeemBatch();
		assertEq(total, 0);
		skip(1 days);
		agent.finish();
		(total,,,) = _redeemBatch();
		assertEq(total, 100e18, 'queued once the timelock is over');
	}

	function test_withdraw_needsTheShares() public {
		_invested(alice, 1, 100e6);
		vm.prank(alice);
		vm.expectRevert(KalyYieldGateway.NotEnoughShares.selector);
		gateway.requestWithdraw(101e18);
		vm.prank(alice);
		vm.expectRevert(KalyYieldGateway.ZeroAmount.selector);
		gateway.requestWithdraw(0);
	}

	function test_aPayMessageBeforeItsUsdc_waits() public {
		_invested(alice, 1, 100e6);
		_withdraw(alice, 100e18);
		queue.settle(address(fund), 10);
		agent.finish();
		uint32 next = kalyMailbox.inboundProcessedNonce();
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.UsdcNotArrived.selector, 100e6, 0));
		kalyMailbox.processInboundMessage(next + 1); // PAY first
		kalyMailbox.processInboundMessage(next); // its USDC
		kalyMailbox.processInboundMessage(next + 1);
		assertEq(kalyUsdc.balanceOf(alice), 100e6);
	}

	/// Review 2026-12-03: the last PAY of a withdrawal lands before an earlier part's (the earlier one waited for its
	/// USDC and was retried late). Both are paid; refused, the earlier part's USDC stayed in the gateway for good.
	function test_theLastPay_beforeAnEarlierPart_bothArePaid() public {
		_invested(alice, 1, 1_000e6);
		fund.invest(manager, 1_000e6);
		_withdraw(alice, 300e18);

		uint32 n = kalyMailbox.inboundProcessedNonce();
		vm.prank(manager);
		baseUsdc.transfer(address(fund), 120e6);
		queue.settle(address(fund), 10);
		agent.finish(); // n: 120 USDC, n + 1: PAY, a part
		vm.prank(manager);
		baseUsdc.transfer(address(fund), 500e6);
		queue.settle(address(fund), 10);
		agent.finish(); // n + 2: 180 USDC, n + 3: PAY, done

		kalyMailbox.processInboundMessage(n);
		kalyMailbox.processInboundMessage(n + 2);
		kalyMailbox.processInboundMessage(n + 3); // the last PAY first
		assertEq(kalyUsdc.balanceOf(alice), 180e6);
		(,, uint256 pendingOut) = gateway.positionOf(alice);
		assertEq(pendingOut, 0, 'done');

		vm.recordLogs();
		kalyMailbox.processInboundMessage(n + 1); // then the earlier part
		assertEq(kalyUsdc.balanceOf(alice), 300e6, 'all of it');
		assertEq(kalyUsdc.balanceOf(address(gateway)), 0, 'nothing stays in the gateway');
		(, KalyYieldGateway.Status status,, uint256 paid) = gateway.withdrawals(1);
		assertEq(uint8(status), uint8(KalyYieldGateway.Status.Done));
		assertEq(paid, 300e6);
		(,, pendingOut) = gateway.positionOf(alice);
		assertEq(pendingOut, 0, 'and the pending shares were taken off once');
		Vm.Log[] memory logs = vm.getRecordedLogs();
		bool sawPaid;
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter != address(gateway) || logs[i].topics[0] != keccak256('WithdrawalPaid(uint256,address,uint256,bool)')) continue;
			(uint256 part, bool done) = abi.decode(logs[i].data, (uint256, bool));
			assertEq(part, 120e6);
			assertTrue(done, 'a late part reports the withdrawal as done');
			sawPaid = true;
		}
		assertTrue(sawPaid);
	}

	/// A PAY for a withdrawal that was never asked for is still refused.
	function test_aPay_forAnUnknownWithdrawal_isRefused() public {
		uint256[] memory ids = new uint256[](1);
		ids[0] = 7;
		bytes memory pay = abi.encode(uint8(5), abi.encode(ids, uint256(0), uint256(0), uint256(0), true));
		vm.prank(address(kalyMailbox));
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.WrongStatus.selector, 7));
		gateway.handle(BASE, address(agent).addressToBytes32(), pay);
	}

	// ─── who may do what ────────────────────────────────────────────────────────────────────────────────────────────

	function test_onlyTheEnrolledRouter_isHeard() public {
		bytes memory credit = abi.encode(uint8(3), abi.encode(new uint256[](0), uint256(0), uint256(0)));
		vm.prank(address(kalyMailbox));
		vm.expectRevert('Enrolled router does not match sender');
		gateway.handle(BASE, makeAddr('impostor').addressToBytes32(), credit);
		vm.expectRevert('MailboxClient: sender not mailbox');
		gateway.handle(BASE, address(agent).addressToBytes32(), credit);
		vm.prank(address(baseMailbox));
		vm.expectRevert('Enrolled router does not match sender');
		agent.handle(KALY, makeAddr('impostor').addressToBytes32(), abi.encode(uint8(1), abi.encode(uint256(1), uint256(1))));
	}

	function test_unknownMessages_areRefused() public {
		bytes memory unknown = abi.encode(uint8(9), bytes(''));
		vm.prank(address(kalyMailbox));
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.UnknownMessage.selector, 9));
		gateway.handle(BASE, address(agent).addressToBytes32(), unknown);
		vm.prank(address(baseMailbox));
		vm.expectRevert(abi.encodeWithSelector(KalyFundAgent.UnknownMessage.selector, 9));
		agent.handle(KALY, address(gateway).addressToBytes32(), unknown);
	}

	function test_selfCallsAndTheRedeemer_areClosed() public {
		vm.expectRevert(KalyFundAgent.OnlySelf.selector);
		agent.startRedeemBatch();
		vm.expectRevert(KalyFundAgent.OnlySelf.selector);
		agent.requeueRedeem();
		KalyFundRedeemer redeemer = KalyFundRedeemer(address(agent.redeemer()));
		vm.expectRevert(KalyFundRedeemer.NotAgent.selector);
		redeemer.send(baseUsdc, address(this), 1);
	}

	// ─── the fund, named once ───────────────────────────────────────────────────────────────────────────────────────

	function test_theFund_isNamedOnce_byTheOwner_andNeverChanges() public {
		KalyFundAgent fresh = _freshAgent();
		assertEq(address(fresh.fund()), address(0));
		assertEq(address(fresh.redeemer()), address(0));

		vm.expectRevert('Ownable: caller is not the owner');
		fresh.setFund(address(fund));
		vm.startPrank(owner);
		vm.expectRevert(KalyFundAgent.ZeroAddress.selector);
		fresh.setFund(address(0));

		fresh.setFund(address(fund));
		assertEq(address(fresh.fund()), address(fund));
		assertEq(address(fresh.queue()), address(queue));
		assertEq(address(fresh.usdc()), address(baseUsdc));
		assertEq(address(fresh.shares()), address(fundShares));
		assertEq(KalyFundRedeemer(address(fresh.redeemer())).agent(), address(fresh), 'its own redeemer');

		MockComptroller other = new MockComptroller(baseUsdc);
		vm.expectRevert(KalyFundAgent.FundAlreadySet.selector);
		fresh.setFund(address(other));
		vm.expectRevert(KalyFundAgent.FundAlreadySet.selector);
		agent.setFund(address(other));
		vm.stopPrank();
		assertEq(address(fresh.fund()), address(fund));
	}

	function test_beforeTheFund_messagesWait_andFinishDoesNothing() public {
		KalyFundAgent fresh = _freshAgent();
		vm.prank(owner);
		fresh.enrollRemoteRouter(KALY, address(gateway).addressToBytes32());
		baseUsdc.mint(address(fresh), 100e6); // the deposit's USDC, released by the route
		bytes memory depositMsg = abi.encode(uint8(1), abi.encode(uint256(1), uint256(100e6)));

		vm.prank(address(baseMailbox));
		vm.expectRevert(KalyFundAgent.FundNotSet.selector);
		fresh.handle(KALY, address(gateway).addressToBytes32(), depositMsg);
		fresh.finish(); // nothing to do, and no revert
		assertEq(fresh.depositTail(), 0);

		vm.prank(owner);
		fresh.setFund(address(fund));
		vm.prank(address(baseMailbox));
		fresh.handle(KALY, address(gateway).addressToBytes32(), depositMsg); // the relayer's retry
		assertEq(fresh.depositTail(), 1);
		(, uint256 batchUsdc, bool requested) = fresh.depositBatch();
		assertEq(batchUsdc, 100e6);
		assertTrue(requested, 'into the fund');
	}

	function test_ownerSettings() public {
		vm.expectRevert('Ownable: caller is not the owner');
		gateway.setVaultNft(address(nft), 0);
		vm.prank(owner);
		gateway.setVaultNft(address(nft), 1000);
		assertEq(gateway.minNftUsd(), 1000);
		vm.deal(address(agent), 1 ether);
		vm.expectRevert('Ownable: caller is not the owner');
		agent.withdrawEth(payable(owner), 1 ether);
		vm.prank(owner);
		agent.withdrawEth(payable(owner), 1 ether);
		assertEq(owner.balance, 1 ether);
	}

	// ─── bridge fees ────────────────────────────────────────────────────────────────────────────────────────────────

	function test_bridgeFees_arePaidFromTheValueSent_andTheRestReturned() public {
		TestPostDispatchHook hook = TestPostDispatchHook(address(kalyMailbox.defaultHook()));
		hook.setFee(0.01 ether);
		uint256 quote = gateway.quoteDeposit();
		// two dispatches (the USDC and the message), each paying the Mailbox's required and default hook, one mock
		assertEq(quote, 0.04 ether);
		_fundKaly(alice, 100e6);
		vm.deal(alice, 1 ether);
		vm.startPrank(alice);
		kalyUsdc.approve(address(gateway), 100e6);
		vm.expectRevert(abi.encodeWithSelector(KalyYieldGateway.GasShort.selector, quote));
		gateway.deposit{value: quote - 1}(100e6, 1);
		gateway.deposit{value: 0.5 ether}(100e6, 1);
		vm.stopPrank();
		assertEq(alice.balance, 1 ether - quote, 'the rest came back');
		assertEq(gateway.quoteWithdraw(), 0.02 ether);
	}

	// ─── upgrades ───────────────────────────────────────────────────────────────────────────────────────────────────

	function test_upgrades_keepEveryRecord() public {
		_invested(alice, 1, 1_000e6);
		address next = address(new KalyYieldGateway(address(kalyMailbox), BASE));
		vm.prank(owner);
		gatewayAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(gateway)), next, '');
		assertEq(gateway.sharesOf(alice), 1_000e18);
		assertEq(gateway.owner(), owner);
		vm.expectRevert('Initializable: contract is already initialized');
		gateway.initialize(address(kalyUsdc), address(nft), 0, address(0), address(0), address(this));

		address nextAgent = address(new KalyFundAgent(address(baseMailbox), KALY));
		vm.prank(owner);
		agentAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(agent)), nextAgent, '');
		assertEq(agent.sharesHeld(), 1_000e18);
		_withdraw(alice, 1_000e18);
		queue.settle(address(fund), 10);
		agent.finish();
		_deliverAll(kalyMailbox);
		assertEq(kalyUsdc.balanceOf(alice), 1_000e6);
	}

	function test_implementations_cantBeInitialized() public {
		KalyYieldGateway bare = new KalyYieldGateway(address(kalyMailbox), BASE);
		vm.expectRevert('Initializable: contract is already initialized');
		bare.initialize(address(kalyUsdc), address(nft), 0, address(0), address(0), address(this));
	}

	// ─── helpers ────────────────────────────────────────────────────────────────────────────────────────────────────

	function _proxy(address implementation, bytes memory init) internal returns (address) {
		return address(new TransparentUpgradeableProxy(implementation, owner, init));
	}

	/// @dev An agent as deployed, before the fund exists.
	function _freshAgent() internal returns (KalyFundAgent) {
		return KalyFundAgent(payable(_proxy(
			address(new KalyFundAgent(address(baseMailbox), KALY)),
			abi.encodeCall(KalyFundAgent.initialize, (address(baseRoute), address(0), address(0), owner))
		)));
	}

	function _admin(address proxy) internal view returns (address) {
		return address(uint160(uint256(vm.load(proxy, 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103))));
	}

	/// @dev Bridged USDC on KalyChain for `user`: real USDC locked in the Base route, minted on KalyChain.
	function _fundKaly(address user, uint256 amount) internal {
		baseUsdc.mint(address(this), amount);
		baseUsdc.approve(address(baseRoute), amount);
		baseRoute.transferRemote(KALY, user.addressToBytes32(), amount);
		_deliverAll(kalyMailbox);
	}

	/// @dev A deposit sent on KalyChain, not yet delivered on Base.
	function _queueDeposit(address user, uint256 nftId, uint256 amount) internal {
		_fundKaly(user, amount);
		vm.startPrank(user);
		kalyUsdc.approve(address(gateway), amount);
		gateway.deposit(amount, nftId);
		vm.stopPrank();
	}

	function _deposit(address user, uint256 nftId, uint256 amount) internal {
		_queueDeposit(user, nftId, amount);
		_deliverAll(baseMailbox);
	}

	/// @dev Deposited, executed and credited (1 USDC a share unless the test set another price).
	function _invested(address user, uint256 nftId, uint256 amount) internal {
		_deposit(user, nftId, amount);
		skip(5 minutes);
		agent.finish();
		_deliverAll(kalyMailbox);
	}

	function _withdraw(address user, uint256 shares) internal {
		vm.prank(user);
		gateway.requestWithdraw(shares);
		_deliverAll(baseMailbox);
	}

	function _deliverAll(MockMailbox mailbox) internal {
		while (mailbox.inboundProcessedNonce() < mailbox.inboundUnprocessedNonce()) mailbox.processNextInboundMessage();
	}

	function _deliverOnly(MockMailbox mailbox, uint32 nonce) internal {
		mailbox.processInboundMessage(nonce);
	}

	function _redeemBatch() internal view returns (uint256 total, uint256 inQueue, uint256 settled, uint256 count) {
		uint256[] memory ids;
		(ids, total, inQueue, settled) = agent.redeemBatch();
		count = ids.length;
	}

	function _depositStatus(uint256 id) internal view returns (KalyYieldGateway.Status status) {
		(, status,,) = gateway.deposits(id);
	}

	function _stepFailed(Vm.Log[] memory logs, string memory step) internal view returns (bool) {
		bytes32 topic = keccak256('StepFailed(string,bytes)');
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter != address(agent) || logs[i].topics[0] != topic) continue;
			(string memory s,) = abi.decode(logs[i].data, (string, bytes));
			if (keccak256(bytes(s)) == keccak256(bytes(step))) return true;
		}
		return false;
	}
}
