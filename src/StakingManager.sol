// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title StakingManager — escrow model of native ETH staking for one Pristine vault.
/// @notice HONEST SCOPE (v1): this contract ESCROWS vault ETH in validator-sized
///         positions and accrues an illustrative reward rate. It does NOT make beacon-chain
///         deposits, hold signing keys, or verify consensus state — real validator
///         integration is a separate component, reviewed in-house (see PROTOCOL.md §8 and REALITY.md).
///         Rewards are paid out of this contract's balance, which on testnet is a
///         pre-funded reserve (`fundRewards`); on mainnet rewards would arrive from the
///         consensus/execution layers. All principal and rewards return ONLY to the vault.
contract StakingManager is Ownable {
    uint256 public constant VALIDATOR_UNIT = 32 ether;
    uint256 public constant MAX_POSITION = 2_048 ether;
    uint256 public constant YEAR = 365 days;
    uint256 public constant BPS = 10_000;

    enum PositionState {
        Active,
        Exiting,
        Completed
    }

    struct Position {
        uint256 principal;
        uint256 accruedRewards; // finalized rewards (accrual stopped or checkpointed)
        uint256 lastAccrual;
        uint256 availableAt; // exit completion timestamp (Exiting only)
        PositionState state;
    }

    address public vault;
    /// @notice Illustrative simple annual reward rate, basis points (README default 3% = 300).
    uint256 public rewardRateBps;
    /// @notice Illustrative exit delay (README default 28 days). The default
    ///         tracks the real Ethereum validator exit queue as of Dec 2026
    ///         (~27–32 days for a full queue) — this is a PRE-GLAMSTERDAM
    ///         value: Glamsterdam's EIP-8061 (targeted Jan 26, 2027) cuts a
    ///         full exit queue to ~4–5 days, and when it lands the default
    ///         passed to the constructor / initialize should drop to match.
    ///         The value itself stays a deployment parameter (owner-adjustable
    ///         via setExitDelay); only the documented default is stated here.
    uint256 public exitDelay;

    Position[] public positions;

    event VaultSet(address vault);
    event Staked(uint256 indexed positionId, uint256 amount);
    event ExitRequested(uint256 indexed positionId, uint256 availableAt);
    event ExitCompleted(uint256 indexed positionId, uint256 principal, uint256 rewards);
    event PenaltyApplied(uint256 indexed positionId, uint256 amount);
    event RewardsFunded(address indexed from, uint256 amount);

    modifier onlyVault() {
        require(msg.sender == vault, "staking: only vault");
        _;
    }

    constructor(uint256 rewardRateBps_, uint256 exitDelay_) Ownable(msg.sender) {
        rewardRateBps = rewardRateBps_;
        exitDelay = exitDelay_;
    }

    bool private _initialized;

    /// @notice One-time initialization for EIP-1167 clones (per-vault managers
    ///         are clones of one shared implementation — identical code,
    ///         per-vault storage). Called by the VaultDeployer in the same
    ///         transaction that creates the clone and its vault, so the
    ///         init-once guard cannot be raced. Direct (non-clone) deployments
    ///         use the constructor + setVault instead and never call this.
    function initialize(uint256 rewardRateBps_, uint256 exitDelay_, address vault_, address owner_) external {
        require(!_initialized, "staking: already initialized");
        require(vault_ != address(0) && owner_ != address(0), "staking: zero address");
        require(rewardRateBps_ <= BPS, "staking: rate too high");
        _initialized = true;
        rewardRateBps = rewardRateBps_;
        exitDelay = exitDelay_;
        vault = vault_;
        _transferOwnership(owner_);
        emit VaultSet(vault_);
    }

    /// @notice One-time wiring by the factory/deployer. The manager serves exactly one vault.
    function setVault(address vault_) external onlyOwner {
        require(vault == address(0), "staking: vault already set");
        require(vault_ != address(0), "staking: zero vault");
        vault = vault_;
        emit VaultSet(vault_);
    }

    function setRewardRateBps(uint256 bps) external onlyOwner {
        require(bps <= BPS, "staking: rate too high");
        rewardRateBps = bps;
    }

    function setExitDelay(uint256 delay) external onlyOwner {
        exitDelay = delay;
    }

    /// @notice Fund the reward reserve. On testnet this is how "rewards" are sourced;
    ///         see the contract notice — this is disclosed simulation, not yield.
    function fundRewards() external payable {
        emit RewardsFunded(msg.sender, msg.value);
    }

    /// @notice Escrow `amount` of vault ETH into a new validator-sized position.
    /// @dev Amount must be a whole number of 32 ETH units, 32–2,048 ETH (README).
    function stake(uint256 amount) external payable onlyVault returns (uint256 positionId) {
        require(msg.value == amount, "staking: value mismatch");
        require(amount >= VALIDATOR_UNIT && amount <= MAX_POSITION, "staking: position size");
        require(amount % VALIDATOR_UNIT == 0, "staking: whole validator units");
        positionId = positions.length;
        positions.push(
            Position({
                principal: amount,
                accruedRewards: 0,
                lastAccrual: block.timestamp,
                availableAt: 0,
                state: PositionState.Active
            })
        );
        emit Staked(positionId, amount);
    }

    /// @notice Rewards accrued (view) for a position, simple interest on principal.
    function pendingRewards(uint256 positionId) public view returns (uint256) {
        Position storage p = positions[positionId];
        if (p.state != PositionState.Active || p.principal == 0 || rewardRateBps == 0) {
            return p.accruedRewards;
        }
        uint256 elapsed = block.timestamp - p.lastAccrual;
        return p.accruedRewards + (p.principal * rewardRateBps * elapsed) / (BPS * YEAR);
    }

    /// @notice Begin an exit: accrual stops, principal+rewards unlock after `exitDelay`.
    /// @dev Existing exit requests are never rewound by later parameter changes
    ///      (availableAt is fixed at request time).
    function requestExit(uint256 positionId) external onlyVault {
        Position storage p = positions[positionId];
        require(p.state == PositionState.Active, "staking: not active");
        p.accruedRewards = pendingRewards(positionId);
        p.lastAccrual = block.timestamp;
        p.state = PositionState.Exiting;
        p.availableAt = block.timestamp + exitDelay;
        emit ExitRequested(positionId, p.availableAt);
    }

    function exitReady(uint256 positionId) public view returns (bool) {
        Position storage p = positions[positionId];
        return p.state == PositionState.Exiting && block.timestamp >= p.availableAt;
    }

    /// @notice Complete a matured exit: principal + rewards return to the vault only.
    /// @return principalPaid Position principal returned.
    /// @return rewardsPaid Rewards returned (the vault skims the protocol's staking
    ///         spread from this portion before crediting the rest as collateral).
    function completeExit(uint256 positionId) external onlyVault returns (uint256 principalPaid, uint256 rewardsPaid) {
        Position storage p = positions[positionId];
        require(p.state == PositionState.Exiting, "staking: not exiting");
        require(block.timestamp >= p.availableAt, "staking: exit not matured");
        uint256 paid = p.principal + p.accruedRewards;
        require(address(this).balance >= paid, "staking: reward reserve insufficient");
        principalPaid = p.principal;
        rewardsPaid = p.accruedRewards;
        p.principal = 0;
        p.accruedRewards = 0;
        p.state = PositionState.Completed;
        (bool ok,) = vault.call{value: paid}("");
        require(ok, "staking: vault payment failed");
        emit ExitCompleted(positionId, principalPaid, rewardsPaid);
    }

    /// @notice LAB/DEMO ONLY — simulate a consensus penalty against a position.
    /// @dev The README's simulator exposes penalty simulation; on a real deployment this
    ///      function must not exist — penalties arrive from the consensus layer, not from
    ///      a callable. The ETH stays in this contract (it becomes reserve surplus),
    ///      mirroring that slashed value is destroyed for the position, not redirected.
    function applyPenalty(uint256 positionId, uint256 amount) external onlyVault {
        Position storage p = positions[positionId];
        require(p.state == PositionState.Active, "staking: not active");
        require(amount <= p.principal, "staking: penalty exceeds principal");
        p.accruedRewards = pendingRewards(positionId);
        p.lastAccrual = block.timestamp;
        p.principal -= amount;
        emit PenaltyApplied(positionId, amount);
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    function getPosition(uint256 positionId)
        external
        view
        returns (uint256 principal, uint256 rewards, PositionState state, uint256 availableAt)
    {
        Position storage p = positions[positionId];
        return (p.principal, pendingRewards(positionId), p.state, p.availableAt);
    }

    /// @notice Principal in positions not yet completed (Active + Exiting).
    function totalLockedPrincipal() external view returns (uint256 total) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state != PositionState.Completed) total += positions[i].principal;
        }
    }

    function hasActivePositions() external view returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state == PositionState.Active) return true;
        }
        return false;
    }

    function hasUnmaturedExits() external view returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state == PositionState.Exiting && block.timestamp < positions[i].availableAt) {
                return true;
            }
        }
        return false;
    }

    /// @notice True while a matured exit has not completed (e.g. reward reserve short).
    /// @dev The vault uses this to refuse shortfall settlement while staked funds are
    ///      still recoverable (PROTOCOL acceptance gate).
    function hasMaturedUncompletedExits() external view returns (bool) {
        for (uint256 i = 0; i < positions.length; i++) {
            if (positions[i].state == PositionState.Exiting && block.timestamp >= positions[i].availableAt) {
                return true;
            }
        }
        return false;
    }

    receive() external payable {}
}
