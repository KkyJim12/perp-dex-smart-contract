// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {MockPyth} from "lib/pyth-sdk-solidity/MockPyth.sol";
import {DeployPyth} from "../script/DeployPyth.s.sol";
import {ppUSDC} from "../src/ppUSDC.sol";
import {opUSDC} from "../src/opUSDC.sol";

contract PythDeploymentFixture is DeployPyth {
    Config private fixture;

    constructor(Config memory config) {
        fixture = config;
    }

    function _deploymentConfig() internal view override returns (Config memory) {
        return fixture;
    }
}

contract DeployPythTest is Test {
    DeployPyth.Config private config;

    function setUp() public {
        config = DeployPyth.Config(1, address(new MockPyth(60, 1)), makeAddr("backend"), 125);
    }

    function _script() private returns (DeployPyth) {
        return DeployPyth(deployCode("DeployPyth.t.sol:PythDeploymentFixture", abi.encode(config)));
    }

    function testFreshCollateralAndPredictionOperator() public {
        DeployPyth.Deployment memory d = _script().run();
        address owner = vm.addr(config.key);
        assertEq(d.usdc.owner(), owner);
        assertEq(d.usdc.decimals(), 6);
        assertEq(d.usdc.totalSupply(), 100_000_000e6);
        assertEq(d.usdc.balanceOf(config.backend), d.usdc.totalSupply());
        assertEq(d.usdc.balanceOf(owner), 0);
        assertEq(d.perp.owner(), owner);
        assertEq(d.prediction.owner(), owner);
        assertEq(d.option.owner(), owner);
        assertEq(d.tradingAccount.IMPLEMENTATION(), address(d.tradingAccount));
        assertEq(d.tradingKey.IMPLEMENTATION(), address(d.tradingKey));
        assertEq(d.perp.tradingSessionDelegate(), address(d.tradingKey));
        assertEq(d.prediction.tradingSessionDelegate(), address(d.tradingKey));
        assertEq(owner.code.length, 0);
        assertTrue(d.prediction.authorizedBackends(config.backend));
        assertFalse(d.option.authorizedBackends(config.backend));
        assertEq(d.prediction.feeBps(), config.predictionFeeBps);
    }

    function testPythVaultsAndShareTokens() public {
        DeployPyth.Deployment memory d = _script().run();
        assertEq(address(d.perp.usdc()), address(d.usdc));
        assertEq(address(d.prediction.usdc()), address(d.usdc));
        assertEq(address(d.option.usdc()), address(d.usdc));
        assertEq(address(d.perp.pyth()), config.pyth);
        assertEq(address(d.prediction.pyth()), config.pyth);
        assertEq(address(d.option.pyth()), config.pyth);
        assertTrue(ppUSDC(address(d.perp.ppUSDC())).authorizedMinters(address(d.perp)));
        assertEq(address(d.perp.coinMarginVault().dex()), address(d.perp));
        assertEq(d.prediction.shareToken().vault(), address(d.prediction));
        assertEq(opUSDC(address(d.option.opUSDC())).optionAMM(), address(d.option));
    }

    function testPairOrderAndMatchingFeeds() public {
        DeployPyth.Deployment memory d = _script().run();
        assertEq(d.perp.allPairs(11).name, "QQQ_USD");
        vm.expectRevert();
        d.perp.allPairs(12);
        assertEq(d.prediction.pairCount(), 3);
        assertEq(d.option.pairCount(), 2);
        string[3] memory symbols = ["BTC", "ETH", "SOL"];
        for (uint256 i; i < symbols.length; ++i) {
            (string memory name, bytes32 feed, bool active) = d.prediction.pairs(i);
            assertEq(name, symbols[i]);
            assertTrue(active);
            assertEq(feed, d.perp.pairInfo(string.concat(name, "_USD")).pythTokenId);
            if (i < 2) {
                (string memory optionName, bytes32 optionFeed, bool optionActive) = d.option.pairs(i);
                assertEq(optionName, name);
                assertEq(optionFeed, feed);
                assertTrue(optionActive);
            }
        }
    }

    function testRejectMissingBackend() public {
        config.backend = address(0);
        DeployPyth deployment = _script();
        vm.expectRevert("Invalid backend address");
        deployment.run();
    }

    function testRejectMissingOracleCode() public {
        config.pyth = makeAddr("no-code");
        DeployPyth deployment = _script();
        vm.expectRevert("Missing Pyth contract");
        deployment.run();
    }

    function testRejectInvalidFee() public {
        config.predictionFeeBps = 501;
        DeployPyth deployment = _script();
        vm.expectRevert("Prediction fee exceeds 5%");
        deployment.run();
    }
}
