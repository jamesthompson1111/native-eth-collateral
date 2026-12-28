// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {SsvStakingManager} from "../../src/SsvStakingManager.sol";
import {IStakingManager} from "../../src/interfaces/IStakingManager.sol";
import {PristineVault} from "../../src/PristineVault.sol";
import {StakingManager} from "../../src/StakingManager.sol";
import {MockSSVNetwork} from "../../src/mocks/MockSSVNetwork.sol";
import {MockBeaconDeposit} from "../../src/mocks/MockBeaconDeposit.sol";
import {MockWithdrawalPrecompile} from "../../src/mocks/MockWithdrawalPrecompile.sol";
import {MockSwapAdapter} from "../../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../../src/tokens/TestToken.sol";

/// @notice REGRESSION suite for the SSV-manager panel findings
///         (VERIFICATION-CASH.md #3, #4, #7, #9k, #9m, #9n). Each test is
///         the corresponding Phase-1 PoC scenario converted to assert the
///         FIXED behavior.
contract VerifySsvTest is Test {
    address internal vaultEoa = address(0xBEEF1);
    address internal borrower = address(0xB0B);
    address internal lender = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);
    address internal stranger = address(0x57A9);
    MockSSVNetwork internal ssv;
    MockBeaconDeposit internal beaconDeposit;
    MockWithdrawalPrecompile internal precompile;
    SsvStakingManager internal manager;
    uint256 internal constant RUNWAY_BLOCKS = 1_296_000;
    uint256 internal constant SEED = 0.05 ether;

    function setUp() public {
        ssv = new MockSSVNetwork();
        ssv.setNetworkFee(3_530_000_000);
        for (uint64 i = 1; i <= 4; i++) ssv.setOperatorFee(i, 1_770_000_000);
        beaconDeposit = new MockBeaconDeposit();
        precompile = new MockWithdrawalPrecompile();
        manager = new SsvStakingManager();
        manager.configure(address(ssv), address(ssv), address(beaconDeposit), address(precompile), _ops(), 35 days, RUNWAY_BLOCKS);
        manager.setVault(vaultEoa);
        vm.deal(vaultEoa, 10_000 ether);
        vm.deal(address(this), 10_000 ether);
        vm.deal(stranger, 100 ether);
    }
    function _ops() internal pure returns (uint64[] memory ids) { ids = new uint64[](4); ids[0]=1; ids[1]=2; ids[2]=3; ids[3]=4; }
    function _pk(uint8 t) internal pure returns (bytes memory pk) { pk = new bytes(48); for (uint256 i=0;i<48;i++) pk[i]=bytes1(t); }
    function _sig(uint8 t) internal pure returns (bytes memory s) { s = new bytes(96); for (uint256 i=0;i<96;i++) s[i]=bytes1(t); }
    function _provision(uint8 t, uint256 amount) internal { manager.provisionValidator(_pk(t), bytes("shares"), _sig(t), amount); }
    function _stake(uint256 a) internal returns (uint256) { vm.prank(vaultEoa); return manager.stake{value: a}(a); }
    function _deliver(uint256 a) internal { (bool ok,) = address(manager).call{value: a}(""); require(ok); }
    /// @dev Reconciliation is vault/owner-only since the Wonder Full C-2
    ///      fix (Dec 28, 2026); attributions are driven as the vault.
    function _reconcile(uint256 pid, uint256 a) internal { vm.prank(vaultEoa); manager.reconcileArrival(pid, a); }

    // F3 (FIXED, extended by the Wonder Full C-2 fix, Dec 28, 2026):
    // attribution is no longer permissionless at all — a stranger's
    // reconcile reverts; the vault's own dust attribution is just a
    // partial attribution against the recorded expectation; and the
    // real sweep still reconciles on top of the dust, completing for
    // its real principal. Nothing is stranded.
    function testF3_DustAttributionCannotCloseExit_RealSweepStillLands() public {
        _provision(0x41, 32 ether); manager.seedRunway{value: SEED}();
        _stake(32 ether);
        vm.prank(vaultEoa); manager.requestExit(0);
        // ATTACKER sends 1 wei and tries to attribute it: reverts — only
        // the vault or the owner may reconcile (C-2).
        vm.deal(stranger, 1 ether);
        vm.prank(stranger); (bool ok,) = address(manager).call{value: 1 wei}(""); assertTrue(ok);
        vm.prank(stranger);
        vm.expectRevert(SsvStakingManager.OnlyVaultOrOwner.selector);
        manager.reconcileArrival(0, 1 wei);
        // The VAULT attributes the dust: a partial attribution only.
        _reconcile(0, 1 wei);
        assertFalse(manager.exitReady(0)); // NOT ready
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.ExitNotArrived.selector);
        manager.completeExit(0); // cannot complete on dust
        // The real 32 ETH sweep arrives and reconciles ON TOP of the dust.
        _deliver(32 ether);
        _reconcile(0, 32 ether);
        assertTrue(manager.exitReady(0));
        uint256 before = vaultEoa.balance;
        vm.prank(vaultEoa); (uint256 pp, uint256 rp) = manager.completeExit(0);
        assertEq(pp, 32 ether); // full principal, not 1 wei
        assertEq(rp, 1 wei); // the attacker's dust is the only "excess"
        assertEq(vaultEoa.balance - before, 32 ether + 1 wei);
        (,, IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Completed));
        assertEq(manager.unattributedBalance(), 0); // nothing stranded
    }

    // F3 consequence (FIXED): ETH arriving with NO matching expectation
    // (a late sweep for a completed position) stays visible as
    // unattributed and is recoverable to the vault — never silently stuck.
    function testF3b_LateSweepRecoverableNotStranded() public {
        _provision(0x48, 32 ether); manager.seedRunway{value: SEED}();
        _stake(32 ether);
        vm.prank(vaultEoa); manager.requestExit(0);
        _deliver(32 ether);
        _reconcile(0, 32 ether);
        vm.prank(vaultEoa); manager.completeExit(0);
        // A late 5 ETH sweep for the completed position has no expectation.
        _deliver(5 ether);
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.NothingToReconcile.selector);
        manager.reconcileArrival(0, 5 ether);
        assertEq(manager.unattributedBalance(), 5 ether); // visible, accounted
        uint256 before = vaultEoa.balance;
        vm.prank(vaultEoa);
        uint256 recovered = manager.recoverStranded();
        assertEq(recovered, 5 ether);
        assertEq(vaultEoa.balance - before, 5 ether); // back with the vault
        assertEq(manager.unattributedBalance(), 0);
    }

    // F3 deep-slash path: a real but heavily short sweep (below the 90%
    // completion floor) completes only when the VAULT attests it is final
    // via acceptShortExit — permissionless reconciliation alone never does.
    function testF3c_DeepShortSweepNeedsVaultAttestation() public {
        _provision(0x49, 32 ether); manager.seedRunway{value: SEED}();
        _stake(32 ether);
        vm.prank(vaultEoa); manager.requestExit(0);
        _deliver(20 ether); // 62.5% of expectation — real money, below the floor
        _reconcile(0, 20 ether);
        assertFalse(manager.exitReady(0));
        vm.prank(vaultEoa); manager.acceptShortExit(0); // vault attests finality
        assertTrue(manager.exitReady(0));
        vm.prank(vaultEoa); (uint256 pp, uint256 rp) = manager.completeExit(0);
        assertEq(pp, 20 ether); // pays what arrived, as before
        assertEq(rp, 0);
    }

    // F4 (FIXED): the slot's signed amount binds the deposit — stake must
    // match the provisioned slot exactly, in size and in credentials.
    function testF4_SlotAmountBindsStake() public {
        _provision(0x42, 32 ether); manager.seedRunway{value: SEED}();
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.SlotAmountMismatch.selector);
        manager.stake{value: 96 ether}(96 ether); // the PoC's oversized stake
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.SlotAmountMismatch.selector);
        manager.stake{value: 33 ether}(33 ether); // and the non-tranche size
        uint256 pid = _stake(32 ether); // exactly the signed amount works
        (uint256 principal,,,) = manager.getPosition(pid);
        assertEq(principal, 32 ether);
        (bytes memory pk,, uint256 amt,) = beaconDeposit.getDeposit(0);
        assertEq(pk, _pk(0x42)); assertEq(amt, 32 ether); // deposit matches the slot
    }

    // F7a (FIXED): the floor is protected in both directions — a fresh
    // 32 ETH position has no surplus and cannot harvest, while a position
    // WITH surplus above the floor (33 ETH) can harvest exactly that
    // surplus, and then no more.
    function testF7a_SurplusAboveFloorHarvestable_FloorProtected() public {
        _provision(0x44, 32 ether); manager.seedRunway{value: SEED}();
        _stake(32 ether);
        vm.expectRevert(SsvStakingManager.HarvestTooLarge.selector);
        manager.requestHarvest{value: 1}(0, 1_000_000_000); // nothing above the floor

        _provision(0x4A, 33 ether);
        uint256 pid = _stake(33 ether);
        manager.requestHarvest{value: 1}(pid, 1_000_000_000); // the 1 ETH surplus: allowed
        _deliver(1 ether);
        _reconcile(pid, 1 ether);
        assertEq(manager.pendingRewards(pid), 1 ether);
        // The surplus is spent: a second harvest would touch the floor.
        vm.expectRevert(SsvStakingManager.HarvestTooLarge.selector);
        manager.requestHarvest{value: 1}(pid, 1_000_000_000);
    }
    // F7b (FIXED): past harvests LOWER the remaining headroom instead of
    // raising it — after harvesting 32 ETH from a 64 ETH position, the
    // position is at its floor and no further harvest is possible (the old
    // bound, principal + harvestedRewards, would have allowed 64 more).
    function testF7b_PastHarvestsLowerTheLimit() public {
        _provision(0x45, 64 ether); manager.seedRunway{value: SEED}();
        _stake(64 ether);
        manager.requestHarvest{value: 1}(0, 32_000_000_000); // 32 ETH — the full above-floor surplus
        _deliver(32 ether);
        _reconcile(0, 32 ether);
        assertEq(manager.pendingRewards(0), 32 ether);
        vm.expectRevert(SsvStakingManager.HarvestTooLarge.selector);
        manager.requestHarvest{value: 1}(0, 1_000_000_000); // any more would dip below the floor
    }

    // F9k(ii) (FIXED): a combined sweep satisfies the in-flight harvest
    // FIRST and the remainder completes the exit — no permanent lockup.
    function testF9k_CombinedSweepClearsHarvestAndCompletesExit() public {
        _provision(0x46, 64 ether); manager.seedRunway{value: SEED}();
        _stake(64 ether);
        manager.requestHarvest{value: 1}(0, 1_000_000_000); // 1 ETH harvest in flight
        vm.prank(vaultEoa); manager.requestExit(0);
        _deliver(65 ether); // ONE combined sweep: 64 principal + the 1 ETH harvest
        _reconcile(0, 65 ether);
        assertTrue(manager.exitReady(0));
        uint256 before = vaultEoa.balance;
        vm.prank(vaultEoa); (uint256 pp, uint256 rp) = manager.completeExit(0); // no longer blocked
        assertEq(pp, 64 ether);
        assertEq(rp, 1 ether); // the harvest, paid as rewards
        assertEq(vaultEoa.balance - before, 65 ether);
        (,, IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Completed));
    }
    // F9k(i): the exit-retry path exists but is vault/owner-only — the
    // verification pass found "no permissionless retry" accurate and "no
    // retry" wrong; no change was made. Kept as a guard of that behavior.
    function testF9k2_ExitRetryNotPermissionless() public {
        _provision(0x47, 32 ether); manager.seedRunway{value: SEED}();
        _stake(32 ether);
        vm.prank(vaultEoa); manager.requestExit(0); // pool empty -> 7002 trigger silently skipped
        assertEq(precompile.requestCount(), 0);
        vm.prank(stranger); vm.expectRevert(SsvStakingManager.OnlyVaultOrOwner.selector);
        manager.triggerExitEip7002(0);
    }

    // F9m (FIXED): with the SSV manager wired in, a deposit that forms a
    // tranche before any DKG slot exists no longer reverts — the tranche
    // stays liquid, and auto-staking resumes once a slot is provisioned
    // (for the exact chunk the vault forms).
    function testF9m_DepositWithoutSlotStaysLiquidThenStakes() public {
        SsvStakingManager m = new SsvStakingManager();
        m.configure(address(ssv), address(ssv), address(beaconDeposit), address(precompile), _ops(), 35 days, RUNWAY_BLOCKS);
        TestToken usdc = new TestToken("tUSDC", "tUSDC", 6);
        MockSwapAdapter ad = new MockSwapAdapter(); ad.setRate(address(usdc), 5e26);
        PristineVault v = new PristineVault(borrower, feeRecipient, address(this), ad, IStakingManager(address(m)));
        m.setVault(address(v));
        vm.deal(borrower, 200 ether);
        vm.prank(borrower); v.deposit{value: 32 ether}(); // no slot: succeeds, stays liquid
        assertEq(v.liquidEth(), 32 ether);
        assertEq(m.positionCount(), 0);
        // Provision a slot for the 64 ETH chunk the next deposit will form
        // (32 already liquid + 32 new), and staking resumes on its own.
        m.provisionValidator(_pk(0x4B), bytes("shares"), _sig(0x4B), 64 ether);
        vm.prank(borrower); v.deposit{value: 32 ether}();
        assertEq(m.positionCount(), 1);
        assertEq(m.totalLockedPrincipal(), 64 ether);
        assertEq(v.liquidEth(), 0);
    }

    // F9n (FIXED): the SSV fee recipient is the MANAGER, and EL rewards
    // forwarded through it are skimmed by the staking spread — the net
    // lands in the vault, the spread with the vault's fee recipient.
    function testF9n_ElRewardsForwardedNetOfSpread() public {
        assertEq(ssv.feeRecipientOf(address(manager)), address(manager)); // not the vault

        // A real vault wired to a fresh SSV manager (seam type, as in the
        // main suite) so the spread rate and fee recipient are the vault's.
        SsvStakingManager m = new SsvStakingManager();
        m.configure(address(ssv), address(ssv), address(beaconDeposit), address(precompile), _ops(), 35 days, RUNWAY_BLOCKS);
        TestToken usdc = new TestToken("tUSDC", "tUSDC", 6);
        MockSwapAdapter ad = new MockSwapAdapter(); ad.setRate(address(usdc), 5e26);
        PristineVault v = new PristineVault(borrower, feeRecipient, address(this), ad, IStakingManager(address(m)));
        m.setVault(address(v));
        assertEq(ssv.feeRecipientOf(address(m)), address(m));
        // An EL reward of 2 ETH lands on the manager (plain ETH arrival).
        _deliverTo(m, 2 ether);
        uint256 feeBefore = feeRecipient.balance;
        uint256 spread = m.forwardElRewards(2 ether);
        assertEq(spread, 0.2 ether); // 10% of EL yield, per _forwardSpread mechanics
        assertEq(feeRecipient.balance - feeBefore, 0.2 ether);
        assertEq(v.liquidEth(), 1.8 ether); // net stays as vault collateral
        assertEq(m.unattributedBalance(), 0);
    }
    function _deliverTo(SsvStakingManager m, uint256 a) internal { (bool ok,) = address(m).call{value: a}(""); require(ok); }
}
