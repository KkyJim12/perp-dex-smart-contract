// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ConfigureAtlasPairs} from "../script/ConfigureAtlasPairs.s.sol";
import {AtlasPairSeedFixture} from "./ConfigureAtlasPairs.t.sol";
import {ConfigureCoinMargin} from "../script/ConfigureCoinMargin.s.sol";
import {CoinMarginVault} from "../src/CoinMarginVault.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";

contract BnbCoinMarginFixture is ConfigureCoinMargin {
    address private immutable target;
    mapping(string => Asset) private assets;

    constructor(address dex) {
        target = dex;
    }

    function setToken(string calldata symbol, address token, bytes4 feed) external {
        assets[symbol] = Asset(token, bytes32(0), bytes32(feed), true);
    }

    function _targets() internal view override returns (uint256, address, address) {
        return (1, address(0), target);
    }

    function _asset(string memory symbol, bool, bool) internal view override returns (Asset memory) {
        return assets[symbol];
    }
}

contract BnbTestnetConfigTest is Test {
    PerpDexAtlas private dex;
    CoinMarginVault private vault;
    AtlasPairSeedFixture private pairs;
    BnbCoinMarginFixture private collateral;
    string[5] private symbols = ["BTCB", "WETH", "NVDAON", "AAPLON", "TSLAON"];
    bytes4[5] private feeds = [bytes4(0x00000272), 0x00000278, 0x000003a6, 0x000003d3, 0x000003a5];
    address[5] private tokens;

    function setUp() public {
        vm.chainId(97);
        address signer = makeAddr("atlas-signer");
        address usdc = deployCode("MockUSDC.sol:MockUSDC");
        address shares = deployCode("ppUSDC.sol:ppUSDC");
        vm.prank(vm.addr(1));
        dex = PerpDexAtlas(deployCode("PerpDexAtlas.sol:PerpDexAtlas", abi.encode(usdc, shares, signer, 5)));
        vault = dex.coinMarginVault();
        ConfigureAtlasPairs.SeedConfig memory config =
            ConfigureAtlasPairs.SeedConfig(1, address(dex), address(0), address(0));
        pairs = AtlasPairSeedFixture(deployCode("ConfigureAtlasPairs.t.sol:AtlasPairSeedFixture", abi.encode(config)));
        pairs.useDefaultFeeds();
        collateral = new BnbCoinMarginFixture(address(dex));

        vm.setEnv("ATLAS_SIGNER", vm.toString(signer));
        vm.setEnv("ATLAS_MAX_PRICE_AGE", "5");
        for (uint256 i; i < symbols.length; ++i) {
            tokens[i] = makeAddr(symbols[i]);
            vm.mockCall(tokens[i], abi.encodeWithSignature("decimals()"), abi.encode(uint8(18)));
            vm.mockCall(tokens[i], abi.encodeWithSignature("symbol()"), abi.encode(symbols[i]));
            collateral.setToken(symbols[i], tokens[i], feeds[i]);
        }
    }

    function testBnbMarketWeightsAndCollateral() public {
        pairs.run();
        uint256[8] memory crypto = [uint256(2000), 1000, 1000, 1000, 200, 500, 500, 500];
        assertEq(dex.totalLiquidityRatio(), 17_200);
        for (uint256 i; i < 15; ++i) {
            PerpDexAtlas.PairInfo memory pair = dex.allPairs(i);
            assertEq(pair.liquidityRatio, i < 8 ? crypto[i] : 1500);
            assertEq(pair.minLeverage, 2);
            assertEq(pair.maxLeverage, i < 3 ? 500 : (i < 8 ? 250 : 100));
            assertEq(pair.maxPositionSize, i < 8 ? 500_000e6 : 50_000e6);
        }
        MockUSDC(address(dex.usdc())).ownerMint(address(dex), 17_200e6);
        (uint256 allocated, uint256 perSide,,,,,,) = dex.getAvailableLiquidity("BTC_USD");
        assertEq(allocated, 2_000e6);
        assertEq(perSide, 200e6);
        collateral.run();
        collateral.run();
        for (uint256 i; i < tokens.length; ++i) {
            (bytes32 feed, uint8 decimals, bool enabled) = vault.collateral(tokens[i]);
            assertEq(feed, bytes32(feeds[i]));
            assertEq(decimals, 18);
            assertTrue(enabled);
        }
    }

    function testRejectsWrongSignerOrAgeBeforeSeedingPairs() public {
        vm.mockCall(address(dex), abi.encodeWithSignature("atlasSigner()"), abi.encode(address(1)));
        vm.expectRevert("Atlas signer mismatch");
        pairs.run();
        vm.clearMockedCalls();
        vm.mockCall(address(dex), abi.encodeWithSignature("maxPriceAge()"), abi.encode(uint256(4)));
        vm.expectRevert("Atlas price age mismatch");
        pairs.run();
        assertEq(dex.totalLiquidityRatio(), 0);
    }

    function testWbnbOnlyUsesBnbMarketAndCanBeRerun() public {
        pairs.run();
        BnbCoinMarginFixture wbnbOnly = new BnbCoinMarginFixture(address(dex));
        vm.expectRevert("Set at least one COIN_M token address");
        wbnbOnly.run();

        address wbnb = makeAddr("WBNB");
        vm.mockCall(wbnb, abi.encodeWithSignature("decimals()"), abi.encode(uint8(18)));
        vm.mockCall(wbnb, abi.encodeWithSignature("symbol()"), abi.encode("WBNB"));
        wbnbOnly.setToken("WBNB", wbnb, feeds[0]);
        vm.expectRevert("Coin-M market feed mismatch");
        wbnbOnly.run();

        wbnbOnly.setToken("WBNB", wbnb, 0x00000279);
        wbnbOnly.run();
        wbnbOnly.run();
        (bytes32 feed, uint8 decimals, bool enabled) = vault.collateral(wbnb);
        assertEq(feed, bytes32(dex.pairInfo("BNB_USD").atlasFeedId));
        assertEq(vault.lpToken(wbnb).symbol(), "ppWBNB");
        assertEq(decimals, 18);
        assertTrue(enabled);
        for (uint256 i; i < tokens.length; ++i) {
            (bytes32 otherFeed,,) = vault.collateral(tokens[i]);
            assertEq(otherFeed, bytes32(0));
        }
    }

    function testRejectsWrongStockFeedOrDecimalsBeforeRegisteringCollateral() public {
        pairs.run();
        collateral.setToken("TSLAON", tokens[4], feeds[3]);
        vm.expectRevert("Coin-M market feed mismatch");
        collateral.run();
        collateral.setToken("TSLAON", tokens[4], feeds[4]);
        vm.mockCall(tokens[4], abi.encodeWithSignature("decimals()"), abi.encode(uint8(6)));
        vm.expectRevert("Coin-M token must have 18 decimals");
        collateral.run();
        (bytes32 feed,,) = vault.collateral(tokens[0]);
        assertEq(feed, bytes32(0));
    }
}
