// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {SsvStakingManager} from "../src/SsvStakingManager.sol";
import {SsvManagerConfig} from "../src/VaultDeployer.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {MockSSVNetwork} from "../src/mocks/MockSSVNetwork.sol";
import {MockBeaconDeposit} from "../src/mocks/MockBeaconDeposit.sol";
import {MockWithdrawalPrecompile} from "../src/mocks/MockWithdrawalPrecompile.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Pristine v1 deployment — SEPOLIA TESTNET ONLY.
/// @dev Refuses to broadcast on any chain other than Sepolia (11155111). The deployer
///      key is a fresh testnet-only key held outside this repo (see REALITY.md).
///      Deploys labeled test tokens, the MOCK swap adapter (simulated liquidity),
///      the factory (SSV-wired: every vault's staking manager is an
///      SsvStakingManager clone), and one demonstration vault.
///
///      SSV LEG — HONEST SCOPE: there is no official SSV Network deployment
///      on Sepolia (SSV's testnet is Hoodi), so the factory's SSV wiring
///      points at this repo's own labeled SSV mocks deployed on Sepolia in
///      this same script (MockSSVNetwork as both network + views,
///      MockBeaconDeposit, MockWithdrawalPrecompile) — exactly as the swap
///      adapter is a mock. The manager's contract-to-contract calls are
///      real on-chain calls with the production selectors and snapshot
///      discipline; the SSV/beacon semantics behind them are the mocks'.
///      The fee parameters are the Dec 27, 2026 research figures the test
///      suite uses (network 0.00928 ETH/yr, operators 0.00465 ETH/yr
///      each, 4 operators, ~180 days of runway blocks).
///
///      The deployer is the demo vault's borrower. The fee recipient is
///      the Pristine wallet (FEE_RECIPIENT below) — the testnet wiring
///      matches the intended mainnet shape: all three fees (origination,
///      servicing, staking spread) route to that one address.
contract Deploy is Script {
    uint256 internal constant SEPOLIA = 11155111;
    address internal constant FEE_RECIPIENT = 0x77EfA13Fd649f658Ed7B6529eA816Ddf292bB83E;
    uint256 internal constant NETWORK_FEE_PER_BLOCK = 3_530_000_000; // wei/block
    uint256 internal constant OPERATOR_FEE_PER_BLOCK = 1_770_000_000; // wei/block
    uint256 internal constant RUNWAY_BLOCKS = 1_296_000; // ~180 days at 12s

    function run() external {
        require(block.chainid == SEPOLIA, "Deploy: Sepolia only");
        address deployer = msg.sender;

        vm.startBroadcast();

        TestToken usdc = new TestToken("Pristine Test USDC (Sepolia)", "tUSDC", 6);
        TestToken eurc = new TestToken("Pristine Test EURC (Sepolia)", "tEURC", 6);
        TestToken wbtc = new TestToken("Pristine Test WBTC (Sepolia)", "tWBTC", 8);
        TestToken wsol = new TestToken("Pristine Test WSOL (Sepolia)", "tWSOL", 9);

        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26); // ETH $2,000 reference
        adapter.setRate(address(eurc), 5.4e26); // EUR $1.08 reference
        adapter.setRate(address(wbtc), 5e29); // BTC $100,000 reference
        adapter.setRate(address(wsol), 1e26); // SOL $200 reference
        usdc.mint(address(adapter), 100_000_000e6);
        eurc.mint(address(adapter), 100_000_000e6);
        wbtc.mint(address(adapter), 100_000e8);
        wsol.mint(address(adapter), 10_000_000e9);

        // SSV leg (labeled mocks — see the header's honest-scope note).
        MockSSVNetwork ssv = new MockSSVNetwork();
        ssv.setNetworkFee(NETWORK_FEE_PER_BLOCK);
        uint64[] memory operatorIds = new uint64[](4);
        for (uint64 i = 0; i < 4; i++) {
            operatorIds[i] = i + 1;
            ssv.setOperatorFee(i + 1, OPERATOR_FEE_PER_BLOCK);
        }
        MockBeaconDeposit beaconDeposit = new MockBeaconDeposit();
        MockWithdrawalPrecompile withdrawalPrecompile = new MockWithdrawalPrecompile();
        SsvStakingManager managerImplementation = new SsvStakingManager();

        SsvManagerConfig memory ssvConfig = SsvManagerConfig({
            ssvNetwork: address(ssv),
            ssvViews: address(ssv),
            depositContract: address(beaconDeposit),
            withdrawalPrecompile: address(withdrawalPrecompile),
            operatorIds: operatorIds,
            runwayBlocks: RUNWAY_BLOCKS
        });

        PristineFactory factory = new PristineFactory(FEE_RECIPIENT, adapter, address(managerImplementation), ssvConfig);
        // No vault-wide lockout (superseded Dec 26, 2026): the lockout is a
        // priced term of each borrower-posted offer, in years. The second
        // argument is the SSV manager's expected-exit-duration ESTIMATE
        // (35 days per the Dec 27, 2026 research); it gates nothing.
        address vaultAddr = factory.createVault(deployer, 35 days);
        factory.setVaultToken(payable(vaultAddr), address(usdc), true);
        factory.setVaultToken(payable(vaultAddr), address(eurc), true);
        factory.setVaultToken(payable(vaultAddr), address(wbtc), true);
        factory.setVaultToken(payable(vaultAddr), address(wsol), true);

        vm.stopBroadcast();

        console.log("chainId:        ", block.chainid);
        console.log("tUSDC:          ", address(usdc));
        console.log("tEURC:          ", address(eurc));
        console.log("tWBTC:          ", address(wbtc));
        console.log("tWSOL:          ", address(wsol));
        console.log("MockSwapAdapter:", address(adapter));
        console.log("MockSSVNetwork: ", address(ssv));
        console.log("MockBeaconDep:  ", address(beaconDeposit));
        console.log("MockWDPrecomp:  ", address(withdrawalPrecompile));
        console.log("SSVManagerImpl: ", address(managerImplementation));
        console.log("Factory:        ", address(factory));
        console.log("DemoVault:      ", vaultAddr);
    }
}
