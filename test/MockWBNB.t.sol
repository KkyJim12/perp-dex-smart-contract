// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Ownable} from "lib/openzeppelin-contracts/contracts/access/Ownable.sol";
import {MockPyth} from "lib/pyth-sdk-solidity/MockPyth.sol";
import {ConfigureAtlasPairs} from "../script/ConfigureAtlasPairs.s.sol";
import {ConfigureCoinMargin} from "../script/ConfigureCoinMargin.s.sol";
import {CoinMarginVault} from "../src/CoinMarginVault.sol";
import {MockWBNB} from "../src/MockWBNB.sol";
import {PerpDex} from "../src/PerpDex.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";
import {AtlasPairSeedFixture} from "./ConfigureAtlasPairs.t.sol";
import {AtlasSignedTest} from "./helpers/AtlasSignedTest.sol";

contract MockWbnbSeedFixture is ConfigureCoinMargin {
    address private immutable pythTarget;
    address private immutable atlasTarget;

    constructor(address perp, address atlas) {
        pythTarget = perp;
        atlasTarget = atlas;
    }

    function _targets() internal view override returns (uint256, address, address) {
        return (1, pythTarget, atlasTarget);
    }

    function _asset(string memory symbol, bool perp, bool atlas) internal view override returns (Asset memory asset) {
        if (keccak256(bytes(symbol)) == keccak256("WBNB")) return super._asset(symbol, perp, atlas);
    }
}

