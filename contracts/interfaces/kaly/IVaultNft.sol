// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice The Kaly Vault NFT (vaults-core VaultManager on KalyChain, 0xDA2A…5982): not enumerable, so a depositor
///         names the NFT they hold.
interface IVaultNft {
	function ownerOf(uint256 tokenId) external view returns (address);
	function tierOf(uint256 tokenId) external view returns (uint8);
	function tiers(uint256 index)
		external
		view
		returns (uint256 priceUSD, uint16 aprBps, uint256 weight, string memory metadataURI, bool active);
}
