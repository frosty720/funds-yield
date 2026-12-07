// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

/// @notice The factory a Slipstream NFT position manager mints for: a strategy checks it is its pool's.
interface INftPositionManagerFactory {
    function factory() external view returns (address);
}
