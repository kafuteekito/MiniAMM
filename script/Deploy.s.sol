// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";

/// @title Deploys two test tokens and a MiniAMM pool, and seeds it with 1,000,000 A / 4,000,000 B
/// @notice For a local Anvil node (or a testnet). Example with Anvil's first, pre-unlocked dev account:
///
///     anvil
///     forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
///         --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
contract Deploy is Script {
    function run() external returns (MiniAMM pool, MockERC20 tokenA, MockERC20 tokenB) {
        vm.startBroadcast();
        address me = msg.sender;

        tokenA = new MockERC20("Token A", "TKA");
        tokenB = new MockERC20("Token B", "TKB");
        pool = new MiniAMM(tokenA, tokenB);

        tokenA.mint(me, 10_000_000);
        tokenB.mint(me, 40_000_000);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        pool.addLiquidity(1_000_000, 4_000_000, 0);

        vm.stopBroadcast();

        console.log("tokenA :", address(tokenA));
        console.log("tokenB :", address(tokenB));
        console.log("pool   :", address(pool));
        console.log("you    :", me);
        console.log("reserves:", pool.reserveA(), pool.reserveB());
        console.log("your LP shares:", pool.balanceOf(me));
    }
}
