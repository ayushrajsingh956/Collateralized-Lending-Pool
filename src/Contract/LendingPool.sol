// SPDX-License-Identifier: MIT
pragma solidity ^0.9.0;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

contract LendingPool {
    using SafeERC20 for IERC20;

    IERC20 public immutable WETHToken;
    IERC20 public immutable USDCToken;

    uint256 public totalLiquiditySupplied;
    uint256 public WETH;
    mapping (address => uint256) public LP;


    error LendingPool_AmountMustBeMoreThanZero();
    error LendingPool_invalidAddress();


    constructor(address weth, address usdc) {
        if(weth == address(0) || usdc == address(0)){
            revert LendingPool_invalidAddress();
        }
        WETHToken = IERC20(weth);
        USDCToken = IERC20(usdc);
    }

    function supplyLiquidity(uint256 amount) external{
        if(amount == 0){
            revert LendingPool_AmountMustBeMoreThanZero();
        }
        totalLiquiditySupplied += amount;
        LP[msg.sender] += amount;

        SafeERC20._safeTransferFrom(USDCtoken, msg.sender, address(this), amount);
    }

    function withdrawLiquidity(uint256 amount) external{

    }

    

}