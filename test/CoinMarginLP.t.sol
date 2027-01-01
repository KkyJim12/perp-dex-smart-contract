// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {CoinMarginVault} from "../src/CoinMarginVault.sol";
import {CoinMarginLP} from "../src/CoinMarginLP.sol";

contract PoolAsset is ERC20 {
    bool public taxTransfers;

    constructor() ERC20("Wrapped BNB", "WBNB") {}

    function mint(address to, uint256 assets) external {
        _mint(to, assets);
    }

    function setTax(bool enabled) external {
        taxTransfers = enabled;
    }

    function transfer(address to, uint256 amount) public override returns (bool) {
        if (taxTransfers) {
            _burn(msg.sender, 1);
            amount -= 1;
        }
        return super.transfer(to, amount);
    }
}

/// @dev Stand in for the DEX to exercise reserves and settlement in exact token units.
contract CoinMarginLPTest is Test {
    event LiquidityDeposited(address indexed token, address indexed provider, uint256 assets, uint256 shares);
    event LiquidityRedeemed(address indexed token, address indexed provider, uint256 assets, uint256 shares);

    address public owner = address(this);
    address public usdc = makeAddr("usdc");
    address private alice = makeAddr("alice");
    address private bob = makeAddr("bob");
    address private trader = makeAddr("trader");
    bytes32 private constant FEED = bytes32(uint256(1));
    bytes32 private constant ID = bytes32(uint256(2));
    CoinMarginVault private vault;
    PoolAsset private asset;
    address private token;
    CoinMarginLP private lp;

    function setUp() public {
        vault = CoinMarginVault(deployCode("CoinMarginVault.sol:CoinMarginVault", abi.encode(false)));
        asset = new PoolAsset();
        token = address(asset);
        vault.configureCollateral(token, FEED, true);
        lp = vault.lpToken(token);
        _approve(alice);
        _approve(bob);
        _approve(trader);
    }

    function _approve(address user) private {
        asset.mint(user, 100 ether);
        vm.prank(user);
        asset.approve(address(vault), type(uint256).max);
    }

    function _deposit(address user, uint256 assets, uint256 shares) private {
        vm.expectEmit(true, true, false, true, address(vault));
        emit LiquidityDeposited(token, user, assets, shares);
        vm.prank(user);
        assertEq(vault.depositLiquidity(token, assets, shares), shares);
        vm.roll(block.number + 1);
    }

    function _open() private {
        CoinMarginVault.Order memory order = CoinMarginVault.Order(token, 1 ether, 0, 10, true, 0, 0);
        assertEq(vault.lockCollateral(ID, trader, order, 1, 0, 2e18), 1e6);
    }

    function testPublicSharesAreTransferableAndOnlyTheHolderCanRedeem() public {
        assertEq(lp.asset(), token);
        assertEq(lp.vault(), address(vault));
        assertEq(lp.symbol(), "ppWBNB");
        assertEq(lp.decimals(), 18);
        _deposit(alice, 10 ether, 10 ether);
        assertEq(vault.balances(token, alice), 0);
        vm.expectRevert(CoinMarginLP.OnlyVault.selector);
        lp.mint(bob, 1);
        vm.expectRevert(CoinMarginLP.OnlyVault.selector);
        lp.burn(alice, 1);
        vm.expectRevert(abi.encodeWithSignature("ERC20InsufficientBalance(address,uint256,uint256)", owner, 0, 1));
        vault.redeemLiquidity(token, 1, 1);
        vm.prank(alice);
        lp.transfer(bob, 3 ether);
        vault.configureCollateral(token, FEED, false);
        assertEq(address(vault.lpToken(token)), address(lp));
        vm.expectRevert(CoinMarginVault.InvalidCollateral.selector);
        vm.prank(bob);
        vault.depositLiquidity(token, 1, 1);
        vm.expectEmit(true, true, false, true, address(vault));
        emit LiquidityRedeemed(token, bob, 3 ether, 3 ether);
        vm.prank(bob);
        assertEq(vault.redeemLiquidity(token, 3 ether, 3 ether), 3 ether);
        assertEq(asset.balanceOf(bob), 103 ether);
        assertEq(lp.balanceOf(bob), 0);
        assertEq(lp.totalSupply(), 7 ether);
        assertEq(vault.totalLiquidity(token), 7 ether);
    }

    function testOpenReservationsDoNotDiscountNewSharesAndPayoutsAreExcluded() public {
        _deposit(alice, 10 ether, 10 ether);
        _open();
        assertEq(vault.reservedLiquidity(token), 2 ether);
        assertEq(vault.totalLiquidity(token), 10 ether);
        _deposit(bob, 10 ether, 10 ether);
        assertEq(vault.availableLiquidity(token), 18 ether);
        vault.settle(ID, trader, 1e6, 1_965_000, 15_000);
        assertEq(vault.reservedLiquidity(token), 0);
        assertEq(vault.totalLiquidity(token), 19.02 ether);
        assertEq(vault.previewRedeem(token, 10 ether), 9.51 ether);
        assertEq(vault.previewDeposit(token, 9.51 ether), 10 ether);
        vm.prank(alice);
        vault.redeemLiquidity(token, 10 ether, 9.51 ether);
        vm.prank(bob);
        vault.redeemLiquidity(token, 10 ether, 9.51 ether);
        assertEq(vault.totalLiquidity(token), 0);
        assertEq(asset.balanceOf(trader), 100.965 ether);
        assertEq(vault.balances(token, trader), 0);
        assertEq(asset.balanceOf(address(vault)), 0.015 ether);
        vault.withdrawPlatformFees(token, 0.015 ether);
        assertEq(asset.balanceOf(address(vault)), 0);
    }

    function testProfitsSlippageRoundingAndDonationIsolation() public {
        _deposit(alice, 2 ether, 2 ether);
        _open();
        vault.settle(ID, trader, 1e6, 0, 0);
        asset.mint(address(vault), 5 ether);
        assertEq(vault.previewDeposit(token, 3 ether), 2 ether);
        vm.startPrank(bob);
        vm.expectRevert(CoinMarginVault.InvalidAmount.selector);
        vault.depositLiquidity(token, 1, 0);
        vm.expectRevert(CoinMarginVault.Slippage.selector);
        vault.depositLiquidity(token, 3 ether, 2 ether + 1);
        vm.stopPrank();
        _deposit(bob, 3 ether, 2 ether);
        vm.expectRevert(CoinMarginVault.Slippage.selector);
        vm.prank(bob);
        vault.redeemLiquidity(token, 2 ether, 3 ether + 1);
        assertEq(lp.balanceOf(bob), 2 ether);
        assertEq(vault.totalLiquidity(token), 6 ether);
    }

    function testSharesCannotExitOrTransferInMintBlock() public {
        vm.startPrank(alice);
        vault.depositLiquidity(token, 1 ether, 1 ether);
        vm.expectRevert(CoinMarginLP.MintBlockLocked.selector);
        vault.redeemLiquidity(token, 1 ether, 1 ether);
        vm.expectRevert(CoinMarginLP.MintBlockLocked.selector);
        lp.transfer(bob, 1 ether);
        vm.stopPrank();
    }

    function testDustLossRequiresFreshSharesAndPreservesDeferredPayout() public {
        // A maximum win of two microdollars rounds both protocol fees to zero.
        _deposit(alice, 2e12, 2e12);
        CoinMarginVault.Order memory order = CoinMarginVault.Order(token, 1e12, 0, 10, true, 0, 0);
        assertEq(vault.lockCollateral(ID, trader, order, 1, 0, 2e18), 1);
        vault.configureCollateral(token, FEED, true);
        assertEq(address(vault.lpToken(token)), address(lp));
        asset.setTax(true);
        vault.settle(ID, trader, 1, 3, 0);
        // An inexact payout must roll back the burn and transfer before crediting the full claim.
        assertEq(asset.balanceOf(address(vault)), 3e12);
        assertEq(asset.balanceOf(trader), 100 ether - 1e12);
        assertEq(vault.balances(token, trader), 3e12);
        asset.setTax(false);
        assertEq(vault.totalLiquidity(token), 0);
        vm.expectRevert(CoinMarginVault.InvalidAmount.selector);
        vm.prank(bob);
        vault.depositLiquidity(token, 1 ether, 0);
        vault.configureCollateral(token, FEED, true);
        CoinMarginLP next = vault.lpToken(token);
        assertNotEq(address(next), address(lp));
        _deposit(bob, 1 ether, 1 ether);
        assertEq(next.balanceOf(alice), 0);
        assertEq(next.balanceOf(bob), 1 ether);
        vm.prank(trader);
        vault.withdrawCollateral(token, 3e12);
        assertEq(vault.balances(token, trader), 0);
        assertEq(asset.balanceOf(trader), 100 ether + 2e12);
        assertEq(asset.balanceOf(address(vault)), 1 ether);
    }

    function testOnlyVaultCanInitiateAutomaticPayment() public {
        _deposit(alice, 2 ether, 2 ether);
        vm.expectRevert(CoinMarginVault.Unauthorized.selector);
        vm.prank(trader);
        vault.paySettlement(token, trader, 1 ether);
        vm.expectRevert(CoinMarginVault.Unauthorized.selector);
        vault.paySettlement(token, trader, 1 ether);
        assertEq(asset.balanceOf(address(vault)), 2 ether);
    }

    function testRejectsInexactLPTransferAndStandaloneTraderDeposit() public {
        (bool ok,) = address(vault).call(abi.encodeWithSignature("depositCollateral(address,uint256)", token, 1));
        assertFalse(ok);
        vm.mockCall(token, abi.encodeCall(asset.transferFrom, (alice, address(vault), 1 ether)), abi.encode(true));
        vm.expectRevert(CoinMarginVault.UnsupportedTransfer.selector);
        vm.prank(alice);
        vault.depositLiquidity(token, 1 ether, 1 ether);
        assertEq(lp.totalSupply(), 0);
        assertEq(vault.totalLiquidity(token), 0);
    }

    function testSeparatePoolsAndOwnerOnlyConfiguration() public {
        address other = address(new PoolAsset());
        vm.expectRevert(CoinMarginVault.Unauthorized.selector);
        vm.prank(alice);
        vault.configureCollateral(other, FEED, true);
        vault.configureCollateral(other, FEED, true);
        _deposit(alice, 3 ether, 3 ether);
        assertNotEq(address(lp), address(vault.lpToken(other)));
        assertEq(vault.lpToken(other).balanceOf(alice), 0);
        assertEq(vault.totalLiquidity(other), 0);
        vm.expectRevert(CoinMarginVault.Unauthorized.selector);
        vm.prank(alice);
        vault.withdrawPlatformFees(token, 1);
    }

    function testFuzzRoundTripDoesNotExtractValue(uint96 first, uint96 second) public {
        uint256 a = bound(first, 2 ether, 100 ether);
        uint256 b = bound(second, 2, 100 ether);
        _deposit(alice, a, a);
        _open();
        vault.settle(ID, trader, 1e6, 0, 0);
        uint256 shares = vault.previewDeposit(token, b);
        _deposit(bob, b, shares);
        vm.prank(bob);
        uint256 received = vault.redeemLiquidity(token, shares, 0);
        assertLe(received, b);
        assertGe(vault.previewRedeem(token, a), a + 1 ether);
        assertEq(vault.totalLiquidity(token), asset.balanceOf(address(vault)));
    }
}
