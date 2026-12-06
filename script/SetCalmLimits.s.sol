// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Script, console2} from 'forge-std/Script.sol';
import {FrostyClmStrategyV2} from '../contracts/strategies/aero/FrostyClmStrategyV2.sol';

/// @notice Widens every v2 vault's calm check (founder 2026-12-04): deposits, the keeper's re-range and the daily fee
///         collection all wait while the pool's price is further than `maxTickDeviation` from its `twapInterval` average.
///         At Beefy's own settings (9 ticks over 120 s; 5 on the crypto pools) the USDC-ANTc vault took deposits 46% of
///         the time mid-session on 2026-12-03 and 9% of the time around the US open on 2026-12-04. At 20 ticks over 60 s
///         the same readings give 90% and 38% (.ops-scratch/calm-check-2026-12-04/calm-grid.mts).
///         What it costs: someone who pushes the price to the limit and deposits into a wholly one-sided vault takes
///         about (limit / 2 − the pool's fee) of it from the holders: nothing at 9 ticks, 0.054% at 20 on a 0.04% pool
///         (test/fork/CalmLimitFork.t.sol). The push itself costs the pool's fee both ways, about $3 on the ANT pool.
///         Skips what is already set, so a run that stopped half way is safe to run again. Rehearsed in
///         test/fork/SetCalmLimitsFork.t.sol. Run by the strategies' owner:
///         forge script script/SetCalmLimits.s.sol --rpc-url base --account frosty-main --sender <deployer> --broadcast --slow
contract SetCalmLimits is Script {
	string internal constant BOOK = 'deployments/base-mainnet-clm-v2.json';
	int56 public constant LIMIT = 20;
	uint32 public constant AVERAGE = 60;

	function run() external {
		vm.startBroadcast();
		uint256 changed = _setAll();
		vm.stopBroadcast();
		console2.log('settings changed', changed);
	}

	/// @notice Every v2 strategy in the address book.
	function strategies() public view returns (FrostyClmStrategyV2[] memory list) {
		string memory book = vm.readFile(BOOK);
		string[] memory symbols = vm.parseJsonKeys(book, '.vaults');
		list = new FrostyClmStrategyV2[](symbols.length);
		for (uint256 i; i < symbols.length; ++i) {
			list[i] = FrostyClmStrategyV2(payable(vm.parseJsonAddress(book, string.concat('.vaults.', symbols[i], '.strategy'))));
		}
	}

	/// @dev One call per setting that differs. Returns how many it made.
	function _setAll() internal returns (uint256 changed) {
		FrostyClmStrategyV2[] memory list = strategies();
		for (uint256 i; i < list.length; ++i) {
			if (list[i].maxTickDeviation() != LIMIT) {
				list[i].setDeviation(LIMIT);
				++changed;
			}
			if (list[i].twapInterval() != AVERAGE) {
				list[i].setTwapInterval(AVERAGE);
				++changed;
			}
		}
	}
}
