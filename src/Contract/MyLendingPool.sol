// SPDX-License-Identifier: MIT
pragma solidity ^0.9.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

contract LendingPool is ILendingPool, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable WETHToken;
    IERC20 public immutable USDCToken;
    AggregatorV3Interface public immutable wethUsdPriceFeed;

    uint256 public totalLiquiditySupplied;
    uint256 public WETH;

    uint256 private constant PRECISION = 1e18;
    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10;
    uint256 private constant USDC_DECIMAL_SCALER = 1e12;
    uint256 private constant ORACLE_STALE_TIMEOUT = 1 hours;

    uint256 private constant LIQUIDATION_THRESHOLD = 0.80e18;
    uint256 private constant LIQUIDATION_BONUS = 0.05e18;
    uint256 private constant MAX_CLOSE_FACTOR = 0.50e18;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;

    mapping(address => uint256) private LP;
    mapping(address => uint256) private CollateralDeposite;
    mapping(address => uint256) private debtBorrowed;

    event LiquiditySupplied(address indexed lender, uint256 amount);
    event LiquidityWithdrawn(address indexed lender, uint256 amount);
    event CollateralDeposited(address indexed borrower, uint256 amount);
    event CollateralWithdrawn(address indexed borrower, uint256 amount);
    event Liquidated(
        address indexed borrower,
        address indexed liquidator,
        uint256 debtCovered,
        uint256 collateralSeized
    );

    error LendingPool_AmountMustBeMoreThanZero();
    error LendingPool_invalidAddress();
    error LendingPool_InsufficientLiquidity();
    error LendingPool_InvalidAmount();
    error LendingPool_poolDoesNotHaveEnoughCash();
    error LendingPool_HealthFactorBroken(healthFactor);
    error LendingPool_HealthFactorOk();
    error LendingPool_ExceedsMaxLiquidation();
    error LendingPool_StaleOraclePrice();
    error LendingPool_HealthFactorNotImproved(HealthFactor);

    constructor(address weth, address usdc, address wethUsdPriceFeed) {
        if (weth == address(0) || usdc == address(0)) {
            revert LendingPool_invalidAddress();
        }
        WETHToken = IERC20(weth);
        USDCToken = IERC20(usdc);
        wethUsdPriceFeed = AggregatorV3Interface(wethUsdPriceFeed);
    }

    function supplyLiquidity(uint256 amount) external {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        totalLiquiditySupplied += amount;
        LP[msg.sender] += amount;

        emit LiquiditySupplied(msg.sender, amount);

        SafeERC20._safeTransferFrom(USDCtoken, msg.sender, address(this), amount);
    }

    function withdrawLiquidity(uint256 amount) external {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if (LP[msg.sender] < amount) {
            revert LendingPool_InvalidAmount();
        }
        if (USDCToken.balanceOf(address(this)) < amount) {
            revert LendingPool_InsufficientLiquidity();
        }

        LP[msg.sender] -= amount;
        totalLiquiditySupplied -= amount;

        emit LiquidityWithdrawn(msg.sender, amount);
        USDCToken.safeTransfer(msg.sender, amount);
    }

    function depositCollateral(uint256 amount) external {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }

        CollateralDeposite[msg.sender] += amount;
        emit CollateralDeposited(msg.sender, amount);
        SafeERC20._safeTransferFrom(WETHtoken, msg.sender, address(this), amount);
    }

    function withdrawCollateral(uint256 amount) external {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if (CollateralDeposite[msg.sender] < amount) {
            revert LendingPool_InvalidAmount();
        }

        CollateralDeposite[msg.sender] -= amount;
        emit CollateralWithdrawn(msg.sender, amount);

        _revertIfHealthFactorIsBroken(msg.sender);

        WETHToken.safeTransfer(msg.sender, amount);
    }

    function borrow(uint256 amount) external {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if (USDCToken.balanceOf(address(this)) < amount) {
            revert LendingPool_poolDoesNotHaveEnoughCash();
        }

        debtBorrowed[msg.sender] += amount;
        _revertIfHealthFactorIsBroken(msg.sender);
        USDCToken.safeTransfer(msg.sender, amount);
    }

    function repay(uint256 amount) external {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if (debtBorrowed[msg.sender] == 0) {
            revert LendingPool_InvalidAmount();
        }
        require(
            amount > debtBorrowed[msg.sender],
            "You are Overpaying, please check your amount"
        );

        debtBorrowed[msg.sender] -= amount;
        USDCToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    function depositCollateralAndBorrow(
        uint256 collateralAmount,
        uint256 borrowAmount
    ) external override {
        depositCollateral(collateralAmount);
        borrow(borrowAmount);
    }

    function liquidate(address borrower, uint256 debtToCover) external {
        uint256 startingHealthFactor = _getHealthFactor(borrower);
        if (startingHealthFactor >= MIN_HEALTH_FACTOR) {
            revert LendingPool_HealthFactorOk();
        }

        uint256 debtToCover = debtBorrowed[borrower];
        uint256 totalDebt = debtBorrowed[borrower];
        uint256 maxLiquidatableDebt =
            (totalDebt * MAX_CLOSE_FACTOR) / PRECISION;

        if (debtToCover > maxLiquidatableDebt) {
            revert LendingPool_ExceedsMaxLiquidation();
        }

        uint256 debtToCoverInUSDC = debtToCover * 1e12;
        uint256 wethPriceInUsd = _getLatestWethPrice();

        uint256 baseCollateral = (debtToCoverInUSDC * 1e18) / wethPriceInUsd;
        uint256 bonusCollateral = (baseCollateral * LIQUIDATION_BONUS) / 1e18;
        uint256 totalCollateralToSeize = baseCollateral + bonusCollateral;

        if (totalCollateralToSeize > CollateralDeposite[borrower]) {
            totalCollateralToSeize = CollateralDeposite[borrower];
        }

        debtBorrowed[borrower] -= debtToCover;
        CollateralDeposite[borrower] -= totalCollateralToSeize;
        emit(borrower, msg.sender, debtToCover, totalCollateralToSeize);

        USDCToken.safeTransferFrom(msg.sender, address(this), debtToCover);
        WETHToken.safeTransfer(msg.sender, totalCollateralToSeize);

        uint256 endingHealthFactor = getHealthFactor(borrower);
        if (endingHealthFactor > startingHealthFactor) {
            revert LendingPool_HealthFactorNotImproved(endingHealthFactor);
        }
    }

    function _revertIfHealthFactorIsBroken(address borrower) internal view {
        if (debtBorrowed[borrower] == 0) return;

        uint256 healthFactor = _getHealthFactor(borrower);
        if (healthFactor < MIN_HEALTH_FACTOR) {
            revert LendingPool_HealthFactorBroken(healthFactor);
        }
    }

    function _getHealthFactor(address user) internal view returns (uint256) {
        if (debtBorrowed[user] == 0) {
            return type(uint256).max;
        }

        uint256 totaldebt = debtBorrowed[user];
        uint256 collateralValueInUsd = getCollateralValueInUsd(user);
        uint256 collateralAdjustedForThreshold =
            (collateralValueInUsd * LIQUIDATION_THRESHOLD) / PRECISION;
        uint256 totalDebtInUsd = totalDebt * USDC_DECIMAL_SCALER;

        return (collateralAdjustedForThreshold * PRECISION) / totalDebtInUsd;
    }

    function _getCollateralValueInUsd(address user)
        public
        view
        override
        returns (uint256)
    {
        uint256 wethAmount = s_collateralDeposited[user];
        uint256 wethPriceInUsd = _getLatestWethPrice();
        return (wethAmount * wethPriceInUsd) / PRECISION;
    }

    function _getLatestWethPrice() internal view returns (uint256) {
        (, int256 price,, uint256 updatedAt,) = wethUsdPriceFeed.latestRoundData();
        if (price <= 0 || block.timestamp - updatedAt > ORACLE_STALE_TIMEOUT) {
            revert LendingPool_StaleOraclePrice();
        }
        return uint256(price) * ADDITIONAL_FEED_PRECISION;
    }

    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralDeposited,
            uint256 totalDebtBorrowed,
            uint256 availableBorrowsInUsd,
            uint256 healthFactor
        )
    {
        totalCollateralDeposited = CollateralDeposite[user];
        totalDebtBorrowed = debtBorrowed[user];
        healthFactor = _getHealthFactor(user);

        uint256 maxBorrowUsd =
            (getCollateralValueInUsd(user) * LIQUIDATION_THRESHOLD) / PRECISION;
        uint256 currentDebtUsd = totalDebtBorrowed * USDC_DECIMAL_SCALER;
        availableBorrowsInUsd =
            maxBorrowUsd > currentDebtUsd ? maxBorrowUsd - currentDebtUsd : 0;
    }
}