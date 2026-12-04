// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Script, console} from 'forge-std/Script.sol';
import {KalyYieldPayout} from '../contracts/partner/KalyYieldPayout.sol';

/// @notice KalyYieldPayout (FrostyFi 2026-12-03, Kaly yield), owned by the deployer until it moves to the founder's
///         multisig. Every address here can be changed later by the owner. Then, once per token Kaly's vaults pay in:
///           cast send <KalyYieldPayout> 'setSellRoute(address,int24)' <token> <its Aero USDC pool's tick spacing>
///         (cast, not forge: stock tokens are B20). Kaly's vaults are deployed with this contract as partnerRecipient.
///         forge script script/DeployKalyYieldPayout.s.sol --rpc-url base --account frosty-main --sender <deployer>
///           --broadcast --slow --verify
contract DeployKalyYieldPayout is Script {
	address public constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
	/// @notice KalyChain mainnet's Hyperlane domain.
	uint32 public constant KALY_DOMAIN = 3890;
	/// @notice KalyChain's bridge: the Base USDC router (kalychain-ops addresses.json baseUsdcRouter, live 2026-12-01).
	address public constant BRIDGE = 0x2fa07E078d82322D3488e1b705A0aA42a9E90fEB;
	/// @notice Aero's Slipstream SwapRouter (funds-core release aeroAdapter.router(); its factory is Aero's CL factory).
	address public constant SWAP_ROUTER = 0x9Ee35Bf1bd69a03c6F0393582030fCe8Bb93D418;
	/// @notice funds-core's live ValueInterpreter (deployments/base-mainnet-release.json).
	address public constant VALUE_INTERPRETER = 0xDD3462fCCEd430050D2151aad077CA7a7722E922;
	/// @notice Founder 2026-12-03: Kaly's share to this address on KalyChain, FrostyFi's to the founder's Safe on Base.
	address public constant KALY_RECIPIENT = 0x12BA3F424d630A583BdBCa56b0c1A0a7C1d7D66e;
	address public constant FROSTY_RECIPIENT = 0x47b7702a4789912d0dfFDadC07c50395c293fF0A;
	uint256 public constant KALY_SHARE_BPS = 5000; // 50/50 (founder 2026-12-03)
	uint256 public constant MAX_SLIPPAGE_BPS = 300; // FrostyFi's liquidation cap
	/// @notice The strategy factory's keeper (funds-keeper).
	address public constant KEEPER = 0x659fb4AD2e3BD86Df7e9B364a8a5aEb281A96C1c;

	function run() external {
		vm.startBroadcast();
		KalyYieldPayout payout = deploy(msg.sender);
		vm.stopBroadcast();
		console.log('KalyYieldPayout', address(payout));
	}

	function deploy(address owner) public returns (KalyYieldPayout) {
		return new KalyYieldPayout(
			KalyYieldPayout.Config({
				usdc: USDC,
				kalyDomain: KALY_DOMAIN,
				bridge: BRIDGE,
				swapRouter: SWAP_ROUTER,
				valueInterpreter: VALUE_INTERPRETER,
				kalyRecipient: KALY_RECIPIENT,
				frostyRecipient: FROSTY_RECIPIENT,
				kalyShareBps: KALY_SHARE_BPS,
				maxSlippageBps: MAX_SLIPPAGE_BPS,
				keeper: KEEPER,
				owner: owner
			})
		);
	}
}
