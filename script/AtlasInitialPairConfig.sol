// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {AtlasSeedConfig} from "./AtlasSeedConfig.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";
import {OptionAMMAtlas} from "../src/OptionAMMAtlas.sol";
import {PredictionMarketAMMAtlas} from "../src/PredictionMarketAMMAtlas.sol";

/// @dev Initial Atlas markets using Atlas-assigned bytes4 feeds.
abstract contract AtlasInitialPairConfig is AtlasSeedConfig {
    uint256 internal constant INITIAL_ATLAS_MAX_TP = 5e18;

    struct AtlasPair {
        string name;
        bytes4 feedId;
        uint256 weight;
        uint256 maxPositionSize;
        uint256 maxLeverage;
    }

    function _initialAtlasPairs(bool includeAllMarkets) internal view returns (AtlasPair[] memory pairs) {
        pairs = new AtlasPair[](includeAllMarkets ? 15 : 3);
        // Public USD feeds from https://atlasoracle.io/feeds. Stock tickers use BNB Chain tokens.
        pairs[0] = _pair("BTC_USD", "ATLAS_BTC_FEED_ID", 0x00000272, 20, 500_000e6, 500); // 626 BTC/USD
        pairs[1] = _pair("ETH_USD", "ATLAS_ETH_FEED_ID", 0x00000278, 10, 500_000e6, 500); // 632 ETH/USD
        pairs[2] = _pair("SOL_USD", "ATLAS_SOL_FEED_ID", 0x0000027b, 10, 500_000e6, 500); // 635 SOL/USD
        if (includeAllMarkets) {
            pairs[3] = _pair("BNB_USD", "ATLAS_BNB_FEED_ID", 0x00000279, 10, 500_000e6, 250); // 633 BNB/USD
            pairs[4] = _pair("HYPE_USD", "ATLAS_HYPE_FEED_ID", 0x00000275, 2, 500_000e6, 250); // 629 HYPE/USD
            pairs[5] = _pair("DOGE_USD", "ATLAS_DOGE_FEED_ID", 0x00000274, 5, 500_000e6, 250); // 628 DOGE/USD
            pairs[6] = _pair("XRP_USD", "ATLAS_XRP_FEED_ID", 0x0000027a, 5, 500_000e6, 250); // 634 XRP/USD
            pairs[7] = _pair("ZEC_USD", "ATLAS_ZEC_FEED_ID", 0x00000282, 5, 500_000e6, 250); // 642 ZEC/USD
            pairs[8] = _pair("AAPL_USD", "ATLAS_AAPL_FEED_ID", 0x000003d3, 5, 50_000e6, 100); // 979 AAPLB/USD
            pairs[9] = _pair("MSFT_USD", "ATLAS_MSFT_FEED_ID", 0x000003af, 5, 50_000e6, 100); // 943 MSFTB/USD
            pairs[10] = _pair("AMZN_USD", "ATLAS_AMZN_FEED_ID", 0x000003d5, 5, 50_000e6, 100); // 981 AMZNB/USD
            pairs[11] = _pair("GOOGL_USD", "ATLAS_GOOGL_FEED_ID", 0x000003b8, 5, 50_000e6, 100); // 952 GOOGLB/USD
            pairs[12] = _pair("META_USD", "ATLAS_META_FEED_ID", 0x000003b0, 5, 50_000e6, 100); // 944 METAB/USD
            pairs[13] = _pair("NVDA_USD", "ATLAS_NVDA_FEED_ID", 0x000003a6, 5, 50_000e6, 100); // 934 NVDAB/USD
            pairs[14] = _pair("TSLA_USD", "ATLAS_TSLA_FEED_ID", 0x000003a5, 5, 50_000e6, 100); // 933 TSLAB/USD
        }
        for (uint256 i; i < pairs.length; ++i) {
            // BNB testnet uses raw backend maxOIPercentage values as relative LP weights.
            // Crypto values are 100 times the legacy weights. Each stock has weight 1,500.
            if (block.chainid == BNB_TESTNET) pairs[i].weight = i < 8 ? pairs[i].weight * 100 : 1_500;
            for (uint256 j; j < i; ++j) {
                require(pairs[i].feedId != pairs[j].feedId, "Duplicate Atlas feed ID");
            }
        }
    }

    function _pair(
        string memory name,
        string memory feedVariable,
        bytes4 defaultFeed,
        uint256 weight,
        uint256 size,
        uint256 leverage
    ) private view returns (AtlasPair memory) {
        bytes memory raw = _atlasFeedBytes(feedVariable);
        // Missing or blank overrides use the public feed defaults.
        if (raw.length == 0) {
            require(defaultFeed != bytes4(0), string.concat(feedVariable, " is required"));
            return AtlasPair(name, defaultFeed, weight, size, leverage);
        }
        require(raw.length == 4, string.concat(feedVariable, " must be exactly 4 bytes"));
        bytes4 feed = bytes4(raw);
        require(feed != bytes4(0), string.concat(feedVariable, " must be nonzero"));
        return AtlasPair(name, feed, weight, size, leverage);
    }

    function _atlasFeedBytes(string memory variable) internal view virtual returns (bytes memory) {
        return vm.envOr(variable, bytes(""));
    }

    function _seedAtlasPerp(PerpDexAtlas dex, AtlasPair[] memory pairs) internal {
        for (uint256 i; i < pairs.length; ++i) {
            AtlasPair memory pair = pairs[i];
            dex.addPair(
                pair.name, pair.feedId, pair.weight, pair.maxPositionSize, 2, pair.maxLeverage, INITIAL_ATLAS_MAX_TP
            );
        }
    }

    function _seedAtlasOption(OptionAMMAtlas amm, AtlasPair[] memory pairs) internal {
        amm.addPair("BTC", pairs[0].feedId);
        amm.addPair("ETH", pairs[1].feedId);
        amm.addPair("SOL", pairs[2].feedId);
    }

    function _seedAtlasPrediction(PredictionMarketAMMAtlas amm, AtlasPair[] memory pairs) internal {
        for (uint256 i; i < pairs.length; ++i) {
            // AMMs use the ticker; perpetuals use TICKER_USD.
            bytes memory name = bytes(pairs[i].name);
            bytes memory ticker = new bytes(name.length - 4);
            for (uint256 j; j < ticker.length; ++j) ticker[j] = name[j];
            amm.addPair(string(ticker), pairs[i].feedId);
        }
    }
}
