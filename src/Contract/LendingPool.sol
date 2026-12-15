// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {ILendingPool} from "../Interface/ILendingPool.sol";

contract LendingPool is ILendingPool, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable WETHToken;
    IERC20 public immutable USDCToken;
    AggregatorV3Interface public immutable wethUsdPriceFeed;

    uint256 public totalLiquiditySupplied;

    uint256 private constant PRECISION = 1e18;
    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10;
    uint256 private constant USDC_DECIMAL_SCALER = 1e12;
    uint256 private constant ORACLE_STALE_TIMEOUT = 1 hours;

    uint256 private constant LIQUIDATION_THRESHOLD = 0.8e18;
    uint256 private constant LIQUIDATION_BONUS = 0.05e18;
    uint256 private constant MAX_CLOSE_FACTOR = 0.5e18;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;

    mapping(address => uint256) private liquiditySupplied;
    mapping(address => uint256) private collateralDeposited;
    mapping(address => uint256) private debtBorrowed;

    constructor(address weth, address usdc, address priceFeedAddress) {
        if (weth == address(0) || usdc == address(0) || priceFeedAddress == address(0)) {
            revert LendingPool_InvalidAddress();
        }

        WETHToken = IERC20(weth);
        USDCToken = IERC20(usdc);
        wethUsdPriceFeed = AggregatorV3Interface(priceFeedAddress);
    }

    function supplyLiquidity(uint256 amount) external override nonReentrant {
        _revertIfAmountIsZero(amount);

        liquiditySupplied[msg.sender] += amount;
        totalLiquiditySupplied += amount;
        USDCToken.safeTransferFrom(msg.sender, address(this), amount);

        emit LiquiditySupplied(msg.sender, amount);
    }

    function withdrawLiquidity(uint256 amount) external override nonReentrant {
        _revertIfAmountIsZero(amount);
        if (liquiditySupplied[msg.sender] < amount) {
            revert LendingPool_InvalidAmount();
        }
        if (USDCToken.balanceOf(address(this)) < amount) {
            revert LendingPool_InsufficientLiquidity();
        }

        liquiditySupplied[msg.sender] -= amount;
        totalLiquiditySupplied -= amount;
        USDCToken.safeTransfer(msg.sender, amount);

        emit LiquidityWithdrawn(msg.sender, amount);
    }

    function depositCollateral(uint256 amount) external override nonReentrant {
        _depositCollateral(msg.sender, amount);
    }

    function withdrawCollateral(uint256 amount) external override nonReentrant {
        _revertIfAmountIsZero(amount);
        if (collateralDeposited[msg.sender] < amount) {
            revert LendingPool_InsufficientCollateral();
        }

        collateralDeposited[msg.sender] -= amount;
        _revertIfHealthFactorIsBroken(msg.sender);
        WETHToken.safeTransfer(msg.sender, amount);

        emit CollateralWithdrawn(msg.sender, amount);
    }

    function borrow(uint256 amount) external override nonReentrant {
        _borrow(msg.sender, amount);
    }

    function repay(uint256 amount) external override nonReentrant {
        _revertIfAmountIsZero(amount);
        uint256 debt = debtBorrowed[msg.sender];
        if (debt == 0 || amount > debt) {
            revert LendingPool_InvalidAmount();
        }

        debtBorrowed[msg.sender] = debt - amount;
        USDCToken.safeTransferFrom(msg.sender, address(this), amount);

        emit Repaid(msg.sender, amount);
    }

    function depositCollateralAndBorrow(uint256 collateralAmount, uint256 borrowAmount) external override nonReentrant {
        _depositCollateral(msg.sender, collateralAmount);
        _borrow(msg.sender, borrowAmount);
    }

    function liquidate(address borrower, uint256 debtToCover) external override nonReentrant {
        _revertIfAmountIsZero(debtToCover);

        uint256 startingHealthFactor = _getHealthFactor(borrower);
        if (startingHealthFactor >= MIN_HEALTH_FACTOR) {
            revert LendingPool_HealthFactorOk();
        }

        uint256 borrowerDebt = debtBorrowed[borrower];
        uint256 maxLiquidatableDebt = (borrowerDebt * MAX_CLOSE_FACTOR) / PRECISION;
        if (debtToCover > maxLiquidatableDebt) {
            revert LendingPool_ExceedsMaxLiquidation();
        }

        uint256 debtValueInUsd = debtToCover * USDC_DECIMAL_SCALER;
        uint256 baseCollateral = (debtValueInUsd * PRECISION) / _getLatestWethPrice();
        uint256 collateralToSeize = baseCollateral + ((baseCollateral * LIQUIDATION_BONUS) / PRECISION);
        if (collateralToSeize > collateralDeposited[borrower]) {
            revert LendingPool_InsufficientCollateral();
        }

        debtBorrowed[borrower] = borrowerDebt - debtToCover;
        collateralDeposited[borrower] -= collateralToSeize;
        USDCToken.safeTransferFrom(msg.sender, address(this), debtToCover);
        WETHToken.safeTransfer(msg.sender, collateralToSeize);

        uint256 endingHealthFactor = _getHealthFactor(borrower);
        if (endingHealthFactor <= startingHealthFactor) {
            revert LendingPool_HealthFactorNotImproved(endingHealthFactor);
        }

        emit Liquidated(borrower, msg.sender, debtToCover, collateralToSeize);
    }

    function getHealthFactor(address user) external view override returns (uint256) {
        return _getHealthFactor(user);
    }

    function getCollateralValueInUsd(address user) public view override returns (uint256) {
        uint256 wethAmount = collateralDeposited[user];
        return (wethAmount * _getLatestWethPrice()) / PRECISION;
    }

    function getUserAccountData(address user)
        external
        view
        override
        returns (
            uint256 totalCollateralDeposited,
            uint256 totalDebtBorrowed,
            uint256 availableBorrowsInUsd,
            uint256 healthFactor
        )
    {
        totalCollateralDeposited = collateralDeposited[user];
        totalDebtBorrowed = debtBorrowed[user];
        healthFactor = _getHealthFactor(user);

        uint256 maxBorrowUsd = (getCollateralValueInUsd(user) * LIQUIDATION_THRESHOLD) / PRECISION;
        uint256 currentDebtUsd = totalDebtBorrowed * USDC_DECIMAL_SCALER;
        availableBorrowsInUsd = maxBorrowUsd > currentDebtUsd ? maxBorrowUsd - currentDebtUsd : 0;
    }

    function _depositCollateral(address borrower, uint256 amount) private {
        _revertIfAmountIsZero(amount);

        collateralDeposited[borrower] += amount;
        WETHToken.safeTransferFrom(borrower, address(this), amount);

        emit CollateralDeposited(borrower, amount);
    }

    function _borrow(address borrower, uint256 amount) private {
        _revertIfAmountIsZero(amount);
        if (USDCToken.balanceOf(address(this)) < amount) {
            revert LendingPool_PoolDoesNotHaveEnoughCash();
        }

        debtBorrowed[borrower] += amount;
        _revertIfHealthFactorIsBroken(borrower);
        USDCToken.safeTransfer(borrower, amount);

        emit Borrowed(borrower, amount);
    }

    function _revertIfAmountIsZero(uint256 amount) private pure {
        if (amount == 0) {
            revert LendingPool_AmountMustBeMoreThanZero();
        }
    }

    function _revertIfHealthFactorIsBroken(address borrower) private view {
        uint256 healthFactor = _getHealthFactor(borrower);
        if (healthFactor < MIN_HEALTH_FACTOR) {
            revert LendingPool_HealthFactorBroken(healthFactor);
        }
    }

    function _getHealthFactor(address user) private view returns (uint256) {
        uint256 debtInUsd = debtBorrowed[user] * USDC_DECIMAL_SCALER;
        if (debtInUsd == 0) {
            return type(uint256).max;
        }

        uint256 collateralAdjustedForThreshold = (getCollateralValueInUsd(user) * LIQUIDATION_THRESHOLD) / PRECISION;
        return (collateralAdjustedForThreshold * PRECISION) / debtInUsd;
    }

    function _getLatestWethPrice() private view returns (uint256) {
        (, int256 price,, uint256 updatedAt,) = wethUsdPriceFeed.latestRoundData();
        if (
            price <= 0 || updatedAt == 0 || updatedAt > block.timestamp
                || block.timestamp - updatedAt > ORACLE_STALE_TIMEOUT
        ) {
            revert LendingPool_StaleOraclePrice();
        }

        return uint256(price) * ADDITIONAL_FEED_PRECISION;
    }
}
