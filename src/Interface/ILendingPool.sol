// SPDX-License-Identifier: MIT
pragma solidity ^0.9.0;

interface ILendingPool {
    
    error LendingPool_AmountMustBeMoreThanZero();
    error LendingPool_invalidAddress();
    error LendingPool_InsufficientLiquidity();
    error LendingPool_InvalidAmount();
    error LendingPool_poolDoesNotHaveEnoughCash();
    error LendingPool_HealthFactorBroken(healthFactor);
    error LendingPool_HealthFactorOk();
    error LendingPool_ExceedsMaxLiquidation();
    error LendingPool_StaleOraclePrice();


    event LiquiditySupplied(address indexed lender, uint256 amount);
    event LiquidityWithdrawn(address indexed lender, uint256 amount);
    event CollateralDeposited(address indexed borrower, uint256 amount);
    event CollateralWithdrawn(address indexed borrower, uint256 amount);
    event Borrowed(address indexed borrower, uint256 amount);
    event Repaid(address indexed borrower, uint256 amount);
    event Liquidated(
        address indexed borrower,
        address indexed liquidator,
        uint256 debtCovered,
        uint256 collateralSeized
    );


    function supplyLiquidity(uint256 amount) external;

    function withdrawLiquidity(uint256 amount) external;

    function depositCollateral(uint256 amount) external;

    function withdrawCollateral(uint256 amount) external;

    function borrow(uint256 amount) external;

    function repay(uint256 amount) external;

    function depositCollateralAndBorrow(uint256 collateralAmount, uint256 borrowAmount) external;

   function liquidate(address borrower, uint256 debtToCover) external;

   function _getHealthFactor(address user) external view returns (uint256);

   function _getCollateralValueInUsd(address user) external view returns (uint256);

    function getUserAccountData(address user)
        external
        view
        returns (
            uint256 totalCollateralDeposited,
            uint256 totalDebtBorrowed,
            uint256 availableBorrowsInUsd,
            uint256 healthFactor
        );
}