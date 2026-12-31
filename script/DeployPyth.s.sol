// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {InitialPairConfig} from "./InitialPairConfig.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {PerpDex} from "../src/PerpDex.sol";
import {PredictionMarketAMM} from "../src/PredictionMarketAMM.sol";
import {OptionAMM} from "../src/OptionAMM.sol";
import {ppUSDC} from "../src/ppUSDC.sol";
import {opUSDC} from "../src/opUSDC.sol";
import {TradingKeySession7702} from "../src/TradingKeySession7702.sol";
import {TradingAccount7702} from "../src/TradingAccount7702.sol";

/// @notice Deploy and initialize the three Pyth markets with fresh six-decimal collateral.
contract DeployPyth is Script, InitialPairConfig {
    struct Config {
        uint256 key;
        address pyth;
        address backend;
        uint256 predictionFeeBps;
    }

    struct Deployment {
        MockUSDC usdc;
        PerpDex perp;
        PredictionMarketAMM prediction;
        OptionAMM option;
        TradingAccount7702 tradingAccount;
        TradingKeySession7702 tradingKey;
    }

    function run() external returns (Deployment memory deployed) {
        Config memory config = _deploymentConfig();
        require(config.pyth.code.length > 0, "Missing Pyth contract");
        require(config.backend != address(0), "Invalid backend address");
        require(config.predictionFeeBps <= 500, "Prediction fee exceeds 5%");

        vm.startBroadcast(config.key);
        deployed.usdc = new MockUSDC();
        address collateral = address(deployed.usdc);

        ppUSDC perpShares = new ppUSDC();
        deployed.perp = new PerpDex(collateral, config.pyth, address(perpShares));
        perpShares.setMinter(address(deployed.perp), true);
        _configurePerpDex(deployed.perp);

        deployed.prediction = new PredictionMarketAMM(collateral, config.pyth, config.predictionFeeBps);
        _configurePredictionPairs(deployed.prediction);
        deployed.prediction.authorizeBackend(config.backend, true);

        opUSDC optionShares = new opUSDC();
        deployed.option = new OptionAMM(collateral, config.pyth, address(optionShares));
        optionShares.setOptionAMM(address(deployed.option));
        _configureBtcEthOptionPairs(deployed.option);

        // Deploying the implementation leaves delegation up to each wallet.
        deployed.tradingAccount = new TradingAccount7702();
        deployed.tradingKey = new TradingKeySession7702();
        deployed.perp.setTradingSessionDelegate(address(deployed.tradingKey));
        deployed.prediction.setTradingSessionDelegate(address(deployed.tradingKey));
        deployed.usdc.ownerMint(config.backend, 100_000_000e6);
        vm.stopBroadcast();
    }

    function _deploymentConfig() internal view virtual returns (Config memory config) {
        config.key = vm.envUint("PRIVATE_KEY");
        config.pyth = vm.envAddress("PYTH_ADDRESS");
        config.backend = vm.envAddress("BACKEND_ADDRESS");
        config.predictionFeeBps = vm.envOr("PREDICTION_FEE_BPS", uint256(300));
    }
}
