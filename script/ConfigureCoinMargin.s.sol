// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20Metadata} from "lib/openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {AtlasSeedConfig} from "./AtlasSeedConfig.sol";
import {CoinMarginVault} from "../src/CoinMarginVault.sol";
import {MockWBNB} from "../src/MockWBNB.sol";
import {PerpDex} from "../src/PerpDex.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";

interface ICoinMarginTarget {
    function owner() external view returns (address);
    function coinMarginVault() external view returns (CoinMarginVault);
}

/// @notice Register the configured crypto and tokenized-stock ERC20s on either Coin-M vault.
contract ConfigureCoinMargin is AtlasSeedConfig {
    struct Asset {
        address token;
        bytes32 pythFeed;
        bytes32 atlasFeed;
        bool enabled;
    }

    function _targets() internal view virtual returns (uint256 key, address perp, address atlas) {
        key = vm.envUint("PRIVATE_KEY");
        string memory defaultTarget = _isBnbChain() ? "atlas" : "both";
        bytes32 target = keccak256(bytes(vm.envOr("COIN_M_SEED_TARGET", defaultTarget)));
        if (target == keccak256("both") || target == keccak256("perp")) {
            perp = vm.envAddress("PERPDEX_ADDRESS");
            require(perp != address(0), "PERPDEX_ADDRESS is zero");
        }
        if (target == keccak256("both") || target == keccak256("atlas")) {
            atlas = vm.envAddress("PERPDEX_ATLAS_ADDRESS");
            require(atlas != address(0), "PERPDEX_ATLAS_ADDRESS is zero");
        }
        require(perp != address(0) || atlas != address(0), "Select both, perp, or atlas");
    }

    function _asset(string memory symbol, bool perp, bool atlas) internal view virtual returns (Asset memory asset) {
        string memory prefix = string.concat("COIN_M_", symbol, "_");
        string memory tokenAddress = vm.envOr(string.concat(prefix, "TOKEN"), string(""));
        bool mockWbnb = keccak256(bytes(symbol)) == keccak256("WBNB") && vm.envOr("USE_MOCK_WBNB", false);
        if (bytes(tokenAddress).length == 0) {
            require(!mockWbnb, "Set COIN_M_WBNB_TOKEN to deployed MockWBNB");
            return asset;
        }
        asset.token = vm.parseAddress(tokenAddress);
        require(asset.token != address(0), "Zero collateral token");
        if (mockWbnb) require(asset.token.codehash == keccak256(type(MockWBNB).runtimeCode), "Expected MockWBNB");
        asset.enabled = vm.envOr(string.concat(prefix, "ENABLED"), true);
        if (perp) {
            asset.pythFeed = vm.envBytes32(string.concat(prefix, "PYTH_FEED_ID"));
            require(asset.pythFeed != bytes32(0), "Empty Pyth feed");
        }
        if (atlas) {
            bytes memory feed = vm.envBytes(string.concat(prefix, "ATLAS_FEED_ID"));
            require(feed.length == 4 && bytes4(feed) != bytes4(0), "Invalid Atlas feed");
            asset.atlasFeed = bytes32(bytes4(feed));
        }
    }

    function run() external {
        (uint256 key, address perpTarget, address atlasTarget) = _targets();
        bool perp = perpTarget != address(0);
        bool atlas = atlasTarget != address(0);
        CoinMarginVault perpVault;
        CoinMarginVault atlasVault;
        if (perp) perpVault = _vault(perpTarget, vm.addr(key));
        if (atlas) atlasVault = _vault(atlasTarget, vm.addr(key));
        require(!perp || !atlas || perpVault != atlasVault, "Targets must be different");

        bool bnb = _isBnbChain();
        bool bnbAtlas = atlas && bnb;
        string[5] memory symbols = [string("WBTC"), "WETH", "AAPLX", "NVDAX", "TSLAX"];
        if (bnbAtlas) {
            symbols = [string("BTCB"), "WETH", "NVDAON", "AAPLON", "TSLAON"];
            _checkBnbPerp(PerpDexAtlas(address(atlasVault.dex())));
        }
        Asset[] memory assets = new Asset[](bnb ? 6 : 5);
        bool configured;
        for (uint256 i = 0; i < assets.length; i++) {
            string memory symbol = i < symbols.length ? symbols[i] : "WBNB";
            assets[i] = _asset(symbol, perp, atlas);
            address token = assets[i].token;
            if (token == address(0)) continue;
            require(token.code.length > 0, "Collateral token has no code on this chain");
            for (uint256 j = 0; j < i; j++) {
                require(token != assets[j].token, "Duplicate collateral token");
            }
            if (bnbAtlas) _checkBnbCollateral(atlasVault, assets[i], i);
            if (perp && i == symbols.length) {
                bytes32 bnbFeed = PerpDex(payable(perpTarget)).pairInfo("BNB_USD").pythTokenId;
                require(assets[i].pythFeed == bnbFeed, "Coin-M Pyth BNB feed mismatch");
                _checkBnbConfig(perpVault, assets[i], bnbFeed);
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

    function _checkBnbCollateral(CoinMarginVault vault, Asset memory asset, uint256 index) private view {
        string[6] memory markets = [string("BTC_USD"), "ETH_USD", "NVDA_USD", "AAPL_USD", "TSLA_USD", "BNB_USD"];
        PerpDexAtlas dex = PerpDexAtlas(address(vault.dex()));
        require(dex.pairInfo(markets[index]).atlasFeedId == bytes4(asset.atlasFeed), "Coin-M market feed mismatch");
        _checkBnbConfig(vault, asset, asset.atlasFeed);
    }

    function _checkBnbConfig(CoinMarginVault vault, Asset memory asset, bytes32 expectedFeed) private view {
        require(IERC20Metadata(asset.token).decimals() == 18, "Coin-M token must have 18 decimals");
        (bytes32 feed, uint8 decimals, bool enabled) = vault.collateral(asset.token);
        if (feed != bytes32(0)) {
            require(feed == expectedFeed && decimals == 18 && enabled == asset.enabled, "Coin-M config mismatch");
        }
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
