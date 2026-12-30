// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {DeployAtlas} from "../script/DeployAtlas.s.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";
import {OptionAMMAtlas} from "../src/OptionAMMAtlas.sol";
import {PredictionMarketAMMAtlas} from "../src/PredictionMarketAMMAtlas.sol";
import {ppUSDC} from "../src/ppUSDC.sol";
import {opUSDC} from "../src/opUSDC.sol";
import {pmUSDC} from "../src/pmUSDC.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {MockWBNB} from "../src/MockWBNB.sol";

contract AtlasDeploymentFixture is DeployAtlas {
    Config private fixtureConfig;

    constructor(Config memory config) {
        fixtureConfig = config;
    }

    function _deploymentConfig() internal view override returns (Config memory) {
        return fixtureConfig;
    }
}

contract DeployAtlasTest is Test {
    DeployAtlas.Config private config;

    function setUp() public {
        config = DeployAtlas.Config({
            key: 1, signer: makeAddr("atlas-signer"), maxPriceAge: 5, predictionFeeBps: 125, useMockWbnb: false
        });
    }

    function _script() private returns (DeployAtlas) {
        return DeployAtlas(deployCode("DeployAtlas.t.sol:AtlasDeploymentFixture", abi.encode(config)));
    }

    function testDeployAllAtlasVaultsWithSeparateWiredLpTokens() public {
        address owner = vm.addr(config.key);
        address firstCreation = vm.computeCreateAddress(owner, vm.getNonce(owner));
        DeployAtlas.Deployment memory deployed = _script().run();
        assertEq(deployed.usdc, firstCreation);
        assertEq(deployed.mockWbnb, address(0));
        assertEq(MockUSDC(deployed.usdc).owner(), owner);
        assertEq(MockUSDC(deployed.usdc).decimals(), 6);

        PerpDexAtlas perp = PerpDexAtlas(deployed.perp);
        assertEq(perp.owner(), owner);
        assertEq(address(perp.usdc()), deployed.usdc);
        assertEq(perp.atlasSigner(), config.signer);
        assertEq(perp.maxPriceAge(), config.maxPriceAge);
        assertEq(address(perp.ppUSDC()), deployed.perpShares);
        assertEq(ppUSDC(deployed.perpShares).owner(), owner);
        assertTrue(ppUSDC(deployed.perpShares).authorizedMinters(deployed.perp));

        OptionAMMAtlas option = OptionAMMAtlas(deployed.option);
        assertEq(option.owner(), owner);
        assertEq(address(option.usdc()), deployed.usdc);
        assertEq(option.atlasSigner(), config.signer);
        assertEq(address(option.opUSDC()), deployed.optionShares);
        assertEq(opUSDC(deployed.optionShares).optionAMM(), deployed.option);
        assertEq(opUSDC(deployed.optionShares).owner(), owner);
        assertEq(option.pairCount(), 0);

        PredictionMarketAMMAtlas prediction = PredictionMarketAMMAtlas(deployed.prediction);
        assertEq(prediction.owner(), owner);
        assertEq(address(prediction.usdc()), deployed.usdc);
        assertEq(prediction.atlasSigner(), config.signer);
        assertEq(prediction.feeBps(), config.predictionFeeBps);
        assertEq(address(prediction.shareToken()), deployed.predictionShares);
        assertEq(pmUSDC(deployed.predictionShares).vault(), deployed.prediction);
        assertEq(prediction.pairCount(), 0);
        assertEq(prediction.marketCount(), 0);

        assertTrue(deployed.perpShares != deployed.optionShares);
        assertTrue(deployed.perpShares != deployed.predictionShares);
        assertTrue(deployed.optionShares != deployed.predictionShares);
        assertEq(ppUSDC(deployed.perpShares).totalSupply(), 0);
        assertEq(opUSDC(deployed.optionShares).totalSupply(), 0);
        assertEq(pmUSDC(deployed.predictionShares).totalSupply(), 0);
    }

    function testDeployMockWbnbForCoinMargin() public {
        vm.chainId(56);
        config.useMockWbnb = true;
        DeployAtlas.Deployment memory deployed = _script().run();
        MockWBNB token = MockWBNB(deployed.mockWbnb);
        assertEq(token.owner(), vm.addr(config.key));
        assertEq(token.symbol(), "mWBNB");
        assertEq(token.decimals(), 18);
        assertEq(token.totalSupply(), 0);
        assertEq(address(PerpDexAtlas(deployed.perp).usdc()), deployed.usdc);
        assertNotEq(deployed.mockWbnb, deployed.usdc);
    }

    function testEachRunCreatesFreshMockUsdc() public {
        DeployAtlas deployment = _script();
        DeployAtlas.Deployment memory first = deployment.run();
        DeployAtlas.Deployment memory second = deployment.run();
        assertNotEq(second.usdc, first.usdc);
        assertEq(address(PerpDexAtlas(second.perp).usdc()), second.usdc);
        assertEq(address(OptionAMMAtlas(second.option).usdc()), second.usdc);
        assertEq(address(PredictionMarketAMMAtlas(second.prediction).usdc()), second.usdc);
    }

    function testRejectInvalidSignerBeforeBroadcast() public {
        config.signer = address(0);
        DeployAtlas deployment = _script();
        vm.expectRevert("Invalid Atlas signer");
        deployment.run();
    }

    function testRejectInvalidPriceAgeBeforeBroadcast() public {
        config.maxPriceAge = 0;
        DeployAtlas deployment = _script();
        vm.expectRevert("Invalid max price age");
        deployment.run();
    }

    function testRejectInvalidFeeBeforeBroadcast() public {
        config.predictionFeeBps = 501;
        DeployAtlas deployment = _script();
        vm.expectRevert("Prediction fee exceeds 5%");
        deployment.run();
    }

    function testRejectPriceAgeAboveFiveSecondsBeforeBroadcast() public {
        config.maxPriceAge = 6;
        DeployAtlas deployment = _script();
        vm.expectRevert("Invalid max price age");
        deployment.run();
    }
}