contract MockWBNBTest is AtlasSignedTest {
    bytes4 private constant BNB = 0x00000279;
    address private owner;
    address private trader;
    uint256 private signerKey;
    MockWBNB private token;
    PerpDexAtlas private dex;
    CoinMarginVault private vault;

    function setUp() public {
        vm.chainId(56);
        vm.warp(1_000);
        owner = vm.addr(1);
        trader = makeAddr("trader");
        address signer;
        (signer, signerKey) = makeAddrAndKey("atlas-signer");
        vm.setEnv("ATLAS_SIGNER", vm.toString(signer));
        vm.setEnv("ATLAS_MAX_PRICE_AGE", "5");
        address usdc = deployCode("MockUSDC.sol:MockUSDC");
        address shares = deployCode("ppUSDC.sol:ppUSDC");
        vm.startPrank(owner);
        dex = PerpDexAtlas(deployCode("PerpDexAtlas.sol:PerpDexAtlas", abi.encode(usdc, shares, signer, 5)));
        token = new MockWBNB();
        vm.stopPrank();
        vault = dex.coinMarginVault();

        ConfigureAtlasPairs.SeedConfig memory config =
            ConfigureAtlasPairs.SeedConfig(1, address(dex), address(0), address(0));
        AtlasPairSeedFixture pairs =
            AtlasPairSeedFixture(deployCode("ConfigureAtlasPairs.t.sol:AtlasPairSeedFixture", abi.encode(config)));
        pairs.useDefaultFeeds();
        pairs.run();
    }

    function testOnlyOwnerCanMint() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, trader));
        vm.prank(trader);
        token.ownerMint(trader, 1 ether);
        assertEq(token.totalSupply(), 0);
    }

    // Keep the process-wide WBNB overrides in a single test.
    function _seedMockWbnb() private {
        ConfigureCoinMargin seed = new MockWbnbSeedFixture(address(0), address(dex));
        vm.setEnv("USE_MOCK_WBNB", "true");
        vm.setEnv("COIN_M_WBNB_ENABLED", "true");
        vm.setEnv("COIN_M_WBNB_TOKEN", "");
        vm.expectRevert("Set COIN_M_WBNB_TOKEN to deployed MockWBNB");
        seed.run();
        vm.setEnv("COIN_M_WBNB_TOKEN", vm.toString(address(dex.ppUSDC())));
        vm.expectRevert("Expected MockWBNB");
        seed.run();
        vm.setEnv("COIN_M_WBNB_TOKEN", vm.toString(address(token)));
        vm.setEnv("COIN_M_WBNB_ATLAS_FEED_ID", "0x00000272");
        vm.expectRevert("Coin-M market feed mismatch");
        seed.run();
        (bytes32 feed,,) = vault.collateral(address(token));
        assertEq(feed, bytes32(0));
        vm.setEnv("COIN_M_WBNB_ATLAS_FEED_ID", "0x00000279");
        _checkPythWbnb();
        seed.run();
        seed.run();
    }

    function _checkPythWbnb() private {
        bytes32 bnbFeed = keccak256("Pyth BNB/USD");
        MockPyth pyth = MockPyth(deployCode("MockPyth.sol:MockPyth", abi.encode(60, 1)));
        address shares = deployCode("ppUSDC.sol:ppUSDC");
        vm.startPrank(owner);
        PerpDex perp = PerpDex(payable(deployCode("PerpDex.sol:PerpDex", abi.encode(dex.usdc(), pyth, shares))));
        perp.addPair("BNB_USD", bnbFeed, 10, 500_000e6, 2, 250, 5e18);
        vm.stopPrank();
        CoinMarginVault pythVault = perp.coinMarginVault();
        ConfigureCoinMargin seed = new MockWbnbSeedFixture(address(perp), address(0));
        vm.setEnv("COIN_M_WBNB_PYTH_FEED_ID", vm.toString(bytes32(BNB)));
        vm.expectRevert("Coin-M Pyth BNB feed mismatch");
        seed.run();
        vm.setEnv("COIN_M_WBNB_PYTH_FEED_ID", vm.toString(bnbFeed));
        seed.run();
        seed.run();
        (bytes32 feed, uint8 decimals, bool enabled) = pythVault.collateral(address(token));
        assertEq(feed, bnbFeed);
        assertEq(decimals, 18);
        assertTrue(enabled);
        (feed,,) = vault.collateral(address(token));
        assertEq(feed, bytes32(0));
        vm.setEnv("COIN_M_WBNB_ENABLED", "false");
        vm.expectRevert("Coin-M config mismatch");
        seed.run();
        vm.setEnv("COIN_M_WBNB_ENABLED", "true");
        new MockWbnbSeedFixture(address(perp), address(dex)).run();
        assertTrue(address(pythVault.lpToken(address(token))) != address(vault.lpToken(address(token))));
        _tradePyth(perp, pythVault, pyth, bnbFeed);
    }

    function _tradePyth(PerpDex perp, CoinMarginVault pythVault, MockPyth pyth, bytes32 bnbFeed) private {
        address pythTrader = makeAddr("pyth-trader");
        vm.startPrank(owner);
        token.ownerMint(owner, 1 ether);
        token.ownerMint(pythTrader, 0.1 ether);
        token.approve(address(pythVault), 1 ether);
        pythVault.depositLiquidity(address(token), 1 ether, 1 ether);
        vm.stopPrank();
        vm.deal(pythTrader, 2);
        vm.startPrank(pythTrader);
        token.approve(address(pythVault), 0.1 ether);
        CoinMarginVault.Order memory order = CoinMarginVault.Order(address(token), 0.1 ether, 60e6, 10, true, 0, 0);
        bytes[] memory updates = new bytes[](1);
        updates[0] = pyth.createPriceFeedUpdateData(bnbFeed, 600e8, 0, -8, 600e8, 0, uint64(block.timestamp));
        perp.openPositionWithCollateral{value: 1}("BNB_USD", order, updates);
        assertEq(token.balanceOf(pythTrader), 0);
        (bytes32 id,,, uint256 margin,,,,,,,,,,,,) = perp.positions(pythTrader, 0);
        assertEq(margin, 60e6);
        vm.warp(block.timestamp + 1);
        updates[0] = pyth.createPriceFeedUpdateData(bnbFeed, 630e8, 0, -8, 630e8, 0, uint64(block.timestamp));
        perp.closePosition{value: 1}(id, updates);
        uint256 payout = pythVault.balances(address(token), pythTrader);
        assertGt(payout, 0.1 ether);
        pythVault.withdrawCollateral(address(token), payout);
        vm.stopPrank();
        assertEq(token.balanceOf(pythTrader), payout);
        assertEq(pythVault.reservedLiquidity(address(token)), 0);
        assertEq(perp.getPoolValue(), 0);
    }

    function testMainnetCoinMarginRoundTrip() public {
        _seedMockWbnb();
        (bytes32 feed, uint8 decimals, bool enabled) = vault.collateral(address(token));
        assertEq(feed, bytes32(BNB));
        assertEq(decimals, 18);
        assertTrue(enabled);

        vm.startPrank(owner);
        address lp = makeAddr("liquidity-provider");
        token.ownerMint(lp, 1 ether);
        token.ownerMint(trader, 0.1 ether);
        vm.stopPrank();
        vm.startPrank(lp);
        token.approve(address(vault), 1 ether);
        vault.depositLiquidity(address(token), 1 ether, 1 ether);
        vm.stopPrank();
        assertEq(vault.lpToken(address(token)).symbol(), "ppmWBNB");
        assertEq(vault.lpToken(address(token)).balanceOf(lp), 1 ether);
        assertEq(vault.balances(address(token), lp), 0);
        vm.prank(trader);
        token.approve(address(vault), 0.1 ether);
        CoinMarginVault.Order memory order = CoinMarginVault.Order(address(token), 0.1 ether, 60e6, 10, true, 0, 0);
        _execute(
            address(dex),
            trader,
            abi.encodeCall(dex.openPositionWithCollateral, ("BNB_USD", order)),
            _payloadWithKey(signerKey, BNB, 600e18, block.timestamp)
        );
        (bytes32 id,,, uint256 margin,,,,,,,,,,,,) = dex.positions(trader, 0);
        assertEq(margin, 60e6);
        assertEq(token.balanceOf(trader), 0);

        vm.warp(block.timestamp + 1);
        _execute(
            address(dex),
            trader,
            abi.encodeCall(dex.closePosition, (id)),
            _payloadWithKey(signerKey, BNB, 630e18, block.timestamp)
        );
        uint256 payout = vault.balances(address(token), trader);
        assertGt(payout, 0.1 ether);
        vm.prank(trader);
        vault.withdrawCollateral(address(token), payout);
        assertEq(token.balanceOf(trader), payout);
        assertEq(
            token.balanceOf(address(vault)),
            vault.availableLiquidity(address(token)) + vault.platformFees(address(token))
        );
        assertEq(dex.getPoolValue(), 0);
        vm.roll(block.number + 1);
        uint256 remaining = vault.availableLiquidity(address(token));
        vm.prank(lp);
        assertEq(vault.redeemLiquidity(address(token), 1 ether, remaining), remaining);
        assertEq(token.balanceOf(lp), remaining);
        assertEq(token.balanceOf(address(vault)), vault.platformFees(address(token)));
    }
}
