// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.13;

import {Test} from "forge-std/Test.sol";
import {AMM} from "../src/AMM.sol";

contract CounterTest is Test {
    AMM public amm;
    address tokenA = makeAddr("tokenA");
    address tokenB = makeAddr("tokenB");
}
