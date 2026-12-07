// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test, Vm} from 'forge-std/Test.sol';
import {Ownable} from '@openzeppelin-4/contracts/access/Ownable.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {KalyYieldPayout} from '../../contracts/partner/KalyYieldPayout.sol';
import {IValueInterpreter} from '../../contracts/interfaces/frosty/IValueInterpreter.sol';
import {IWarpRoute} from '../../contracts/interfaces/hyperlane/IWarpRoute.sol';
import {DeployKalyYieldPayout} from '../../script/DeployKalyYieldPayout.s.sol';
import {FrostyClmStrategyFactory} from '../../contracts/strategies/FrostyClmStrategyFactory.sol';

/// @notice KalyYieldPayout (FrostyFi 2026-12-03) on a Base fork with the real Aero router, funds-core's live
///         ValueInterpreter and KalyChain's Base USDC route: WETH stands in for a stock token (B20 tokens can't run on a
///         fork). A run sells at no less than the oracle's value less 3%, splits the USDC 50/50, bridges Kaly's half to
///         KalyChain and pays FrostyFi's on Base; a token it can't price or sell waits, and the USDC still goes out.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-contract KalyYieldPayoutFork -vv
contract KalyYieldPayoutForkTest is Test {
	uint256 internal constant FORK_BLOCK = 65_600_000; // 2026-12-03
	address internal constant WETH = 0x4200000000000000000000000000000000000006;
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	address internal constant BASE_MAILBOX = 0xeA87ae93Fa0019a82A727bfd3eBd1cFCa8f64f1D;
	address internal constant STRATEGY_FACTORY = 0x99c49323e589136BD4F9937b6ae226fD25A267aa;
	int24 internal constant WETH_USDC_SPACING = 50; // Aero's WETH/USDC 0.04% pool
	bytes32 internal constant DISPATCH = keccak256('Dispatch(address,uint32,bytes32,bytes)');
	bytes32 internal constant SALE_SKIPPED = keccak256('SaleSkipped(address,uint256,bytes)');

	bool internal forked;
	DeployKalyYieldPayout internal script;
	KalyYieldPayout internal payout;
	address internal keeper;
	address internal kaly;
	address internal frosty;
	address internal bridge;

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, vm.envOr('BASE_FORK_BLOCK_PARTNER', FORK_BLOCK));
		vm.setEvmVersion('cancun'); // Aero's pools use Cancun opcodes
		forked = true;
		script = new DeployKalyYieldPayout();
		payout = script.deploy(address(this));
		payout.setSellRoute(WETH, WETH_USDC_SPACING);
		keeper = payout.keeper();
		kaly = payout.kalyRecipient();
		frosty = payout.frostyRecipient();
		bridge = address(payout.bridge());
	}

	// ─── the deploy script ──────────────────────────────────────────────────────────────────────────────────────────

	function test_script_setsTheFoundersSettings() public {
		vm.skip(!forked);
		assertEq(address(payout.usdc()), USDC);
		assertEq(payout.kalyDomain(), 3890);
		assertEq(kaly, 0x12BA3F424d630A583BdBCa56b0c1A0a7C1d7D66e);
		assertEq(frosty, 0x47b7702a4789912d0dfFDadC07c50395c293fF0A);
		assertEq(payout.kalyShareBps(), 5000);
		assertEq(payout.maxSlippageBps(), 300);
		assertEq(payout.owner(), address(this));
		assertEq(keeper, FrostyClmStrategyFactory(STRATEGY_FACTORY).keeper(), 'the vaults keeper');
		assertEq(IWarpRoute(bridge).quoteGasPayment(3890), 0, 'the Base route charges no gas');
	}

	// ─── a run ──────────────────────────────────────────────────────────────────────────────────────────────────────

	function test_distribute_sells_splitsFiftyFifty_bridgesKalysHalf_andPaysFrostysOnBase() public {
		vm.skip(!forked);
		deal(WETH, address(payout), 0.5 ether);
		deal(USDC, address(payout), 100e6);
		uint256 minOut = payout.minUsdcOut(WETH, 0.5 ether);
		uint256 collateral0 = IERC20(USDC).balanceOf(bridge);
		uint256 frosty0 = IERC20(USDC).balanceOf(frosty);

		vm.recordLogs();
		vm.prank(keeper);
		payout.distribute();
		Vm.Log[] memory logs = vm.getRecordedLogs();

		assertEq(IERC20(WETH).balanceOf(address(payout)), 0, 'WETH sold');
		assertEq(IERC20(USDC).balanceOf(address(payout)), 0, 'nothing left');
		uint256 sold = _soldFor(logs);
		assertGe(sold, minOut, 'at least the oracle value less 3%');
		uint256 total = 100e6 + sold;
		uint256 kalyAmount = total / 2;
		assertEq(IERC20(USDC).balanceOf(bridge) - collateral0, kalyAmount, 'Kaly half locked in the Base route');
		assertEq(IERC20(USDC).balanceOf(frosty) - frosty0, total - kalyAmount, 'FrostyFi half paid on Base');

		(uint32 destination, bytes32 recipient, uint256 amount) = _warpMessage(logs);
		assertEq(destination, 3890);
		assertEq(recipient, bytes32(uint256(uint160(kaly))), 'to Kaly on KalyChain');
		assertEq(amount, kalyAmount);
	}

	function test_distribute_keeperOrOwnerOnly() public {
		vm.skip(!forked);
		vm.prank(makeAddr('stranger'));
		vm.expectRevert(KalyYieldPayout.NotKeeperOrOwner.selector);
		payout.distribute();
		payout.distribute(); // the owner may
	}

	function test_distribute_withNothing_doesNothing_andReturnsTheValueSent() public {
		vm.skip(!forked);
		vm.deal(keeper, 1 ether);
		vm.recordLogs();
		vm.prank(keeper);
		payout.distribute{value: 0.1 ether}();
		assertEq(vm.getRecordedLogs().length, 0);
		assertEq(keeper.balance, 1 ether);
	}

	// ─── what waits ─────────────────────────────────────────────────────────────────────────────────────────────────

	function test_aTokenTheOracleCantPrice_waits_andTheUsdcStillGoesOut() public {
		vm.skip(!forked);
		deal(WETH, address(payout), 0.5 ether);
		deal(USDC, address(payout), 100e6);
		vm.mockCallRevert(
			address(payout.valueInterpreter()), abi.encodeWithSelector(IValueInterpreter.calcCanonicalAssetValue.selector), 'stale'
		);
		uint256 frosty0 = IERC20(USDC).balanceOf(frosty);
		vm.recordLogs();
		vm.prank(keeper);
		payout.distribute();
		assertEq(IERC20(WETH).balanceOf(address(payout)), 0.5 ether, 'WETH waits');
		assertEq(_skipped(vm.getRecordedLogs()), WETH);
		assertEq(IERC20(USDC).balanceOf(frosty) - frosty0, 50e6);
		assertEq(IERC20(USDC).balanceOf(address(payout)), 0);
	}

	function test_aPriceOfZero_isNoPrice() public {
		vm.skip(!forked);
		vm.mockCall(
			address(payout.valueInterpreter()), abi.encodeWithSelector(IValueInterpreter.calcCanonicalAssetValue.selector), abi.encode(0)
		);
		vm.expectRevert(KalyYieldPayout.NoPrice.selector);
		payout.minUsdcOut(WETH, 1 ether);
	}

	/// The pool pays less than the oracle's value less 3%: no sale, the WETH waits, and no allowance is left behind.
	function test_aSaleBelowTheOracleMinimum_waits() public {
		vm.skip(!forked);
		deal(WETH, address(payout), 0.5 ether);
		uint256 fair = IValueInterpreter(address(payout.valueInterpreter())).calcCanonicalAssetValue(WETH, 0.5 ether, USDC);
		vm.mockCall(
			address(payout.valueInterpreter()),
			abi.encodeWithSelector(IValueInterpreter.calcCanonicalAssetValue.selector),
			abi.encode(fair * 11 / 10) // the oracle 10% above the pool
		);
		vm.recordLogs();
		vm.prank(keeper);
		payout.distribute();
		assertEq(IERC20(WETH).balanceOf(address(payout)), 0.5 ether, 'not sold');
		assertEq(_skipped(vm.getRecordedLogs()), WETH);
		assertEq(IERC20(WETH).allowance(address(payout), address(payout.swapRouter())), 0);
	}

	// ─── the bridge's gas ───────────────────────────────────────────────────────────────────────────────────────────

	function test_aGasQuote_isPaidFromTheValueSent_andTheRestReturned() public {
		vm.skip(!forked);
		deal(USDC, address(payout), 100e6);
		vm.mockCall(bridge, abi.encodeWithSelector(IWarpRoute.quoteGasPayment.selector, uint32(3890)), abi.encode(0.001 ether));
		vm.deal(keeper, 1 ether);
		vm.prank(keeper);
		vm.expectRevert(abi.encodeWithSelector(KalyYieldPayout.GasShort.selector, 0.001 ether));
		payout.distribute();

		bytes memory call = abi.encodeCall(IWarpRoute.transferRemote, (uint32(3890), bytes32(uint256(uint160(kaly))), 50e6));
		vm.mockCall(bridge, 0.001 ether, call, abi.encode(bytes32(uint256(1))));
		vm.expectCall(bridge, 0.001 ether, call);
		vm.prank(keeper);
		payout.distribute{value: 0.005 ether}();
		assertEq(keeper.balance, 1 ether - 0.001 ether, 'the rest is returned');
	}

	// ─── splits ─────────────────────────────────────────────────────────────────────────────────────────────────────

	function test_allToFrosty_bridgesNothing_allToKaly_paysFrostyNothing() public {
		vm.skip(!forked);
		payout.setKalyShareBps(0);
		deal(USDC, address(payout), 100e6);
		uint256 collateral0 = IERC20(USDC).balanceOf(bridge);
		uint256 frosty0 = IERC20(USDC).balanceOf(frosty);
		vm.prank(keeper);
		payout.distribute();
		assertEq(IERC20(USDC).balanceOf(bridge), collateral0);
		assertEq(IERC20(USDC).balanceOf(frosty) - frosty0, 100e6);

		payout.setKalyShareBps(10_000);
		deal(USDC, address(payout), 100e6);
		vm.prank(keeper);
		payout.distribute();
		assertEq(IERC20(USDC).balanceOf(bridge) - collateral0, 100e6);
		assertEq(IERC20(USDC).balanceOf(frosty) - frosty0, 100e6);
	}

	// ─── owner settings ─────────────────────────────────────────────────────────────────────────────────────────────

	function test_settings_ownerOnly_andBounded() public {
		vm.skip(!forked);
		address stranger = makeAddr('stranger');
		vm.startPrank(stranger);
		bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger);
		vm.expectRevert(notOwner);
		payout.setRecipients(stranger, stranger);
		vm.expectRevert(notOwner);
		payout.setKalyShareBps(1);
		vm.expectRevert(notOwner);
		payout.setSellRoute(WETH, 1);
		vm.expectRevert(notOwner);
		payout.setKeeper(stranger);
		vm.expectRevert(notOwner);
		payout.setBridge(stranger);
		vm.expectRevert(notOwner);
		payout.setSwapRouter(stranger);
		vm.expectRevert(notOwner);
		payout.setValueInterpreter(stranger);
		vm.expectRevert(notOwner);
		payout.setMaxSlippageBps(1);
		vm.stopPrank();

		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setRecipients(address(0), frosty);
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setRecipients(kaly, address(0));
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setKalyShareBps(10_001);
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setMaxSlippageBps(1001);
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setSellRoute(USDC, 50);
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setSellRoute(WETH, -1);
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setKeeper(address(0));
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setBridge(address(0));
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setSwapRouter(address(0));
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		payout.setValueInterpreter(address(0));

		address next = makeAddr('next');
		payout.setRecipients(next, next);
		payout.setKeeper(next);
		payout.setBridge(next);
		payout.setSwapRouter(next);
		payout.setValueInterpreter(next);
		payout.setMaxSlippageBps(1000);
		assertEq(payout.kalyRecipient(), next);
		assertEq(payout.frostyRecipient(), next);
		assertEq(payout.keeper(), next);
		assertEq(address(payout.bridge()), next);
		assertEq(address(payout.swapRouter()), next);
		assertEq(address(payout.valueInterpreter()), next);
		assertEq(payout.maxSlippageBps(), 1000);
	}

	function test_sellRoutes_addAndRemove() public {
		vm.skip(!forked);
		address[] memory list = payout.sellTokenList();
		assertEq(list.length, 1);
		assertEq(list[0], WETH);
		payout.setSellRoute(WETH, 0);
		assertEq(payout.sellTokenList().length, 0);
		assertEq(payout.sellRoute(WETH), 0);
		deal(WETH, address(payout), 1 ether);
		payout.distribute();
		assertEq(IERC20(WETH).balanceOf(address(payout)), 1 ether, 'no route, no sale');
	}

	function test_ownership_movesInTwoSteps() public {
		vm.skip(!forked);
		address multisig = makeAddr('multisig');
		payout.transferOwnership(multisig);
		assertEq(payout.owner(), address(this), 'not until accepted');
		vm.prank(multisig);
		payout.acceptOwnership();
		assertEq(payout.owner(), multisig);
	}

	function test_constructor_refusesNoUsdcOrNoDomain() public {
		vm.skip(!forked);
		KalyYieldPayout.Config memory cfg = _config();
		cfg.usdc = address(0);
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		new KalyYieldPayout(cfg);
		cfg = _config();
		cfg.kalyDomain = 0;
		vm.expectRevert(KalyYieldPayout.InvalidInput.selector);
		new KalyYieldPayout(cfg);
	}

	// ─── helpers ────────────────────────────────────────────────────────────────────────────────────────────────────

	function _config() internal view returns (KalyYieldPayout.Config memory) {
		return KalyYieldPayout.Config({
			usdc: USDC,
			kalyDomain: 3890,
			bridge: bridge,
			swapRouter: address(payout.swapRouter()),
			valueInterpreter: address(payout.valueInterpreter()),
			kalyRecipient: kaly,
			frostyRecipient: frosty,
			kalyShareBps: 5000,
			maxSlippageBps: 300,
			keeper: keeper,
			owner: address(this)
		});
	}

	function _soldFor(Vm.Log[] memory logs) internal view returns (uint256 out) {
		bytes32 topic = keccak256('Sold(address,uint256,uint256)');
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter == address(payout) && logs[i].topics[0] == topic) (, out) = abi.decode(logs[i].data, (uint256, uint256));
		}
	}

	function _skipped(Vm.Log[] memory logs) internal view returns (address token) {
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter == address(payout) && logs[i].topics[0] == SALE_SKIPPED) {
				token = address(uint160(uint256(logs[i].topics[1])));
			}
		}
	}

	/// @dev The Mailbox's Dispatch from the Base route: Hyperlane message = version(1) nonce(4) origin(4) sender(32)
	///      destination(4) recipient(32) body; the warp body = recipient(32) amount(32).
	function _warpMessage(Vm.Log[] memory logs) internal view returns (uint32 destination, bytes32 recipient, uint256 amount) {
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter != BASE_MAILBOX || logs[i].topics[0] != DISPATCH) continue;
			assertEq(address(uint160(uint256(logs[i].topics[1]))), bridge, 'sent by the Base route');
			destination = uint32(uint256(logs[i].topics[2]));
			bytes memory message = abi.decode(logs[i].data, (bytes));
			(recipient, amount) = abi.decode(_slice(message, 77, 64), (bytes32, uint256));
		}
	}

	function _slice(bytes memory data, uint256 start, uint256 len) internal pure returns (bytes memory out) {
		out = new bytes(len);
		for (uint256 i; i < len; ++i) out[i] = data[start + i];
	}
}
