// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test} from 'forge-std/Test.sol';
import {Ownable} from '@openzeppelin-4/contracts/access/Ownable.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {DeployClmPartner} from '../../script/DeployClmPartner.s.sol';
import {ClmPoolDeployerPartner} from '../../contracts/deploy/ClmPoolDeployerPartner.sol';
import {FrostyClmStrategyPartner} from '../../contracts/strategies/aero/FrostyClmStrategyPartner.sol';
import {FrostyClmStrategyFactory} from '../../contracts/strategies/FrostyClmStrategyFactory.sol';
import {FrostyClmVault} from '../../contracts/vault/FrostyClmVault.sol';
import {FrostyClmVaultFactory} from '../../contracts/vault/FrostyClmVaultFactory.sol';
import {TickMath} from '../../contracts/utils/TickMath.sol';
import {KalyYieldPayout} from '../../contracts/partner/KalyYieldPayout.sol';
import {DeployKalyYieldPayout} from '../../script/DeployKalyYieldPayout.s.sol';

interface IClmVaultPriceFeed {
	function isSupportedAsset(address asset) external view returns (bool);
	function strategyFactory() external view returns (address);
}

interface IAeroSwapPool {
	function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
		external
		returns (int256 amount0, int256 amount1);
}

/// @notice Rehearses DeployClmPartner (FrostyFi 2026-12-03, Kaly yield) on the live strategy factory: the factory's owner
///         adds the partner type beside v1 and v2 without touching them, a Kaly vault deploys on Aero's WETH/USDC pool,
///         the live fund price feed (funds-core deployments/base-mainnet-release.json clmFeed) accepts it, and it takes a
///         deposit, pays the partner at a harvest and pays the deposit back.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-contract DeployClmPartnerFork -vv
contract DeployClmPartnerForkTest is Test {
	uint256 internal constant FORK_BLOCK = 65_600_000; // 2026-12-03
	address internal constant POOL = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // WETH/USDC 0.04%
	address internal constant WETH = 0x4200000000000000000000000000000000000006;
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	address internal constant CLM_FEED = 0x16d7fEA5cA3a8987C35ae092F60392925c980397;

	address internal partner = makeAddr('kalyPayout');
	address internal alice = makeAddr('alice');

	bool internal forked;
	DeployClmPartner internal script;
	FrostyClmStrategyFactory internal strategyFactory;
	ClmPoolDeployerPartner internal deployer;
	address internal implementation;
	string[] internal typesBefore;
	address[] internal implementationsBefore;

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, vm.envOr('BASE_FORK_BLOCK_PARTNER', FORK_BLOCK));
		vm.setEvmVersion('cancun'); // Aero's pools use Cancun opcodes
		forked = true;
		script = new DeployClmPartner();
		(strategyFactory,) = script.v1Factories();
		typesBefore = strategyFactory.getStrategyTypes();
		for (uint256 i; i < typesBefore.length; ++i) {
			implementationsBefore.push(strategyFactory.getImplementation(typesBefore[i]));
		}
		(implementation, deployer) = script.deployCore(address(this));
		// run()'s second call, made by the factory's owner (frosty-main) in the real broadcast
		address factoryOwner = Ownable(address(strategyFactory)).owner();
		string memory name = deployer.STRATEGY_NAME();
		vm.prank(factoryOwner);
		strategyFactory.addStrategy(name, implementation);
	}

	function test_addsThePartnerType_andLeavesTheOthersAsTheyWere() public {
		vm.skip(!forked);
		string[] memory types = strategyFactory.getStrategyTypes();
		assertEq(types.length, typesBefore.length + 1);
		for (uint256 i; i < typesBefore.length; ++i) {
			assertEq(types[i], typesBefore[i]);
			assertEq(strategyFactory.getImplementation(types[i]), implementationsBefore[i], 'v1 and v2 untouched');
		}
		assertEq(types[types.length - 1], 'FrostyClmStrategy-partner-v1');
		assertEq(strategyFactory.getImplementation('FrostyClmStrategy-partner-v1'), implementation);
	}

	function test_aKalyVault_isPricedByTheLiveFeed_andWorks() public {
		vm.skip(!forked);
		(FrostyClmStrategyPartner strategy, FrostyClmVault vault) = deployer.deployPool(
			ClmPoolDeployerPartner.PoolConfig({
				compoundToken: USDC, maxTickDeviation: 250, pool: POOL, positionWidth: 10, symbol: 'WETH-USDC', twapInterval: 120
			}),
			partner
		);
		assertEq(IClmVaultPriceFeed(CLM_FEED).strategyFactory(), address(strategyFactory));
		assertTrue(IClmVaultPriceFeed(CLM_FEED).isSupportedAsset(address(vault)), 'the fund can hold it');
		assertEq(strategy.perfFeeBps(), strategyFactory.perfFeeBps(), 'the live 9.5% still applies');
		assertEq(strategy.treasury(), strategyFactory.treasury());

		deal(WETH, alice, 10 ether);
		deal(USDC, alice, 40_000e6);
		vm.startPrank(alice);
		IERC20(WETH).approve(address(vault), 10 ether);
		IERC20(USDC).approve(address(vault), 40_000e6);
		vault.deposit(10 ether, 40_000e6, 0);
		vm.stopPrank();
		skip(121);
		for (uint256 i; i < 8; ++i) {
			(, int256 out1) = IAeroSwapPool(POOL).swap(address(this), true, 20 ether, TickMath.MIN_SQRT_RATIO + 1, '');
			IAeroSwapPool(POOL).swap(address(this), false, -out1, TickMath.MAX_SQRT_RATIO - 1, '');
		}
		skip(121);
		vm.prank(strategyFactory.keeper());
		strategy.harvest();
		assertGt(IERC20(USDC).balanceOf(partner), 0, 'the partner is paid');
		assertGt(IERC20(WETH).balanceOf(partner), 0);

		uint256 shares = vault.balanceOf(alice);
		vm.prank(alice);
		vault.withdraw(shares, 0, 0);
		assertEq(vault.balanceOf(alice), 0);
		assertGt(IERC20(USDC).balanceOf(alice), 0);
	}

	/// The whole 20% path: a Kaly vault pays the payout contract at a harvest, and its run sells the WETH, bridges Kaly's
	/// half to KalyChain over the Base USDC route and pays FrostyFi's half on Base.
	function test_aKalyVault_paysThePayout_whichBridgesKalysHalf() public {
		vm.skip(!forked);
		KalyYieldPayout payout = new DeployKalyYieldPayout().deploy(address(this));
		payout.setSellRoute(WETH, 50);
		(FrostyClmStrategyPartner strategy, FrostyClmVault vault) = deployer.deployPool(
			ClmPoolDeployerPartner.PoolConfig({
				compoundToken: USDC, maxTickDeviation: 250, pool: POOL, positionWidth: 10, symbol: 'WETH-USDC', twapInterval: 120
			}),
			address(payout)
		);
		deal(WETH, alice, 10 ether);
		deal(USDC, alice, 40_000e6);
		vm.startPrank(alice);
		IERC20(WETH).approve(address(vault), 10 ether);
		IERC20(USDC).approve(address(vault), 40_000e6);
		vault.deposit(10 ether, 40_000e6, 0);
		vm.stopPrank();
		skip(121);
		for (uint256 i; i < 8; ++i) {
			(, int256 out1) = IAeroSwapPool(POOL).swap(address(this), true, 20 ether, TickMath.MIN_SQRT_RATIO + 1, '');
			IAeroSwapPool(POOL).swap(address(this), false, -out1, TickMath.MAX_SQRT_RATIO - 1, '');
		}
		skip(121);
		vm.prank(strategyFactory.keeper());
		strategy.harvest();
		uint256 weth = IERC20(WETH).balanceOf(address(payout));
		uint256 usdc = IERC20(USDC).balanceOf(address(payout));
		assertGt(weth, 0, 'the 20% arrived in WETH');
		assertGt(usdc, 0, 'and in USDC');

		address route = address(payout.bridge());
		uint256 collateral0 = IERC20(USDC).balanceOf(route);
		uint256 frosty0 = IERC20(USDC).balanceOf(payout.frostyRecipient());
		vm.prank(payout.keeper());
		payout.distribute();
		uint256 bridged = IERC20(USDC).balanceOf(route) - collateral0;
		uint256 paid = IERC20(USDC).balanceOf(payout.frostyRecipient()) - frosty0;
		assertEq(IERC20(WETH).balanceOf(address(payout)), 0, 'WETH sold');
		assertGt(bridged, usdc / 2, 'Kaly half, WETH proceeds included');
		assertApproxEqAbs(bridged, paid, 1, '50/50');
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
}
