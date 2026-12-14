// SPDX-License-Identifier: MIT
pragma solidity ^0.9.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract LendingPool {
    using SafeERC20 for IERC20;

    IERC20 public immutable WETHToken;
    IERC20 public immutable USDCToken;
    AggregatorV3Interface public immutable wethUsdPriceFeed;

    uint256 public totalLiquiditySupplied;
    uint256 public WETH;

    uint256 private constant LIQUIDATION_THRESHOLD = 0.80e18;
    uint256 private constant LIQUIDATION_BONUS = 0.05e18;
    uint256 private constant MAX_CLOSE_FACTOR = 0.50e18;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;

    mapping (address => uint256) private LP;
    mapping (address => uint256) private CollateralDeposite;
    mapping(address => uint256) private debtBorrowed;


    event LiquiditySupplied(address indexed lender, uint256 amount);
    event LiquidityWithdrawn(address indexed lender, uint256 amount);
    event CollateralDeposited(address indexed borrower, uint256 amount);
    event CollateralWithdrawn(address indexed borrower, uint256 amount);


    error LendingPool_AmountMustBeMoreThanZero();
    error LendingPool_invalidAddress();
    error LendingPool_InsufficientLiquidity();
    error LendingPool_InvalidAmount();
    error LendingPool_poolDoesNotHaveEnoughCash();
    error LendingPool_HealthFactorBroken(healthFactor);
    error LendingPool_HealthFactorOk();
    error LendingPool_ExceedsMaxLiquidation();
    error LendingPool_StaleOraclePrice();


    constructor(address weth, address usdc,address wethUsdPriceFeed) {
        if(weth == address(0) || usdc == address(0)){
            revert LendingPool_invalidAddress();
        }
        WETHToken = IERC20(weth);
        USDCToken = IERC20(usdc);
        wethUsdPriceFeed = AggregatorV3Interface(wethUsdPriceFeed);
    }

    function supplyLiquidity(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        totalLiquiditySupplied += amount;
        LP[msg.sender] += amount;

        emit LiquiditySupplied(msg.sender, amount);

        SafeERC20._safeTransferFrom(USDCtoken, msg.sender, address(this), amount);
    }

    function withdrawLiquidity(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if(LP[msg.sender] < amount){
            revert LendingPool_InvalidAmount();
        }
        if (USDCToken.balanceOf(address(this)) < amount) {
            revert LendingPool_InsufficientLiquidity();
        }

        LP[msg.sender] -= amount;
        totalLiquiditySupplied -=amount;

        emit LiquidityWithdrawn(msg.sender, amount);

        //SafeERC20.safeTransfer(USDCToken,msg.sender, amount);
        USDCToken.safeTransfer(msg.sender, amount);
    }

    function depositCollateral(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }

        CollateralDeposite[msg.sender] += amount;
        emit CollateralDeposited(msg.sender, amount);
        SafeERC20._safeTransferFrom(WETHtoken, msg.sender, address(this), amount);
    }

    function withdrawCollateral(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if(CollateralDeposite[msg.sender] < amount){
            revert LendingPool_InvalidAmount();
        }

        CollateralDeposite[msg.sender] -= amount;
        emit CollateralWithdrawn(msg.sender, amount);

        _revertIfHealthFactorIsBroken(msg.sender);

        WETHToken.safeTransfer(msg.sender, amount);
    }

    function borrow(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if(USDCToken.balanceOf(address(this)) < amount){
            revert LendingPool_poolDoesNotHaveEnoughCash();
        }

        debtBorrowed[msg.sender] += amount;
        _revertIfHealthFactorIsBroken(msg.sender);
        USDCToken.safeTransfer(msg.sender, amount);
    }

    function repay(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        if (debtBorrowed[msg.sender] == 0) {
            revert LendingPool_InvalidAmount();
        }
        require(amount > debtBorrowed[msg.sender],"You are Overpaying, please check your amount");

        debtBorrowed[msg.sender] -= amount;
        USDCToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    function depositCollateralAndBorrow(uint256 collateralAmount, uint256 borrowAmount) external override{
        depositCollateral(collateralAmount);
        borrow(borrowAmount);
    }

    function liquidate(address borrower, uint256 debtToCover) external{
        uint256 startingHealthFactor = _getHealthFactor(borrower);
        if(startingHealthFactor >= 1e18){
            revert LendingPool_HealthFactorOk();
        }
    }

    function _revertIfHealthFactorIsBroken(address borrower) internal view {
        if (debtBorrowed[borrower] == 0) return;

        uint256 healthFactor = _getHealthFactor(borrower);
        if (healthFactor < MIN_HEALTH_FACTOR) {
            revert LendingPool_HealthFactorBroken(healthFactor);
        }
    }

    function _getHealthFactor(address user) internal view returns (uint256){
        if (debtBorrowed[user] == 0){
            return type(uint256).max;
        }
        uint256 totaldebt = debtBorrowed[user];
        uint256 collateralValueInUsd = getCollateralValueInUsd(user);
        uint256 collateralAdjustedForThreshold = (collateralValueInUsd * LIQUIDATION_THRESHOLD) /PRECISION;
        uint256 totalDebtInUsd = totalDebt * USDC_DECIMAL_SCALER; // Scale 1e6 USDC to 1e18

        return (collateralAdjustedForThreshold * PRECISION) / totalDebtInUsd;
    }

    function _getCollateralValueInUsd(address user) public view override returns (uint256) {
        uint256 wethAmount = s_collateralDeposited[user]; 
        uint256 wethPriceInUsd = _getLatestWethPrice();  
        return (wethAmount * wethPriceInUsd) / PRECISION;
    }

    function _getLatestWethPrice() internal view returns (uint256) {
        (, int256 price, , uint256 updatedAt, ) = wethUsdPriceFeed.latestRoundData();
        if (price <= 0 || block.timestamp - updatedAt > ORACLE_STALE_TIMEOUT) {
            revert LendingPool_StaleOraclePrice();
        }
        return uint256(price) * ADDITIONAL_FEED_PRECISION;
    }


}