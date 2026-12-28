// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {SsvStakingManager} from "../src/SsvStakingManager.sol";
import {SsvManagerConfig} from "../src/VaultDeployer.sol";
import {ISwapAdapter} from "../src/interfaces/ISwapAdapter.sol";
import {MockSSVNetwork} from "../src/mocks/MockSSVNetwork.sol";
import {MockBeaconDeposit} from "../src/mocks/MockBeaconDeposit.sol";
import {MockWithdrawalPrecompile} from "../src/mocks/MockWithdrawalPrecompile.sol";

/// @notice Shared fixture for the suites that build vaults through the
///         factory: the factory is wired the production way (SSV wiring,
///         Dec 27, 2026) — a shared SsvStakingManager implementation whose
///         clones are initialized with the protocol SSV config, talking to
///         the labeled SSV mocks with the fee model of the Dec 27, 2026
///         research (the same figures test/SsvStakingManager.t.sol uses).
///         Suites whose subject is the escrow model's simulation
///         semantics build their vaults directly instead (see
///         test/PristineInvariant.t.sol).
abstract contract SsvFactoryFixture is Test {
    uint256 internal constant FIXTURE_NETWORK_FEE_PER_BLOCK = 3_530_000_000;
    uint256 internal constant FIXTURE_OPERATOR_FEE_PER_BLOCK = 1_770_000_000;
    uint256 internal constant FIXTURE_RUNWAY_BLOCKS = 1_296_000; // ~180 days
    uint256 internal constant FIXTURE_SEED = 0.05 ether;

    MockSSVNetwork internal fixtureSsv;
    MockBeaconDeposit internal fixtureBeaconDeposit;
    MockWithdrawalPrecompile internal fixturePrecompile;
    SsvStakingManager internal fixtureManagerImpl;

    function fixtureOperatorIds() internal pure returns (uint64[] memory ids) {
        ids = new uint64[](4);
        ids[0] = 1;
        ids[1] = 2;
        ids[2] = 3;
        ids[3] = 4;
    }

    /// @notice Deploy the mock SSV leg + implementation and return a
    ///         factory whose vaults are born with SSV manager clones.
    function makeSsvFactory(address feeRecipient, ISwapAdapter adapter) internal returns (PristineFactory) {
        fixtureSsv = new MockSSVNetwork();
        fixtureSsv.setNetworkFee(FIXTURE_NETWORK_FEE_PER_BLOCK);
        for (uint64 i = 1; i <= 4; i++) {
            fixtureSsv.setOperatorFee(i, FIXTURE_OPERATOR_FEE_PER_BLOCK);
        }
        fixtureBeaconDeposit = new MockBeaconDeposit();
        fixturePrecompile = new MockWithdrawalPrecompile();
        fixtureManagerImpl = new SsvStakingManager();
        SsvManagerConfig memory cfg = SsvManagerConfig({
            ssvNetwork: address(fixtureSsv),
            ssvViews: address(fixtureSsv),
            depositContract: address(fixtureBeaconDeposit),
            withdrawalPrecompile: address(fixturePrecompile),
            operatorIds: fixtureOperatorIds(),
            runwayBlocks: FIXTURE_RUNWAY_BLOCKS
        });
        return new PristineFactory(feeRecipient, adapter, address(fixtureManagerImpl), cfg);
    }

    function fixturePubkey(uint8 tag) internal pure returns (bytes memory pk) {
        pk = new bytes(48);
        for (uint256 i = 0; i < 48; i++) {
            pk[i] = bytes1(tag);
        }
    }

    function fixtureSignature(uint8 tag) internal pure returns (bytes memory sig) {
        sig = new bytes(96);
        for (uint256 i = 0; i < 96; i++) {
            sig[i] = bytes1(tag);
        }
    }

    function ssvManagerOf(PristineVault vault) internal view returns (SsvStakingManager) {
        return SsvStakingManager(payable(address(vault.stakingManager())));
    }

    /// @notice Enqueue a DKG validator slot on a factory-made vault's
    ///         manager. The clone's owner is the factory, so the
    ///         owner-only call is driven as the factory — the same
    ///         ownership shape a live deployment has.
    function provisionSlot(PristineFactory factory, PristineVault vault, uint8 tag, uint256 amount) internal {
        // Hoist the manager read BEFORE the prank (a getter call would
        // consume the prank and the owner-only call would run as the
        // test contract instead of the factory).
        SsvStakingManager m = ssvManagerOf(vault);
        vm.prank(address(factory));
        m.provisionValidator(fixturePubkey(tag), bytes("ssv-dkg-shares"), fixtureSignature(tag), amount);
    }

    /// @notice Seed a factory-made vault's cluster runway (owner-only on
    ///         the manager; driven as the factory, as on a live deployment).
    function seedManager(PristineFactory factory, PristineVault vault, uint256 amount) internal {
        SsvStakingManager m = ssvManagerOf(vault);
        vm.deal(address(factory), amount);
        vm.prank(address(factory));
        m.seedRunway{value: amount}();
    }

    /// @notice Simulate a beacon sweep landing on the manager and
    ///         attribute it to the position expecting it (the real flow:
    ///         proceeds arrive unattributed at the manager's 0x02
    ///         credentials). Since the Wonder Full C-2 fix (Dec 28, 2026)
    ///         reconciliation is vault/owner-only, the attribution here
    ///         is driven as the vault itself.
    function deliverArrival(PristineVault vault, uint256 positionId, uint256 amount) internal {
        SsvStakingManager m = ssvManagerOf(vault);
        (bool ok,) = address(m).call{value: amount}("");
        require(ok, "fixture: arrival delivery failed");
        vm.prank(address(vault));
        m.reconcileArrival(positionId, amount);
    }
}
