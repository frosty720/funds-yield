// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Script, console} from 'forge-std/Script.sol';
import {ClmPoolDeployerPartner} from '../contracts/deploy/ClmPoolDeployerPartner.sol';
import {FrostyClmStrategyPartner} from '../contracts/strategies/aero/FrostyClmStrategyPartner.sol';
import {FrostyClmStrategyFactory} from '../contracts/strategies/FrostyClmStrategyFactory.sol';
import {FrostyClmVaultFactory} from '../contracts/vault/FrostyClmVaultFactory.sol';

/// @notice FrostyClmStrategyPartner (FrostyFi 2026-12-03, Kaly yield 80/20), added to v1's strategy factory and vault
///         factory as DeployClmV2 added v2: the same treasury, 9.5% fee, keeper and rebalancers, and ClmVaultPriceFeed
///         prices its vaults (it checks the strategy's factory). No pools are chosen yet: Kaly's vaults are deployed when
///         the fund needs them.
///         1. forge, by the strategy factory's owner (addStrategy is owner or keeper only):
///            forge script script/DeployClmPartner.s.sol --rpc-url base --account frosty-main --sender <deployer> --broadcast
///              --slow --verify
///         2. cast, per pool (stock tokens are B20: only Base's own node runs them), by the deployer's owner:
///            cast send <ClmPoolDeployerPartner> 'deployPool((address,int56,address,int24,string,uint32),address)'
///              '(<compoundToken>,<maxTickDeviation>,<pool>,<positionWidth>,<symbol>,<twapInterval>)' <partnerRecipient>
///         3. forge, read-only: writes deployments/base-mainnet-clm-partner.json from the chain.
///            forge script script/DeployClmPartner.s.sol --sig 'writeDeployments(address)' <ClmPoolDeployerPartner>
///              --rpc-url base
contract DeployClmPartner is Script {
	string public constant V1_PATH = 'deployments/base-mainnet-clm.json';
	string public constant OUTPUT_PATH = 'deployments/base-mainnet-clm-partner.json';

	function run() external {
		(FrostyClmStrategyFactory strategyFactory,) = v1Factories();
		vm.startBroadcast();
		(address implementation, ClmPoolDeployerPartner deployer) = deployCore(msg.sender);
		strategyFactory.addStrategy(deployer.STRATEGY_NAME(), implementation);
		vm.stopBroadcast();
		console.log('FrostyClmStrategyPartner', implementation);
		console.log('ClmPoolDeployerPartner', address(deployer));
	}

	/// @notice v1's strategy factory and vault factory.
	function v1Factories() public view returns (FrostyClmStrategyFactory strategyFactory, FrostyClmVaultFactory vaultFactory) {
		string memory json = vm.readFile(V1_PATH);
		strategyFactory = FrostyClmStrategyFactory(vm.parseJsonAddress(json, '.strategyFactory'));
		vaultFactory = FrostyClmVaultFactory(vm.parseJsonAddress(json, '.vaultFactory'));
	}

	/// @notice The partner implementation and a pool deployer owned by `owner`; the factory's owner then adds the
	///         implementation under the deployer's STRATEGY_NAME (run does, in the same broadcast).
	function deployCore(address owner) public returns (address implementation, ClmPoolDeployerPartner deployer) {
		(FrostyClmStrategyFactory strategyFactory, FrostyClmVaultFactory vaultFactory) = v1Factories();
		implementation = address(new FrostyClmStrategyPartner());
		deployer = new ClmPoolDeployerPartner(strategyFactory, vaultFactory, owner);
	}

	/// @notice Writes deployments/base-mainnet-clm-partner.json from what `deployer` recorded on chain.
	function writeDeployments(ClmPoolDeployerPartner deployer) external {
		FrostyClmStrategyFactory strategyFactory = deployer.strategyFactory();
		string memory vaultsJson = '{}';
		for (uint256 i; i < deployer.deploymentCount(); ++i) {
			vaultsJson = _vaultJson(deployer, i);
		}
		vm.serializeAddress('clm', 'strategyFactory', address(strategyFactory));
		vm.serializeAddress('clm', 'vaultFactory', address(deployer.vaultFactory()));
		vm.serializeAddress('clm', 'poolDeployer', address(deployer));
		vm.serializeAddress('clm', 'strategyImplementation', strategyFactory.getImplementation(deployer.STRATEGY_NAME()));
		vm.serializeUint('clm', 'partnerFeeBps', deployer.PARTNER_FEE_BPS());
		vm.serializeString('clm', 'strategyName', deployer.STRATEGY_NAME());
		vm.writeJson(vm.serializeString('clm', 'vaults', vaultsJson), OUTPUT_PATH);
		console.log('wrote', OUTPUT_PATH);
	}

	/// @dev Adds deployment `i` to the 'vaults' object and returns that object so far.
	function _vaultJson(ClmPoolDeployerPartner deployer, uint256 i) private returns (string memory) {
		(string memory symbol, address pool,, address strategy, address vault) = deployer.deployments(i);
		vm.serializeAddress(symbol, 'vault', vault);
		vm.serializeAddress(symbol, 'strategy', strategy);
		vm.serializeAddress(symbol, 'partnerRecipient', FrostyClmStrategyPartner(payable(strategy)).partnerRecipient());
		return vm.serializeString('vaults', symbol, vm.serializeAddress(symbol, 'pool', pool));
	}
}
