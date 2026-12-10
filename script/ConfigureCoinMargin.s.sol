// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {CoinMarginVault} from "../src/CoinMarginVault.sol";

interface ICoinMarginTarget {
    function owner() external view returns (address);
    function coinMarginVault() external view returns (CoinMarginVault);
}

/// @notice Register the configured crypto and tokenized-stock ERC20s on either Coin-M vault.
contract ConfigureCoinMargin is Script {
    struct Asset {
        address token;
        bytes32 pythFeed;
        bytes32 atlasFeed;
        bool enabled;
    }

    function run() external {
        uint256 key = vm.envUint("PRIVATE_KEY");
        bytes32 target = keccak256(bytes(vm.envOr("COIN_M_SEED_TARGET", string("both"))));
        bool perp = target == keccak256("both") || target == keccak256("perp");
        bool atlas = target == keccak256("both") || target == keccak256("atlas");
        require(perp || atlas, "Select both, perp, or atlas");

        CoinMarginVault perpVault;
        CoinMarginVault atlasVault;
        if (perp) perpVault = _vault(vm.envAddress("PERPDEX_ADDRESS"), vm.addr(key));
        if (atlas) atlasVault = _vault(vm.envAddress("PERPDEX_ATLAS_ADDRESS"), vm.addr(key));
        require(!perp || !atlas || perpVault != atlasVault, "Targets must be different");

        string[5] memory symbols = [string("WBTC"), "WETH", "AAPLX", "NVDAX", "TSLAX"];
        Asset[5] memory assets;
        bool configured;
        for (uint256 i = 0; i < symbols.length; i++) {
            string memory prefix = string.concat("COIN_M_", symbols[i], "_");
            string memory tokenAddress = vm.envOr(string.concat(prefix, "TOKEN"), string(""));
            if (bytes(tokenAddress).length == 0) continue;
            address token = vm.parseAddress(tokenAddress);
            require(token.code.length > 0, "Collateral token has no code on this chain");
            for (uint256 j = 0; j < i; j++) {
                require(token != assets[j].token, "Duplicate collateral token");
            }
            assets[i].token = token;
            assets[i].enabled = vm.envOr(string.concat(prefix, "ENABLED"), true);
            if (perp) {
                assets[i].pythFeed = vm.envBytes32(string.concat(prefix, "PYTH_FEED_ID"));
                require(assets[i].pythFeed != bytes32(0), "Empty Pyth feed");
            }
            if (atlas) {
                bytes memory feed = vm.envBytes(string.concat(prefix, "ATLAS_FEED_ID"));
                require(feed.length == 4 && bytes4(feed) != bytes4(0), "Invalid Atlas feed");
                assets[i].atlasFeed = bytes32(bytes4(feed));
            }
            configured = true;
        }
        require(configured, "Set at least one COIN_M token address");

        vm.startBroadcast(key);
        for (uint256 i = 0; i < assets.length; i++) {
            Asset memory asset = assets[i];
            if (asset.token == address(0)) continue;
            if (perp) _configure(perpVault, asset.token, asset.pythFeed, asset.enabled);
            if (atlas) _configure(atlasVault, asset.token, asset.atlasFeed, asset.enabled);
        }
        vm.stopBroadcast();
    }

    function _vault(address target, address signer) private view returns (CoinMarginVault vault) {
        require(target.code.length > 0, "PerpDex target has no code");
        ICoinMarginTarget dex = ICoinMarginTarget(target);
        require(dex.owner() == signer, "Signer is not PerpDex owner");
        vault = dex.coinMarginVault();
        require(address(vault).code.length > 0 && address(vault.dex()) == target, "Invalid Coin-M vault");
    }

    function _configure(CoinMarginVault vault, address token, bytes32 feed, bool enabled) private {
        (bytes32 currentFeed,,) = vault.collateral(token);
        if (currentFeed == bytes32(0)) vault.configureCollateral(token, feed, enabled);
        else require(currentFeed == feed, "Collateral already registered with a different feed");
    }
}
