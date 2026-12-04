// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test, Vm} from 'forge-std/Test.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {IERC721} from '@openzeppelin-4/contracts/token/ERC721/IERC721.sol';
import {FrostyClmStrategyPartner} from '../../contracts/strategies/aero/FrostyClmStrategyPartner.sol';
import {FrostyClmStrategyV2} from '../../contracts/strategies/aero/FrostyClmStrategyV2.sol';
import {FrostyClmStrategyFactory} from '../../contracts/strategies/FrostyClmStrategyFactory.sol';
import {StratFeeManagerInitializable} from '../../contracts/strategies/StratFeeManagerInitializable.sol';
import {FrostyClmVault} from '../../contracts/vault/FrostyClmVault.sol';
import {FrostyClmVaultFactory} from '../../contracts/vault/FrostyClmVaultFactory.sol';
import {ClmPoolDeployerPartner} from '../../contracts/deploy/ClmPoolDeployerPartner.sol';
import {ClmPoolDeployerV2} from '../../contracts/deploy/ClmPoolDeployerV2.sol';
import {TickMath} from '../../contracts/utils/TickMath.sol';
import {MockValueInterpreter} from '../mocks/MockValueInterpreter.sol';

interface IAeroPoolP {
	function fee() external view returns (uint24);
	function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, bool);
	function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
		external
		returns (int256 amount0, int256 amount1);
}

