// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IStakingManager} from "./interfaces/IStakingManager.sol";

/// @dev The two vault getters the EL-reward forward reads (panel fix #9n):
///      the live staking-spread rate (so the factory's downward-only
///      ratchet governs EL yield too) and the single fee recipient. Both
///      are public getters on PristineVault.
interface IVaultFeeView {
    function stakingSpreadBps() external view returns (uint256);
    function feeRecipient() external view returns (address);
}
import {ISSVNetwork, ISSVNetworkViews, ISSVNetworkCore} from "./interfaces/ISSVNetwork.sol";
import {IDepositContract} from "./interfaces/IBeaconDeposit.sol";

/// @title SsvStakingManager — real beacon staking for one Pristine vault, via SSV (DVT).
/// @notice PRODUCTION-SHAPED, NOT DEPLOYED (see REALITY.md). Implements the
///         exact staking seam `PristineVault` already uses (IStakingManager),
///         with real mechanics behind it instead of the escrow model's
///         illustrative accrual:
///         - `stake` makes a REAL beacon deposit (deposit contract verifies
///           the data root computed here) for a 0x02 COMPOUNDING validator
///           and registers it on SSV Network with DKG-generated key shares.
///           This contract never sees a whole validator key and contains no
///           key-splitting logic: shares arrive ready-made from an off-chain
///           DKG ceremony via `provisionValidator`. There is deliberately NO
///           function that accepts a keystore or private key.
///         - WITHDRAWAL CREDENTIALS POINT AT THIS MANAGER, not the vault —
///           a deliberate, documented deviation from the route note's first
///           wording, RATIFIED by the owner Dec 27, 2026 (REALITY.md records
///           it). Two
///           mechanical reasons: (1) EIP-7002 requests are honored only
///           when the caller IS the credential address, and the vault has
///           no precompile call path; (2) the vault's seam requires
///           `completeExit` to PAY principal + rewards to the vault, which
///           only works if beacon proceeds land here first. Custody is
///           unchanged in substance: this manager is an immutable per-vault
///           clone whose code has exactly three ETH-out paths — to its
///           vault (completeExit / remainder), to its own SSV cluster
///           balance (registration + runway), and the seed-refund leg — and
///           the SSV execution-layer fee recipient is set to THIS MANAGER
///           (panel fix #9n, Dec 27, 2026), which forwards EL rewards to
///           the vault net of the staking spread via `forwardElRewards`.
///         - Rewards accounting is REALIZED-ONLY: 0x02 rewards compound
///           inside the validator's beacon balance, which no contract can
///           read on-chain (beacon-state proofs remain owed, PROTOCOL §9).
///           `pendingRewards` therefore reports only yield that has actually
///           arrived back here (harvest sweeps + exit-sweep excess), never
///           an illustrative accrual like the escrow model's.
///         - There is NO `applyPenalty` here and never will be: penalties
///           arrive from the consensus layer, not from a callable.
contract SsvStakingManager is Ownable, IStakingManager {
    uint256 public constant VALIDATOR_UNIT = 32 ether;
    uint256 public constant MAX_POSITION = 2_048 ether;
    uint256 public constant BPS = 10_000;

    // ------------------------------------------------------------ positions

    struct Position {
        bytes pubkey; // 48-byte validator pubkey (empty until staked)
        uint256 principal; // ETH deposited to the beacon chain for this validator
        uint256 harvestedRewards; // realized rewards credited to this position, unpaid
        uint256 harvestInFlightWei; // partial withdrawal requested, sweep not yet reconciled
        uint256 totalHarvested; // cumulative harvest amounts requested (panel fix #7:
            // past harvests LOWER the remaining harvestable headroom, never raise it)
        uint256 exitProceeds; // cumulative full-exit sweep attributed, awaiting completion
        bool exitProceedsReceived;
        uint256 expectedExitProceeds; // recorded at exit request (panel fix #3):
            // principal less harvests already taken — the sweep an exit is
            // expected to bring; attribution completes only near it
        uint256 exitRequestedAt;
        uint256 expectedAvailableAt; // ESTIMATE ONLY — see requestExit
        bool removalPending; // exit completed; SSV removal still owed (fees burn until then)
        bool ssvRemoved;
        IStakingManager.PositionState state;
    }

    struct ValidatorSlot {
        bytes pubkey;
        bytes sharesData; // SSV key shares payload, from the off-chain DKG ceremony
        bytes signature; // beacon deposit signature (96 bytes)
        uint256 amount; // the SIGNED deposit amount (panel fix #4): the deposit
            // signature commits to an amount, so the slot records it at
            // provisioning and `stake` must deposit exactly it
        bytes32 withdrawalCredentials; // the withdrawal credentials the
            // deposit was signed for (this manager's 0x02 credentials,
            // recorded at provisioning so the binding is on-chain)
    }

    // -------------------------------------------------------------- wiring

    address public vault;
    ISSVNetwork public ssvNetwork;
    ISSVNetworkViews public ssvViews;
    IDepositContract public depositContract;
    /// @notice EIP-7002 precompile (0x00000961Ef480Eb55e80D19ad83579A64c007002
    ///         on mainnet/Hoodi); a parameter so tests can substitute a mock.
    address public withdrawalPrecompile;

    uint64[] internal _operatorIds;
    /// @notice The manager's stored SSV cluster snapshot. SSV validates it on
    ///         every mutating call; the manager keeps it in step ITSELF —
    ///         after every SSV interaction it re-syncs the balance from
    ///         SSV's views (`_syncSnapshotBalance`), so no external sync
    ///         process exists. `updateClusterSnapshot` remains only as an
    ///         owner recovery lever for desyncs this contract cannot see
    ///         (e.g. a third-party deposit into this cluster, or live-network
    ///         fee-index drift beyond the manager's local accounting).
    ISSVNetworkCore.Cluster public clusterSnapshot;

    /// @notice Expected full-exit duration used ONLY to fill the seam's
    ///         `availableAt` estimate. It is a planning parameter, NOT a
    ///         promise and NOT a gate: `exitReady` is arrival-based. The
    ///         real exit queue is variable (observed ~27–32 days end-to-end
    ///         in Dec 2026; it has also been near zero). Owner-settable as
    ///         conditions change.
    uint256 public expectedExitDuration;
    /// @notice Runway policy: in-flow maintenance tops the SSV cluster
    ///         balance up to this many blocks of fee burn (default ~180
    ///         days of blocks). See `_topUpRunwayFromPool`.
    uint256 public runwayBlocks;
    /// @notice Harvest policy: when a harvest arrival is credited, the
    ///         manager opportunistically fires the position's next EIP-7002
    ///         partial-withdrawal request in the same call — but only when
    ///         the credited harvest is at least this large (dust harvests
    ///         don't justify the precompile fee). Owner-settable.
    uint256 public harvestThreshold;

    // ------------------------------------------------------- runway seeding

    /// @notice The initial runway is seeded ONCE by the owner/operator
    ///         (`seedRunway`), before the first registration. After that the
    ///         runway is self-funding AND self-maintaining: in-flow
    ///         maintenance (`_topUpRunwayFromPool`, run inside reward
    ///         reconciliation and exit completion) pays SSV fees ONLY out
    ///         of harvested staking rewards held here — never out of
    ///         collateral principal (which sits on the beacon chain and is
    ///         never in this contract except as exit proceeds in transit,
    ///         a bucket the runway code cannot touch) and never out of new
    ///         external money. No keeper process exists or is needed.
    address public seedDepositor;
    uint256 public totalSeedFunded;
    uint256 public totalSeedRefunded;

    /// @notice Harvested staking rewards held here, undistributed: the ONLY
    ///         source for runway top-ups, and the pool position reward
    ///         claims are paid from at exit completion. SSV running costs
    ///         are senior to undistributed yield by design — the yield pays
    ///         the bill that earns it.
    uint256 public rewardsPool;

    /// @notice The part of `rewardsPool` that is already spoken for: the
    ///         sum of every non-completed position's credited
    ///         `harvestedRewards` (Wonder Full fix, Dec 28, 2026 — review
    ///         H-9). Credited harvests are a position's claim, not a
    ///         spendable balance: runway top-ups, EIP-7002 fees and stake
    ///         registration attach may only spend the UNRESERVED surplus
    ///         (`rewardsPool - reservedRewards`), so a position's claim
    ///         always pays in full at its exit completion regardless of
    ///         what maintenance ran before it. Invariant:
    ///         `rewardsPool >= reservedRewards` at all times.
    uint256 public reservedRewards;

    /// @dev Rewards the maintenance flows may actually spend: the pool
    ///      net of every outstanding position claim.
    function _freeRewards() internal view returns (uint256) {
        return rewardsPool > reservedRewards ? rewardsPool - reservedRewards : 0;
    }

    Position[] public positions;
    ValidatorSlot[] internal _slots;
    uint256 public nextSlot;

    // --------------------------------------------------------------- events

    event VaultSet(address vault);
    event Configured(address ssvNetwork, address depositContract, uint256 operatorCount);
    event ClusterSnapshotUpdated(uint32 validatorCount, uint256 balance);
    event ValidatorProvisioned(bytes pubkey);
    event Staked(uint256 indexed positionId, uint256 amount);
    event ValidatorRegistered(uint256 indexed positionId, bytes pubkey);
    event SeedFunded(address indexed from, uint256 amount);
    event RunwayToppedUp(uint256 amount, uint256 clusterBalance);
    event HarvestRequested(uint256 indexed positionId, uint256 amountGwei, uint256 feePaid);
    event HarvestCredited(uint256 indexed positionId, uint256 amount);
    event ExitRequested(uint256 indexed positionId, uint256 expectedAvailableAt);
    event ExitTriggeredEip7002(uint256 indexed positionId);
    event ExitSignalFailed(uint256 indexed positionId);
    event ExitProceedsReceived(uint256 indexed positionId, uint256 amount);
    event ExitCompleted(uint256 indexed positionId, uint256 principal, uint256 rewards);
    event ValidatorRemoved(uint256 indexed positionId);
    event ValidatorRemovalPending(uint256 indexed positionId);
    event ClusterRemainderWithdrawn(uint256 seedRefund, uint256 vaultAmount);
    event ElRewardsForwarded(uint256 amount, uint256 spreadPaid);
    event StrandedRecovered(uint256 amount);

    // --------------------------------------------------------------- errors

    error OnlyVault();
    error OnlyVaultOrOwner();
    error ZeroAddress();
    error AlreadyConfigured();
    error NotConfigured();
    error AlreadyInitialized();
    error VaultAlreadySet();
    error InvalidOperatorCount();
    error InvalidPubkeyLength();
    error InvalidSignatureLength();
    error EmptyShares();
    error ValueMismatch();
    error InvalidPositionSize();
    error NoValidatorProvisioned();
    error NotActive();
    error NotExiting();
    error ExitNotArrived();
    error HarvestStillInFlight();
    error HarvestTooLarge();
    error HarvestAlreadyInFlight();
    error InsufficientRewards();
    error WithdrawalFeeQueryFailed();
    error WithdrawalRequestFailed();
    error NothingToReconcile();
    error ReconcileExceedsUnattributed();
    error ReconcileExceedsExpectation();
    error SlotAmountMismatch();
    error ElForwardBlocked();
    error VaultPaymentFailed();
    error RefundFailed();
    error ClusterNotEmpty();
    error EmptySeed();

    modifier onlyVault() {
        require(msg.sender == vault, OnlyVault());
        _;
    }

    modifier onlyVaultOrOwner() {
        require(msg.sender == vault || msg.sender == owner(), OnlyVaultOrOwner());
        _;
    }

    constructor() Ownable(msg.sender) {}

    bool private _initialized;
    bool private _configured;

    /// @notice One-time initialization for EIP-1167 clones (per-vault
    ///         managers are clones of one shared implementation — identical
    ///         code, per-vault storage), mirroring the escrow manager's
    ///         pattern. NOTE: the factory/deployer still clone the escrow
    ///         manager today; wiring this manager in is the flagged
    ///         follow-up recorded in REALITY.md, not part of this build.
    function initialize(
        address ssvNetwork_,
        address ssvViews_,
        address depositContract_,
        address withdrawalPrecompile_,
        uint64[] calldata operatorIds_,
        uint256 expectedExitDuration_,
        uint256 runwayBlocks_,
        address vault_,
        address owner_
    ) external {
        require(!_initialized, AlreadyInitialized());
        _initialized = true;
        _configure(ssvNetwork_, ssvViews_, depositContract_, withdrawalPrecompile_, operatorIds_, expectedExitDuration_, runwayBlocks_);
        _wireVault(vault_);
        _transferOwnership(owner_);
    }

    /// @notice Direct (non-clone) deployments: configure once, then setVault.
    function configure(
        address ssvNetwork_,
        address ssvViews_,
        address depositContract_,
        address withdrawalPrecompile_,
        uint64[] calldata operatorIds_,
        uint256 expectedExitDuration_,
        uint256 runwayBlocks_
    ) external onlyOwner {
        _configure(ssvNetwork_, ssvViews_, depositContract_, withdrawalPrecompile_, operatorIds_, expectedExitDuration_, runwayBlocks_);
    }

    function _configure(
        address ssvNetwork_,
        address ssvViews_,
        address depositContract_,
        address withdrawalPrecompile_,
        uint64[] calldata operatorIds_,
        uint256 expectedExitDuration_,
        uint256 runwayBlocks_
    ) internal {
        require(!_configured, AlreadyConfigured());
        require(
            ssvNetwork_ != address(0) && ssvViews_ != address(0) && depositContract_ != address(0)
                && withdrawalPrecompile_ != address(0),
            ZeroAddress()
        );
        // Protocol policy: 4–7 operators per cluster (SSV itself allows up
        // to 13; 4 tolerates 1 faulty share-holder, 7 tolerates 2).
        require(operatorIds_.length >= 4 && operatorIds_.length <= 7, InvalidOperatorCount());
        _configured = true;
        ssvNetwork = ISSVNetwork(ssvNetwork_);
        ssvViews = ISSVNetworkViews(ssvViews_);
        depositContract = IDepositContract(depositContract_);
        withdrawalPrecompile = withdrawalPrecompile_;
        for (uint256 i = 0; i < operatorIds_.length; i++) {
            _operatorIds.push(operatorIds_[i]);
        }
        expectedExitDuration = expectedExitDuration_;
        runwayBlocks = runwayBlocks_;
        harvestThreshold = 0.1 ether;
        clusterSnapshot = ISSVNetworkCore.Cluster({validatorCount: 0, networkFeeIndex: 0, index: 0, active: true, balance: 0});
        emit Configured(ssvNetwork_, depositContract_, operatorIds_.length);
    }

    /// @notice One-time wiring. The manager serves exactly one vault.
    function setVault(address vault_) external onlyOwner {
        require(vault == address(0), VaultAlreadySet());
        _wireVault(vault_);
    }

    function _wireVault(address vault_) internal {
        require(vault_ != address(0), ZeroAddress());
        require(_configured, NotConfigured());
        vault = vault_;
        // Panel fix #9n (Dec 27, 2026): the SSV fee recipient is THIS
        // MANAGER, not the vault — execution-layer rewards land here and
        // are forwarded to the vault through `forwardElRewards`, which
        // skims the staking spread exactly like exit-completion rewards,
        // instead of EL yield reaching the vault with no spread touchpoint.
        ssvNetwork.setFeeRecipientAddress(address(this));
        emit VaultSet(vault_);
    }

    function operatorIds() external view returns (uint64[] memory) {
        return _operatorIds;
    }

    function setExpectedExitDuration(uint256 duration) external onlyOwner {
        expectedExitDuration = duration;
    }

    function setRunwayBlocks(uint256 blocks_) external onlyOwner {
        runwayBlocks = blocks_;
    }

    function setHarvestThreshold(uint256 threshold) external onlyOwner {
        harvestThreshold = threshold;
    }

    /// @notice Owner RECOVERY lever — not part of routine operation. The
    ///         manager keeps its stored snapshot in step itself, in-flow,
    ///         after every SSV interaction (`_syncSnapshotBalance`); this
    ///         entry exists only to repair a desync caused by an event the
    ///         manager cannot see (a third-party deposit into this cluster,
    ///         live-network fee-index drift). The protocol works
    ///         indefinitely without anyone ever calling it.
    function updateClusterSnapshot(ISSVNetworkCore.Cluster calldata snapshot) external onlyOwner {
        clusterSnapshot = snapshot;
        emit ClusterSnapshotUpdated(snapshot.validatorCount, snapshot.balance);
    }

    // ----------------------------------------------------------- provisioning

    /// @notice Enqueue a DKG-generated validator slot. The key shares were
    ///         produced by an off-chain DKG ceremony (ssv-dkg): no operator —
    ///         and not this contract — ever holds the whole validator key.
    ///         Slots are consumed FIFO by `stake`.
    /// @dev Panel fix #4 (Dec 27, 2026): the slot records the deposit
    ///      amount its signature was made for, and this manager's expected
    ///      withdrawal credentials. `stake` deposits EXACTLY the recorded
    ///      amount under the recorded credentials — the amount can no
    ///      longer be chosen later, after the signature exists. (Whether
    ///      the beacon chain itself ignores a mismatched signature or a
    ///      first deposit fixes a pubkey's credentials is beacon-chain
    ///      semantics no on-chain code here can reach — see REALITY.md;
    ///      the binding this contract CAN enforce is that it never makes
    ///      a deposit its slot did not sign for.)
    function provisionValidator(bytes calldata pubkey, bytes calldata sharesData, bytes calldata signature, uint256 amount)
        external
        onlyOwner
    {
        require(pubkey.length == 48, InvalidPubkeyLength());
        require(signature.length == 96, InvalidSignatureLength());
        require(sharesData.length > 0, EmptyShares());
        require(amount >= VALIDATOR_UNIT && amount <= MAX_POSITION && amount % 1 ether == 0, InvalidPositionSize());
        _slots.push(
            ValidatorSlot({
                pubkey: pubkey,
                sharesData: sharesData,
                signature: signature,
                amount: amount,
                withdrawalCredentials: _withdrawalCredentials()
            })
        );
        emit ValidatorProvisioned(pubkey);
    }

    function provisionedCount() external view returns (uint256) {
        return _slots.length - nextSlot;
    }

    // ---------------------------------------------------------------- runway

    /// @notice Seed the cluster runway (owner/operator money, one bootstrap).
    ///         Goes straight into the SSV cluster balance. The unspent
    ///         remainder is refundable on cluster teardown
    ///         (`withdrawClusterRemainder`).
    function seedRunway() external payable onlyOwner {
        require(msg.value > 0, EmptySeed());
        if (seedDepositor == address(0)) seedDepositor = msg.sender;
        totalSeedFunded += msg.value;
        ssvNetwork.deposit{value: msg.value}(address(this), _operatorIds, clusterSnapshot);
        _syncSnapshotBalance();
        emit SeedFunded(msg.sender, msg.value);
    }

    /// @notice Re-sync the stored snapshot's balance from SSV's views. Called
    ///         immediately after a mutating SSV interaction, in the same
    ///         block: the interaction settles the cluster's accrued fees,
    ///         so the views balance read back here is exactly the network's
    ///         stored balance and the snapshot stays valid for the next
    ///         call — with no external sync step, ever. (Between
    ///         interactions the stored balance does not move; accrual is a
    ///         views-side computation until the next interaction settles
    ///         it, which is why the read-back must ride an interaction and
    ///         is never done standalone.)
    function _syncSnapshotBalance() internal {
        if (!_configured) return;
        // Wonder Full fix (Dec 28, 2026 — review H-10): the read-back is a
        // VIEW call into SSV's views contract; if it ever reverts, the
        // sync must not revert the host flow with it (this runs inside
        // exit completion, after the payout). The stored balance simply
        // stays stale for the next interaction to refresh — the same
        // skip-silently discipline as every other maintenance step here.
        try ssvViews.getBalance(address(this), _operatorIds, clusterSnapshot) returns (uint256 bal) {
            clusterSnapshot.balance = bal;
        } catch {}
    }

    /// @notice The cluster's effective SSV balance right now (after accrued fees).
    function clusterBalance() public view returns (uint256) {
        if (!_configured) return 0;
        return ssvViews.getBalance(address(this), _operatorIds, clusterSnapshot);
    }

    /// @notice The cluster's total SSV fee burn per block at its current size.
    function clusterBurnRate() public view returns (uint256) {
        if (!_configured) return 0;
        return ssvViews.getBurnRate(address(this), _operatorIds, clusterSnapshot);
    }

    /// @notice Runway target: the greater of the policy runway (runwayBlocks
    ///         of burn) and SSV's own liquidation floor (the liquidation
    ///         threshold period of burn).
    function runwayTarget() public view returns (uint256) {
        uint256 burn = clusterBurnRate();
        if (burn == 0) return 0;
        uint256 policy = burn * runwayBlocks;
        uint256 floor = burn * ssvViews.getLiquidationThresholdPeriod();
        return policy > floor ? policy : floor;
    }

    function runwayShortfall() public view returns (uint256) {
        uint256 target = runwayTarget();
        uint256 balance = clusterBalance();
        return target > balance ? target - balance : 0;
    }

    /// @notice OPTIONAL ACCELERATOR — the protocol maintains itself in-flow
    ///         and is indifferent to whether anyone ever calls this. It
    ///         exists only so an impatient operator can refill the runway
    ///         ahead of the next reconciliation/exit touch. Bring the
    ///         cluster balance up to the runway target, paid ONLY from
    ///         harvested rewards held here; callable by anyone — it can
    ///         only move this contract's reward pool into its own SSV
    ///         cluster. Returns the amount moved (0 when the pool is empty
    ///         or the runway is already funded: after the seed, the yield
    ///         pays this bill, and if there is no yield yet there is
    ///         nothing to pay it with — by design).
    function topUpRunway() external returns (uint256 toppedUp) {
        return _topUpRunwayFromPool();
    }

    /// @dev Failure-swallowing wrapper for the in-flow call sites
    ///      (Wonder Full fix, Dec 28, 2026 — review H-10): the top-up
    ///      reads SSV views (`runwayShortfall` → `clusterBalance` →
    ///      `getBalance`) OUTSIDE the deposit's own try/catch, so a views
    ///      revert would otherwise brick the host flow (reconciliation,
    ///      exit completion). In-flow maintenance may fail silently; it
    ///      may never block settlement.
    function _safeTopUpRunwayFromPool() internal {
        try this.topUpRunway() returns (uint256) {} catch {}
    }

    /// @dev The runway top-up itself, shared by the external accelerator
    ///      above and the in-flow maintenance that runs inside
    ///      `reconcileArrival` and `completeExit` (owner directive, Dec 27,
    ///      2026: "We don't want to have to manage stuff" — maintenance
    ///      executes inside flows that already happen, never as a process
    ///      someone runs). NEVER reverts: if the SSV deposit cannot land
    ///      (e.g. the stored snapshot was desynced by an external event),
    ///      the pool is restored untouched and the shortfall is left for
    ///      the next touch — the same skip-silently discipline as the
    ///      EIP-7002 exit trigger in `requestExit`.
    function _topUpRunwayFromPool() internal returns (uint256 toppedUp) {
        uint256 shortfall = runwayShortfall();
        if (shortfall == 0) return 0;
        // Wonder Full fix (Dec 28, 2026 — review H-9): only the UNRESERVED
        // surplus is spendable — credited position harvests are claims,
        // not maintenance funds (see `reservedRewards`).
        uint256 free = _freeRewards();
        toppedUp = shortfall < free ? shortfall : free;
        if (toppedUp == 0) return 0;
        rewardsPool -= toppedUp;
        try ssvNetwork.deposit{value: toppedUp}(address(this), _operatorIds, clusterSnapshot) {
            _syncSnapshotBalance();
            emit RunwayToppedUp(toppedUp, clusterBalance());
        } catch {
            rewardsPool += toppedUp;
            toppedUp = 0;
        }
    }

    /// @notice Cluster teardown: after every validator is removed, withdraw
    ///         the leftover runway. The seed depositor is made whole first
    ///         (up to their seed); anything beyond the seed — yield the
    ///         runway didn't burn — goes to the vault.
    function withdrawClusterRemainder() external onlyOwner returns (uint256 seedRefund, uint256 vaultAmount) {
        require(clusterSnapshot.validatorCount == 0, ClusterNotEmpty());
        for (uint256 i = 0; i < positions.length; i++) {
            require(positions[i].state == IStakingManager.PositionState.Completed, ClusterNotEmpty());
        }
        uint256 balance = clusterBalance();
        if (balance == 0) return (0, 0);
        ssvNetwork.withdraw(_operatorIds, balance, clusterSnapshot);
        clusterSnapshot.balance = 0;
        uint256 seedOwed = totalSeedFunded - totalSeedRefunded;
        seedRefund = balance < seedOwed ? balance : seedOwed;
        totalSeedRefunded += seedRefund;
        vaultAmount = balance - seedRefund;
        if (seedRefund > 0) {
            (bool ok,) = seedDepositor.call{value: seedRefund}("");
            require(ok, RefundFailed());
        }
        if (vaultAmount > 0) {
            (bool ok,) = vault.call{value: vaultAmount}("");
            require(ok, VaultPaymentFailed());
        }
        emit ClusterRemainderWithdrawn(seedRefund, vaultAmount);
    }

    // ---------------------------------------------------------------- staking

    /// @notice Stake vault ETH into a new 0x02 compounding validator:
    ///         beacon deposit (credentials = this manager, 0x02 compounding
    ///         prefix) + SSV registration with the next DKG-provisioned slot.
    ///         Every wei of `amount` goes to the beacon deposit — SSV
    ///         funding attached to the registration comes from the seed /
    ///         rewards pool, never from collateral principal.
    function stake(uint256 amount) external payable override onlyVault returns (uint256 positionId) {
        require(msg.value == amount, ValueMismatch());
        require(amount >= VALIDATOR_UNIT && amount <= MAX_POSITION && amount % 1 ether == 0, InvalidPositionSize());
        require(nextSlot < _slots.length, NoValidatorProvisioned());
        ValidatorSlot storage slot = _slots[nextSlot];
        // Panel fix #4: deposit EXACTLY the amount the slot's signature
        // commits to, under the credentials recorded with the slot.
        require(amount == slot.amount, SlotAmountMismatch());
        nextSlot += 1;

        bytes32 credentials = slot.withdrawalCredentials;
        bytes32 root = _depositDataRoot(slot.pubkey, credentials, uint64(amount / 1 gwei), slot.signature);
        depositContract.deposit{value: amount}(slot.pubkey, abi.encodePacked(credentials), slot.signature, root);

        positionId = positions.length;
        positions.push(
            Position({
                pubkey: slot.pubkey,
                principal: amount,
                harvestedRewards: 0,
                harvestInFlightWei: 0,
                totalHarvested: 0,
                exitProceeds: 0,
                exitProceedsReceived: false,
                expectedExitProceeds: 0,
                exitRequestedAt: 0,
                expectedAvailableAt: 0,
                removalPending: false,
                ssvRemoved: false,
                state: IStakingManager.PositionState.Active
            })
        );

        // Registration funding: top the cluster toward its runway target
        // from harvested rewards if any are on hand (the seed covers the
        // bootstrap; see seedRunway / topUpRunway). Only the unreserved
        // surplus may attach (Wonder Full H-9 fix — credited position
        // harvests are claims, not maintenance funds).
        uint256 shortfall = runwayShortfall();
        uint256 free = _freeRewards();
        uint256 attach = shortfall < free ? shortfall : free;
        if (attach > 0) rewardsPool -= attach;
        ssvNetwork.registerValidator{value: attach}(slot.pubkey, _operatorIds, slot.sharesData, clusterSnapshot);
        clusterSnapshot.validatorCount += 1;
        _syncSnapshotBalance();

        emit Staked(positionId, amount);
        emit ValidatorRegistered(positionId, slot.pubkey);
    }

    /// @notice This manager's 0x02 compounding withdrawal credentials:
    ///         0x02 prefix, 11 zero bytes, this contract's address. Beacon
    ///         proceeds (partial withdrawals and exit sweeps) can only ever
    ///         land here, and this contract can only pay them on to its vault.
    function withdrawalCredentials() external view returns (bytes32) {
        return _withdrawalCredentials();
    }

    function _withdrawalCredentials() internal view returns (bytes32) {
        return bytes32(uint256(uint160(address(this))) | (uint256(0x02) << 248));
    }

    /// @dev The beacon deposit data root, computed exactly as the canonical
    ///      deposit contract computes (and verifies) it — copied from its
    ///      source: SSZ hash-tree root of (pubkey, credentials, amount,
    ///      signature), amount in Gwei, little-endian.
    function _depositDataRoot(bytes memory pubkey, bytes32 credentials, uint64 amountGwei, bytes memory signature)
        internal
        pure
        returns (bytes32)
    {
        bytes memory amount = _toLittleEndian64(amountGwei);
        bytes32 pubkeyRoot = sha256(abi.encodePacked(pubkey, bytes16(0)));
        bytes32 signatureRoot = sha256(
            abi.encodePacked(
                sha256(abi.encodePacked(_slice(signature, 0, 64))),
                sha256(abi.encodePacked(_slice(signature, 64, 32), bytes32(0)))
            )
        );
        return sha256(
            abi.encodePacked(
                sha256(abi.encodePacked(pubkeyRoot, abi.encodePacked(credentials))),
                sha256(abi.encodePacked(amount, bytes24(0), signatureRoot))
            )
        );
    }

    function _slice(bytes memory data, uint256 start, uint256 len) internal pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i = 0; i < len; i++) {
            out[i] = data[start + i];
        }
    }

    function _toLittleEndian64(uint64 value) internal pure returns (bytes memory ret) {
        ret = new bytes(8);
        bytes8 be = bytes8(value);
        for (uint256 i = 0; i < 8; i++) {
            ret[i] = be[7 - i];
        }
    }

    // --------------------------------------------------------------- harvesting

    /// @notice OPTIONAL ACCELERATOR — pull an EIP-7002 partial withdrawal
    ///         (harvest) of compounded rewards from an Active validator now,
    ///         instead of waiting for the in-flow chain (`reconcileArrival`
    ///         fires follow-up harvests on its own; see
    ///         `_tryOpportunisticHarvest`). This entry's remaining job is
    ///         the FIRST harvest of a fresh validator, whose yield no
    ///         arrival has demonstrated yet. 0x02 rewards do not sweep on
    ///         their own — this is how yield is pulled down. The precompile
    ///         fee is paid from msg.value if sent, else from the rewards
    ///         pool; any excess msg.value joins the pool. The sweep itself
    ///         arrives later as unattributed ETH and is credited by
    ///         `reconcileArrival`.
    /// @dev Guard (panel fix #7, Dec 27, 2026): harvestable is the balance
    ///      above the 32 ETH activation floor MINUS everything already
    ///      harvested — `principal − VALIDATOR_UNIT − totalHarvested`.
    ///      The previous bound added already-credited harvests back in
    ///      (`principal + harvestedRewards`), so past harvests RAISED the
    ///      limit instead of lowering it and a fat position could harvest
    ///      its own principal into the rewards pool. Now the floor is
    ///      protected in both directions: a position can harvest its
    ///      surplus above the floor (a 33 ETH position can harvest 1 ETH),
    ///      and no sequence of harvests can take the position's remaining
    ///      balance below the floor. The caller (who sees real beacon
    ///      state) picks the amount within that bound; the bound is the
    ///      on-chain sanity floor, not a balance oracle.
    function requestHarvest(uint256 positionId, uint64 amountGwei) external payable onlyOwner returns (uint256 feePaid) {
        Position storage p = positions[positionId];
        require(p.state == IStakingManager.PositionState.Active, NotActive());
        require(p.harvestInFlightWei == 0, HarvestAlreadyInFlight());
        uint256 amountWei = uint256(amountGwei) * 1 gwei;
        require(amountWei > 0 && amountWei + VALIDATOR_UNIT + p.totalHarvested <= p.principal, HarvestTooLarge());

        uint256 fee = _withdrawalFee();
        uint256 fromValue = msg.value < fee ? msg.value : fee;
        uint256 fromPool = fee - fromValue;
        // Only the unreserved surplus may pay the fee (Wonder Full H-9
        // fix): credited position harvests are claims, not fee funds.
        require(fromPool <= _freeRewards(), InsufficientRewards());
        rewardsPool -= fromPool;
        if (msg.value > fee) rewardsPool += msg.value - fee;
        feePaid = fee;

        (bool ok,) = withdrawalPrecompile.call{value: fee}(abi.encodePacked(p.pubkey, abi.encodePacked(amountGwei)));
        require(ok, WithdrawalRequestFailed());
        p.harvestInFlightWei = amountWei;
        p.totalHarvested += amountWei;
        emit HarvestRequested(positionId, amountGwei, fee);
    }

    /// @notice Credit an arrived beacon sweep to the position expecting it.
    ///         Beacon withdrawals land here unattributed (plain ETH to the
    ///         credential address); the caller — who observed which
    ///         validator's withdrawal landed — reconciles it. Attribution
    ///         can only move value between this manager's own buckets:
    ///         harvest expectations are credited first (bounded by the
    ///         requested amount), otherwise an exiting position's full-exit
    ///         sweep is recorded. Funds remain payable only to the vault.
    /// @dev Reconciliation is also a maintenance touch (no-management law):
    ///      once the arrival is credited, the runway top-up runs from the
    ///      rewards pool IN THE SAME CALL — the arrival is credited first
    ///      precisely so its yield can fund the top-up that saves a starved
    ///      cluster — and a harvest credit additionally fires the
    ///      position's next harvest opportunistically. Neither maintenance
    ///      step can revert this reconciliation.
    /// @dev Panel fix #3 (Dec 27, 2026): attribution is bound to recorded
    ///      expectations. A harvest arrival is credited only against an
    ///      outstanding in-flight harvest and only up to its amount. An
    ///      exit attribution ACCUMULATES against the position's recorded
    ///      expected sweep (`expectedExitProceeds`, set at exit request)
    ///      and completes the exit only when the cumulative attribution
    ///      reaches the completion floor (90% of expectation — the band
    ///      that lets a moderately slashed sweep complete; a deeper short
    ///      sweep is finalized by the vault via `acceptShortExit`). An
    ///      arbitrary dust arrival therefore completes nothing, credits
    ///      nothing and closes nothing — and because attribution is
    ///      cumulative, the real sweep that arrives later still reconciles
    ///      on top of it: nothing is stranded by an early dust arrival.
    ///      Panel fix #9k (Dec 27, 2026): in the exit branch, an
    ///      outstanding in-flight harvest is satisfied FIRST out of a
    ///      combined sweep, so a single sweep carrying both the harvest
    ///      and the exit proceeds clears the in-flight marker and the
    ///      exit can complete — the two accounting paths no longer lock
    ///      each other.
    /// @dev Wonder Full fix (Dec 28, 2026 — review C-2): reconciliation is
    ///      no longer permissionless. Attribution decides what counts as
    ///      "actually received" for exit completion, so the caller must be
    ///      the vault or the manager's owner (the same binding
    ///      `triggerExitEip7002` / `recoverStranded` already use) — a
    ///      stranger can no longer fabricate a receipt against ETH that
    ///      happens to be sitting here. And `unattributedBalance` now
    ///      deducts EVERY position's attributed proceeds (see there), so
    ///      the same wei can never be attributed twice. (On the review's
    ///      `expectedExitProceeds` cap suggestion, see the note in the
    ///      exit branch below: a hard cap is incompatible with the
    ///      ratified yield-at-completion design and was not applied;
    ///      the expectation still governs completion through the 90%
    ///      floor and `acceptShortExit`.)
    function reconcileArrival(uint256 positionId, uint256 amount) external onlyVaultOrOwner {
        require(amount > 0, NothingToReconcile());
        require(amount <= unattributedBalance(), ReconcileExceedsUnattributed());
        Position storage p = positions[positionId];
        if (p.state == IStakingManager.PositionState.Exiting && !p.exitProceedsReceived) {
            uint256 rest = amount;
            if (p.harvestInFlightWei > 0) {
                uint256 harvestPart = rest < p.harvestInFlightWei ? rest : p.harvestInFlightWei;
                p.harvestInFlightWei -= harvestPart;
                p.harvestedRewards += harvestPart;
                rewardsPool += harvestPart;
                reservedRewards += harvestPart;
                rest -= harvestPart;
                emit HarvestCredited(positionId, harvestPart);
            }
            if (rest > 0) {
                // NOTE (Wonder Full C-2, Dec 28, 2026): cumulative
                // attribution is deliberately NOT hard-capped at
                // `expectedExitProceeds`. The expectation (principal less
                // harvests taken) governs COMPLETION — the 90% floor
                // below, `acceptShortExit` for deep shorts — but a real
                // sweep is the expectation PLUS realized yield, and the
                // excess-over-principal is exactly what `completeExit`
                // pays as rewards (the vault's staking-spread flow is
                // built on it, as is the combined-sweep path of panel fix
                // #9k, where the in-flight harvest returns inside the
                // exit sweep). A hard cap would strand that yield in
                // this contract: on factory-made clones neither the vault
                // nor the factory has a `recoverStranded` passthrough to
                // free it. The fabrication the review confirmed is closed
                // instead by the two binding fixes above: reconciliation
                // is vault/owner-only, and `unattributedBalance` deducts
                // every attribution, so credited proceeds are always
                // backed by ETH that actually arrived and is not already
                // spoken for.
                p.exitProceeds += rest;
                if (p.exitProceeds >= _exitCompletionFloor(p)) {
                    p.exitProceedsReceived = true;
                }
                emit ExitProceedsReceived(positionId, p.exitProceeds);
            }
            _safeTopUpRunwayFromPool();
        } else if (p.harvestInFlightWei > 0 && amount <= p.harvestInFlightWei) {
            p.harvestInFlightWei -= amount;
            p.harvestedRewards += amount;
            rewardsPool += amount;
            reservedRewards += amount;
            emit HarvestCredited(positionId, amount);
            _safeTopUpRunwayFromPool();
            _tryOpportunisticHarvest(positionId, amount);
        } else {
            revert NothingToReconcile();
        }
    }

    /// @dev The cumulative exit attribution at which an exit counts as
    ///      arrived: 90% of the recorded expectation. The 10% band absorbs
    ///      ordinary slashing/penalty shortfalls (a 30-of-32 ETH sweep
    ///      completes); dust attributions (1 wei against a 32 ETH
    ///      expectation) never reach it.
    function _exitCompletionFloor(Position storage p) internal view returns (uint256) {
        return p.expectedExitProceeds * 9_000 / BPS;
    }

    /// @notice Vault-attested finalization of a deeply short exit sweep
    ///         (panel fix #3): the cumulative attribution is real but
    ///         below the completion floor (heavy slashing), and the vault —
    ///         which can see that no more is coming — accepts it as the
    ///         final sweep. Only the vault may attest; permissionless
    ///         reconciliation alone never completes a short exit.
    function acceptShortExit(uint256 positionId) external onlyVault {
        Position storage p = positions[positionId];
        require(p.state == IStakingManager.PositionState.Exiting, NotExiting());
        // Wonder Full fix (Dec 28, 2026 — review H-10): a genuinely
        // ZERO-proceeds exit (total slash — the sweep is 0 wei) must also
        // be attestable. The old `exitProceeds > 0` requirement made such
        // an exit uncompletable forever: `exitReady` never flipped and the
        // position could never close. The vault's attestation is the
        // evidence of finality in both cases — it asserts nothing more is
        // coming, for the exit sweep AND for any harvest still marked in
        // flight (whose short/zero delivery is exactly what left the
        // marker set and blocked `completeExit`'s
        // `harvestInFlightWei == 0` gate). The residual in-flight marker
        // is therefore written off by the same attestation; the credited
        // harvests, if any, are unaffected and still pay at completion.
        require(!p.exitProceedsReceived, ExitNotArrived());
        p.harvestInFlightWei = 0;
        p.exitProceedsReceived = true;
        emit ExitProceedsReceived(positionId, p.exitProceeds);
    }

    /// @notice Fire a position's next EIP-7002 partial withdrawal from
    ///         inside reward reconciliation — no keeper call, no separate
    ///         process. The requested amount is the size of the harvest
    ///         that just landed (yield the validator demonstrably had),
    ///         rounded down to whole Gwei and bounded by the same
    ///         activation-balance guard `requestHarvest` enforces. Two
    ///         restraint rules keep the automation honest: the credited
    ///         harvest must clear `harvestThreshold` (dust doesn't justify
    ///         the precompile fee), and the fee is paid ONLY from rewards
    ///         credited by EARLIER arrivals — the arrival being reconciled
    ///         is never spent by its own maintenance pass, so crediting a
    ///         harvest never reduces it. Every failure mode (position not
    ///         Active, a harvest still in flight, fee unqueryable or
    ///         unaffordable under the rule above, precompile call fails)
    ///         skips silently and leaves the position exactly as the
    ///         credit left it; the next arrival retries.
    function _tryOpportunisticHarvest(uint256 positionId, uint256 justCredited) internal {
        Position storage p = positions[positionId];
        if (p.state != IStakingManager.PositionState.Active) return;
        if (p.harvestInFlightWei != 0) return; // a harvest is still in flight (partial landing)
        if (justCredited < harvestThreshold) return;
        uint256 amountGwei = justCredited / 1 gwei;
        if (amountGwei == 0) return;
        uint256 amountWei = amountGwei * 1 gwei;
        // Same guard as requestHarvest (panel fix #7): the headroom is the
        // balance above the activation floor net of everything already
        // harvested — credited harvests do not raise it.
        uint256 aboveFloor =
            p.principal > p.totalHarvested + VALIDATOR_UNIT ? p.principal - p.totalHarvested - VALIDATOR_UNIT : 0;
        if (aboveFloor == 0) return;
        if (amountWei > aboveFloor) {
            amountGwei = aboveFloor / 1 gwei;
            if (amountGwei == 0) return;
            amountWei = amountGwei * 1 gwei;
        }
        (bool feeOk, uint256 fee) = _tryWithdrawalFee();
        if (!feeOk) return;
        // The fee must be covered without touching the arrival being
        // credited — nor ANY credited harvest: only the unreserved
        // surplus may pay it (Wonder Full H-9 fix). The just-credited
        // arrival is inside `reservedRewards` by the time this runs, so
        // the free-balance check subsumes the old pool-minus-arrival rule.
        if (_freeRewards() < fee) return;
        rewardsPool -= fee;
        (bool ok,) = withdrawalPrecompile.call{value: fee}(abi.encodePacked(p.pubkey, abi.encodePacked(uint64(amountGwei))));
        if (!ok) {
            rewardsPool += fee;
            return;
        }
        p.harvestInFlightWei = amountWei;
        p.totalHarvested += amountWei;
        emit HarvestRequested(positionId, amountGwei, fee);
    }

    /// @notice Forward execution-layer rewards to the vault, net of the
    ///         staking spread (panel fix #9n, Dec 27, 2026). SSV pays EL
    ///         rewards to this manager (see `_wireVault`); they arrive as
    ///         unattributed ETH, indistinguishable from beacon sweeps —
    ///         so forwarding is blocked while any sweep is still expected
    ///         (a harvest in flight, or an exit whose proceeds have not
    ///         been received), when an arrival cannot be told apart from
    ///         beacon money. The spread math mirrors the vault's
    ///         `_forwardSpread` exactly (bps of rewards only, rounded up,
    ///         to the vault's single fee recipient, read live from the
    ///         vault so the downward-only ratchet applies here too); a
    ///         failed spread forward never bricks the net forward — the
    ///         spread stays unattributed for a later call, as in the
    ///         vault. Permissionless: it can only move unattributed ETH
    ///         to the vault and its fee recipient, in the protocol's own
    ///         proportions.
    function forwardElRewards(uint256 amount) external returns (uint256 spreadPaid) {
        require(amount > 0, NothingToReconcile());
        require(amount <= unattributedBalance(), ReconcileExceedsUnattributed());
        require(!_sweepExpected(), ElForwardBlocked());
        uint256 bps = IVaultFeeView(vault).stakingSpreadBps();
        address recipient = IVaultFeeView(vault).feeRecipient();
        spreadPaid = amount == 0 || bps == 0 ? 0 : (amount * bps + BPS - 1) / BPS;
        uint256 net = amount - spreadPaid;
        (bool ok,) = vault.call{value: net}("");
        require(ok, VaultPaymentFailed());
        if (spreadPaid > 0) {
            (bool okSpread,) = recipient.call{value: spreadPaid}("");
            if (!okSpread) spreadPaid = 0; // stays unattributed; never bricks
        }
        emit ElRewardsForwarded(amount, spreadPaid);
    }

    /// @notice Recover ETH that arrived with no matching expectation
    ///         (panel fix #3, stranded-sweep consequence): e.g. a late
    ///         sweep for an already-completed position. Such ETH stays
    ///         visible in `unattributedBalance` forever until it is either
    ///         reconciled against a live expectation or recovered here —
    ///         it is never silently absorbed into any bucket. Recovery
    ///         sends it to the vault (it is that vault's collateral
    ///         economically) and is blocked while any sweep is still
    ///         expected, when an arrival may yet be beacon money in
    ///         transit. Vault or owner only — it moves funds.
    function recoverStranded() external returns (uint256 amount) {
        require(msg.sender == vault || msg.sender == owner(), OnlyVaultOrOwner());
        require(!_sweepExpected(), ElForwardBlocked());
        amount = unattributedBalance();
        require(amount > 0, NothingToReconcile());
        (bool ok,) = vault.call{value: amount}("");
        require(ok, VaultPaymentFailed());
        emit StrandedRecovered(amount);
    }

    /// @dev True while any beacon sweep is still expected: a harvest in
    ///      flight on any position, or an exit whose proceeds have not
    ///      been received.
    function _sweepExpected() internal view returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].harvestInFlightWei > 0) return true;
            if (positions[i].state == IStakingManager.PositionState.Exiting && !positions[i].exitProceedsReceived) {
                return true;
            }
        }
        return false;
    }

    /// @notice ETH held here that no bucket has claimed yet (arrived beacon
    ///         sweeps awaiting reconciliation).
    function unattributedBalance() public view returns (uint256) {
        uint256 accounted = rewardsPool;
        for (uint256 i = 0; i < positions.length; i++) {
            // Wonder Full fix (Dec 28, 2026 — review C-2): deduct EVERY
            // position's attributed exit proceeds, not only the ones whose
            // `exitProceedsReceived` flag has flipped. A partial
            // attribution is spoken for the moment it is credited; counting
            // it as still-unattributed let the same wei be attributed
            // again across positions and calls. (Completed positions carry
            // `exitProceeds == 0` — completion zeroes the bucket — so the
            // state check is belt-and-braces.)
            if (positions[i].state != IStakingManager.PositionState.Completed) {
                accounted += positions[i].exitProceeds;
            }
        }
        uint256 balance = address(this).balance;
        return balance > accounted ? balance - accounted : 0;
    }

    // ------------------------------------------------------------------- exits

    /// @notice Begin a full exit. PRIMARY path: the EIP-7002 full-exit
    ///         trigger, sent by this contract as the withdrawal-credential
    ///         address — no operator cooperation needed. The SSV
    ///         `exitValidator` signal is ALSO sent (operators co-sign a
    ///         voluntary exit and wind down duties; it is the fallback if
    ///         the 7002 trigger could not be paid for). `removeValidator`
    ///         deliberately does NOT happen here: SSV cannot exit a removed
    ///         validator, and fees accrue until removal — removal is
    ///         sequenced after the exit completes (see completeExit).
    /// @dev Never reverts for a valid Active position: the vault calls this
    ///      in an unguarded loop when a call pends against staked collateral.
    ///      The `expectedAvailableAt` recorded is an ESTIMATE for display —
    ///      readiness is governed by proceeds arrival, never by the clock.
    function requestExit(uint256 positionId) external override onlyVault {
        Position storage p = positions[positionId];
        require(p.state == IStakingManager.PositionState.Active, NotActive());
        p.state = IStakingManager.PositionState.Exiting;
        p.exitRequestedAt = block.timestamp;
        p.expectedAvailableAt = block.timestamp + expectedExitDuration;
        // Panel fix #3: record the expected sweep — principal still on the
        // validator (deposited less harvests already taken). Yield only
        // adds to the real sweep; this is the floor expectation that exit
        // attribution is measured against in `reconcileArrival`.
        p.expectedExitProceeds = p.principal - p.totalHarvested;
        p.exitProceeds = 0;
        _tryTriggerFullExit(positionId);
        try ssvNetwork.exitValidator(p.pubkey, _operatorIds) {} catch {
            emit ExitSignalFailed(positionId);
        }
        emit ExitRequested(positionId, p.expectedAvailableAt);
    }

    /// @notice Retry the EIP-7002 full-exit trigger for an exiting position
    ///         (e.g. the rewards pool could not cover the precompile fee at
    ///         request time and has since been replenished by a harvest).
    function triggerExitEip7002(uint256 positionId) external returns (bool triggered) {
        require(msg.sender == vault || msg.sender == owner(), OnlyVaultOrOwner());
        Position storage p = positions[positionId];
        require(p.state == IStakingManager.PositionState.Exiting, NotExiting());
        if (p.exitProceedsReceived) return false; // already landed — nothing to trigger
        return _tryTriggerFullExit(positionId);
    }

    function _tryTriggerFullExit(uint256 positionId) internal returns (bool) {
        Position storage p = positions[positionId];
        (bool feeOk, uint256 fee) = _tryWithdrawalFee();
        // Only the unreserved surplus may pay the fee (Wonder Full H-9
        // fix): credited position harvests are claims, not fee funds.
        if (!feeOk || _freeRewards() < fee) return false;
        rewardsPool -= fee;
        (bool ok,) = withdrawalPrecompile.call{value: fee}(abi.encodePacked(p.pubkey, abi.encodePacked(uint64(0))));
        if (!ok) {
            rewardsPool += fee;
            return false;
        }
        emit ExitTriggeredEip7002(positionId);
        return true;
    }

    function _tryWithdrawalFee() internal view returns (bool ok, uint256 fee) {
        (bool success, bytes memory ret) = withdrawalPrecompile.staticcall("");
        if (!success || ret.length != 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    function _withdrawalFee() internal view returns (uint256 fee) {
        (bool ok, uint256 f) = _tryWithdrawalFee();
        require(ok, WithdrawalFeeQueryFailed());
        return f;
    }

    /// @notice Arrival-based readiness: the exit sweep has actually landed.
    ///         Time alone never makes an exit "ready" — the queue decides,
    ///         and this contract believes the ETH, not the estimate.
    function exitReady(uint256 positionId) public view override returns (bool) {
        Position storage p = positions[positionId];
        return p.state == IStakingManager.PositionState.Exiting && p.exitProceedsReceived;
    }

    /// @notice Complete an exit whose sweep has arrived: principal + realized
    ///         rewards are paid to the vault in this call (the vault skims
    ///         its staking spread from the rewards portion, as with the
    ///         escrow manager). A sweep smaller than principal (slashing)
    ///         pays what arrived — principalPaid is the arrival, never a
    ///         promise. Afterwards the validator is removed from SSV (fees
    ///         stop); if that call fails, removal stays pending for
    ///         `removeExitedValidator` instead of bricking the payout.
    function completeExit(uint256 positionId) external override onlyVault returns (uint256 principalPaid, uint256 rewardsPaid) {
        Position storage p = positions[positionId];
        require(p.state == IStakingManager.PositionState.Exiting, NotExiting());
        require(p.exitProceedsReceived, ExitNotArrived());
        require(p.harvestInFlightWei == 0, HarvestStillInFlight());

        // In-flow maintenance FIRST, before the payout (no-management law):
        // the runway top-up runs from the rewards pool as a side effect of
        // this completion — SSV running costs are senior to undistributed
        // yield, the yield pays the bill that earns it — and a starved
        // cluster is refilled by the very flow that is closing out a
        // position against it. It never reverts this completion: the call
        // goes through the failure-swallowing wrapper (Wonder Full H-10
        // fix — the top-up's SSV views reads sit outside its own
        // try/catch) and it may spend only the UNRESERVED surplus
        // (Wonder Full H-9 fix, below).
        _safeTopUpRunwayFromPool();

        uint256 proceeds = p.exitProceeds;
        principalPaid = proceeds < p.principal ? proceeds : p.principal;
        uint256 exitRewards = proceeds - principalPaid;
        // Wonder Full fix (Dec 28, 2026 — review H-9): the position's
        // credited harvests pay IN FULL. They were reserved against the
        // pool from the moment they were credited, so the pool always
        // covers them — the old `min(harvestedRewards, rewardsPool)`
        // silently shorted a position whose credits maintenance had
        // already spent, and the difference vanished with no ledger entry.
        uint256 fromPool = p.harvestedRewards;
        rewardsPaid = exitRewards + fromPool;
        rewardsPool -= fromPool;
        reservedRewards -= fromPool;

        bytes memory pubkey = p.pubkey;
        p.principal = 0;
        p.harvestedRewards = 0;
        p.exitProceeds = 0;
        p.exitProceedsReceived = false;
        p.state = IStakingManager.PositionState.Completed;

        (bool ok,) = vault.call{value: principalPaid + rewardsPaid}("");
        require(ok, VaultPaymentFailed());
        emit ExitCompleted(positionId, principalPaid, rewardsPaid);

        if (!p.ssvRemoved) {
            bool removed = false;
            try ssvNetwork.removeValidator(pubkey, _operatorIds, clusterSnapshot) {
                p.ssvRemoved = true;
                removed = true;
                if (clusterSnapshot.validatorCount > 0) clusterSnapshot.validatorCount -= 1;
                emit ValidatorRemoved(positionId);
            } catch {
                p.removalPending = true;
                emit ValidatorRemovalPending(positionId);
            }
            if (removed) _syncSnapshotBalance();
        }
    }

    /// @notice Retry SSV removal for a completed exit (fees burn until it lands).
    function removeExitedValidator(uint256 positionId) external {
        Position storage p = positions[positionId];
        require(p.state == IStakingManager.PositionState.Completed && p.removalPending && !p.ssvRemoved, NotExiting());
        ssvNetwork.removeValidator(p.pubkey, _operatorIds, clusterSnapshot);
        p.ssvRemoved = true;
        p.removalPending = false;
        if (clusterSnapshot.validatorCount > 0) clusterSnapshot.validatorCount -= 1;
        _syncSnapshotBalance();
        emit ValidatorRemoved(positionId);
    }

    // ------------------------------------------------------------ seam views

    /// @notice Realized rewards only (see the contract header): credited
    ///         harvests plus, once an exit sweep lands, its excess over
    ///         principal. Unrealized compounding yield inside the validator
    ///         is not observable on-chain and is never reported.
    function pendingRewards(uint256 positionId) public view override returns (uint256) {
        Position storage p = positions[positionId];
        if (p.state == IStakingManager.PositionState.Completed) return 0;
        uint256 total = p.harvestedRewards;
        if (p.exitProceedsReceived && p.exitProceeds > p.principal) {
            total += p.exitProceeds - p.principal;
        }
        return total;
    }

    function getPosition(uint256 positionId)
        external
        view
        override
        returns (uint256 principal, uint256 rewards, IStakingManager.PositionState state, uint256 availableAt)
    {
        Position storage p = positions[positionId];
        state = p.state;
        principal = state == IStakingManager.PositionState.Completed ? 0 : p.principal;
        rewards = pendingRewards(positionId);
        availableAt = state == IStakingManager.PositionState.Exiting ? p.expectedAvailableAt : 0;
    }

    function positionCount() external view override returns (uint256) {
        return positions.length;
    }

    function totalLockedPrincipal() external view override returns (uint256 total) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state != IStakingManager.PositionState.Completed) total += positions[i].principal;
        }
    }

    function hasActivePositions() external view override returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state == IStakingManager.PositionState.Active) return true;
        }
        return false;
    }

    /// @notice Exits requested whose sweeps have not landed yet.
    function hasUnmaturedExits() external view override returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state == IStakingManager.PositionState.Exiting && !positions[i].exitProceedsReceived) {
                return true;
            }
        }
        return false;
    }

    /// @notice Exit sweeps sitting here, recoverable but uncompleted — the
    ///         vault refuses to declare shortfall while this is true.
    function hasMaturedUncompletedExits() external view override returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state == IStakingManager.PositionState.Exiting && positions[i].exitProceedsReceived) {
                return true;
            }
        }
        return false;
    }

    /// @notice Beacon sweeps (partial withdrawals + exit proceeds) land here.
    receive() external payable {}
}
