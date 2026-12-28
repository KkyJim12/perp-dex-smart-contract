// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "lib/openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import {ReentrancyGuard} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";

interface ICoinMarginDex {
    function owner() external view returns (address);
    function usdc() external view returns (address);
}

/// @notice Holds Coin-M trader balances and owner-funded liquidity for one PerpDex.
contract CoinMarginVault is ReentrancyGuard {
    using SafeERC20 for IERC20;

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
    mapping(address => mapping(address => uint256)) public balances; // token => trader => amount
    mapping(address => uint256) public availableLiquidity;
    mapping(address => uint256) public platformFees;
    mapping(bytes32 => CollateralPosition) public positions;

    error Unauthorized();
    error InvalidCollateral();
    error InvalidAmount();
    error InsufficientBalance();
    error InsufficientLiquidity();
    error UnsupportedTransfer();

    event CollateralConfigured(address indexed token, bytes32 indexed feedId, uint8 decimals, bool enabled);
    event CollateralDeposited(address indexed token, address indexed trader, uint256 amount);
    event CollateralWithdrawn(address indexed token, address indexed trader, uint256 amount);
    event LiquidityFunded(address indexed token, uint256 amount);
    event LiquidityWithdrawn(address indexed token, uint256 amount);
    event PlatformFeesWithdrawn(address indexed token, uint256 amount);
    event CollateralLocked(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 amount, uint256 usdMargin
    );
    event CollateralSettled(
        bytes32 indexed positionId, address indexed token, address indexed trader, uint256 payout, uint256 platformFee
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
    function configureCollateral(address token, bytes32 feedId, bool enabled) external onlyOwner {
        if (token.code.length == 0 || token == dex.usdc() || feedId == bytes32(0)) revert InvalidCollateral();
        if (atlas && bytes32(bytes4(feedId)) != feedId) revert InvalidCollateral();
        uint8 decimals = IERC20Metadata(token).decimals();
        if (decimals > 36) revert InvalidCollateral();
        collateral[token] = Collateral(feedId, decimals, enabled);
        emit CollateralConfigured(token, feedId, decimals, enabled);
    }

    function depositCollateral(address token, uint256 amount) external nonReentrant {
        if (!collateral[token].enabled) revert InvalidCollateral();
        _receive(token, msg.sender, amount);
        balances[token][msg.sender] += amount;
        emit CollateralDeposited(token, msg.sender, amount);
    }

    function withdrawCollateral(address token, uint256 amount) external nonReentrant {
        if (amount > balances[token][msg.sender]) revert InsufficientBalance();
        balances[token][msg.sender] -= amount;
        _send(token, amount);
        emit CollateralWithdrawn(token, msg.sender, amount);
    }

    function fundLiquidity(address token, uint256 amount) external onlyOwner nonReentrant {
        if (!collateral[token].enabled) revert InvalidCollateral();
        _receive(token, msg.sender, amount);
        availableLiquidity[token] += amount;
        emit LiquidityFunded(token, amount);
    }

    function withdrawLiquidity(address token, uint256 amount) external onlyOwner nonReentrant {
        if (amount > availableLiquidity[token]) revert InsufficientLiquidity();
        availableLiquidity[token] -= amount;
        _send(token, amount);
        emit LiquidityWithdrawn(token, amount);
    }

    function withdrawPlatformFees(address token, uint256 amount) external onlyOwner nonReentrant {
        if (amount > platformFees[token]) revert InsufficientBalance();
        platformFees[token] -= amount;
        _send(token, amount);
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
        if (reservedProfit > availableLiquidity[token]) revert InsufficientLiquidity();
        // Reuse free collateral, pulling only the remainder from the trader who called the DEX.
        uint256 balance = balances[token][trader];
        if (amount > balance) {
            uint256 shortfall = amount - balance;
            _receive(token, trader, shortfall);
            emit CollateralDeposited(token, trader, shortfall);
            balance = amount;
        }
        balances[token][trader] = balance - amount;
        availableLiquidity[token] -= reservedProfit;
        positions[id] = CollateralPosition(token, amount, reservedProfit, 0);
        emit CollateralLocked(id, token, trader, amount, usdMargin);
    }

    /// @dev Uses the entry conversion ratio. Crediting balances keeps settlement independent of ERC20 transfers.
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
        availableLiquidity[token] += amount + position.reservedProfit - tokenPayout - tokenFee;
        platformFees[token] += tokenFee;
        balances[token][trader] += tokenPayout;
        position.payout = tokenPayout;
        emit CollateralSettled(id, token, trader, tokenPayout, tokenFee);
        return true;
    }

    function _receive(address token, address from, uint256 amount) private {
        if (amount == 0) revert InvalidAmount();
        IERC20 asset = IERC20(token);
        uint256 beforeBalance = asset.balanceOf(address(this));
        asset.safeTransferFrom(from, address(this), amount);
        if (asset.balanceOf(address(this)) != beforeBalance + amount) revert UnsupportedTransfer();
    }

    function _send(address token, uint256 amount) private {
        if (amount == 0) revert InvalidAmount();
        IERC20 asset = IERC20(token);
        uint256 beforeBalance = asset.balanceOf(address(this));
        uint256 beforeRecipientBalance = asset.balanceOf(msg.sender);
        asset.safeTransfer(msg.sender, amount);
        if (
            asset.balanceOf(address(this)) != beforeBalance - amount
                || asset.balanceOf(msg.sender) != beforeRecipientBalance + amount
        ) revert UnsupportedTransfer();
    }
}
