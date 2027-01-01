// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "lib/openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {CoinMarginLP} from "./CoinMarginLP.sol";

interface ICoinMarginDex {
    function owner() external view returns (address);
    function usdc() external view returns (address);
}

/// @notice Holds wallet-funded Coin-M positions and pays traders in their original collateral token.
contract CoinMarginVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 private constant AUTO_PAYOUT_GAS = 100_000;

    struct Collateral {
        bytes32 feedId;
        uint8 decimals;
        bool enabled;
    }

    struct CollateralPosition {
        address token;
        uint256 amount;
        uint256 reservedProfit;
        uint256 payout;
    }

    struct Order {
        address token;
        uint256 amount;
        uint256 minUsdMargin;
        uint256 leverage;
        bool isLong;
        uint256 takeProfit;
        uint256 stopLoss;
    }

    ICoinMarginDex public immutable dex;
    bool public constant supportsWalletFunding = true;
    bool private immutable atlas;
    mapping(address => Collateral) public collateral;
    mapping(address => mapping(address => uint256)) public balances; // token => trader => deferred payout
    mapping(address => CoinMarginLP) public lpToken;
    mapping(address => uint256) public reservedLiquidity;
    mapping(address => uint256) public availableLiquidity;
    mapping(address => uint256) public platformFees;
    mapping(bytes32 => CollateralPosition) public positions;

    error Unauthorized();
    error InvalidCollateral();
    error InvalidAmount();
    error InsufficientBalance();
    error InsufficientLiquidity();
    error UnsupportedTransfer();
    error Slippage();

    event CollateralConfigured(address indexed token, bytes32 indexed feedId, uint8 decimals, bool enabled);
    event CollateralDeposited(address indexed token, address indexed trader, uint256 amount);
    event CollateralWithdrawn(address indexed token, address indexed trader, uint256 amount);
    event LiquidityFunded(address indexed token, uint256 amount);
    event LiquidityWithdrawn(address indexed token, uint256 amount);
    event PoolCreated(address indexed token, address indexed shares);
    event LiquidityDeposited(address indexed token, address indexed provider, uint256 assets, uint256 shares);
    event LiquidityRedeemed(address indexed token, address indexed provider, uint256 assets, uint256 shares);
    event PlatformFeesWithdrawn(address indexed token, uint256 amount);
    event CollateralLocked(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 amount, uint256 usdMargin
    );
    event CollateralSettled(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 payout, uint256 platformFee
    );
    event CollateralPayoutDeferred(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 amount
    );

    constructor(bool usesAtlas) {
        dex = ICoinMarginDex(msg.sender);
        atlas = usesAtlas;
    }

    modifier onlyOwner() {
        if (msg.sender != dex.owner()) revert Unauthorized();
        _;
    }

    modifier onlyDex() {
        if (msg.sender != address(dex)) revert Unauthorized();
        _;
    }

    /// @dev Atlas IDs are encoded as bytes32(bytes4(feedId)). Disabling only blocks deposits and new positions.
    function configureCollateral(address token, bytes32 feedId, bool enabled) external onlyOwner nonReentrant {
        if (token.code.length == 0 || token == dex.usdc() || feedId == bytes32(0)) revert InvalidCollateral();
        if (atlas && bytes32(bytes4(feedId)) != feedId) revert InvalidCollateral();
        uint8 decimals = IERC20Metadata(token).decimals();
        if (decimals > 36) revert InvalidCollateral();
        CoinMarginLP shares = lpToken[token];
        // A complete loss (possible with dust-sized fees) must not give old shares a claim on new capital.
        if (address(shares) == address(0) || (enabled && totalLiquidity(token) == 0 && shares.totalSupply() != 0)) {
            shares = new CoinMarginLP(token, IERC20Metadata(token).symbol(), decimals);
            lpToken[token] = shares;
            emit PoolCreated(token, address(shares));
        } else if (shares.decimals() != decimals) {
            revert InvalidCollateral();
        }
        collateral[token] = Collateral(feedId, decimals, enabled);
        emit CollateralConfigured(token, feedId, decimals, enabled);
    }

    /// @notice Claim a failed automatic payout. Opening a position never spends this balance.
    function withdrawCollateral(address token, uint256 amount) external nonReentrant {
        if (amount > balances[token][msg.sender]) revert InsufficientBalance();
        balances[token][msg.sender] -= amount;
        _send(token, msg.sender, amount);
        emit CollateralWithdrawn(token, msg.sender, amount);
    }

    /// @notice Realized pool equity. Reservations remain LP assets until settlement.
    function totalLiquidity(address token) public view returns (uint256) {
        return availableLiquidity[token] + reservedLiquidity[token];
    }

    function previewDeposit(address token, uint256 assets) public view returns (uint256) {
        CoinMarginLP lp = lpToken[token];
        if (address(lp) == address(0)) revert InvalidCollateral();
        uint256 supply = lp.totalSupply();
        if (supply == 0) return assets;
        uint256 equity = totalLiquidity(token);
        return equity == 0 ? 0 : Math.mulDiv(assets, supply, equity);
    }

    function previewRedeem(address token, uint256 shares) public view returns (uint256) {
        CoinMarginLP lp = lpToken[token];
        if (address(lp) == address(0)) revert InvalidCollateral();
        uint256 supply = lp.totalSupply();
        return supply == 0 ? 0 : Math.mulDiv(shares, totalLiquidity(token), supply);
    }

    function depositLiquidity(address token, uint256 assets, uint256 minShares)
        external
        nonReentrant
        returns (uint256 shares)
    {
        if (!collateral[token].enabled) revert InvalidCollateral();
        shares = previewDeposit(token, assets);
        if (shares == 0) revert InvalidAmount();
        if (shares < minShares) revert Slippage();
        _receive(token, msg.sender, assets);
        availableLiquidity[token] += assets;
        lpToken[token].mint(msg.sender, shares);
        emit LiquidityFunded(token, assets);
        emit LiquidityDeposited(token, msg.sender, assets, shares);
    }

    function redeemLiquidity(address token, uint256 shares, uint256 minAssets)
        external
        nonReentrant
        returns (uint256 assets)
    {
        assets = previewRedeem(token, shares);
        if (assets == 0) revert InvalidAmount();
        if (assets < minAssets) revert Slippage();
        if (assets > availableLiquidity[token]) revert InsufficientLiquidity();
        lpToken[token].burn(msg.sender, shares);
        availableLiquidity[token] -= assets;
        _send(token, msg.sender, assets);
        emit LiquidityWithdrawn(token, assets);
        emit LiquidityRedeemed(token, msg.sender, assets, shares);
    }

    function withdrawPlatformFees(address token, uint256 amount) external onlyOwner nonReentrant {
        if (amount > platformFees[token]) revert InsufficientBalance();
        platformFees[token] -= amount;
        _send(token, msg.sender, amount);
        emit PlatformFeesWithdrawn(token, amount);
    }

    function lockCollateral(
        bytes32 id,
        address trader,
        Order calldata order,
        uint256 price,
        int32 exponent,
        uint256 maxTP
    ) external onlyDex nonReentrant returns (uint256 usdMargin) {
        address token = order.token;
        uint256 amount = order.amount;
        Collateral memory config = collateral[token];
        if (!config.enabled) revert InvalidCollateral();
        if (amount == 0 || price == 0 || exponent < -36 || exponent > 36) revert InvalidAmount();

        // Normalize to six-decimal USD units, rounding down for position sizing.
        int256 scale = int256(uint256(config.decimals)) - int256(exponent) - 6;
        usdMargin =
            scale >= 0 ? Math.mulDiv(amount, price, 10 ** uint256(scale)) : amount * price * 10 ** uint256(-scale);
        if (usdMargin == 0 || usdMargin < order.minUsdMargin) revert InvalidAmount();

        uint256 reservedProfit = Math.mulDiv(Math.mulDiv(usdMargin, maxTP, 1e18), amount, usdMargin);
        if (reservedProfit == 0) revert InvalidAmount();
        if (reservedProfit > availableLiquidity[token]) revert InsufficientLiquidity();
        _receive(token, trader, amount);
        emit CollateralDeposited(token, trader, amount);
        availableLiquidity[token] -= reservedProfit;
        reservedLiquidity[token] += reservedProfit;
        positions[id] = CollateralPosition(token, amount, reservedProfit, 0);
        emit CollateralLocked(id, token, trader, amount, usdMargin);
    }

    /// @dev The locked token and entry conversion ratio apply even if the owner disables new orders.
    function settle(bytes32 id, address trader, uint256 margin, uint256 payout, uint256 platformFee)
        external
        onlyDex
        nonReentrant
        returns (bool)
    {
        CollateralPosition storage position = positions[id];
        address token = position.token;
        if (token == address(0)) return false;

        uint256 amount = position.amount;
        uint256 tokenPayout = Math.mulDiv(payout, amount, margin);
        uint256 tokenFee = Math.mulDiv(platformFee, amount, margin);
        reservedLiquidity[token] -= position.reservedProfit;
        availableLiquidity[token] += amount + position.reservedProfit - tokenPayout - tokenFee;
        platformFees[token] += tokenFee;
        position.payout = tokenPayout;
        emit CollateralSettled(id, token, trader, tokenPayout, tokenFee);

        if (tokenPayout != 0) {
            // Isolate the transfer so even a partial or taxed transfer rolls back before a claim is credited.
            try this.paySettlement{gas: AUTO_PAYOUT_GAS}(token, trader, tokenPayout) {
                emit CollateralWithdrawn(token, trader, tokenPayout);
            } catch {
                balances[token][trader] += tokenPayout;
                emit CollateralPayoutDeferred(id, token, trader, tokenPayout);
            }
        }
        return true;
    }

    /// @dev Only callable from settle, under its reentrancy guard.
    function paySettlement(address token, address trader, uint256 amount) external {
        if (msg.sender != address(this)) revert Unauthorized();
        _send(token, trader, amount);
    }

    function _receive(address token, address from, uint256 amount) private {
        if (amount == 0) revert InvalidAmount();
        IERC20 asset = IERC20(token);
        uint256 beforeBalance = asset.balanceOf(address(this));
        asset.safeTransferFrom(from, address(this), amount);
        if (asset.balanceOf(address(this)) != beforeBalance + amount) revert UnsupportedTransfer();
    }

    function _send(address token, address recipient, uint256 amount) private {
        if (amount == 0) revert InvalidAmount();
        IERC20 asset = IERC20(token);
        uint256 beforeBalance = asset.balanceOf(address(this));
        uint256 beforeRecipientBalance = asset.balanceOf(recipient);
        asset.safeTransfer(recipient, amount);
        if (
            asset.balanceOf(address(this)) != beforeBalance - amount
                || asset.balanceOf(recipient) != beforeRecipientBalance + amount
        ) revert UnsupportedTransfer();
    }
}
