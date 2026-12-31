// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {TradingSessionMarket} from "./TradingSessionMarket.sol";
import {CoinMarginVault} from "./CoinMarginVault.sol";

import "lib/pyth-sdk-solidity/PythStructs.sol";
import "lib/pyth-sdk-solidity/IPyth.sol";
import "lib/openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";

interface IppUSDC {
    function mint(address to, uint256 amount) external;
    function burn(address from, uint256 amount) external;
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function decimals() external view returns (uint8);
}

contract PerpDex is TradingSessionMarket {
    IPyth public pyth;
    ERC20 public usdc;
    IppUSDC public ppUSDC; // LP token

    address public owner;
    CoinMarginVault public immutable coinMarginVault;

    modifier onlyOwner() {
        require(msg.sender == owner, "Not admin");
        _;
    }

    uint256 public constant ONE = 1e18;

    uint256 public constant PLATFORM_FEE_BPS = 150; // 1.5% of realized profit
    uint256 public constant LP_FEE_BPS = 200; // 2% of realized profit
    uint256 public constant WINNING_FEE_BPS = PLATFORM_FEE_BPS + LP_FEE_BPS; // 3.5% total
    uint256 public constant SPREAD_BPS = 0;
    uint256 public constant MAINTENANCE_MARGIN_RATIO = 0;
    uint256 public constant LIQUIDATION_REWARD_RATIO = 0;

    uint256 public constant MAX_DAILY_FUNDING_BPS = 0; // Disabled funding
    uint256 public constant FUNDING_MAX_PER_SEC = 0; // Disabled funding

    // Profit ratios use 18 decimals: 1e18 = 100% profit on position margin.
    uint256 public constant DEFAULT_MAX_TP = 5e18; // 500%
    uint256 public constant MAX_PNL_RATIO = DEFAULT_MAX_TP; // Backwards-compatible alias

    struct Position {
        bytes32 id;
        string pairs;
        bool isLong;
        uint256 margin;
        uint256 leverage;
        uint256 size;
        uint256 entryPrice;
        bytes32 pythTokenId;
        bool isClosed;
        uint256 closePrice;
        uint256 payout;
        uint256 liquidationPrice;
        uint256 fees;
        int256 fundingEntry;
        uint256 takeProfit;
        uint256 stopLoss;
    }

    struct PairFunding {
        uint256 oiLong; // Open long notional: sum of margin * leverage
        uint256 oiShort; // Open short notional: sum of margin * leverage
        int256 growth;
        uint256 lastUpdate;
    }

    struct PairInfo {
        string name;
        bytes32 pythTokenId;
        bool active;
        uint256 liquidityRatio; // Relative weight of LP capital allocated to this pair
        uint256 maxPositionSize; // Max size per position in USDC (e.g., 5000e6 = 5000 USDC)
        uint256 minLeverage; // Minimum leverage allowed (e.g., 2 = 2x)
        uint256 maxLeverage; // Maximum leverage allowed (e.g., 100 = 100x)
        uint256 maxTP; // Maximum gross profit as a ratio of margin (1e18 = 100%)
        uint256 availableLiquidity; // Remaining margin capacity, calculated by the pair getters
        uint256 usedLiquidity; // Total open long + short margin in collateral units
    }

    struct OpenMargins {
        uint256 longMargin;
        uint256 shortMargin;
    }

    mapping(string => OpenMargins) private pairOpenMargins;
    mapping(address => Position[]) public positions;
    mapping(address => string) public username;
    mapping(string => address) public usernameTaken;
    mapping(string => PairFunding) public pairFunding;
    mapping(string => PairInfo) private _pairInfo;
    mapping(string => bool) public pairPaused;

    string[] private pairNames;
    address[] public allUsers;

    uint256 public totalOpenMargin; // USDC margin held by this DEX
    uint256 public totalLiquidityRatio; // Sum of all pair liquidity allocation weights

    // USDC pool exposure. Coin-M reservations are held by the collateral vault.
    uint256 public totalWorstCaseProfit;
    mapping(bytes32 => uint256) public positionWorstCaseProfit;

    uint256 public constant MAX_DRAWDOWN_BPS = 3_000; // 30%
    uint256 public constant BPS = 10_000;
    bool public tradingPaused;
    uint256 public latestLiquiditySnapshot;
    uint256 public lastLiquiditySnapshotTimestamp;

    // Secondary Vault (Fee Vault) - serves as backup for main vault
    uint256 public totalSecondaryShares;
    mapping(address => uint256) public secondaryShares;
    uint256 public secondaryVaultBalance; // Accumulated fees

    // Main Vault PnL Tracking
    int256 public vaultTotalPnL; // Cumulative vault profit/loss
    uint256 public vaultTotalProfit; // Total profit earned by vault
    uint256 public vaultTotalLoss; // Total loss taken by vault
    mapping(address => bool) private knownUser;

    event OpenPosition(
        bytes32 indexed id,
        address indexed user,
        string pairs,
        bool isLong,
        uint256 margin,
        uint256 leverage,
        uint256 size,
        uint256 entryPrice,
        bytes32 pythTokenId,
        uint256 liquidationPrice,
        uint256 fees,
        uint256 takeProfit,
        uint256 stopLoss
    );

    event ClosePosition(
        bytes32 indexed id,
        address indexed user,
        uint256 closePrice,
        uint256 payout,
        uint256 closeFee,
        string status
    );

    event RegisterUser(address indexed userAddress, string username);
    event FundingUpdated(
        string pairs,
        int256 newGrowth,
        uint256 oiLong,
        uint256 oiShort,
        uint256 timestamp
    );
    event PairAdded(string name, bytes32 pythTokenId);
    event PairStatus(string name, bool active);
    event PairPaused(string name, bool paused);
    event OwnershipTransferred(
        address indexed oldOwner,
        address indexed newOwner
    );
    event AllPositionsClosed(address indexed admin, uint256 timestamp);
    event LPDeposit(address indexed user, uint256 amount, uint256 shares);
    event LPWithdraw(address indexed user, uint256 amount, uint256 shares);
    event StakingDebug(
        address indexed user,
        string action,
        uint256 amount,
        uint256 shares,
        uint256 totalSupply,
        uint256 tvl,
        uint256 userPercentage
    );
    event TPSLModified(
        bytes32 indexed positionId,
        address indexed user,
        uint256 newTakeProfit,
        uint256 newStopLoss
    );
    event TPSLValidated(
        bytes32 indexed positionId,
        address indexed user,
        uint256 currentPrice,
        uint256 takeProfit,
        uint256 stopLoss,
        bool isLong,
        string action
    );
    event FeeCollected(
        bytes32 indexed positionId,
        address indexed user,
        uint256 feeAmount
    );
    event ProfitFeeSplit(bytes32 indexed positionId, uint256 platformFee, uint256 liquidityFee);
    event SecondaryVaultDeposit(
        address indexed user,
        uint256 amount,
        uint256 shares
    );
    event SecondaryVaultWithdraw(
        address indexed user,
        uint256 amount,
        uint256 shares
    );
    event VaultBackupUsed(uint256 amount, uint256 timestamp);
    event SLExecutedByLiquidationBot(
        bytes32 indexed positionId,
        address indexed user,
        address indexed liquidator,
        uint256 slPrice,
        uint256 payout,
        string reason
    );
    event LiquiditySnapshot(uint256 poolValue, uint256 timestamp);
    event TradingPaused(uint256 poolValue, uint256 drawdownThreshold);
    event TradingResumed(address indexed admin);

    constructor(address _usdc, address _pyth, address _ppUSDC) {
        _initialize(_usdc, _pyth, _ppUSDC, msg.sender);
        coinMarginVault = new CoinMarginVault(false);
    }

    function _initialize(
        address _usdc,
        address _pyth,
        address _ppUSDC,
        address initialOwner
    ) internal {
        require(
            _usdc != address(0) && _pyth != address(0) && _ppUSDC != address(0),
            "Invalid address"
        );
        require(initialOwner != address(0), "Invalid owner");
        usdc = ERC20(_usdc);
        pyth = IPyth(_pyth);
        ppUSDC = IppUSDC(_ppUSDC);
        owner = initialOwner;
        emit OwnershipTransferred(address(0), initialOwner);
    }

    receive() external payable {}

    modifier whenTradingActive() {
        require(!tradingPaused, "Trading paused");
        _;
    }

    function _addPair(
        string memory pairs,
        bytes32 pythTokenId,
        uint256 liquidityRatio,
        uint256 maxPositionSize,
        uint256 minLeverage,
        uint256 maxLeverage,
        uint256 maxTP
    ) internal {
        _validatePairMaxTP(maxTP);
        _pairInfo[pairs] = PairInfo(
            pairs,
            pythTokenId,
            true,
            liquidityRatio,
            maxPositionSize,
            minLeverage,
            maxLeverage,
            maxTP,
            0,
            0
        );
        pairNames.push(pairs);
        totalLiquidityRatio += liquidityRatio; // Add to total ratio sum
        emit PairAdded(pairs, pythTokenId);
        emit PairStatus(pairs, true);
    }

    // ------------------------------------------------------------------
    // Register Username
    // ------------------------------------------------------------------
    function registerUsername(string calldata newName) external {
        require(bytes(newName).length > 0, "Empty username");
        require(usernameTaken[newName] == address(0), "Name already used");

        string memory oldName = username[msg.sender];

        // If user already had a username, free it
        if (bytes(oldName).length > 0) {
            usernameTaken[oldName] = address(0);
        }
        _trackUser(msg.sender);

        // Assign new username
        username[msg.sender] = newName;
        usernameTaken[newName] = msg.sender;

        emit RegisterUser(msg.sender, newName);
    }

    // ------------------------------------------------------------------
    // LP POOL
    // ------------------------------------------------------------------

    function getPoolValue() public view returns (uint256) {
        uint256 contractBalance = usdc.balanceOf(address(this));
        
        // Subtract reserved amounts (trader margins + secondary vault)
        uint256 reserved = totalOpenMargin + secondaryVaultBalance;
        
        if (contractBalance <= reserved) {
            return 0; // Pool is empty or negative
        }
        
        // For now, use simple calculation without PnL tracking
        // This represents the actual USDC available to LPs
        return contractBalance - reserved;
    }

    // Alternative function that includes PnL (for future use)
    function getPoolValueWithPnL() public view returns (uint256) {
        uint256 basePoolValue = getPoolValue();
        
        // Add/subtract unrealized PnL from vault perspective
        if (vaultTotalPnL >= 0) {
            return basePoolValue + uint256(vaultTotalPnL);
        } else {
            uint256 loss = uint256(-vaultTotalPnL);
            return basePoolValue > loss ? basePoolValue - loss : 0;
        }
    }

    function getppUSDCPrice() external view returns (uint256) {
        uint256 totalSupply = ppUSDC.totalSupply();
        if (totalSupply == 0) return ONE; // 1:1 ratio for first deposit
        
        uint256 poolValue = getPoolValue();
        if (poolValue == 0) return 0; // Pool is empty
        
        // Return a WAD price independent of collateral and LP-token decimals.
        return
            (poolValue * (10 ** ppUSDC.decimals()) * ONE) /
            (totalSupply * (10 ** usdc.decimals()));
    }

    /**
     * @notice Returns the current USDC value of an address's LP stake.
     * @dev user value = (user ppUSDC / total minted ppUSDC) * total LP
     *      staking. Multiplication is performed before division to preserve
     *      precision. This is a current value, not historical deposits.
     */
    function getUserLPStakingValue(address user) public view returns (uint256) {
        uint256 lpShares = ppUSDC.balanceOf(user);
        uint256 totalMintedppUSDC = ppUSDC.totalSupply();

        if (lpShares == 0 || totalMintedppUSDC == 0) return 0;
        return (lpShares * getPoolValue()) / totalMintedppUSDC;
    }

    /// @notice Backwards-compatible alias for getUserLPStakingValue.
    function getUserLPValue(address user) external view returns (uint256) {
        return getUserLPStakingValue(user);
    }

    // Helper function to calculate how much ppUSDC user would get for a deposit
    function calculateDepositShares(uint256 depositAmount) external view returns (uint256) {
        (uint256 shares,) = _quoteLpDeposit(depositAmount);
        return shares;
    }

    function _quoteLpDeposit(uint256 amount) internal view returns (uint256 shares, uint256 poolValue) {
        require(amount > 0, "Amount must be > 0");
        uint256 supply = ppUSDC.totalSupply();
        poolValue = getPoolValue();
        if (supply == 0) return (_initialLpShares(amount), poolValue);
        require(poolValue > 0, "Pool has no value");
        shares = (amount * supply) / poolValue;
    }

    // Helper function to calculate how much USDC user would get for burning ppUSDC
    function calculateWithdrawAmount(uint256 ppUSDCAmount) external view returns (uint256) {
        require(ppUSDCAmount > 0, "Amount must be > 0");
        
        uint256 totalSupply = ppUSDC.totalSupply();
        require(totalSupply > 0, "No ppUSDC in circulation");
        
        uint256 currentTVL = getPoolValue();
        require(currentTVL > 0, "Pool has no value");
        
        return (ppUSDCAmount * currentTVL) / totalSupply;
    }

    function depositLP(uint256 amount) external {
        (uint256 ppUSDCToMint, uint256 currentTVL) = _quoteLpDeposit(amount);

        require(ppUSDCToMint > 0, "Shares must be > 0");

        // Transfer USDC from user to contract
        require(
            usdc.transferFrom(msg.sender, address(this), amount),
            "Transfer failed"
        );

        // Mint ppUSDC tokens to user
        ppUSDC.mint(msg.sender, ppUSDCToMint);

        // Set a baseline when the pool first receives liquidity. Subsequent
        // snapshots are intentionally keeper-triggered once per day.
        if (latestLiquiditySnapshot == 0) {
            _recordLiquiditySnapshot(getPoolValue());
        }

        // Calculate user's new percentage
        uint256 newTotalSupply = ppUSDC.totalSupply();
        uint256 userPercentage = (ppUSDCToMint * 10000) / newTotalSupply;

        emit LPDeposit(msg.sender, amount, ppUSDCToMint);
        emit StakingDebug(
            msg.sender,
            "deposit",
            amount,
            ppUSDCToMint,
            newTotalSupply,
            currentTVL + amount,
            userPercentage
        );
    }

    function withdrawLP(uint256 ppUSDCAmount) external {
        require(ppUSDCAmount > 0, "Amount must be > 0");
        
        uint256 userBalance = ppUSDC.balanceOf(msg.sender);
        require(userBalance >= ppUSDCAmount, "Insufficient ppUSDC");

        uint256 totalSupply = ppUSDC.totalSupply();
        require(totalSupply > 0, "No ppUSDC in circulation");
        
        uint256 currentTVL = getPoolValue();
        require(currentTVL > 0, "Pool has no value");
        
        // Calculate USDC to return: USDC_to_return = (ppUSDC_to_burn * current_TVL) / total_ppUSDC_supply
        uint256 usdcAmount = (ppUSDCAmount * currentTVL) / totalSupply;
        require(usdcAmount > 0, "Amount must be > 0");
        
        // SAFETY CHECK: Ensure withdrawal amount is reasonable
        // User should not get more USDC than their percentage of the pool
        uint256 userPercentage = (ppUSDCAmount * 10000) / totalSupply; // Basis points (10000 = 100%)
        uint256 maxExpectedUSDC = (currentTVL * userPercentage) / 10000;
        
        // Allow small rounding differences (0.1% tolerance)
        uint256 tolerance = maxExpectedUSDC / 1000;
        require(
            usdcAmount <= maxExpectedUSDC + tolerance,
            "Withdrawal amount exceeds expected share"
        );
        
        // Additional safety check: ensure contract has enough USDC
        uint256 contractBalance = usdc.balanceOf(address(this));
        require(contractBalance >= usdcAmount, "Insufficient contract balance");

        // Burn ppUSDC from user
        ppUSDC.burn(msg.sender, ppUSDCAmount);

        // Transfer USDC to user
        require(usdc.transfer(msg.sender, usdcAmount), "Transfer failed");

        emit LPWithdraw(msg.sender, usdcAmount, ppUSDCAmount);
        emit StakingDebug(
            msg.sender,
            "withdraw",
            usdcAmount,
            ppUSDCAmount,
            totalSupply - ppUSDCAmount,
            currentTVL - usdcAmount,
            userPercentage
        );
    }

    // ------------------------------------------------------------------
    // VAULT PnL TRACKING
    // ------------------------------------------------------------------
    function getVaultPnL() external view returns (int256) {
        return vaultTotalPnL;
    }

    function getVaultStats()
        external
        view
        returns (
            int256 totalPnL,
            uint256 totalProfit,
            uint256 totalLoss,
            uint256 netProfit
        )
    {
        totalPnL = vaultTotalPnL;
        totalProfit = vaultTotalProfit;
        totalLoss = vaultTotalLoss;
        netProfit = vaultTotalProfit > vaultTotalLoss
            ? vaultTotalProfit - vaultTotalLoss
            : 0;
    }

    // ------------------------------------------------------------------
    // SECONDARY VAULT (FEE VAULT) - Backup for Main Vault
    // ------------------------------------------------------------------

    function getSecondaryVaultValue() public view returns (uint256) {
        return secondaryVaultBalance;
    }

    function getSecondarySharePrice() external view returns (uint256) {
        if (totalSecondaryShares == 0) return ONE;
        return (secondaryVaultBalance * ONE) / totalSecondaryShares;
    }

    function depositSecondaryVault(uint256 amount) external onlyOwner {
        require(amount > 0, "Amount must be > 0");
        uint256 vaultBefore = secondaryVaultBalance;

        uint256 shares = (totalSecondaryShares == 0 || vaultBefore == 0)
            ? amount
            : (amount * totalSecondaryShares) / vaultBefore;

        require(shares > 0, "Shares must be > 0");

        require(
            usdc.transferFrom(msg.sender, address(this), amount),
            "Transfer failed"
        );

        secondaryShares[msg.sender] += shares;
        totalSecondaryShares += shares;
        secondaryVaultBalance += amount;

        emit SecondaryVaultDeposit(msg.sender, amount, shares);
    }

    function withdrawSecondaryVault(uint256 shares) external onlyOwner {
        require(shares > 0, "Shares must be > 0");
        uint256 userShares = secondaryShares[msg.sender];
        require(userShares >= shares, "Insufficient shares");

        uint256 vault = secondaryVaultBalance;
        require(vault > 0, "Vault empty");

        uint256 amount = (shares * vault) / totalSecondaryShares;
        require(amount > 0, "Amount must be > 0");

        secondaryShares[msg.sender] = userShares - shares;
        totalSecondaryShares -= shares;
        secondaryVaultBalance -= amount;

        require(usdc.transfer(msg.sender, amount), "Transfer failed");
        emit SecondaryVaultWithdraw(msg.sender, amount, shares);
    }

    // Use secondary vault to backup main vault in emergency
    function useSecondaryVaultBackup(uint256 amount) external onlyOwner {
        require(amount > 0, "Amount must be > 0");
        require(
            secondaryVaultBalance >= amount,
            "Insufficient secondary vault"
        );

        secondaryVaultBalance -= amount;
        // Amount stays in contract, now available for main vault

        emit VaultBackupUsed(amount, block.timestamp);
    }

    // Collect fees to secondary vault (internal function)
    function _collectFeeToSecondaryVault(
        uint256 feeAmount,
        bytes32 positionId,
        address user
    ) internal {
        if (feeAmount > 0) {
            secondaryVaultBalance += feeAmount;
            emit FeeCollected(positionId, user, feeAmount);
        }
    }

    function _initialLpShares(uint256 collateralAmount) internal view returns (uint256) {
        uint8 collateralDecimals = usdc.decimals();
        uint8 lpTokenDecimals = ppUSDC.decimals();

        if (lpTokenDecimals >= collateralDecimals) {
            return collateralAmount * (10 ** (lpTokenDecimals - collateralDecimals));
        }
        return collateralAmount / (10 ** (collateralDecimals - lpTokenDecimals));
    }

    // ------------------------------------------------------------------
    // RISK CONTROLS
    // ------------------------------------------------------------------

    /// @notice Permissionless daily snapshot for the keeper bot.
    function snapshotLiquidityPool() external returns (uint256 poolValue) {
        require(
            block.timestamp >= lastLiquiditySnapshotTimestamp + 1 days,
            "Snapshot not due"
        );
        poolValue = getPoolValue();
        _pauseIfDrawdownExceeded(poolValue);
        _recordLiquiditySnapshot(poolValue);
    }

    /// @notice Allows any caller to trip the drawdown circuit breaker early.
    function checkDrawdown() external returns (bool) {
        _pauseIfDrawdownExceeded(getPoolValue());
        return tradingPaused;
    }

    function resumeTrading() external onlyOwner {
        require(tradingPaused, "Trading active");
        tradingPaused = false;
        emit TradingResumed(msg.sender);
    }

    function getDrawdownThreshold() public view returns (uint256) {
        return (latestLiquiditySnapshot * (BPS - MAX_DRAWDOWN_BPS)) / BPS;
    }

    function getMaxWorstCaseProfit() public view returns (uint256) {
        // Reserve up to 100% of LP capital, independently of the drawdown breaker.
        return getPoolValue();
    }

    function _getMaxOpenMarginPerSide(
        PairInfo storage info,
        uint256 poolValue
    ) internal view returns (uint256) {
        if (totalLiquidityRatio == 0 || info.maxTP == 0) return 0;
        uint256 pairProfitBudget = (poolValue * info.liquidityRatio) / totalLiquidityRatio;
        return ((pairProfitBudget * ONE) / info.maxTP) / 2;
    }

    function _releasePairExposure(Position storage pos, bool coinM) internal {
        PairFunding storage pf = pairFunding[pos.pairs];
        OpenMargins storage margins = pairOpenMargins[pos.pairs];
        if (pos.isLong) {
            pf.oiLong -= pos.size;
            if (!coinM) margins.longMargin -= pos.margin;
        } else {
            pf.oiShort -= pos.size;
            if (!coinM) margins.shortMargin -= pos.margin;
        }
    }

    function _recordLiquiditySnapshot(uint256 poolValue) internal {
        latestLiquiditySnapshot = poolValue;
        lastLiquiditySnapshotTimestamp = block.timestamp;
        emit LiquiditySnapshot(poolValue, block.timestamp);
    }

    function _pauseIfDrawdownExceeded(uint256 poolValue) internal {
        uint256 snapshot = latestLiquiditySnapshot;
        if (!tradingPaused && snapshot > 0 && poolValue <= getDrawdownThreshold()) {
            tradingPaused = true;
            _pauseAllPairs();
            emit TradingPaused(poolValue, getDrawdownThreshold());
        }
    }

    function _pauseAllPairs() internal {
        for (uint256 i = 0; i < pairNames.length; i++) {
            string memory pairs = pairNames[i];
            if (!pairPaused[pairs]) {
                pairPaused[pairs] = true;
                emit PairPaused(pairs, true);
            }
        }
    }

    function _validateWorstCaseProfit(uint256 margin, uint256 maxTP) internal view {
        uint256 additionalExposure = (margin * maxTP) / ONE;
        require(
            totalWorstCaseProfit + additionalExposure <= getMaxWorstCaseProfit(),
            "Exceeds 100% worst-case loss limit"
        );
    }

    // ------------------------------------------------------------------
    // FUNDING (DISABLED - SET TO 0)
    // ------------------------------------------------------------------

    function updateFunding(string calldata pairs) public {
        _accrueFunding(pairs);
        PairFunding storage pf = pairFunding[pairs];
        emit FundingUpdated(
            pairs,
            pf.growth, // Always 0 since funding is disabled
            pf.oiLong,
            pf.oiShort,
            block.timestamp
        );
    }

    function _accrueFunding(string memory pairs) internal {
        PairFunding storage pf = pairFunding[pairs];
        
        pf.lastUpdate = block.timestamp;
        
        // Funding growth remains 0 since FUNDING_MAX_PER_SEC = 0
        // pf.growth stays unchanged (always 0 for new pairs)
    }

    // ------------------------------------------------------------------
    // ORACLE HELPERS
    // ------------------------------------------------------------------

    function _updateAndGetPythPrice(
        bytes[] calldata priceUpdateData,
        bytes32 priceId
    ) internal returns (PythStructs.Price memory) {
        _updatePythFeeds(priceUpdateData);
        return _getPythPrice(priceId);
    }

    function _updatePythFeeds(bytes[] calldata priceUpdateData) internal {
        uint256 fee = pyth.getUpdateFee(priceUpdateData);
        require(msg.value >= fee);
        pyth.updatePriceFeeds{value: fee}(priceUpdateData);
    }

    function _getPythPrice(bytes32 priceId) internal view returns (PythStructs.Price memory) {
        PythStructs.Price memory p = pyth.getPrice(priceId);
        require(p.price > 0);
        return p;
    }

    /**
     * @notice Calculate the furthest TP price allowed by a pair's profit cap.
     * @dev maxTP is an 18-decimal profit-on-margin ratio (1e18 = 100%).
     *      A short cannot earn more than leverage * margin even if price reaches
     *      zero, so its lowest representable TP is one price unit.
     */
    function _calculateMaxTakeProfitPrice(
        uint256 entryPrice,
        uint256 leverage,
        bool isLong,
        uint256 maxTP
    ) internal pure returns (uint256) {
        require(entryPrice > 0 && leverage > 0, "Invalid position");
        require(maxTP > 0, "Invalid maxTP");

        uint256 priceDelta = (entryPrice * maxTP) / (ONE * leverage);

        if (isLong) {
            return entryPrice + priceDelta;
        }

        return priceDelta >= entryPrice ? 1 : entryPrice - priceDelta;
    }

    function _validatePairMaxTP(uint256 maxTP) internal pure {
        require(maxTP > 0, "Invalid maxTP");
    }

    function _validateTakeProfitCap(
        PairInfo storage info,
        bool isLong,
        uint256 margin,
        uint256 size,
        uint256 entryPrice,
        uint256 takeProfit
    ) internal view {
        uint256 priceDifference = isLong
            ? takeProfit - entryPrice
            : entryPrice - takeProfit;
        uint256 takeProfitPnl = (size * priceDifference) / entryPrice;
        uint256 maxPnl = (margin * info.maxTP) / ONE;

        require(takeProfitPnl <= maxPnl, "TP exceeds pair maxTP");
    }

    // ------------------------------------------------------------------
    // OPEN POSITION
    // ------------------------------------------------------------------

    function setTradingSessionDelegate(address implementation) external onlyOwner {
        _configureSessions(implementation);
    }

    function openPosition(
        string calldata pairs,
        bool isLong,
        uint256 margin,
        uint256 leverage,
        bytes[] calldata priceUpdateData,
        uint256 takeProfit,
        uint256 stopLoss
    ) external payable whenTradingActive {
        CoinMarginVault.Order memory order = CoinMarginVault.Order(
            address(0), margin, 0, leverage, isLong, takeProfit, stopLoss
        );
        _openPosition(_trader(), pairs, order, priceUpdateData);
    }

    /// @notice Open with the full Coin-M margin transferred from the caller's wallet by the vault.
    function openPositionWithCollateral(string calldata pairs, CoinMarginVault.Order calldata order, bytes[] calldata priceUpdateData)
        external
        payable
        whenTradingActive
    {
        if (order.token == address(0)) revert CoinMarginVault.InvalidCollateral();
        _openPosition(msg.sender, pairs, order, priceUpdateData);
    }

    function _validatePositionSize(string calldata pairs, PairInfo storage info, uint256 margin, uint256 leverage)
        internal
        view
        returns (uint256 size)
    {
        require(margin > 0 && leverage > 0);
        require(info.active);
        require(!pairPaused[pairs], "Pair paused");
        require(leverage >= info.minLeverage, "Leverage below pair minimum");
        require(leverage <= info.maxLeverage, "Leverage exceeds pair maximum");
        size = margin * leverage;
        require(size <= info.maxPositionSize, "Position size exceeds pair limit");
    }

    function _validateUsdcLiquidity(string calldata pairs, PairInfo storage info, bool isLong, uint256 margin)
        internal
        view
    {
        uint256 poolValue = getPoolValue();
        require(poolValue > 0, "Pool is empty");
        require(totalLiquidityRatio > 0, "No pairs configured");
        _validateWorstCaseProfit(margin, info.maxTP);

        OpenMargins storage margins = pairOpenMargins[pairs];
        uint256 limit = _getMaxOpenMarginPerSide(info, poolValue);
        if (isLong) {
            require(margins.longMargin + margin <= limit, "Insufficient long liquidity");
        } else {
            require(margins.shortMargin + margin <= limit, "Insufficient short liquidity");
        }
    }

    function _trackUser(address user) internal {
        if (!knownUser[user]) {
            knownUser[user] = true;
            allUsers.push(user);
        }
    }

    function _nextPositionId(address trader) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(trader, block.timestamp, block.number, positions[trader].length));
    }

    function _openPosition(address trader, string calldata pairs, CoinMarginVault.Order memory order, bytes[] calldata priceUpdateData) internal {
        PairInfo storage info = _pairInfo[pairs];
        bool coinM = order.token != address(0);
        uint256 margin = order.amount;
        uint256 price;
        bytes32 id;
        if (coinM) {
            (bytes32 collateralFeed,, bool enabled) = coinMarginVault.collateral(order.token);
            if (!enabled) revert CoinMarginVault.InvalidCollateral();
            _updatePythFeeds(priceUpdateData);
            PythStructs.Price memory quote = pyth.getPriceNoOlderThan(collateralFeed, 60);
            if (quote.price <= 0 || quote.publishTime == 0 || quote.publishTime > block.timestamp) {
                revert CoinMarginVault.InvalidCollateral();
            }
            id = _nextPositionId(trader);
            margin = coinMarginVault.lockCollateral(id, trader, order, toUint(quote.price), quote.expo, info.maxTP);
            // A token callback must not consume this position ID through a nested USD-M open.
            require(id == _nextPositionId(trader));
            _trackUser(trader);
        }

        bool isLong = order.isLong;
        uint256 leverage = order.leverage;
        uint256 size = _validatePositionSize(pairs, info, margin, leverage);
        if (!coinM) {
            _validateUsdcLiquidity(pairs, info, isLong, margin);
            _updatePythFeeds(priceUpdateData);
        }
        price = toUint(_getPythPrice(info.pythTokenId).price);

        uint256 takeProfit = order.takeProfit;
        uint256 stopLoss = order.stopLoss;
        if (takeProfit == 0) {
            takeProfit = _calculateMaxTakeProfitPrice(price, leverage, isLong, info.maxTP);
        }
        if (isLong) {
            require(takeProfit > price, "Long TP must be above entry price");
        } else {
            require(takeProfit < price, "Short TP must be below entry price");
        }
        _validateTakeProfitCap(info, isLong, margin, size, price, takeProfit);

        if (stopLoss > 0) {
            if (isLong) require(stopLoss < price, "Long SL must be below entry price");
            else require(stopLoss > price, "Short SL must be above entry price");
            require(takeProfit != stopLoss, "TP and SL cannot be the same price");
        }

        uint256 exposure = (margin * info.maxTP) / ONE;
        if (!coinM) {
            require(usdc.transferFrom(trader, address(this), margin));
            id = _nextPositionId(trader);
            totalOpenMargin += margin;
            totalWorstCaseProfit += exposure;
            OpenMargins storage margins = pairOpenMargins[pairs];
            if (isLong) margins.longMargin += margin;
            else margins.shortMargin += margin;
        }
        positionWorstCaseProfit[id] = exposure;
        _finalizeOpenPosition(trader, id, pairs, isLong, margin, leverage, size, info.pythTokenId, 0, price, takeProfit, stopLoss);
    }

    function _validateStopLoss(bool isLong, uint256 price, uint256 takeProfit, uint256 stopLoss) internal pure {
        if (stopLoss == 0) return;
        if (isLong) {
            require(stopLoss < price, "Long SL must be below current price");
        } else {
            require(stopLoss > price, "Short SL must be above current price");
        }
        require(takeProfit != stopLoss, "TP and SL cannot be the same price");
    }

    function _finalizeOpenPosition(
        address trader,
        bytes32 id,
        string calldata pairs,
        bool isLong,
        uint256 netMargin,
        uint256 leverage,
        uint256 netSize,
        bytes32 pythTokenId,
        uint256 fees,
        uint256 signedPrice,
        uint256 tp,
        uint256 sl
    ) internal {
        _accrueFunding(pairs);

        uint256 entryPrice = applySpread(signedPrice, isLong, true);

        uint256 liquidationPrice = calculateLiquidationPrice(
            entryPrice,
            netSize,
            netMargin,
            isLong
        );

        PairFunding storage pf = pairFunding[pairs];

        positions[trader].push(
            Position(
                id,
                pairs,
                isLong,
                netMargin,
                leverage,
                netSize,
                entryPrice,
                pythTokenId,
                false,
                0,
                0,
                liquidationPrice,
                fees,
                pf.growth,
                tp,
                sl
            )
        );

        if (isLong) pf.oiLong += netSize;
        else pf.oiShort += netSize;

        emit OpenPosition(
            id,
            trader,
            pairs,
            isLong,
            netMargin,
            leverage,
            netSize,
            entryPrice,
            pythTokenId,
            liquidationPrice,
            fees,
            tp,
            sl
        );

        // Emit validation event if TP/SL were set
        if (tp > 0 || sl > 0) {
            emit TPSLValidated(id, trader, entryPrice, tp, sl, isLong, "open");
        }
    }

    // ------------------------------------------------------------------
    // MODIFY TP / SL
    // ------------------------------------------------------------------

    function _positionTrader(bytes32 positionId) private returns (address trader) {
        trader = _trader();
        if (trader != msg.sender) {
            (address token,,,) = coinMarginVault.positions(positionId);
            require(token == address(0));
        }
    }

    function modifyTpSl(
        bytes32 positionId,
        uint256 newTP,
        uint256 newSL,
        bytes[] calldata priceUpdateData
    ) external payable {
        address trader = _positionTrader(positionId);
        Position storage pos = _findOpenPosition(trader, positionId);
        uint256 currentPrice = toUint(_updateAndGetPythPrice(priceUpdateData, pos.pythTokenId).price);
        PairInfo storage info = _pairInfo[pos.pairs];

        if (newTP == 0) {
            newTP = _calculateMaxTakeProfitPrice(pos.entryPrice, pos.leverage, pos.isLong, info.maxTP);
        }
        if (pos.isLong) {
            require(newTP > currentPrice, "Long TP must be above current price");
        } else {
            require(newTP < currentPrice, "Short TP must be below current price");
        }
        _validateTakeProfitCap(info, pos.isLong, pos.margin, pos.size, pos.entryPrice, newTP);
        _validateStopLoss(pos.isLong, currentPrice, newTP, newSL);

        pos.takeProfit = newTP;
        pos.stopLoss = newSL;
        emit TPSLModified(positionId, trader, newTP, newSL);
        emit TPSLValidated(positionId, trader, currentPrice, newTP, newSL, pos.isLong, "modify");
    }

    function closePosition(
        bytes32 positionId,
        bytes[] calldata priceUpdateData
    ) external payable {
        address trader = _positionTrader(positionId);
        Position storage pos = _findOpenPosition(trader, positionId);
        require(!pairPaused[pos.pairs], "Pair paused");
        uint256 price = toUint(_updateAndGetPythPrice(priceUpdateData, pos.pythTokenId).price);
        _closePosition(trader, pos, price, "close");
    }

    function triggerTpSl(
        address user,
        bytes32 positionId,
        bytes[] calldata priceUpdateData
    ) external payable {
        Position storage pos = _findOpenPosition(user, positionId);
        require(!pairPaused[pos.pairs], "Pair paused");
        uint256 price = toUint(_updateAndGetPythPrice(priceUpdateData, pos.pythTokenId).price);
        require(_positionEquity(pos, price) > 0, "Position is liquidatable, use liquidate() function");

        uint256 closePrice;
        string memory status;
        if (_stopLossHit(pos, price)) {
            closePrice = pos.stopLoss;
            status = "sl";
        } else {
            closePrice = pos.takeProfit;
            require(closePrice > 0 && (pos.isLong ? price >= closePrice : price <= closePrice), "No TP/SL triggered");
            status = "tp";
        }
        require(_positionEquity(pos, closePrice) > 0, "TP/SL would result in liquidation, use liquidate() function");
        _closePosition(user, pos, closePrice, status);
    }

    function liquidate(
        address user,
        bytes32 positionId,
        bytes[] calldata priceUpdateData
    ) external payable {
        Position storage pos = _findOpenPosition(user, positionId);
        uint256 price = toUint(_updateAndGetPythPrice(priceUpdateData, pos.pythTokenId).price);

        if (_stopLossHit(pos, price)) {
            int256 slEquity = _positionEquity(pos, pos.stopLoss);
            if (slEquity > 0) {
                emit SLExecutedByLiquidationBot(
                    pos.id,
                    user,
                    msg.sender,
                    pos.stopLoss,
                    uint256(slEquity > int256(pos.margin) ? slEquity : int256(pos.margin)),
                    "TP/SL bot out of gas, liquidation bot executed SL"
                );
                _closePosition(user, pos, pos.stopLoss, "sl");
                return;
            }
        }

        require(!pairPaused[pos.pairs], "Pair paused");
        require(_positionEquity(pos, price) <= 0, "Not liquidatable");
        _settlePosition(user, pos, price, 0, 0, 0, "liquidate");
    }

    function _stopLossHit(Position storage pos, uint256 price) internal view returns (bool) {
        uint256 stopLoss = pos.stopLoss;
        return stopLoss > 0 && (pos.isLong ? price <= stopLoss : price >= stopLoss);
    }

    // ------------------------------------------------------------------

    // INTERNAL CLOSE LOGIC
    // ------------------------------------------------------------------

    function _closePosition(
        address user,
        Position storage pos,
        uint256 price,
        string memory status
    ) internal {
        require(!pairPaused[pos.pairs], "Pair paused");
        _accrueFunding(pos.pairs);

        int256 cappedPnl = _positionPnl(pos, price);

        if (cappedPnl > 0) {
            // Use the liability reserved at open, not the mutable pair
            // configuration, so later maxTP changes cannot increase LP risk.
            int256 maxPnl = int256(positionWorstCaseProfit[pos.id]);
            if (cappedPnl > maxPnl) cappedPnl = maxPnl;
        }

        int256 rawPayout = int256(pos.margin) + cappedPnl;
        uint256 payout = rawPayout > 0 ? uint256(rawPayout) : 0;

        // Charge only realized profit: 1.5% to the platform, 2% retained by LPs.
        uint256 closeFee = 0;
        uint256 platformFee = 0;
        if (payout > pos.margin) {
            uint256 profit = payout - pos.margin;
            closeFee = (profit * WINNING_FEE_BPS) / BPS;
            platformFee = (profit * PLATFORM_FEE_BPS) / BPS;
            payout -= closeFee;
        }

        _settlePosition(user, pos, price, payout, closeFee, platformFee, status);
    }

    function _settlePosition(
        address user,
        Position storage pos,
        uint256 price,
        uint256 payout,
        uint256 closeFee,
        uint256 platformFee,
        string memory status
    ) internal {
        pos.isClosed = true;
        pos.closePrice = price;
        pos.payout = payout;

        uint256 exposure = positionWorstCaseProfit[pos.id];
        delete positionWorstCaseProfit[pos.id];

        bool coinM = coinMarginVault.settle(pos.id, user, pos.margin, payout, platformFee);
        _releasePairExposure(pos, coinM);

        if (!coinM) _collectFeeToSecondaryVault(platformFee, pos.id, user);
        if (payout > pos.margin) emit ProfitFeeSplit(pos.id, platformFee, closeFee - platformFee);

        if (!coinM) {
            totalOpenMargin -= pos.margin;
            totalWorstCaseProfit -= exposure;

            int256 vaultPnL = int256(pos.margin) - int256(payout) - int256(platformFee);
            vaultTotalPnL += vaultPnL;
            if (vaultPnL > 0) vaultTotalProfit += uint256(vaultPnL);
            else if (vaultPnL < 0) vaultTotalLoss += uint256(-vaultPnL);

            if (payout > 0) require(usdc.transfer(user, payout));
            _pauseIfDrawdownExceeded(getPoolValue());
        }

        emit ClosePosition(pos.id, user, price, payout, closeFee, status);
    }

    // ------------------------------------------------------------------

    // ADMIN EMERGENCY CLOSE ALL
    // ------------------------------------------------------------------

    function closeAllPositions() external onlyOwner {
        for (uint256 u = 0; u < allUsers.length; u++) {
            address user = allUsers[u];
            Position[] storage userPositions = positions[user];

            for (uint256 i = 0; i < userPositions.length; i++) {
                Position storage pos = userPositions[i];

                if (!pos.isClosed && !pairPaused[pos.pairs]) {
                    PythStructs.Price memory token = pyth.getPrice(
                        pos.pythTokenId
                    );
                    if (token.price <= 0) continue;

                    uint256 price = toUint(token.price);
                    _closePosition(user, pos, price, "close");
                }
            }
        }

        emit AllPositionsClosed(msg.sender, block.timestamp);
    }

    // ------------------------------------------------------------------
    // ADMIN FUNCTIONS - Pair Configuration
    // ------------------------------------------------------------------

    error InvalidPairConfig();

    function _validatePairConfig(uint256 ratio, uint256 size, uint256 minLev, uint256 maxLev) private pure {
        if (minLev == 0 || minLev > maxLev || ratio == 0 || size == 0) revert InvalidPairConfig();
    }

    /**
     * @notice Update pair configuration (owner only)
     * @param pairs Trading pair name (e.g., "BTC_USD")
     * @param liquidityRatio Liquidity allocation weight (e.g., 10 for BTC, 5 for ETH)
     * @param maxPositionSize Max position size in USDC (e.g., 5000e6 = 5000 USDC)
     * @param minLeverage Minimum leverage allowed (e.g., 2 = 2x)
     * @param maxLeverage Maximum leverage allowed (e.g., 100 = 100x)
     */
    function updatePairConfig(
        string calldata pairs,
        uint256 liquidityRatio,
        uint256 maxPositionSize,
        uint256 minLeverage,
        uint256 maxLeverage
    ) external onlyOwner {
        PairInfo storage info = _pairInfo[pairs];
        require(bytes(info.name).length > 0, "Pair does not exist");
        _validatePairConfig(liquidityRatio, maxPositionSize, minLeverage, maxLeverage);
        _validatePairMaxTP(info.maxTP);

        // Update total ratio
        totalLiquidityRatio = totalLiquidityRatio - info.liquidityRatio + liquidityRatio;
        
        info.liquidityRatio = liquidityRatio;
        info.maxPositionSize = maxPositionSize;
        info.minLeverage = minLeverage;
        info.maxLeverage = maxLeverage;

        emit PairConfigUpdated(pairs, liquidityRatio, maxPositionSize, minLeverage, maxLeverage);
    }

    /**
     * @notice Update the maximum gross profit for a pair.
     * @param pairs Trading pair name
     * @param maxTP Maximum profit as an 18-decimal ratio of margin
     *              (1e18 = 100%, 5e18 = 500%)
     */
    function updatePairMaxTP(
        string calldata pairs,
        uint256 maxTP
    ) external onlyOwner {
        PairInfo storage info = _pairInfo[pairs];
        require(bytes(info.name).length > 0, "Pair does not exist");
        _validatePairMaxTP(maxTP);

        info.maxTP = maxTP;

        emit PairMaxTPUpdated(pairs, maxTP);
    }

    /**
     * @notice Update pair active status (owner only)
     * @param pairs Trading pair name
     * @param active True to activate, false to deactivate
     */
    function setPairActive(string calldata pairs, bool active) external onlyOwner {
        PairInfo storage info = _pairInfo[pairs];
        require(bytes(info.name).length > 0, "Pair does not exist");
        
        info.active = active;
        emit PairStatus(pairs, active);
    }

    /// @notice Freezes every trading action for one pair except TP/SL edits.
    function setPairPaused(string calldata pairs, bool paused) external onlyOwner {
        require(bytes(_pairInfo[pairs].name).length > 0, "Pair does not exist");
        pairPaused[pairs] = paused;
        emit PairPaused(pairs, paused);
    }

    /// @notice Owner emergency action to pause every configured market.
    function pauseAllPairs() external onlyOwner {
        _pauseAllPairs();
    }

    /**
     * @notice Add a new trading pair (owner only)
     * @param pairs Trading pair name
     * @param pythTokenId Pyth price feed ID
     * @param liquidityRatio Liquidity allocation weight
     * @param maxPositionSize Max position size in USDC
     * @param minLeverage Minimum leverage
     * @param maxLeverage Maximum leverage
     * @param maxTP Maximum profit ratio (1e18 = 100% of margin)
     */
    function addPair(
        string calldata pairs,
        bytes32 pythTokenId,
        uint256 liquidityRatio,
        uint256 maxPositionSize,
        uint256 minLeverage,
        uint256 maxLeverage,
        uint256 maxTP
    ) external onlyOwner {
        require(bytes(_pairInfo[pairs].name).length == 0, "Pair already exists");
        _validatePairConfig(liquidityRatio, maxPositionSize, minLeverage, maxLeverage);

        _addPair(
            pairs,
            pythTokenId,
            liquidityRatio,
            maxPositionSize,
            minLeverage,
            maxLeverage,
            maxTP
        );
    }

    event PairConfigUpdated(
        string pairs,
        uint256 liquidityRatio,
        uint256 maxPositionSize,
        uint256 minLeverage,
        uint256 maxLeverage
    );
    event PairMaxTPUpdated(string pairs, uint256 maxTP);

    // ------------------------------------------------------------------
    // HELPERS
    // ------------------------------------------------------------------

    function calculateLiquidationPrice(
        uint256 entryPrice,
        uint256 size,
        uint256 margin,
        bool isLong
    ) internal pure returns (uint256) {
        uint256 priceChange = (entryPrice * margin) / size;
        return isLong ? entryPrice - priceChange : entryPrice + priceChange;
    }

    function applySpread(
        uint256 price,
        bool isLong,
        bool isEntry
    ) internal pure returns (uint256) {
        uint256 spread = (price * SPREAD_BPS) / 10000;
        if (isEntry) return isLong ? price + spread : price - spread;
        return isLong ? price - spread : price + spread;
    }

    function toUint(int64 x) internal pure returns (uint256) {
        require(x >= 0);
        return uint256(int256(x));
    }

    function _findOpenPosition(address user, bytes32 id) internal view returns (Position storage pos) {
        Position[] storage userPositions = positions[user];
        for (uint256 i = 0; i < userPositions.length; i++) {
            pos = userPositions[i];
            if (pos.id == id && !pos.isClosed) return pos;
        }
        revert("Position not found");
    }

    function _positionPnl(Position storage pos, uint256 price) internal view returns (int256) {
        int256 change = int256(price) - int256(pos.entryPrice);
        if (!pos.isLong) change = -change;
        return (int256(pos.size) * change) / int256(pos.entryPrice);
    }

    function _positionEquity(Position storage pos, uint256 price) internal view returns (int256) {
        return int256(pos.margin) + _positionPnl(pos, price);
    }

    // Position equity is denominated in six-decimal USD units.
    function getPositionEquity(address user, bytes32 positionId, uint256 currentPrice)
        external
        view
        returns (int256 equity, bool isLiquidatable)
    {
        equity = _positionEquity(_findOpenPosition(user, positionId), currentPrice);
        isLiquidatable = equity <= 0;
    }

    function getppUSDCAddress() external view returns (address) {
        return address(ppUSDC);
    }

    function getUSDCAddress() external view returns (address) {
        return address(usdc);
    }

    /// @notice Pair configuration with available liquidity calculated from current LP capital.
    function pairInfo(string memory pairs) public view returns (PairInfo memory info) {
        info = _pairInfo[pairs];
        uint256 longMargin;
        uint256 shortMargin;
        (,, longMargin, shortMargin,,,, info.availableLiquidity) = getAvailableLiquidity(pairs);
        info.usedLiquidity = longMargin + shortMargin;
    }

    function allPairs(uint256 index) external view returns (PairInfo memory) {
        return pairInfo(pairNames[index]);
    }

    /// @notice Open interest statistics in leveraged notional collateral units.
    function getOpenInterest(string calldata pairs)
        external view returns (uint256 longOI, uint256 shortOI, uint256 totalOI)
    {
        PairFunding storage pf = pairFunding[pairs];
        longOI = pf.oiLong;
        shortOI = pf.oiShort;
        totalOI = longOI + shortOI;
    }

    /**
     * @notice Available Liquidity derived from the pair's allocation weight and maxTP.
     * @param pairs Trading pair name (e.g., "BTC_USD")
     * @return allocatedLiquidity Current LP capital allocated to this pair
     * @return maxMarginPerSide Maximum open margin per side at the current pair maxTP
     * @return currentLongMargin Current open long margin
     * @return currentShortMargin Current open short margin
     * @return availableLongLiquidity Additional long margin, capped by global profit capacity
     * @return availableShortLiquidity Additional short margin, capped by global profit capacity
     * @return maxPositionSize Maximum leveraged notional size per position
     * @return availableLiquidity Combined remaining margin capacity, capped by global profit capacity
     */
    function getAvailableLiquidity(string memory pairs)
        public
        view
        returns (
            uint256 allocatedLiquidity,
            uint256 maxMarginPerSide,
            uint256 currentLongMargin,
            uint256 currentShortMargin,
            uint256 availableLongLiquidity,
            uint256 availableShortLiquidity,
            uint256 maxPositionSize,
            uint256 availableLiquidity
        )
    {
        PairInfo storage info = _pairInfo[pairs];
        OpenMargins storage margins = pairOpenMargins[pairs];
        
        uint256 poolValue = getPoolValue();
        
        allocatedLiquidity = totalLiquidityRatio > 0 ? (poolValue * info.liquidityRatio) / totalLiquidityRatio : 0;
        maxMarginPerSide = _getMaxOpenMarginPerSide(info, poolValue);
        
        currentLongMargin = margins.longMargin;
        currentShortMargin = margins.shortMargin;
        
        availableLongLiquidity = maxMarginPerSide > currentLongMargin ? maxMarginPerSide - currentLongMargin : 0;
        availableShortLiquidity = maxMarginPerSide > currentShortMargin ? maxMarginPerSide - currentShortMargin : 0;

        uint256 remainingProfit = poolValue > totalWorstCaseProfit ? poolValue - totalWorstCaseProfit : 0;
        uint256 availableMargin = info.maxTP > 0 ? (remainingProfit * ONE) / info.maxTP : 0;
        if (availableLongLiquidity > availableMargin) availableLongLiquidity = availableMargin;
        if (availableShortLiquidity > availableMargin) availableShortLiquidity = availableMargin;
        availableLiquidity = availableLongLiquidity + availableShortLiquidity;
        if (availableLiquidity > availableMargin) availableLiquidity = availableMargin;
        
        maxPositionSize = info.maxPositionSize;
    }

}
