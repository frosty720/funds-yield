// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test} from 'forge-std/Test.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {FrostyClmStrategyV2} from '../../contracts/strategies/aero/FrostyClmStrategyV2.sol';
import {FrostyClmStrategyFactory} from '../../contracts/strategies/FrostyClmStrategyFactory.sol';
import {FrostyClmVault} from '../../contracts/vault/FrostyClmVault.sol';
import {FrostyClmVaultFactory} from '../../contracts/vault/FrostyClmVaultFactory.sol';
import {ClmPoolDeployerV2} from '../../contracts/deploy/ClmPoolDeployerV2.sol';
import {TickMath} from '../../contracts/utils/TickMath.sol';
import {MockValueInterpreter} from '../mocks/MockValueInterpreter.sol';

interface ICalmPool {
	function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, bool);
	function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
		external
		returns (int256 amount0, int256 amount1);
}

/// @notice What the calm limit (`maxTickDeviation`) is worth to someone who pushes the pool's price (founder 2026-12-04:
///         deposits into the stock vaults waited for minutes at the 9-tick limit, so the limit is being widened).
///         A deposit is priced at the pool's price (FrostyClmVault.deposit). The pusher moves the price to the limit,
///         deposits the token a one-sided vault is short of, valued too high by the push, moves the price back and
///         leaves. The one-sided vault is the worst case: a balanced one takes both tokens at its own ratio and the
///         push prices both sides of the trade alike.
///         On Aero's WETH/USDC pool (B20 stock tokens can't run on a fork), fee 0.04%; the stock pools charge 0.05%.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-contract CalmLimitFork -vv
contract CalmLimitForkTest is Test {
	address internal constant POOL = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // WETH/USDC 0.04%, tick spacing 50
	address internal constant WETH = 0x4200000000000000000000000000000000000006; // token0
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913; // token1
	address internal constant TREASURY = 0x47b7702a4789912d0dfFDadC07c50395c293fF0A;
	uint256 internal constant FORK_BLOCK = 53_075_000; // FrostyClmV2AeroFork's
	string internal constant STRATEGY_NAME = 'FrostyClmStrategy-v2';
	int24 internal constant WIDTH = 10; // × tick spacing 50 = 500 ticks a side, about ±5%
	uint256 internal constant BPS_E2 = 1_000_000; // a loss is reported in hundredths of a basis point

	address internal keeper = makeAddr('keeper');
	address internal alice = makeAddr('alice');
	address internal pusher = makeAddr('pusher');

	bool internal forked;
	FrostyClmStrategyV2 internal strategy;
	FrostyClmVault internal vault;

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, vm.envOr('BASE_FORK_BLOCK_AERO', FORK_BLOCK));
		// Aero's swap hook (the pool's fee()) uses Cancun opcodes; our code still compiles for paris (Beefy's settings)
		vm.setEvmVersion('cancun');
		forked = true;

		FrostyClmStrategyFactory strategyFactory =
			new FrostyClmStrategyFactory(keeper, TREASURY, address(new MockValueInterpreter()), 950);
		strategyFactory.addStrategy(STRATEGY_NAME, address(new FrostyClmStrategyV2()));
		FrostyClmVaultFactory vaultFactory = new FrostyClmVaultFactory(address(0));
		ClmPoolDeployerV2 deployer = new ClmPoolDeployerV2(strategyFactory, vaultFactory, address(this));
		(strategy, vault) = deployer.deployPool(
			ClmPoolDeployerV2.PoolConfig({
				compoundToken: USDC,
				maxTickDeviation: 9,
				pool: POOL,
				positionWidth: WIDTH,
				symbol: 'WETH-USDC',
				twapInterval: 120
			})
		);
	}

	/// At Beefy's own setting (9 ticks, just under the pool's fee both ways) a push takes next to nothing; every tick
	/// past it is paid by the holders, never more than half the limit of a wholly one-sided vault.
	function test_aPushToTheCalmLimit_costsHoldersMoreTheWiderTheLimit_neverOverHalfOfIt() public {
		vm.skip(!forked);
		uint256 at9 = _holderLossAt(9);
		uint256 at20 = _holderLossAt(20);
		uint256 at30 = _holderLossAt(30);
		emit log_named_uint('holders lose, hundredths of a basis point of the vault, limit 9', at9);
		emit log_named_uint('holders lose, hundredths of a basis point of the vault, limit 20', at20);
		emit log_named_uint('holders lose, hundredths of a basis point of the vault, limit 30', at30);

		assertLt(at9, 100, 'under 0.01% at 9 ticks');
		assertGt(at20, at9, 'a wider limit costs holders more');
		assertGt(at30, at20, 'and more again');
		assertLe(at20, 20 * 100 / 2, 'at most half of a 20-tick limit');
		assertLe(at30, 30 * 100 / 2, 'at most half of a 30-tick limit');
	}

	/// The same push one tick past the limit is refused: the limit is what bounds the loss above.
	function test_aPushPastTheCalmLimit_isRefused() public {
		vm.skip(!forked);
		_oneSidedVault(20);
		_swapTo(_tick() + 21);
		(, uint256 usdc) = vault.balances();
		uint256 weth = usdc * 1e36 / strategy.price();
		deal(WETH, pusher, weth);
		vm.startPrank(pusher);
		IERC20(WETH).approve(address(vault), weth);
		vm.expectRevert(FrostyClmStrategyV2.NotCalm.selector);
		vault.deposit(weth, 0, 0);
		vm.stopPrank();
	}

	// ─── helpers ─────────────────────────────────────────────────────────────────

	/// @dev The whole push with the calm limit at `limit` ticks, undone afterwards. Returns what Alice, the only
	///      holder, lost: hundredths of a basis point of her vault, both valued at the price before the push.
	function _holderLossAt(int56 limit) internal returns (uint256 loss) {
		uint256 snapshot = vm.snapshot();
		_oneSidedVault(limit);
		uint256 truePrice = strategy.price();
		(uint160 sqrtBefore, int24 tick,,,,) = ICalmPool(POOL).slot0();
		uint256 holderBefore = _vaultValue(truePrice);

		_swapTo(tick + int24(limit));
		assertTrue(strategy.isCalm(), 'a push to the limit still passes the calm check');
		// WETH worth the vault's USDC at the pushed price: the most the vault takes of the side it is short of
		(, uint256 usdc) = vault.balances();
		uint256 weth = usdc * 1e36 / strategy.price();
		deal(WETH, pusher, weth);
		vm.startPrank(pusher);
		IERC20(WETH).approve(address(vault), weth);
		vault.deposit(weth, 0, 0);
		vm.stopPrank();
		assertEq(IERC20(WETH).balanceOf(pusher), 0, 'the vault took all of it');

		ICalmPool(POOL).swap(address(this), true, type(int128).max, sqrtBefore, '');
		vm.prank(pusher);
		vault.withdrawAll(0, 0);

		uint256 holderAfter = _vaultValue(truePrice);
		loss = holderBefore > holderAfter ? (holderBefore - holderAfter) * BPS_E2 / holderBefore : 0;
		vm.revertTo(snapshot);
	}

	/// @dev Alice deposits both tokens, then the price leaves her range upwards and settles there: the vault holds
	///      USDC only, as a stock vault does after a rally that wasn't re-ranged.
	function _oneSidedVault(int56 limit) internal {
		strategy.setDeviation(limit);
		deal(WETH, alice, 10 ether);
		deal(USDC, alice, 30_000e6);
		vm.startPrank(alice);
		IERC20(WETH).approve(address(vault), 10 ether);
		IERC20(USDC).approve(address(vault), 30_000e6);
		vault.deposit(10 ether, 30_000e6, 0);
		vm.stopPrank();
		skip(121);
		_swapTo(_tick() + 600);
		skip(121);
		(uint256 weth,) = vault.balances();
		assertLt(weth, 1e10, 'the vault is all USDC, but for dust');
	}

	/// @dev The vault's holdings in USDC at `price`. Alice is the only holder whenever this is read.
	function _vaultValue(uint256 price) internal view returns (uint256) {
		(uint256 weth, uint256 usdc) = vault.balances();
		return usdc + weth * price / 1e36;
	}

	function _tick() internal view returns (int24 tick) {
		(, tick,,,,) = ICalmPool(POOL).slot0();
	}

	/// @dev Buys WETH until the pool's tick is `target` (above the current one).
	function _swapTo(int24 target) internal {
		ICalmPool(POOL).swap(address(this), false, type(int128).max, TickMath.getSqrtRatioAtTick(target), '');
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
