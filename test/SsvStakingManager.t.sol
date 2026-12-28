// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {SsvStakingManager} from "../src/SsvStakingManager.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {IStakingManager} from "../src/interfaces/IStakingManager.sol";
import {ISSVNetwork, ISSVNetworkCore} from "../src/interfaces/ISSVNetwork.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {MockSSVNetwork} from "../src/mocks/MockSSVNetwork.sol";
import {MockBeaconDeposit} from "../src/mocks/MockBeaconDeposit.sol";
import {MockWithdrawalPrecompile} from "../src/mocks/MockWithdrawalPrecompile.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Tests for the SSV staking manager: the real beacon/SSV mechanics
///         behind the vault's existing staking seam, exercised against the
///         labeled mocks (MockSSVNetwork / MockBeaconDeposit /
///         MockWithdrawalPrecompile — see REALITY.md for what they do and do
///         not model). The final test runs the full pending-call flow
///         through a REAL PristineVault wired to this manager through
///         the IStakingManager seam type the vault is written against.
contract SsvStakingManagerTest is Test {
    address internal vaultEoa = address(0xBEEF1);
    address internal borrower = address(0xB0B);
    address internal lender = address(0xA11CE);
    address internal feeRecipient = address(0xFEE);

    MockSSVNetwork internal ssv;
    MockBeaconDeposit internal beaconDeposit;
    MockWithdrawalPrecompile internal precompile;
    SsvStakingManager internal manager;

    // Fee model from the Dec 27, 2026 research: network fee 0.00928 ETH/yr
    // per validator ≈ 3.53e9 wei/block; operator default ≈ 0.00465 ETH/yr
    // ≈ 1.77e9 wei/block; 4 operators → ≈0.0279 ETH/yr all-in per validator.
    uint256 internal constant NETWORK_FEE_PER_BLOCK = 3_530_000_000;
    uint256 internal constant OPERATOR_FEE_PER_BLOCK = 1_770_000_000;
    uint256 internal constant BURN_PER_VALIDATOR = NETWORK_FEE_PER_BLOCK + 4 * OPERATOR_FEE_PER_BLOCK; // 10_610_000_000
    uint256 internal constant RUNWAY_BLOCKS = 1_296_000; // ~180 days at 12s
    uint256 internal constant SEED = 0.05 ether;

    function setUp() public {
        ssv = new MockSSVNetwork();
        ssv.setNetworkFee(NETWORK_FEE_PER_BLOCK);
        for (uint64 i = 1; i <= 4; i++) {
            ssv.setOperatorFee(i, OPERATOR_FEE_PER_BLOCK);
        }
        beaconDeposit = new MockBeaconDeposit();
        precompile = new MockWithdrawalPrecompile();
        manager = _deployManager(vaultEoa);
        vm.deal(vaultEoa, 1_000 ether);
        vm.deal(address(this), 1_000 ether);
    }

    // -------------------------------------------------------------- helpers

    function _operatorIds() internal pure returns (uint64[] memory ids) {
        ids = new uint64[](4);
        ids[0] = 1;
        ids[1] = 2;
        ids[2] = 3;
        ids[3] = 4;
    }

    function _deployManager(address vault_) internal returns (SsvStakingManager m) {
        m = new SsvStakingManager();
        m.configure(
            address(ssv), address(ssv), address(beaconDeposit), address(precompile), _operatorIds(), 35 days, RUNWAY_BLOCKS
        );
        m.setVault(vault_);
    }

    function _pubkey(uint8 tag) internal pure returns (bytes memory pk) {
        pk = new bytes(48);
        for (uint256 i = 0; i < 48; i++) {
            pk[i] = bytes1(tag);
        }
    }

    function _signature(uint8 tag) internal pure returns (bytes memory sig) {
        sig = new bytes(96);
        for (uint256 i = 0; i < 96; i++) {
            sig[i] = bytes1(tag);
        }
    }

    function _provision(uint8 tag, uint256 amount) internal {
        manager.provisionValidator(_pubkey(tag), bytes("ssv-dkg-shares"), _signature(tag), amount);
    }

    function _seed() internal {
        // seedRunway is owner-only: the test contract is the manager's owner
        // (and therefore the recorded seed depositor).
        manager.seedRunway{value: SEED}();
    }

    function _stakeFromVault(SsvStakingManager m, address vault_, uint256 amount) internal returns (uint256 positionId) {
        vm.prank(vault_);
        positionId = m.stake{value: amount}(amount);
    }

    /// @dev Refresh the manager's stored SSV snapshot from the (mock)
    ///      subgraph — the owner recovery lever (`updateClusterSnapshot`).
    ///      The in-flow maintenance tests below deliberately never call
    ///      this: the manager now keeps its snapshot in step itself. It
    ///      remains here for the older accelerator-path test above.
    function _syncSnapshot(SsvStakingManager m) internal {
        m.updateClusterSnapshot(ssv.clusterSnapshotOf(address(m), _operatorIds()));
    }

    function _deliverEth(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        require(ok, "deliver failed");
    }

    /// @dev Reconciliation is vault/owner-only since the Wonder Full C-2
    ///      fix (Dec 28, 2026); this suite's manager serves `vaultEoa`, so
    ///      attributions are driven as the vault.
    function _reconcile(uint256 positionId, uint256 amount) internal {
        vm.prank(vaultEoa);
        manager.reconcileArrival(positionId, amount);
    }

    // ---------------------------------------------------------------- tests

    function testRegistrationAccounting() public {
        _provision(0x11, 64 ether);
        _seed();
        uint256 positionId = _stakeFromVault(manager, vaultEoa, 64 ether);
        assertEq(positionId, 0);

        // Beacon deposit happened, for the full amount, root verified by the mock.
        assertEq(beaconDeposit.depositCount(), 1);
        (bytes memory pk, bytes memory creds, uint256 amount,) = beaconDeposit.getDeposit(0);
        assertEq(pk, _pubkey(0x11));
        assertEq(amount, 64 ether);
        // 0x02 compounding credentials pointing at the manager.
        assertEq(creds.length, 32);
        assertEq(uint8(creds[0]), 0x02);
        bytes32 credWord;
        assembly {
            credWord := mload(add(creds, 32))
        }
        assertEq(credWord, manager.withdrawalCredentials());
        assertEq(manager.withdrawalCredentials(), bytes32(uint256(uint160(address(manager))) | (uint256(0x02) << 248)));

        // SSV registration + cluster accounting.
        assertTrue(ssv.getValidator(address(manager), _pubkey(0x11)));
        assertEq(ssv.clusterSnapshotOf(address(manager), _operatorIds()).validatorCount, 1);
        assertEq(manager.clusterBalance(), SEED); // no blocks passed, nothing burned yet
        // Panel fix #9n: the MANAGER is the cluster's SSV fee recipient —
        // EL rewards land here and are forwarded net of the spread.
        assertEq(ssv.feeRecipientOf(address(manager)), address(manager));

        // Seam surface.
        (uint256 principal, uint256 rewards, IStakingManager.PositionState state, uint256 availableAt) = manager.getPosition(0);
        assertEq(principal, 64 ether);
        assertEq(rewards, 0);
        assertEq(uint256(state), uint256(IStakingManager.PositionState.Active));
        assertEq(availableAt, 0);
        assertEq(manager.totalLockedPrincipal(), 64 ether);
        assertTrue(manager.hasActivePositions());
    }

    function testStakeRevertsWithoutProvisionedSlot() public {
        _seed();
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.NoValidatorProvisioned.selector);
        manager.stake{value: 32 ether}(32 ether);
    }

    function testStakeValidationMirrorsSeam() public {
        _provision(0x12, 32 ether);
        _seed();
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.InvalidPositionSize.selector);
        manager.stake{value: 16 ether}(16 ether); // below one validator
        vm.prank(vaultEoa);
        vm.expectRevert(SsvStakingManager.ValueMismatch.selector);
        manager.stake{value: 31 ether}(32 ether);
    }

    function testOperatorCountPolicy() public {
        SsvStakingManager m = new SsvStakingManager();
        uint64[] memory three = new uint64[](3);
        three[0] = 1;
        three[1] = 2;
        three[2] = 3;
        vm.expectRevert(SsvStakingManager.InvalidOperatorCount.selector);
        m.configure(address(ssv), address(ssv), address(beaconDeposit), address(precompile), three, 35 days, RUNWAY_BLOCKS);

        SsvStakingManager m2 = new SsvStakingManager();
        uint64[] memory eight = new uint64[](8);
        for (uint64 i = 0; i < 8; i++) {
            eight[i] = i + 1;
        }
        vm.expectRevert(SsvStakingManager.InvalidOperatorCount.selector);
        m2.configure(address(ssv), address(ssv), address(beaconDeposit), address(precompile), eight, 35 days, RUNWAY_BLOCKS);
    }

    function testNoApplyPenaltyExists() public {
        // The escrow manager's LAB-ONLY penalty simulator must not exist here:
        // a call carrying its selector must fail (no such function, no fallback).
        bytes memory payload = abi.encodeWithSelector(StakingManager.applyPenalty.selector, uint256(0), uint256(1));
        (bool ok,) = address(manager).call(payload);
        assertFalse(ok);
    }

    function testHarvestCreditsRewards() public {
        _provision(0x13, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);

        // Harvest 1 ETH of compounded rewards; the keeper pays the 1-wei fee.
        manager.requestHarvest{value: 1}(0, 1_000_000_000); // 1_000_000_000 gwei = 1 ETH
        assertEq(precompile.requestCount(), 1);
        (address source, bytes memory pk, uint64 amountGwei, uint256 feePaid) = precompile.getRequest(0);
        assertEq(source, address(manager));
        assertEq(pk, _pubkey(0x13));
        assertEq(amountGwei, 1_000_000_000);
        assertEq(feePaid, 1);

        // The sweep arrives as plain ETH and is reconciled to the position.
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);
        assertEq(manager.pendingRewards(0), 1 ether);
        assertEq(manager.rewardsPool(), 1 ether);
        assertEq(manager.unattributedBalance(), 0);
    }

    function testHarvestGuardKeepsActivationBalance() public {
        _provision(0x14, 32 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 32 ether);
        // 32 ETH validator: nothing above the activation balance to harvest.
        vm.expectRevert(SsvStakingManager.HarvestTooLarge.selector);
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
    }

    /// @notice REWRITTEN by the Wonder Full H-9 fix (Dec 28, 2026). The
    ///         old version of this test asserted the flaw: a permissionless
    ///         runway top-up paid itself out of a position's credited
    ///         harvests, and the position's later claim was silently
    ///         shorted by exactly that spend. Now credited harvests are
    ///         RESERVED: top-ups may spend only unreserved surplus, and
    ///         the claim pays in full at completion.
    function testRunwayTopUpCannotSpendCreditedRewards() public {
        _provision(0x15, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);

        // Earn 1 ETH of harvest: credited to the position and reserved.
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);
        assertEq(manager.rewardsPool(), 1 ether);
        assertEq(manager.reservedRewards(), 1 ether);
        assertEq(manager.pendingRewards(0), 1 ether);

        // Burn for 5,000,000 blocks: 10.61e9 * 5e6 = 0.05305 ETH > seed 0.05.
        vm.roll(block.number + 5_000_000);
        assertEq(manager.clusterBalance(), 0); // runway fully burned
        uint256 target = manager.runwayTarget();
        assertEq(target, BURN_PER_VALIDATOR * RUNWAY_BLOCKS);

        // The permissionless top-up now moves NOTHING: the pool holds only
        // the position's reserved claim. Cluster, pool and claim all
        // untouched; collateral principal was never reachable either.
        uint256 topped = manager.topUpRunway();
        assertEq(topped, 0);
        assertEq(manager.clusterBalance(), 0);
        assertEq(manager.rewardsPool(), 1 ether);
        assertEq(manager.pendingRewards(0), 1 ether);
        assertEq(manager.totalLockedPrincipal(), 64 ether);
        assertEq(manager.unattributedBalance(), 0);

        // Unreserved surplus IS spendable: a harvest request carrying
        // excess value joins the excess to the pool unreserved, and the
        // top-up spends exactly that (up to the target). (The second
        // harvest is kept below the opportunistic-chain threshold.)
        manager.requestHarvest{value: 1 ether}(0, 50_000_000); // 0.05 ETH harvest
        assertEq(manager.reservedRewards(), 1 ether); // unchanged by the excess
        uint256 topped2 = manager.topUpRunway();
        assertEq(topped2, target);
        assertEq(manager.clusterBalance(), target);
        assertEq(manager.pendingRewards(0), 1 ether); // claim still whole
        _deliverEth(address(manager), 0.05 ether);
        _reconcile(0, 0.05 ether); // second harvest credited + reserved
        assertEq(manager.pendingRewards(0), 1.05 ether);

        // And at completion BOTH credited harvests pay IN FULL — the
        // whole point of the fix — even though maintenance ran throughout.
        vm.prank(vaultEoa);
        manager.requestExit(0); // expectation: 64 − 1.05 harvested = 62.95
        _deliverEth(address(manager), 62.95 ether);
        _reconcile(0, 62.95 ether);
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 62.95 ether);
        assertEq(rewardsPaid, 1.05 ether); // both harvests, in full
        assertEq(manager.rewardsPool(), 1 ether - 2 - target); // surplus remainder only
        assertEq(manager.reservedRewards(), 0);
    }

    function testTopUpRunwayNoopWithoutRewards() public {
        _provision(0x16, 32 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 32 ether);
        vm.roll(block.number + 5_000_000);
        assertEq(manager.clusterBalance(), 0);
        // Pool is empty: the keeper call moves nothing (seed already spent by
        // the burn; the design never reaches for outside money).
        assertEq(manager.topUpRunway(), 0);
        assertEq(manager.rewardsPool(), 0);
    }

    function testExitReadyOnlyOnArrival() public {
        _provision(0x17, 32 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 32 ether);

        vm.prank(vaultEoa);
        manager.requestExit(0);
        // The SSV voluntary-exit signal went out...
        assertTrue(ssv.exitSignalled(keccak256(_pubkey(0x17))));
        // ...but the EIP-7002 trigger could not fire: the rewards pool is
        // empty and cannot cover even the 1-wei precompile fee. No revert —
        // the vault's unguarded exit loop depends on that.
        assertEq(precompile.requestCount(), 0);

        // Time alone never matures the exit (the queue decides, not the clock).
        vm.warp(vm.getBlockTimestamp() + 90 days);
        assertFalse(manager.exitReady(0));
        assertTrue(manager.hasUnmaturedExits());
        assertFalse(manager.hasMaturedUncompletedExits());

        // The sweep lands: now it is ready, and reads as matured-uncompleted.
        _deliverEth(address(manager), 32 ether);
        _reconcile(0, 32 ether);
        assertTrue(manager.exitReady(0));
        assertTrue(manager.hasMaturedUncompletedExits());
    }

    function testExitTriggerFiresWhenPoolFunded() public {
        _provision(0x18, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);
        // Fund the pool's UNRESERVED surplus so the 7002 fee is payable:
        // the harvest request carries excess value (the excess joins the
        // pool unreserved), and the small harvest credit itself is
        // reserved for the position under the Wonder Full H-9 fix — the
        // fee can no longer be paid out of credited harvests. The harvest
        // is kept below the opportunistic-chain threshold so its landing
        // fires no follow-up request.
        manager.requestHarvest{value: 0.5 ether}(0, 50_000_000); // 0.05 ETH harvest
        _deliverEth(address(manager), 0.05 ether);
        _reconcile(0, 0.05 ether);

        vm.prank(vaultEoa);
        manager.requestExit(0);
        // Primary path fired: a 0-amount (full exit) 7002 request from the
        // manager as withdrawal-credential address.
        assertEq(precompile.requestCount(), 2); // harvest + exit
        (address source,, uint64 amountGwei,) = precompile.getRequest(1);
        assertEq(source, address(manager));
        assertEq(amountGwei, 0);
    }

    function testCompleteExitPaysPrincipalAndRewardsAndRemoves() public {
        _provision(0x19, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);

        vm.prank(vaultEoa);
        manager.requestExit(0);
        // Full-exit sweep: 64 principal + 2 fresh rewards (the earlier
        // harvest of 1 ETH is separate, still credited to the position).
        _deliverEth(address(manager), 66 ether);
        _reconcile(0, 66 ether);
        assertEq(manager.pendingRewards(0), 3 ether); // 1 harvested + 2 sweep excess

        uint256 vaultBefore = vaultEoa.balance;
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 64 ether);
        // All 3 ETH of rewards pay out — and the credited harvest among
        // them pays IN FULL (Wonder Full H-9 fix): no maintenance could
        // spend it, and no exit fee was taken from it (the 7002 trigger
        // skipped at request time — the pool held no unreserved surplus
        // to pay its fee; the old flow took the 1-wei fee from the pool).
        assertEq(rewardsPaid, 3 ether);
        assertEq(vaultEoa.balance - vaultBefore, 67 ether);
        assertEq(manager.rewardsPool(), 0);
        assertEq(manager.reservedRewards(), 0);

        // Removal sequenced after completion: validator gone from SSV, fees stop.
        assertFalse(ssv.getValidator(address(manager), _pubkey(0x19)));
        assertEq(ssv.clusterSnapshotOf(address(manager), _operatorIds()).validatorCount, 0);
        (uint256 principal,, IStakingManager.PositionState state,) = manager.getPosition(0);
        assertEq(principal, 0);
        assertEq(uint256(state), uint256(IStakingManager.PositionState.Completed));
        assertEq(manager.totalLockedPrincipal(), 0);
    }

    function testCompleteExitShortSweepPaysWhatArrived() public {
        _provision(0x1A, 32 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 32 ether);
        vm.prank(vaultEoa);
        manager.requestExit(0);
        // Slashed sweep: only 30 of 32 ETH comes back.
        _deliverEth(address(manager), 30 ether);
        _reconcile(0, 30 ether);
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 30 ether); // the arrival, never a promise
        assertEq(rewardsPaid, 0);
    }

    function testRunwayRemainderRefund() public {
        _provision(0x1B, 32 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 32 ether);
        vm.prank(vaultEoa);
        manager.requestExit(0);
        _deliverEth(address(manager), 32 ether);
        _reconcile(0, 32 ether);
        vm.prank(vaultEoa);
        manager.completeExit(0);

        // Cluster is empty; the unspent seed comes back to the depositor
        // (the test contract, as manager owner).
        uint256 seedBefore = address(this).balance;
        (uint256 seedRefund, uint256 vaultAmount) = manager.withdrawClusterRemainder();
        assertEq(seedRefund, SEED); // no blocks passed: nothing burned
        assertEq(vaultAmount, 0);
        assertEq(address(this).balance - seedBefore, SEED);
        assertEq(manager.clusterBalance(), 0);
    }

    /// @notice The money test: a claim surrender pends against an SSV-staked
    ///         position in a REAL PristineVault, the exit lands, and the
    ///         waterfall pays the holder — spread skimmed from rewards only.
    function testPendingCallAgainstSsvStakedPosition() public {
        // Fresh manager wired to a real vault through the seam type.
        SsvStakingManager m = new SsvStakingManager();
        m.configure(address(ssv), address(ssv), address(beaconDeposit), address(precompile), _operatorIds(), 35 days, RUNWAY_BLOCKS);

        TestToken usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26); // ETH $2,000
        usdc.mint(address(adapter), 100_000_000e6);

        PristineVault vault = new PristineVault(borrower, feeRecipient, address(this), adapter, IStakingManager(address(m)));
        m.setVault(address(vault));
        vault.setAllowedToken(address(usdc), true);

        m.provisionValidator(_pubkey(0x21), bytes("ssv-dkg-shares"), _signature(0x21), 96 ether);
        m.provisionValidator(_pubkey(0x22), bytes("ssv-dkg-shares"), _signature(0x22), 32 ether);
        m.seedRunway{value: SEED}();

        // Deposit 100 ETH: auto-stake forms ONE 96 ETH position (whole
        // tranches), 4 ETH stays liquid.
        vm.deal(borrower, 1_000 ether);
        vm.prank(borrower);
        vault.deposit{value: 100 ether}();
        assertEq(m.positionCount(), 1);
        assertEq(m.totalLockedPrincipal(), 96 ether);
        assertEq(vault.liquidEth(), 4 ether);

        // Borrower posts terms; lender funds 10,000 tUSDC @ 5%, 0-year lockout.
        usdc.mint(lender, 10_000e6);
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), 10_000e6, 500, 0, block.timestamp + 30 days);
        // The 0.5% origination fee (50_000_000) is netted out of the funding
        // itself — the borrower needs no fee funds or allowance.
        vm.prank(lender);
        uint256 loanId = vault.fundOffer(offerId);

        // Surrender: the claim needs 5 ETH of collateral; only 4 is liquid,
        // so the call pends and the vault requests the staking exit.
        vm.prank(lender);
        vault.safeTransferFrom(lender, address(vault), loanId + 1, "");
        (bool active,, uint256 amount, bool full,,) = vault.pendingCall();
        assertTrue(active);
        assertEq(amount, 10_000e6);
        assertTrue(full);
        assertTrue(ssv.exitSignalled(keccak256(_pubkey(0x21))));
        assertFalse(m.exitReady(0));

        // The exit sweep lands: 96 principal + 2 rewards. Since the
        // Wonder Full C-2 fix (Dec 28, 2026), reconciliation is driven by
        // the vault (or the manager's owner) — never permissionless.
        _deliverEth(address(m), 98 ether);
        vm.prank(address(vault));
        m.reconcileArrival(0, 98 ether);
        assertTrue(m.exitReady(0));

        // Anyone can execute the pending call now.
        uint256 feeRecipientBefore = feeRecipient.balance;
        vault.executePendingCall(type(uint256).max);
        assertEq(usdc.balanceOf(lender), 10_000e6); // holder paid in full
        // Spread: 10% of the 2 ETH rewards — and only from rewards.
        assertEq(feeRecipient.balance - feeRecipientBefore, 0.2 ether);
        (bool stillActive,,,,,) = vault.pendingCall();
        assertFalse(stillActive);
        // Position completed and removed from SSV behind the scenes.
        assertEq(m.totalLockedPrincipal(), 0);
        assertFalse(ssv.getValidator(address(m), _pubkey(0x21)));
    }

    // ------------------------------------------- in-flow maintenance (Dec 27)
    // The no-management law: runway top-up, snapshot refresh and harvest
    // chaining happen INSIDE reconcileArrival / completeExit. None of the
    // tests in this section call topUpRunway or updateClusterSnapshot
    // after setup — that absence is the point.

    function testReconcileTopsUpRunwayInFlowNoKeeperCall() public {
        _provision(0x31, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);

        // Fund the rewards pool (the accelerator entry starts the first
        // harvest; everything after this is in-flow). Post-H-9-fix the
        // refill source is the pool's UNRESERVED surplus: the harvest
        // request carries 1 ETH of excess value (joins the pool
        // unreserved), while the 0.05 ETH harvest credit itself is
        // reserved for the position (and kept below the chain threshold).
        manager.requestHarvest{value: 1 ether}(0, 50_000_000);
        _deliverEth(address(manager), 0.05 ether);
        _reconcile(0, 0.05 ether);
        assertEq(manager.rewardsPool(), 1.05 ether - 1);
        assertEq(manager.reservedRewards(), 0.05 ether);
        assertEq(manager.clusterBalance(), SEED); // runway still just the seed

        // The runway burns to zero over a long gap.
        vm.roll(block.number + 5_000_000);
        assertEq(manager.clusterBalance(), 0);

        // The position exits (the vault's flow) and the exit sweep is
        // reconciled — and THAT ordinary touch, with no topUpRunway call
        // anywhere, refills the runway from the unreserved surplus.
        vm.prank(vaultEoa);
        manager.requestExit(0); // the 7002 trigger pays its 1-wei fee from the surplus
        _deliverEth(address(manager), 66 ether);
        _reconcile(0, 66 ether);
        uint256 target = BURN_PER_VALIDATOR * RUNWAY_BLOCKS;
        assertEq(manager.clusterBalance(), target);
        assertEq(manager.rewardsPool(), 1.05 ether - 2 - target); // pool − exit fee − refill
        (uint256 principal,,,) = manager.getPosition(0);
        assertEq(principal, 64 ether); // collateral accounting untouched by maintenance

        // The in-flow snapshot refresh kept the stored snapshot valid:
        // completing the exit (which calls removeValidator with it) works,
        // and the position's reserved harvest claim pays in full, inside
        // the rewards (2 ETH of sweep excess + the 0.05 ETH harvest).
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 64 ether);
        assertEq(rewardsPaid, 2.05 ether);
        assertEq(manager.rewardsPool(), 1 ether - 2 - target); // surplus remainder
        assertEq(manager.reservedRewards(), 0);
    }

    function testCompleteExitLeavesRunwayAtTarget() public {
        _provision(0x32, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);
        // Pool funded as in the reconcile test above: 0.05 ETH harvest
        // credit (reserved) + ~1 ETH of unreserved surplus from the
        // request's excess value.
        manager.requestHarvest{value: 1 ether}(0, 50_000_000);
        _deliverEth(address(manager), 0.05 ether);
        _reconcile(0, 0.05 ether);
        assertEq(manager.rewardsPool(), 1.05 ether - 1);

        vm.prank(vaultEoa);
        manager.requestExit(0);
        _deliverEth(address(manager), 66 ether);
        _reconcile(0, 66 ether);
        // No blocks passed: the reconcile's maintenance had nothing to do —
        // the seed still covers the target.
        uint256 target = BURN_PER_VALIDATOR * RUNWAY_BLOCKS;
        assertEq(manager.clusterBalance(), SEED);

        // NOW the gap: the runway burns away while the exit sweep sits
        // uncompleted. Completing the exit — an ordinary vault flow —
        // refills the runway FIRST, before paying out, spending only the
        // unreserved surplus (Wonder Full H-9 fix).
        vm.roll(block.number + 5_000_000);
        assertEq(manager.clusterBalance(), 0);
        uint256 vaultBefore = vaultEoa.balance;
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(manager.clusterBalance(), target);
        assertEq(principalPaid, 64 ether);
        // Rewards: 2 ETH sweep excess + the position's 0.05 ETH credited
        // harvest, paid IN FULL — the refill came out of the surplus,
        // never out of the claim.
        assertEq(rewardsPaid, 2.05 ether);
        assertEq(vaultEoa.balance - vaultBefore, 66.05 ether);
        assertEq(manager.rewardsPool(), 1 ether - 2 - target);
        assertEq(manager.reservedRewards(), 0);
    }

    function testLongGapSingleTouchRestoresRunway() public {
        _provision(0x33, 64 ether);
        _provision(0x34, 32 ether); // staked after the gap, proving the snapshot stayed valid
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);
        // Harvest requests carry 1 ETH of excess value each: the excess is
        // the pool's unreserved surplus (the post-H-9 refill source); the
        // 0.05 ETH harvest credits themselves are reserved claims.
        manager.requestHarvest{value: 1 ether}(0, 50_000_000);
        _deliverEth(address(manager), 0.05 ether);
        _reconcile(0, 0.05 ether);
        assertEq(manager.rewardsPool(), 1.05 ether - 1);

        // A long silence: ~20M blocks of burn. The cluster's effective
        // balance is zero — far below SSV's liquidation floor.
        vm.roll(block.number + 20_000_000);
        assertEq(manager.clusterBalance(), 0);
        uint256 liqFloor = BURN_PER_VALIDATOR * ssv.getLiquidationThresholdPeriod();
        assertTrue(manager.clusterBalance() < liqFloor);

        // ONE ordinary touch: the next harvest is requested (accelerator)
        // and its sweep is reconciled. No topUpRunway, no snapshot sync —
        // the reconciliation alone restores the runway to target, back
        // above the liquidation floor, in the same call.
        manager.requestHarvest{value: 1 ether}(0, 50_000_000);
        _deliverEth(address(manager), 0.05 ether);
        _reconcile(0, 0.05 ether);
        uint256 target = BURN_PER_VALIDATOR * RUNWAY_BLOCKS;
        assertEq(manager.clusterBalance(), target);
        assertTrue(manager.clusterBalance() >= liqFloor);
        // Pool: ~2 ETH of surplus + 0.1 ETH of reserved credits − the refill.
        assertEq(manager.rewardsPool(), 2.1 ether - 2 - target);
        assertEq(manager.reservedRewards(), 0.1 ether); // both claims intact
        assertEq(precompile.requestCount(), 2); // no chain: credits are below the chain threshold

        // And the snapshot the manager maintained in-flow is valid for the
        // next SSV mutation: staking the second validator just works.
        uint256 positionId2 = _stakeFromVault(manager, vaultEoa, 32 ether);
        assertEq(positionId2, 1);
        assertEq(ssv.clusterSnapshotOf(address(manager), _operatorIds()).validatorCount, 2);
    }

    function testMaintenanceWithEmptyPoolNeverReverts() public {
        _provision(0x35, 32 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 32 ether);
        // Burn the runway dry with an empty rewards pool: maintenance has
        // nothing to pay with and must simply do nothing — in-flow.
        vm.roll(block.number + 5_000_000);
        assertEq(manager.clusterBalance(), 0);
        assertEq(manager.rewardsPool(), 0);

        vm.prank(vaultEoa);
        manager.requestExit(0); // the 7002 trigger also skips: fee uncoverable
        _deliverEth(address(manager), 32 ether);
        _reconcile(0, 32 ether); // maintenance runs, moves 0, no revert
        assertTrue(manager.exitReady(0));
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 32 ether);
        assertEq(rewardsPaid, 0);
        assertEq(manager.clusterBalance(), 0); // still starved — and nothing broke
    }

    function testMaintenanceWithDesyncedSnapshotNeverReverts() public {
        _provision(0x36, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);
        assertEq(manager.rewardsPool(), 1 ether);

        // An external event desyncs the stored snapshot (simulated by the
        // owner writing a wrong one through the recovery lever — or, on the
        // live network, a third-party deposit into this cluster). Every
        // SSV call carrying it now reverts StaleClusterSnapshot.
        manager.updateClusterSnapshot(
            ISSVNetworkCore.Cluster({validatorCount: 1, networkFeeIndex: 0, index: 0, active: true, balance: 999 ether})
        );

        // Burn so a top-up is genuinely due, then reconcile an exit sweep:
        // the maintenance deposit fails inside its try/catch, the pool is
        // restored untouched, and the host flow completes regardless.
        vm.roll(block.number + 5_000_000);
        vm.prank(vaultEoa);
        manager.requestExit(0); // trigger skips: no unreserved surplus for its fee
        _deliverEth(address(manager), 66 ether);
        _reconcile(0, 66 ether); // must not revert
        assertTrue(manager.exitReady(0));
        assertEq(manager.rewardsPool(), 1 ether); // untouched: the claim is reserved

        // Exit completion also survives: the payout lands in full, and the
        // SSV removal fails against the stale snapshot and stays pending
        // (existing behavior) instead of bricking the payout.
        uint256 vaultBefore = vaultEoa.balance;
        vm.prank(vaultEoa);
        (uint256 principalPaid, uint256 rewardsPaid) = manager.completeExit(0);
        assertEq(principalPaid, 64 ether);
        assertEq(rewardsPaid, 3 ether); // 2 sweep excess + the credited harvest, in full
        assertEq(vaultEoa.balance - vaultBefore, 67 ether);
        assertTrue(ssv.getValidator(address(manager), _pubkey(0x36))); // removal still pending
    }

    function testInFlowHarvestChainsFromReconcile() public {
        _provision(0x37, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);

        // First harvest via the accelerator. Its landing does NOT chain:
        // a follow-up's fee may never be paid out of the arrival being
        // credited, and the pool held nothing before it.
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);
        assertEq(precompile.requestCount(), 1);
        assertEq(manager.rewardsPool(), 1 ether);

        // Second harvest (accelerator again — this time carrying 1 ETH of
        // excess value, which joins the pool as UNRESERVED surplus: since
        // the H-9 fix the chain's fee may only come from surplus, never
        // from credited harvests). When the second sweep lands, the
        // reconciliation ITSELF fires the third request — no keeper call
        // in between.
        manager.requestHarvest{value: 1 ether}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);
        assertEq(precompile.requestCount(), 3);
        (address source, bytes memory pk, uint64 amountGwei, uint256 feePaid) = precompile.getRequest(2);
        assertEq(source, address(manager));
        assertEq(pk, _pubkey(0x37));
        assertEq(amountGwei, 1_000_000_000); // the size of the harvest that just landed
        assertEq(feePaid, 1);
        assertEq(manager.rewardsPool(), 3 ether - 2); // 2 credits + surplus − the in-flow fee
        (uint256 principal, uint256 rewards,,) = manager.getPosition(0);
        assertEq(principal, 64 ether);
        assertEq(rewards, 2 ether);
    }

    function testInFlowHarvestSkipsWhenFeeUncoverable() public {
        _provision(0x38, 64 ether);
        _seed();
        _stakeFromVault(manager, vaultEoa, 64 ether);
        manager.requestHarvest{value: 1}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether);
        assertEq(manager.rewardsPool(), 1 ether);

        // The 7002 fee spikes beyond what earlier rewards can cover: the
        // second landing reconciles cleanly and simply doesn't chain.
        precompile.setFee(3 ether);
        manager.requestHarvest{value: 3 ether}(0, 1_000_000_000);
        _deliverEth(address(manager), 1 ether);
        _reconcile(0, 1 ether); // must not revert
        assertEq(precompile.requestCount(), 2); // no chain fired
        assertEq(manager.rewardsPool(), 2 ether);
        assertEq(manager.pendingRewards(0), 2 ether);
    }

    receive() external payable {}
}
