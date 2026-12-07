// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test} from 'forge-std/Test.sol';
import {IERC20} from '@openzeppelin-4/contracts/token/ERC20/IERC20.sol';
import {FrostyClmStrategyV2} from '../../contracts/strategies/aero/FrostyClmStrategyV2.sol';
import {FrostyClmVault} from '../../contracts/vault/FrostyClmVault.sol';
import {TickMath} from '../../contracts/utils/TickMath.sol';
import {SetCalmLimits} from '../../script/SetCalmLimits.s.sol';

interface ILimitPool {
	function slot0() external view returns (uint160 sqrtPriceX96, int24 tick, uint16, uint16, uint16, bool);
	function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
		external
		returns (int256 amount0, int256 amount1);
}

/// @notice script/SetCalmLimits.s.sol against the live v2 vaults (founder 2026-12-04): every strategy takes the new
///         limit and average from its owner, a second run changes nothing, and the live USDC-WETH vault takes a deposit
///         after a price move its old limit refused. The script's own loop runs here, as the owner.
///         Run: BASE_MAINNET_RPC=<archive url> forge test --match-contract SetCalmLimitsFork -vv
contract SetCalmLimitsForkTest is SetCalmLimits, Test {
	uint256 internal constant FORK_BLOCK = 66_031_000; // 2026-12-04, every vault in the address book deployed
	address internal constant OWNER = 0xaE51f2EfE70e57b994BE8F7f97C4dC824c51802a;
	address internal constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	address internal constant WETH = 0x4200000000000000000000000000000000000006;
	address internal constant POOL = 0x4A7af46bC8aBc00048c6c7920a1488DAF568366c; // WETH/USDC, tick spacing 50
	FrostyClmVault internal constant VAULT = FrostyClmVault(0x7be92D15f7cC0E458fa06243072197440E47b234);
	FrostyClmStrategyV2 internal constant STRATEGY = FrostyClmStrategyV2(payable(0x1Bda2790A85164539521656d24dF36aA3BEdcd45));
	int24 internal constant MOVE = 15; // past the old 5-tick limit, inside the new one

	bool internal forked;
	address internal alice = makeAddr('alice');

	function setUp() public {
		string memory rpc = vm.envOr('BASE_MAINNET_RPC', string(''));
		if (bytes(rpc).length == 0) return;
		vm.createSelectFork(rpc, FORK_BLOCK);
		vm.setEvmVersion('cancun'); // Aero's pools use Cancun opcodes (as DeployClmV2Fork)
		forked = true;
	}

	function test_fork_everyStrategyTakesTheNewLimitAndAverage() public {
		vm.skip(!forked);
		FrostyClmStrategyV2[] memory list = strategies();
		assertGe(list.length, 29, 'every vault of 2026-12-04');
		assertEq(STRATEGY.maxTickDeviation(), 5, 'the old limit, before');

		vm.startPrank(OWNER);
		uint256 changed = _setAll();
		vm.stopPrank();

		assertEq(changed, list.length * 2, 'both settings on every strategy');
		for (uint256 i; i < list.length; ++i) {
			assertEq(list[i].maxTickDeviation(), LIMIT);
			assertEq(list[i].twapInterval(), AVERAGE);
		}
	}

	function test_fork_aSecondRunChangesNothing() public {
		vm.skip(!forked);
		vm.startPrank(OWNER);
		_setAll();
		assertEq(_setAll(), 0);
		vm.stopPrank();
	}

	function test_fork_onlyTheOwnerCanSetThem() public {
		vm.skip(!forked);
		vm.prank(alice);
		vm.expectRevert('Ownable: caller is not the owner');
		STRATEGY.setDeviation(LIMIT);
	}

	function test_fork_aLiveVaultTakesADeposit_afterAMoveTheOldLimitRefused() public {
		vm.skip(!forked);
		deal(WETH, alice, 1 ether);
		deal(USDC, alice, 3_000e6);
		vm.startPrank(alice);
		IERC20(WETH).approve(address(VAULT), 1 ether);
		IERC20(USDC).approve(address(VAULT), 3_000e6);
		vm.stopPrank();
		skip(121); // no swaps: the average catches up with the price
		(, int24 tick,,,,) = ILimitPool(POOL).slot0();
		ILimitPool(POOL).swap(address(this), false, type(int128).max, TickMath.getSqrtRatioAtTick(tick + MOVE), '');

		vm.prank(alice);
		vm.expectRevert(FrostyClmStrategyV2.NotCalm.selector);
		VAULT.deposit(1 ether, 3_000e6, 0);

		vm.startPrank(OWNER);
		_setAll();
		vm.stopPrank();

		vm.prank(alice);
		VAULT.deposit(1 ether, 3_000e6, 0);
		assertGt(VAULT.balanceOf(alice), 0, 'the same deposit, taken');

		skip(61);
		vm.prank(alice);
		VAULT.withdrawAll(0, 0);
		assertEq(VAULT.balanceOf(alice), 0);
		assertGt(IERC20(WETH).balanceOf(alice) + IERC20(USDC).balanceOf(alice), 0, 'paid back');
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
