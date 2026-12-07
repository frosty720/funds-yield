// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Script, console2} from 'forge-std/Script.sol';
import {TypeCasts} from '@hyperlane-xyz/core/contracts/libs/TypeCasts.sol';
import {TransparentUpgradeableProxy} from '@openzeppelin-4/contracts/proxy/transparent/TransparentUpgradeableProxy.sol';
import {KalyYieldGateway} from '../contracts/partner/KalyYieldGateway.sol';
import {KalyFundAgent} from '../contracts/partner/KalyFundAgent.sol';

/// @notice Deploys Kaly yield's two contracts, each behind a TransparentUpgradeableProxy (OZ 5.0.2: the proxy creates its
///         own ProxyAdmin) whose ProxyAdmin, and the contract itself, the signer owns: the founder, until ownership moves
///         to the multisig. Each proxy is created and initialized in one transaction.
///         1. KalyChain: `forge script script/DeployKalyYield.s.sol --sig 'gateway()' --rpc-url <3890> --account frosty-main --broadcast`
///         2. Base:      forge script ... --sig 'agent()' --rpc-url <base> ...
///         3. KalyChain: GATEWAY=.. AGENT=.. forge script ... --sig 'enrollOnKaly()' ...
///         4. Base:      GATEWAY=.. AGENT=.. forge script ... --sig 'enrollOnBase()' ...
///         5. Base, once the boss has created Kaly Fund: AGENT=.. FUND=<Kaly Fund comptroller> forge script ...
///            --sig 'setFund()' ... (once: it can't be changed)
///         Addresses read on-chain 2026-12-03 (the USDC routes' mailbox, hook and ISM).
contract DeployKalyYield is Script {
	using TypeCasts for address;

	uint32 internal constant KALY_DOMAIN = 3890;
	uint32 internal constant BASE_DOMAIN = 8453;

	address internal constant KALY_MAILBOX = 0x069255299Bb729399f3CECaBdc73d15d3D10a2A3;
	/// @dev Bridged USDC on KalyChain (HypERC20, enrolled with the Base route).
	address internal constant KALY_USDC = 0xf00A4b733093C21b0892eae0578F0a926f9370b3;
	address internal constant VAULT_NFT = 0xDA2A7a2D504949896e709F546B6Bc06C2E7c5982;
	/// @dev $100 (founder 2026-11-30).
	uint256 internal constant MIN_NFT_USD = 100;

	address internal constant BASE_MAILBOX = 0xeA87ae93Fa0019a82A727bfd3eBd1cFCa8f64f1D;
	/// @dev The Base USDC route (HypERC20Collateral) and its hook and ISM.
	address internal constant BASE_USDC_ROUTE = 0x2fa07E078d82322D3488e1b705A0aA42a9E90fEB;
	address internal constant BASE_HOOK = 0x19dc38aeae620380430C200a6E990D5Af5480117;
	address internal constant BASE_ISM = 0xCe28bE52248F5250A45461d97bC846dEcCc8BE3C;

	/// @dev ERC-1967's admin slot: where the proxy keeps the address of its ProxyAdmin.
	bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

	function gateway() external returns (KalyYieldGateway proxy) {
		vm.startBroadcast();
		proxy = deployGateway(msg.sender);
		vm.stopBroadcast();
		console2.log('KalyYieldGateway proxy', address(proxy));
		console2.log('ProxyAdmin (KalyChain)', proxyAdmin(address(proxy)));
	}

	function agent() external returns (KalyFundAgent proxy) {
		vm.startBroadcast();
		proxy = deployAgent(msg.sender);
		vm.stopBroadcast();
		console2.log('KalyFundAgent proxy', address(proxy));
		console2.log('ProxyAdmin (Base)', proxyAdmin(address(proxy)));
	}

	function setFund() external {
		KalyFundAgent ag = KalyFundAgent(payable(vm.envAddress('AGENT')));
		vm.startBroadcast();
		ag.setFund(vm.envAddress('FUND'));
		vm.stopBroadcast();
		console2.log('KalyFundRedeemer', address(ag.redeemer()));
	}

	function enrollOnKaly() external {
		vm.startBroadcast();
		KalyYieldGateway(payable(vm.envAddress('GATEWAY'))).enrollRemoteRouter(BASE_DOMAIN, vm.envAddress('AGENT').addressToBytes32());
		vm.stopBroadcast();
	}

	function enrollOnBase() external {
		vm.startBroadcast();
		KalyFundAgent(payable(vm.envAddress('AGENT'))).enrollRemoteRouter(KALY_DOMAIN, vm.envAddress('GATEWAY').addressToBytes32());
		vm.stopBroadcast();
	}

	/// @dev Hook and ISM 0: the Mailbox defaults, as KalyChain's USDC route.
	function deployGateway(address owner) public returns (KalyYieldGateway proxy) {
		KalyYieldGateway implementation = new KalyYieldGateway(KALY_MAILBOX, BASE_DOMAIN);
		bytes memory init =
			abi.encodeCall(KalyYieldGateway.initialize, (KALY_USDC, VAULT_NFT, MIN_NFT_USD, address(0), address(0), owner));
		proxy = KalyYieldGateway(payable(address(new TransparentUpgradeableProxy(address(implementation), owner, init))));
	}

	function deployAgent(address owner) public returns (KalyFundAgent proxy) {
		KalyFundAgent implementation = new KalyFundAgent(BASE_MAILBOX, KALY_DOMAIN);
		bytes memory init = abi.encodeCall(KalyFundAgent.initialize, (BASE_USDC_ROUTE, BASE_HOOK, BASE_ISM, owner));
		proxy = KalyFundAgent(payable(address(new TransparentUpgradeableProxy(address(implementation), owner, init))));
	}

	function proxyAdmin(address proxy) public view returns (address) {
		return address(uint160(uint256(vm.load(proxy, ADMIN_SLOT))));
	}
}
