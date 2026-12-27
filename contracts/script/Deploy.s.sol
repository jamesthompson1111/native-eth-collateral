// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Pristine v1 deployment — SEPOLIA TESTNET ONLY.
/// @dev Refuses to broadcast on any chain other than Sepolia (11155111). The deployer
///      key is a fresh testnet-only key held outside this repo (see REALITY.md).
///      Deploys labeled test tokens, the MOCK swap adapter (simulated liquidity),
///      the factory, and one demonstration vault with the production-shaped
///      parameters (five-year lockout, 3% staking rate, 7-day exit delay).
///      The deployer is the demo vault's borrower and the fee recipient.
contract Deploy is Script {
    uint256 internal constant SEPOLIA = 11155111;

    function run() external {
        require(block.chainid == SEPOLIA, "Deploy: Sepolia only");
        address deployer = msg.sender;

        vm.startBroadcast();

        TestToken usdc = new TestToken("Pristine Test USDC (Sepolia)", "tUSDC", 6);
        TestToken wbtc = new TestToken("Pristine Test WBTC (Sepolia)", "tWBTC", 8);
        TestToken wsol = new TestToken("Pristine Test WSOL (Sepolia)", "tWSOL", 9);

        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26); // ETH $2,000 reference
        adapter.setRate(address(wbtc), 5e29); // BTC $100,000 reference
        adapter.setRate(address(wsol), 1e26); // SOL $200 reference
        usdc.mint(address(adapter), 100_000_000e6);
        wbtc.mint(address(adapter), 100_000e8);
        wsol.mint(address(adapter), 10_000_000e9);

        PristineFactory factory = new PristineFactory(deployer, adapter);
        // No vault-wide lockout (superseded Dec 26, 2026): the lockout is a
        // priced term of each borrower-posted offer, in years.
        address vaultAddr = factory.createVault(deployer, 300, 7 days);
        factory.setVaultToken(payable(vaultAddr), address(usdc), true);
        factory.setVaultToken(payable(vaultAddr), address(wbtc), true);
        factory.setVaultToken(payable(vaultAddr), address(wsol), true);

        vm.stopBroadcast();

        console.log("chainId:        ", block.chainid);
        console.log("tUSDC:          ", address(usdc));
        console.log("tWBTC:          ", address(wbtc));
        console.log("tWSOL:          ", address(wsol));
        console.log("MockSwapAdapter:", address(adapter));
        console.log("Factory:        ", address(factory));
        console.log("DemoVault:      ", vaultAddr);
    }
}
