// SPDX-License-Identifier: MIT
pragma solidity ^0.9.0;


contract LendingPool {
    uint256 public totalLiquidity;
    mapping (address => uint256) public LP;


    function supplyLiquidity(uint256 amount) external{
        totalLiquidity += amount;
        LP[msg.sender] += amount;
    }

}