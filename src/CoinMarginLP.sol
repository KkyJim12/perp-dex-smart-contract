// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

/// @notice Transferable shares of one collateral pool on one CoinMarginVault.
contract CoinMarginLP is ERC20 {
    address public immutable vault;
    address public immutable asset;
    uint8 private immutable shareDecimals;
    mapping(address => uint256) private lastMintBlock;

    error OnlyVault();
    error MintBlockLocked();

    constructor(address token, string memory ticker, uint8 decimals_)
        ERC20(string.concat("PerpDex Pool ", ticker), string.concat("pp", ticker))
    {
        vault = msg.sender;
        asset = token;
        shareDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return shareDecimals;
    }

    function mint(address to, uint256 shares) external {
        if (msg.sender != vault) revert OnlyVault();
        lastMintBlock[to] = block.number;
        _mint(to, shares);
    }

    function burn(address from, uint256 shares) external {
        if (msg.sender != vault) revert OnlyVault();
        _burn(from, shares);
    }

    // Prevent flash-funded deposits around a settlement, including via a second wallet.
    function _update(address from, address to, uint256 amount) internal override {
        if (from != address(0) && lastMintBlock[from] == block.number) revert MintBlockLocked();
        super._update(from, to, amount);
    }
}