/// @notice FrostyClmStrategyPartner (FrostyFi 2026-12-03, Kaly yield 80/20) on Aero's WETH/USDC pool, beside a v2 vault on
///         the same pool, as FrostyClmV2AeroFork tests v2 (B20 stock tokens can't run on a fork). At every collect the
///         9.5% performance fee is paid first, then 20% of what is left goes to the partner in both tokens, and the rest
///         compounds; a token that refuses the partner's transfer leaves that cut to compound, and nothing reverts.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-contract FrostyClmPartnerAeroFork -vv
contract FrostyClmPartnerAeroForkTest is Test {
	address internal constant POOL = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // WETH/USDC 0.04%, tick spacing 50
	address internal constant AERO_NFT_MANAGER = 0x4857DB576eE0e45F10525eC59527BfD10beeC60b;
	address internal constant WETH = 0x4200000000000000000000000000000000000006; // token0
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913; // token1
	address internal constant TREASURY = 0x47b7702a4789912d0dfFDadC07c50395c293fF0A;
	uint256 internal constant FORK_BLOCK = 53_075_000; // FrostyClmV2AeroFork's block
	uint256 internal constant PERF_FEE_BPS = 950;
	uint256 internal constant PARTNER_FEE_BPS = 2000;
	int24 internal constant WIDTH = 10;
	int24 internal constant PUSH = 300; // past the 250-tick calm deviation, inside the 500-tick range

	bytes32 internal constant FEES_COLLECTED = keccak256('FeesCollected(uint256,uint256,uint256,uint256)');
	bytes32 internal constant COMPOUNDED = keccak256('Compounded(uint256,uint256)');
	bytes32 internal constant PARTNER_FEE_PAID = keccak256('PartnerFeePaid(address,uint256,uint256)');
	bytes32 internal constant PARTNER_FEE_NOT_PAID = keccak256('PartnerFeeNotPaid(address,address,uint256)');

	address internal keeper = makeAddr('keeper');
	address internal rebalancer = makeAddr('rebalancer');
	address internal partner = makeAddr('kalyPayout');
	address internal alice = makeAddr('alice');
	address internal bob = makeAddr('bob');

	bool internal forked;
	FrostyClmStrategyFactory internal strategyFactory;
	FrostyClmVaultFactory internal vaultFactory;
	ClmPoolDeployerPartner internal deployer;
	FrostyClmStrategyPartner internal strategy;
	FrostyClmVault internal vault;

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, vm.envOr('BASE_FORK_BLOCK_AERO', FORK_BLOCK));
		vm.setEvmVersion('cancun'); // Aero's swap hook (the pool's fee()) uses Cancun opcodes
		forked = true;

		strategyFactory = new FrostyClmStrategyFactory(keeper, TREASURY, address(new MockValueInterpreter()), PERF_FEE_BPS);
		strategyFactory.addRebalancer(rebalancer);
		vaultFactory = new FrostyClmVaultFactory(address(0));
		deployer = new ClmPoolDeployerPartner(strategyFactory, vaultFactory, address(this));
		strategyFactory.addStrategy(deployer.STRATEGY_NAME(), address(new FrostyClmStrategyPartner()));
		(strategy, vault) = deployer.deployPool(_config(), partner);
	}

	// ─── deploying ────────────────────────────────────────────────────────────────────────────────────────────────────

	function test_deployer_wiresThePartnersCut() public {
		vm.skip(!forked);
		assertEq(strategy.partnerFeeBps(), PARTNER_FEE_BPS);
		assertEq(strategy.partnerRecipient(), partner);
		assertEq(strategy.pool(), POOL);
		assertEq(strategy.owner(), address(this));
		assertEq(vault.owner(), address(this));
		assertEq(address(vault.strategy()), address(strategy));
		assertEq(vault.name(), 'FrostyFi Kaly CLM WETH-USDC');
		assertEq(vault.symbol(), 'fkcWETH-USDC');
		(string memory symbol, address pool, address gauge, address strat, address vlt) = deployer.deployments(0);
		assertEq(symbol, 'WETH-USDC');
		assertEq(pool, POOL);
		assertEq(gauge, address(0));
		assertEq(strat, address(strategy));
		assertEq(vlt, address(vault));
	}

	function test_deployer_onlyItsOwner() public {
		vm.skip(!forked);
		vm.prank(alice);
		vm.expectRevert(ClmPoolDeployerPartner.NotOwner.selector);
		deployer.deployPool(_config(), partner);
	}

	function test_deployer_refusesPreUpgradePools_andForeignCompoundTokens_andCountsDeployments() public {
		vm.skip(!forked);
		ClmPoolDeployerPartner.PoolConfig memory cfg = _config();
		cfg.pool = 0x3FE04A59Ebd38cF06080a6F60a98D124eb59392A; // Aerodrome's pre-upgrade WETH/USDC pool
		vm.expectRevert(abi.encodeWithSelector(ClmPoolDeployerPartner.WrongPool.selector, 'WETH-USDC'));
		deployer.deployPool(cfg, partner);
		cfg = _config();
		cfg.compoundToken = makeAddr('notAPoolToken');
		vm.expectRevert(abi.encodeWithSelector(ClmPoolDeployerPartner.WrongPool.selector, 'WETH-USDC'));
		deployer.deployPool(cfg, partner);
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		deployer.deployPool(_config(), address(0));
		assertEq(deployer.deploymentCount(), 1);
		cfg = _config();
		cfg.twapInterval = 300;
		(FrostyClmStrategyPartner second,) = deployer.deployPool(cfg, partner);
		assertEq(second.twapInterval(), 300);
		assertEq(deployer.deploymentCount(), 2);
	}

	function test_initialize_refusesNoCut_tooBigACut_andNoRecipient() public {
		vm.skip(!forked);
		FrostyClmStrategyPartner bare = _bare();
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		bare.initialize(POOL, AERO_NFT_MANAGER, WIDTH, USDC, _common(address(vault)), 0, partner);
		uint256 tooBig = bare.MAX_PARTNER_FEE_BPS() + 1;
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		bare.initialize(POOL, AERO_NFT_MANAGER, WIDTH, USDC, _common(address(vault)), tooBig, partner);
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		bare.initialize(POOL, AERO_NFT_MANAGER, WIDTH, USDC, _common(address(vault)), PARTNER_FEE_BPS, address(0));
		bare.initialize(POOL, AERO_NFT_MANAGER, WIDTH, USDC, _common(address(vault)), 3000, partner);
		assertEq(bare.partnerFeeBps(), 3000, 'the cap itself is allowed');
	}

	// ─── the split ──────────────────────────────────────────────────────────────────────────────────────────────────

	function test_harvest_paysTheFeeFirst_thenTwentyPercentOfTheRestToThePartner_inBothTokens() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		uint256 treasury0 = IERC20(WETH).balanceOf(TREASURY);
		uint256 treasury1 = IERC20(USDC).balanceOf(TREASURY);

		vm.recordLogs();
		vm.prank(keeper);
		strategy.harvest();
		Vm.Log[] memory logs = vm.getRecordedLogs();
		(uint256 got0, uint256 got1, uint256 perf0, uint256 perf1) = _feesCollected(logs);

		assertGt(got0, 0, 'WETH fees');
		assertGt(got1, 0, 'USDC fees');
		assertEq(perf0, got0 * PERF_FEE_BPS / 10_000, 'the performance fee is on the whole');
		assertEq(perf1, got1 * PERF_FEE_BPS / 10_000);
		assertEq(IERC20(WETH).balanceOf(TREASURY) - treasury0, perf0);
		assertEq(IERC20(USDC).balanceOf(TREASURY) - treasury1, perf1);

		uint256 cut0 = (got0 - perf0) * PARTNER_FEE_BPS / 10_000;
		uint256 cut1 = (got1 - perf1) * PARTNER_FEE_BPS / 10_000;
		assertGt(cut0, 0);
		assertGt(cut1, 0);
		assertEq(IERC20(WETH).balanceOf(partner), cut0, 'the partner is paid in kind');
		assertEq(IERC20(USDC).balanceOf(partner), cut1);
		(address paidTo, uint256 paid0, uint256 paid1) = _partnerFeePaid(logs);
		assertEq(paidTo, partner);
		assertEq(paid0, cut0);
		assertEq(paid1, cut1);

		// the subgraph's yield sums Compounded: what the depositors keep, after both cuts
		uint256 net0 = got0 - perf0 - cut0;
		uint256 net1 = got1 - perf1 - cut1;
		assertEq(_compounded(logs), net1 + net0 * strategy.price() / 1e36);
	}

	/// A vault that reports in its token0 (WETH) values the same split in WETH.
	function test_compoundingInToken0_reportsTheKeptFeesInWeth() public {
		vm.skip(!forked);
		ClmPoolDeployerPartner.PoolConfig memory cfg = _config();
		cfg.compoundToken = WETH;
		(strategy, vault) = deployer.deployPool(cfg, partner);
		_deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		vm.recordLogs();
		vm.prank(keeper);
		strategy.harvest();
		Vm.Log[] memory logs = vm.getRecordedLogs();
		(uint256 got0, uint256 got1, uint256 perf0, uint256 perf1) = _feesCollected(logs);
		(, uint256 paid0, uint256 paid1) = _partnerFeePaid(logs);
		uint256 net1 = got1 - perf1 - paid1;
		assertEq(_compounded(logs), (got0 - perf0 - paid0) + net1 * 1e36 / strategy.price());
	}

	function test_everyCollectPaysThePartner_aDepositToo() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		vm.recordLogs();
		_deposit(bob, 0.01 ether, 30e6);
		Vm.Log[] memory logs = vm.getRecordedLogs();
		(uint256 got0, uint256 got1, uint256 perf0, uint256 perf1) = _feesCollected(logs);
		assertGt(got0 + got1, 0);
		assertEq(IERC20(WETH).balanceOf(partner), (got0 - perf0) * PARTNER_FEE_BPS / 10_000);
		assertEq(IERC20(USDC).balanceOf(partner), (got1 - perf1) * PARTNER_FEE_BPS / 10_000);
	}

	/// The same capital in a v2 vault and a partner vault on the same pool earns the same fees; the partner vault's
	/// depositors keep 80% of what the v2 vault's keep.
	function test_depositorsKeepEightyPercentOfWhatAV2VaultKeeps() public {
		vm.skip(!forked);
		ClmPoolDeployerV2 v2Deployer = new ClmPoolDeployerV2(strategyFactory, vaultFactory, address(this));
		strategyFactory.addStrategy(v2Deployer.STRATEGY_NAME(), address(new FrostyClmStrategyV2()));
		(FrostyClmStrategyV2 v2Strategy, FrostyClmVault v2Vault) = v2Deployer.deployPool(_v2Config());
		_depositInto(v2Vault, alice, 10 ether, 30_000e6);
		_depositInto(vault, bob, 10 ether, 30_000e6);
		_trade(8);

		vm.recordLogs();
		vm.startPrank(keeper);
		v2Strategy.harvest();
		strategy.harvest();
		vm.stopPrank();
		Vm.Log[] memory logs = vm.getRecordedLogs();

		uint256 v2Kept;
		uint256 partnerKept;
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].topics[0] != COMPOUNDED) continue;
			(, uint256 received) = abi.decode(logs[i].data, (uint256, uint256));
			if (logs[i].emitter == address(v2Strategy)) v2Kept += received;
			if (logs[i].emitter == address(strategy)) partnerKept += received;
		}
		assertGt(v2Kept, 0);
		assertApproxEqRel(partnerKept, v2Kept * 8 / 10, 0.01e18, 'depositors keep 80% of v2');
	}

	// ─── a refused payment never blocks the vault ───────────────────────────────────────────────────────────────────

	function test_aTokenThatRevertsOnThePartner_leavesThatCutToCompound_andTheVaultWorks() public {
		vm.skip(!forked);
		uint256 shares = _deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		vm.mockCallRevert(USDC, abi.encodeWithSelector(IERC20.transfer.selector, partner), 'blocked');

		vm.recordLogs();
		vm.prank(keeper);
		strategy.harvest();
		Vm.Log[] memory logs = vm.getRecordedLogs();
		(uint256 got0, uint256 got1, uint256 perf0, uint256 perf1) = _feesCollected(logs);

		assertEq(IERC20(USDC).balanceOf(partner), 0, 'USDC refused');
		assertEq(IERC20(WETH).balanceOf(partner), (got0 - perf0) * PARTNER_FEE_BPS / 10_000, 'WETH still paid');
		(address to, address token, uint256 amount) = _partnerFeeNotPaid(logs);
		assertEq(to, partner);
		assertEq(token, USDC);
		assertEq(amount, (got1 - perf1) * PARTNER_FEE_BPS / 10_000);
		(, uint256 paid0, uint256 paid1) = _partnerFeePaid(logs);
		assertGt(paid0, 0);
		assertEq(paid1, 0);
		uint256 net0 = got0 - perf0 - paid0;
		assertEq(_compounded(logs), (got1 - perf1) + net0 * strategy.price() / 1e36, 'the refused cut compounds');

		_trade(2);
		uint256 before = IERC20(USDC).balanceOf(alice);
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		assertGt(IERC20(USDC).balanceOf(alice), before, 'the withdrawal is paid');
		assertEq(vault.balanceOf(alice), 0);
	}

	function test_aTokenThatReturnsFalseOnThePartner_isNotCountedAsPaid() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		vm.mockCall(USDC, abi.encodeWithSelector(IERC20.transfer.selector, partner), abi.encode(false));
		vm.recordLogs();
		vm.prank(keeper);
		strategy.harvest();
		Vm.Log[] memory logs = vm.getRecordedLogs();
		(, address token,) = _partnerFeeNotPaid(logs);
		assertEq(token, USDC);
		(, uint256 paid0, uint256 paid1) = _partnerFeePaid(logs);
		assertGt(paid0, 0);
		assertEq(paid1, 0);
	}

	// ─── the recipient ──────────────────────────────────────────────────────────────────────────────────────────────

	function test_setPartnerRecipient_ownerOnly_neverZero_andTheNextCollectPaysTheNewOne() public {
		vm.skip(!forked);
		address next = makeAddr('nextPayout');
		vm.prank(alice);
		vm.expectRevert('Ownable: caller is not the owner');
		strategy.setPartnerRecipient(next);
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		strategy.setPartnerRecipient(address(0));

		strategy.setPartnerRecipient(next);
		assertEq(strategy.partnerRecipient(), next);
		_deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		vm.prank(keeper);
		strategy.harvest();
		assertGt(IERC20(USDC).balanceOf(next), 0);
		assertEq(IERC20(USDC).balanceOf(partner), 0);
	}

	function test_withdraw_aWholeExitAfterAHarvest() public {
		vm.skip(!forked);
		uint256 shares = _deposit(alice, 10 ether, 30_000e6);
		_trade(8);
		vm.prank(keeper);
		strategy.harvest();
		_settle();
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		assertEq(vault.balanceOf(alice), 0);
		assertEq(vault.totalSupply(), 1000, 'only the locked first shares remain');
	}

	// ─── v2's behaviour, unchanged in the copy (FrostyClmV2AeroFork's cases) ─────────────────────────────────────────

	function test_moveTicks_followsThePrice_andPaysThePartnerWhatItCollects() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		_trade(4);
		(, int24 lowerBefore, int24 upperBefore) = strategy.positionMain();
		_pushPrice(upperBefore - _tick() + 100); // out of range above
		_settle();
		vm.prank(rebalancer);
		strategy.moveTicks();
		(uint256 mainId, int24 lower, int24 upper) = strategy.positionMain();
		(uint256 altId,,) = strategy.positionAlt();
		int24 tick = _tick();
		assertTrue(lower <= tick && tick < upper, 'the new range holds the price');
		assertTrue(lower != lowerBefore);
		assertTrue(mainId != 0 || altId != 0, 'the liquidity is back in the pool');
		if (mainId != 0) assertEq(IERC721(AERO_NFT_MANAGER).ownerOf(mainId), address(strategy));
		assertGt(IERC20(USDC).balanceOf(partner) + IERC20(WETH).balanceOf(partner), 0, 'a rebalance collects too');
	}

	function test_moveTicks_priceDown() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		(, int24 lowerBefore,) = strategy.positionMain();
		_pushPrice(lowerBefore - _tick() - 100); // out of range below
		_settle();
		vm.prank(rebalancer);
		strategy.moveTicks();
		(, int24 lower, int24 upper) = strategy.positionMain();
		int24 tick = _tick();
		assertTrue(lower <= tick && tick < upper, 'the new range holds the price');
	}

	function test_moveTicks_rebalancersOnly() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		vm.prank(alice);
		vm.expectRevert(FrostyClmStrategyPartner.NotAuthorized.selector);
		strategy.moveTicks();
	}

	function test_harvest_keeperOrOwnerOnly() public {
		vm.skip(!forked);
		vm.prank(alice);
		vm.expectRevert(StratFeeManagerInitializable.NotManager.selector);
		strategy.harvest();
	}

	function test_firstDeposit_ofAnExactTie_works() public {
		vm.skip(!forked);
		uint256 amount0 = 1 ether;
		_deposit(alice, amount0, amount0 * strategy.price() / 1e36);
		(, int24 altLower, int24 altUpper) = strategy.positionAlt();
		assertTrue(altLower != altUpper, 'a real alt range');
	}

	function test_panic_thenAWithdrawal_thenUnpause() public {
		vm.skip(!forked);
		uint256 shares = _deposit(alice, 10 ether, 30_000e6);
		vm.prank(keeper);
		strategy.panic(0, 0);
		(uint256 mainId,,) = strategy.positionMain();
		assertEq(mainId, 0, 'liquidity out of the pool');
		vm.prank(keeper);
		vm.expectRevert(StratFeeManagerInitializable.StrategyPaused.selector);
		strategy.harvest();
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		assertEq(vault.balanceOf(alice), 0);
		vm.prank(keeper);
		strategy.unpause();
		assertFalse(strategy.paused());
	}

	function test_panic_refusesWhenTooLittleIsLeft() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		vm.prank(keeper);
		vm.expectRevert(FrostyClmStrategyPartner.TooMuchSlippage.selector);
		strategy.panic(type(uint256).max, 0);
	}

	function test_withdraw_whenNotCalm_paysTheLeaver_andAddsNothingBack() public {
		vm.skip(!forked);
		uint256 shares = _deposit(alice, 10 ether, 30_000e6);
		_deposit(bob, 10 ether, 30_000e6);
		_pushPrice(PUSH);
		assertFalse(strategy.isCalm());
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		assertEq(vault.balanceOf(alice), 0);
		assertGt(IERC20(WETH).balanceOf(alice), 0);
		assertGt(IERC20(USDC).balanceOf(alice), 0);
		(uint256 mainId,,) = strategy.positionMain();
		(uint256 altId,,) = strategy.positionAlt();
		assertEq(mainId + altId, 0, 'nothing re-added at the pushed price');
	}

	function test_harvest_afterANotCalmWithdrawal_reAddsTheLiquidity() public {
		vm.skip(!forked);
		uint256 shares = _deposit(alice, 10 ether, 30_000e6);
		_deposit(bob, 10 ether, 30_000e6);
		int24 start = _tick();
		_pushPrice(PUSH);
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		_pushPrice(start - _tick());
		_settle();
		vm.prank(keeper);
		strategy.harvest();
		(uint256 mainId,,) = strategy.positionMain();
		assertGt(mainId, 0, 'back in the pool');
	}

	function test_deposit_whenNotCalm_reverts() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		_pushPrice(PUSH);
		deal(WETH, bob, 1 ether);
		deal(USDC, bob, 3_000e6);
		vm.startPrank(bob);
		IERC20(WETH).approve(address(vault), 1 ether);
		IERC20(USDC).approve(address(vault), 3_000e6);
		vm.expectRevert(FrostyClmStrategyPartner.NotCalm.selector);
		vault.deposit(1 ether, 3_000e6, 0);
		vm.stopPrank();
	}

	function test_onlyTheVault_movesFunds() public {
		vm.skip(!forked);
		vm.expectRevert(FrostyClmStrategyPartner.NotVault.selector);
		strategy.beforeAction();
		vm.expectRevert(FrostyClmStrategyPartner.NotVault.selector);
		strategy.withdraw(1, 1);
	}

	function test_ownerSettings_andTheirBounds() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		strategy.setDeviation(50 * 40); // tick spacing 50 × 40
		strategy.setDeviation(300);
		assertEq(strategy.maxTickDeviation(), 300);
		vm.expectRevert(FrostyClmStrategyPartner.InvalidInput.selector);
		strategy.setTwapInterval(59);
		strategy.setTwapInterval(180);
		assertEq(strategy.twapInterval(), 180);
		_settle();
		strategy.setPositionWidth(20);
		(, int24 lower, int24 upper) = strategy.positionMain();
		assertEq(upper - lower, 2 * 20 * 50, 'the new width');
		vm.prank(alice);
		vm.expectRevert('Ownable: caller is not the owner');
		strategy.setPositionWidth(5);
	}

	function test_views() public {
		vm.skip(!forked);
		_deposit(alice, 10 ether, 30_000e6);
		assertEq(strategy.actionableAt(), 0);
		assertEq(strategy.swapFee(), uint256(IAeroPoolP(POOL).fee()) * 1e18 / 1e6, 'the pool\'s current fee, 18 decimals');
		(uint256 lowerPrice, uint256 upperPrice) = strategy.range();
		assertLt(lowerPrice, strategy.price());
		assertGt(upperPrice, strategy.price());
		(uint256 locked0, uint256 locked1) = strategy.lockedProfit();
		assertEq(locked0 + locked1, 0);
		(uint256 all0, uint256 all1) = strategy.balances();
		(uint256 pool0, uint256 pool1,,,,) = strategy.balancesOfPool();
		(uint256 this0, uint256 this1) = strategy.balancesOfThis();
		assertEq(all0, pool0 + this0);
		assertEq(all1, pool1 + this1);
		assertEq(strategy.onERC721Received(address(0), address(0), 0, ''), strategy.onERC721Received.selector);
	}

	function test_receive_onlyFromTheNftManager() public {
		vm.skip(!forked);
		vm.deal(alice, 1 ether);
		vm.prank(alice);
		(bool ok,) = address(strategy).call{value: 1}('');
		assertFalse(ok);
	}

	function test_retireVault_onceOnlyTheLockedSharesRemain() public {
		vm.skip(!forked);
		uint256 shares = _deposit(alice, 10 ether, 30_000e6);
		vm.expectRevert(FrostyClmStrategyPartner.NotAuthorized.selector);
		strategy.retireVault();
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		strategy.retireVault();
		assertEq(strategy.owner(), address(0));
		vm.prank(keeper);
		vm.expectRevert(FrostyClmStrategyPartner.NotAuthorized.selector);
		strategy.unpause();
	}

	// ─── helpers ────────────────────────────────────────────────────────────────────────────────────────────────────

	function _bare() internal returns (FrostyClmStrategyPartner) {
		return FrostyClmStrategyPartner(payable(strategyFactory.createStrategy(deployer.STRATEGY_NAME())));
	}

	function _config() internal pure returns (ClmPoolDeployerPartner.PoolConfig memory) {
		return ClmPoolDeployerPartner.PoolConfig({
			compoundToken: USDC, maxTickDeviation: 250, pool: POOL, positionWidth: WIDTH, symbol: 'WETH-USDC', twapInterval: 120
		});
	}

	function _v2Config() internal pure returns (ClmPoolDeployerV2.PoolConfig memory) {
		return ClmPoolDeployerV2.PoolConfig({
			compoundToken: USDC, maxTickDeviation: 250, pool: POOL, positionWidth: WIDTH, symbol: 'WETH-USDC', twapInterval: 120
		});
	}

	function _common(address vault_) internal view returns (StratFeeManagerInitializable.CommonAddresses memory) {
		return StratFeeManagerInitializable.CommonAddresses({
			vault: vault_, unirouter: address(0), strategist: address(this), factory: address(strategyFactory)
		});
	}

	function _settle() internal {
		skip(uint256(strategy.twapInterval()) + 1);
	}

	function _deposit(address user, uint256 amount0, uint256 amount1) internal returns (uint256) {
		return _depositInto(vault, user, amount0, amount1);
	}

	function _depositInto(FrostyClmVault into, address user, uint256 amount0, uint256 amount1) internal returns (uint256 shares) {
		deal(WETH, user, IERC20(WETH).balanceOf(user) + amount0);
		deal(USDC, user, IERC20(USDC).balanceOf(user) + amount1);
		vm.startPrank(user);
		IERC20(WETH).approve(address(into), amount0);
		IERC20(USDC).approve(address(into), amount1);
		uint256 before = into.balanceOf(user);
		into.deposit(amount0, amount1, 0);
		shares = into.balanceOf(user) - before;
		vm.stopPrank();
		_settle();
	}

	/// @dev `rounds` of selling 20 WETH, then selling back the USDC it got: fees in both tokens, the price back near
	///      where it started.
	function _trade(uint256 rounds) internal {
		for (uint256 i; i < rounds; ++i) {
			(, int256 out1) = IAeroPoolP(POOL).swap(address(this), true, 20 ether, TickMath.MIN_SQRT_RATIO + 1, '');
			IAeroPoolP(POOL).swap(address(this), false, -out1, TickMath.MAX_SQRT_RATIO - 1, '');
		}
		_settle();
	}

	function _pushPrice(int24 ticks) internal {
		IAeroPoolP(POOL).swap(address(this), ticks < 0, type(int128).max, TickMath.getSqrtRatioAtTick(_tick() + ticks), '');
	}

	function _tick() internal view returns (int24 tick) {
		(, tick,,,,) = IAeroPoolP(POOL).slot0();
	}

	function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
		require(msg.sender == POOL, 'not the pool');
		if (amount0Delta > 0) _pay(WETH, uint256(amount0Delta));
		if (amount1Delta > 0) _pay(USDC, uint256(amount1Delta));
	}

	function _pay(address token, uint256 amount) private {
		deal(token, address(this), IERC20(token).balanceOf(address(this)) + amount);
		IERC20(token).transfer(msg.sender, amount);
	}

	function _feesCollected(Vm.Log[] memory logs) internal view returns (uint256 got0, uint256 got1, uint256 perf0, uint256 perf1) {
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter == address(strategy) && logs[i].topics[0] == FEES_COLLECTED) {
				(uint256 a0, uint256 a1, uint256 p0, uint256 p1) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
				got0 += a0;
				got1 += a1;
				perf0 += p0;
				perf1 += p1;
			}
		}
	}

	function _partnerFeePaid(Vm.Log[] memory logs) internal view returns (address to, uint256 paid0, uint256 paid1) {
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter == address(strategy) && logs[i].topics[0] == PARTNER_FEE_PAID) {
				to = address(uint160(uint256(logs[i].topics[1])));
				(uint256 a0, uint256 a1) = abi.decode(logs[i].data, (uint256, uint256));
				paid0 += a0;
				paid1 += a1;
			}
		}
	}

	function _partnerFeeNotPaid(Vm.Log[] memory logs) internal view returns (address to, address token, uint256 amount) {
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter == address(strategy) && logs[i].topics[0] == PARTNER_FEE_NOT_PAID) {
				to = address(uint160(uint256(logs[i].topics[1])));
				token = address(uint160(uint256(logs[i].topics[2])));
				amount += abi.decode(logs[i].data, (uint256));
			}
		}
	}

	function _compounded(Vm.Log[] memory logs) internal view returns (uint256 received) {
		for (uint256 i; i < logs.length; ++i) {
			if (logs[i].emitter == address(strategy) && logs[i].topics[0] == COMPOUNDED) {
				(, uint256 r) = abi.decode(logs[i].data, (uint256, uint256));
				received += r;
			}
		}
	}
}
