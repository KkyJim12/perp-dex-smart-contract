// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {MockPyth} from "lib/pyth-sdk-solidity/MockPyth.sol";
import {PythErrors} from "lib/pyth-sdk-solidity/PythErrors.sol";
import {CoinMarginVault} from "../src/CoinMarginVault.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {PerpDex} from "../src/PerpDex.sol";
import {PerpDexAtlas} from "../src/PerpDexAtlas.sol";
import {ppUSDC} from "../src/ppUSDC.sol";
import {ConfigureCoinMargin} from "../script/ConfigureCoinMargin.s.sol";
import {AtlasSignedTest} from "./helpers/AtlasSignedTest.sol";

contract CoinMarginTestToken is ERC20 {
    uint8 private immutable tokenDecimals;

    constructor(string memory ticker, uint8 decimals_) ERC20(ticker, ticker) {
        tokenDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return tokenDecimals;
    }

    function mint(address recipient, uint256 amount) external {
        _mint(recipient, amount);
    }
}

contract CoinMarginTest is AtlasSignedTest {
    event CollateralSettled(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 payout, uint256 platformFee
    );
    event CollateralWithdrawn(address indexed token, address indexed trader, uint256 amount);
    event CollateralPayoutDeferred(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 amount
    );
    event CollateralDeposited(address indexed token, address indexed trader, uint256 amount);
    event CollateralLocked(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 amount, uint256 usdMargin
    );

    bytes32 private constant MARKET = bytes32(uint256(1));
    bytes32 private constant STOCK = bytes32(uint256(2));
    string private constant PAIR = "BTC_USD";
    address private trader = makeAddr("trader");
    uint256 private constant SIZE_USD = 2_000e6;

    MockPyth private pyth;
    MockUSDC private usdc;
    PerpDex private perp;
    PerpDexAtlas private atlas;
    CoinMarginTestToken private stock;
    CoinMarginTestToken private weth;

    function setUp() public {
        vm.warp(1_000);
        pyth = new MockPyth(60, 1);
        usdc = new MockUSDC();
        ppUSDC pp = new ppUSDC();
        perp = PerpDex(payable(deployCode("PerpDex.sol:PerpDex", abi.encode(usdc, pyth, pp))));
        atlas = PerpDexAtlas(deployCode("PerpDexAtlas.sol:PerpDexAtlas", abi.encode(usdc, pp, vm.addr(ATLAS_KEY), 5)));
        perp.addPair(PAIR, MARKET, 1, 50_000e6, 2, 20, 2e18);
        atlas.addPair(PAIR, BTC, 1, 50_000e6, 2, 20, 2e18);

        stock = new CoinMarginTestToken("AAPLX", 6);
        weth = new CoinMarginTestToken("WETH", 18);
        _fund(perp.coinMarginVault(), stock, STOCK, 10e6, 1e6);
        _fund(atlas.coinMarginVault(), weth, bytes32(ETH), 2e18, 0.1e18);
        vm.deal(trader, 1 ether);
    }

    function testPythStockProfitPaidAtEntryConversionEvenAfterDisable() public {
        CoinMarginVault vault = perp.coinMarginVault();
        assertTrue(vault.supportsWalletFunding());
        assertEq(vault.balances(address(stock), trader), 0);
        bytes32 id = _openPyth();
        assertEq(stock.balanceOf(trader), 0);
        assertEq(stock.balanceOf(address(vault)), 11e6);
        assertEq(stock.allowance(trader, address(vault)), 0);
        assertEq(vault.balances(address(stock), trader), 0);
        assertEq(pyth.getPrice(STOCK).expo, -4);
        assertEq(perp.positionWorstCaseProfit(id), 400e6);
        assertEq(perp.totalWorstCaseProfit(), 0);
        assertEq(perp.totalOpenMargin(), 0);
        (uint256 longOI,,) = perp.getOpenInterest(PAIR);
        assertEq(longOI, SIZE_USD);
        assertEq(vault.availableLiquidity(address(stock)), 8e6);

        vault.configureCollateral(address(stock), STOCK, false);
        vm.warp(block.timestamp + 61);
        bytes[] memory updates = _pythMarket(55_000e8);
        vm.expectEmit(true, true, true, true, address(vault));
        emit CollateralSettled(id, address(stock), trader, 1_965_000, 15_000);
        vm.expectEmit(true, true, false, true, address(vault));
        emit CollateralWithdrawn(address(stock), trader, 1_965_000);
        vm.prank(trader);
        perp.closePosition{value: 1}(id, updates);

        // $200 trading profit, $7 total fee, paid at $200 per collateral token.
        assertEq(stock.balanceOf(trader), 1_965_000);
        assertEq(vault.balances(address(stock), trader), 0);
        assertEq(vault.platformFees(address(stock)), 15_000);
        assertEq(vault.availableLiquidity(address(stock)), 9_020_000);
        assertEq(perp.getPoolValue(), 0);
        assertEq(perp.secondaryVaultBalance(), 0);
        (longOI,,) = perp.getOpenInterest(PAIR);
        assertEq(longOI, 0);

        vm.expectRevert(CoinMarginVault.InsufficientBalance.selector);
        vm.prank(trader);
        vault.withdrawCollateral(address(stock), 1);
    }

    function testPythLossPaysLockedAddressDespiteMatchingSymbolAndFeed() public {
        CoinMarginVault vault = perp.coinMarginVault();
        bytes32 id = _openPyth();
        CoinMarginTestToken other = new CoinMarginTestToken("AAPLX", 6);
        vm.expectRevert(CoinMarginVault.Unauthorized.selector);
        vm.prank(trader);
        vault.configureCollateral(address(other), STOCK, true);
        _fund(vault, other, STOCK, 10e6, 0);
        vm.warp(block.timestamp + 1);
        bytes[] memory updates = _pythMarket(47_500e8);
        vm.prank(trader);
        perp.closePosition{value: 1}(id, updates);

        assertEq(stock.balanceOf(trader), 500_000);
        assertEq(vault.totalLiquidity(address(stock)), 10_500_000);
        assertEq(other.balanceOf(trader), 0);
        assertEq(other.balanceOf(address(vault)), 10e6);
        assertEq(usdc.balanceOf(trader), 0);
        assertEq(vault.balances(address(stock), trader), 0);
    }

    function testPythLiquidationReleasesReservesAfterLPWithdrawsFreeLiquidity() public {
        bytes32 id = _openPyth();
        CoinMarginVault vault = perp.coinMarginVault();
        vm.expectRevert(CoinMarginVault.InsufficientLiquidity.selector);
        vault.redeemLiquidity(address(stock), 8e6 + 1, 0);
        vault.redeemLiquidity(address(stock), 8e6, 8e6);

        vm.warp(block.timestamp + 1);
        vm.deal(address(this), 1 ether);
        perp.liquidate{value: 1}(trader, id, _pythMarket(44_000e8));
        assertEq(vault.balances(address(stock), trader), 0);
        assertEq(vault.availableLiquidity(address(stock)), 3e6);
        assertEq(vault.reservedLiquidity(address(stock)), 0);
        assertEq(vault.previewRedeem(address(stock), 2e6), 3e6);
        assertEq(perp.positionWorstCaseProfit(id), 0);
        assertEq(perp.vaultTotalProfit(), 0);
    }

    function testPythRejectsStaleCollateralAndPaysOracleOnlyOnce() public {
        _openPyth();
        assertEq(address(pyth).balance, 2);
        vm.warp(block.timestamp + 61);
        bytes[] memory updates = _pythMarket(50_000e8);
        vm.expectRevert(PythErrors.StalePrice.selector);
        vm.prank(trader);
        perp.openPositionWithCollateral{value: 1}(PAIR, _order(address(stock), 1e6), updates);
    }

    function testPythEmergencyCloseIncludesCoinTraderWithoutUsername() public {
        _openPyth();
        perp.closeAllPositions();
        assertEq(stock.balanceOf(trader), 1e6);
        assertEq(perp.coinMarginVault().balances(address(stock), trader), 0);
    }

    function testAtlasRequiresBothFreshSignedFeedsAndSettlesTakeProfit() public {
        bytes memory callData = abi.encodeCall(atlas.openPositionWithCollateral, (PAIR, _order(address(weth), 0.1e18)));
        _reject(
            address(atlas),
            trader,
            callData,
            _payload(BTC, 50_000e18, block.timestamp),
            abi.encodeWithSignature("UnmatchedFeedID(bytes4)", ETH)
        );
        _reject(address(atlas), trader, callData, _atlasPrices(block.timestamp - 6), _reason("Stale oracle price"));
        _execute(address(atlas), trader, callData, _atlasPrices(block.timestamp));
        assertEq(weth.balanceOf(trader), 0);
        assertEq(weth.balanceOf(address(atlas.coinMarginVault())), 2.1e18);

        bytes32 id = _firstPosition(address(atlas));
        uint256 quotedAmount = 0.293e18; // 0.1 ETH margin + 0.2 ETH gross profit, less 3.5% of profit.
        vm.warp(block.timestamp + 1);
        _execute(
            address(atlas),
            address(this),
            abi.encodeCall(atlas.triggerTpSl, (trader, id)),
            _payload(BTC, 65_000e18, block.timestamp)
        );
        assertEq(weth.balanceOf(trader), quotedAmount);
        assertEq(weth.balanceOf(address(this)), 0);
        assertEq(atlas.coinMarginVault().balances(address(weth), trader), 0);
        assertEq(atlas.coinMarginVault().platformFees(address(weth)), 0.003e18);
        assertEq(atlas.getPoolValue(), 0);
    }

    function testAtlasPullsFullOrderFromWallet() public {
        CoinMarginVault vault = atlas.coinMarginVault();

        bytes memory callData = abi.encodeCall(atlas.openPositionWithCollateral, (PAIR, _order(address(weth), 0.1e18)));
        bytes memory prices = _atlasPrices(block.timestamp);
        vm.expectEmit(true, true, false, true, address(vault));
        emit CollateralDeposited(address(weth), trader, 0.1e18);
        vm.expectEmit(false, true, true, true, address(vault));
        emit CollateralLocked(bytes32(0), address(weth), trader, 0.1e18, 200e6);
        _execute(address(atlas), trader, callData, prices);
        assertEq(vault.balances(address(weth), trader), 0);
        assertEq(weth.balanceOf(trader), 0);
        assertEq(weth.allowance(trader, address(vault)), 0);
        assertEq(vault.availableLiquidity(address(weth)), 1.8e18);
    }

    function testPythFailedPayoutRemainsClaimableAndCannotFundAnotherTrade() public {
        bytes32 id = _openPyth();
        CoinMarginVault vault = perp.coinMarginVault();
        vm.mockCallRevert(address(stock), abi.encodeCall(stock.transfer, (trader, 1e6)), "blocked");
        vm.expectEmit(true, true, true, true, address(vault));
        emit CollateralPayoutDeferred(id, address(stock), trader, 1e6);
        perp.closeAllPositions();
        vm.clearMockedCalls();
        assertEq(stock.balanceOf(trader), 0);
        assertEq(vault.reservedLiquidity(address(stock)), 0);
        assertEq(stock.allowance(trader, address(vault)), 0);
        stock.mint(trader, 1e6);
        bytes[] memory updates = _pythMarket(50_000e8);
        vm.expectRevert(
            abi.encodeWithSignature("ERC20InsufficientAllowance(address,uint256,uint256)", address(vault), 0, 1e6)
        );
        vm.prank(trader);
        perp.openPositionWithCollateral{value: 1}(PAIR, _order(address(stock), 1e6), updates);
        assertEq(vault.balances(address(stock), trader), 1e6);
        assertEq(stock.balanceOf(address(vault)), 11e6);
        vm.prank(trader);
        stock.approve(address(vault), 1e6);
        _openPyth();
        assertEq(stock.balanceOf(trader), 0);
        assertEq(vault.balances(address(stock), trader), 1e6);
        assertEq(stock.balanceOf(address(vault)), 12e6);
        vm.prank(trader);
        vault.withdrawCollateral(address(stock), 1e6);
        assertEq(stock.balanceOf(trader), 1e6);
        assertEq(vault.balances(address(stock), trader), 0);
    }

    function testAtlasMissingApprovalLeavesVaultUntouched() public {
        CoinMarginVault vault = atlas.coinMarginVault();
        vm.prank(trader);
        weth.approve(address(vault), 0);
        _reject(
            address(atlas),
            trader,
            abi.encodeCall(atlas.openPositionWithCollateral, (PAIR, _order(address(weth), 0.1e18))),
            _atlasPrices(block.timestamp),
            abi.encodeWithSignature("ERC20InsufficientAllowance(address,uint256,uint256)", address(vault), 0, 0.1e18)
        );
        assertEq(weth.balanceOf(trader), 0.1e18);
        assertEq(vault.availableLiquidity(address(weth)), 2e18);
    }

    function testAtlasRejectsTransferWithoutExactReceipt() public {
        CoinMarginVault vault = atlas.coinMarginVault();
        vm.mockCall(
            address(weth), abi.encodeCall(weth.transferFrom, (trader, address(vault), 0.1e18)), abi.encode(true)
        );
        _reject(
            address(atlas),
            trader,
            abi.encodeCall(atlas.openPositionWithCollateral, (PAIR, _order(address(weth), 0.1e18))),
            _atlasPrices(block.timestamp),
            abi.encodeWithSelector(CoinMarginVault.UnsupportedTransfer.selector)
        );
        assertEq(vault.availableLiquidity(address(weth)), 2e18);
        assertEq(weth.balanceOf(trader), 0.1e18);
    }

    function testAtlasRejectsSlippageAndRollsBackTransferOnInvalidTrade() public {
        CoinMarginVault.Order memory order = _order(address(weth), 0.1e18);
        order.minUsdMargin = 200e6 + 1;
        _reject(
            address(atlas),
            trader,
            abi.encodeCall(atlas.openPositionWithCollateral, (PAIR, order)),
            _atlasPrices(block.timestamp),
            abi.encodeWithSelector(CoinMarginVault.InvalidAmount.selector)
        );
        order.minUsdMargin = 0;
        order.leverage = 21;
        _reject(
            address(atlas),
            trader,
            abi.encodeCall(atlas.openPositionWithCollateral, (PAIR, order)),
            _atlasPrices(block.timestamp),
            _reason("Leverage exceeds pair maximum")
        );
        CoinMarginVault vault = atlas.coinMarginVault();
        assertEq(vault.balances(address(weth), trader), 0);
        assertEq(weth.balanceOf(trader), 0.1e18);
        assertEq(weth.allowance(trader, address(vault)), 0.1e18);
        assertEq(vault.availableLiquidity(address(weth)), 2e18);
    }

    function testSeedRegistersCryptoAndStockOnBothVaultsAndCanBeRerun() public {
        // Parallel deployment fixtures also set the process-wide PRIVATE_KEY to 1.
        uint256 ownerKey = 1;
        address owner = vm.addr(ownerKey);
        ppUSDC shares = new ppUSDC();
        bytes memory pythArgs = abi.encode(usdc, pyth, shares);
        bytes memory atlasArgs = abi.encode(usdc, shares, vm.addr(ATLAS_KEY), 5);
        vm.startPrank(owner);
        address pythTarget = vm.deployCode("PerpDex.sol:PerpDex", pythArgs);
        address atlasTarget = vm.deployCode("PerpDexAtlas.sol:PerpDexAtlas", atlasArgs);
        vm.stopPrank();

        vm.setEnv("PRIVATE_KEY", vm.toString(ownerKey));
        vm.setEnv("COIN_M_SEED_TARGET", "both");
        vm.setEnv("PERPDEX_ADDRESS", vm.toString(pythTarget));
        vm.setEnv("PERPDEX_ATLAS_ADDRESS", vm.toString(atlasTarget));
        vm.setEnv("COIN_M_WBTC_TOKEN", "");
        vm.setEnv("COIN_M_NVDAX_TOKEN", "");
        vm.setEnv("COIN_M_WETH_TOKEN", vm.toString(address(weth)));
        vm.setEnv("COIN_M_WETH_ENABLED", "true");
        vm.setEnv("COIN_M_WETH_PYTH_FEED_ID", vm.toString(bytes32(uint256(3))));
        vm.setEnv("COIN_M_WETH_ATLAS_FEED_ID", "0x00000002");
        vm.setEnv("COIN_M_AAPLX_TOKEN", vm.toString(address(stock)));
        vm.setEnv("COIN_M_AAPLX_ENABLED", "true");
        vm.setEnv("COIN_M_AAPLX_PYTH_FEED_ID", vm.toString(STOCK));
        vm.setEnv("COIN_M_AAPLX_ATLAS_FEED_ID", "0x00000003");
        CoinMarginTestToken tesla = new CoinMarginTestToken("TSLAX", 18);
        bytes32 teslaPyth = bytes32(uint256(4));
        vm.setEnv("COIN_M_TSLAX_TOKEN", vm.toString(address(tesla)));
        vm.setEnv("COIN_M_TSLAX_PYTH_FEED_ID", vm.toString(teslaPyth));
        vm.setEnv("COIN_M_TSLAX_ATLAS_FEED_ID", "0x00000004");
        vm.setEnv("COIN_M_TSLAX_ENABLED", "false");

        ConfigureCoinMargin seed = new ConfigureCoinMargin();
        seed.run();
        seed.run();

        CoinMarginVault pythVault = PerpDex(payable(pythTarget)).coinMarginVault();
        CoinMarginVault atlasVault = PerpDexAtlas(atlasTarget).coinMarginVault();
        (bytes32 pythStock, uint8 stockDecimals, bool stockEnabled) = pythVault.collateral(address(stock));
        (bytes32 atlasEth, uint8 ethDecimals, bool ethEnabled) = atlasVault.collateral(address(weth));
        assertEq(pythStock, STOCK);
        assertEq(stockDecimals, 6);
        assertTrue(stockEnabled);
        assertEq(atlasEth, bytes32(ETH));
        assertEq(ethDecimals, 18);
        assertTrue(ethEnabled);
        (bytes32 configuredPyth,, bool pythTeslaEnabled) = pythVault.collateral(address(tesla));
        (bytes32 configuredAtlas,, bool atlasTeslaEnabled) = atlasVault.collateral(address(tesla));
        assertEq(configuredPyth, teslaPyth);
        assertEq(configuredAtlas, bytes32(bytes4(0x00000004)));
        assertFalse(pythTeslaEnabled);
        assertFalse(atlasTeslaEnabled);
    }

    function _fund(CoinMarginVault vault, CoinMarginTestToken token, bytes32 feed, uint256 lp, uint256 margin) private {
        vault.configureCollateral(address(token), feed, true);
        token.mint(address(this), lp);
        token.approve(address(vault), lp);
        vault.depositLiquidity(address(token), lp, lp);
        vm.roll(block.number + 1);
        token.mint(trader, margin);
        vm.prank(trader);
        token.approve(address(vault), margin);
    }

    function _openPyth() private returns (bytes32 id) {
        bytes[] memory updates = new bytes[](2);
        updates[0] = _pythMarket(50_000e8)[0];
        updates[1] = pyth.createPriceFeedUpdateData(STOCK, 200e4, 0, -4, 200e4, 0, uint64(block.timestamp));
        vm.prank(trader);
        perp.openPositionWithCollateral{value: 2}(PAIR, _order(address(stock), 1e6), updates);
        return _firstPosition(address(perp));
    }

    function _pythMarket(int64 price) private view returns (bytes[] memory updates) {
        updates = new bytes[](1);
        updates[0] = pyth.createPriceFeedUpdateData(MARKET, price, 0, -8, price, 0, uint64(block.timestamp));
    }

    function _order(address token, uint256 amount) private pure returns (CoinMarginVault.Order memory) {
        return CoinMarginVault.Order(token, amount, 0, 10, true, 0, 0);
    }

    function _atlasPrices(uint256 collateralTimestamp) private view returns (bytes memory) {
        bytes memory data = abi.encodePacked(
            BTC,
            uint80(50_000e18),
            uint48(block.timestamp),
            ETH,
            uint80(2_000e18),
            uint48(collateralTimestamp),
            uint8(2)
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ATLAS_KEY, keccak256(data));
        return abi.encodePacked(data, r, s, v, uint16(0x7096));
    }

    function _firstPosition(address dex) private view returns (bytes32) {
        (bool ok, bytes memory data) = dex.staticcall(abi.encodeWithSignature("positions(address,uint256)", trader, 0));
        assertTrue(ok);
        return abi.decode(data, (bytes32));
    }
}
