// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title IStakingManager — the staking seam PristineVault is written against.
/// @notice This interface captures, function for function, the surface
///         `PristineVault` calls on its staking manager (its calls resolve
///         to exactly these selectors, and its `getPosition` reads expect
///         exactly this tuple shape with these enum ordinals).
///         `SsvStakingManager` implements this interface with real beacon /
///         SSV semantics behind identical selectors, and the factory /
///         deployer wire every new vault to an `SsvStakingManager` clone
///         (owner-approved Dec 27, 2026 — the wiring is a pure type
///         substitution in the vault, the deployer and the factory; no
///         vault logic changed). The escrow-model `StakingManager` remains
///         an ABI-compatible implementation of the same seam, used by test
///         fixtures that model its simulation semantics directly.
/// @dev Enum ordinal compatibility is load-bearing: Active = 0, Exiting = 1,
///      Completed = 2, matching `StakingManager.PositionState`.
interface IStakingManager {
    enum PositionState {
        Active,
        Exiting,
        Completed
    }

    /// @notice Validator unit (32 ETH) — the vault's auto-stake chunking reads it.
    function VALIDATOR_UNIT() external view returns (uint256);
    /// @notice Maximum ETH in one position (2,048 ETH, the 0x02 compounding cap).
    function MAX_POSITION() external view returns (uint256);

    /// @notice Stake `amount` of vault ETH (msg.value == amount) into a new position.
    function stake(uint256 amount) external payable returns (uint256 positionId);
    /// @notice Begin an exit for a position. Must not revert for a valid Active
    ///         position: the vault calls it in an unguarded loop when a call
    ///         pends against staked collateral.
    function requestExit(uint256 positionId) external;
    /// @notice True once a requested exit's proceeds have actually arrived and
    ///         can be completed. Arrival-based, never merely time-based.
    function exitReady(uint256 positionId) external view returns (bool);
    /// @notice Complete a matured exit: principal + rewards are PAID to the
    ///         vault inside this call (the vault skims its staking spread from
    ///         the returned rewards portion).
    function completeExit(uint256 positionId) external returns (uint256 principalPaid, uint256 rewardsPaid);

    /// @notice Realized rewards attributable to a position (implementations
    ///         differ on what "realized" means — see each manager's docs).
    function pendingRewards(uint256 positionId) external view returns (uint256);
    function getPosition(uint256 positionId)
        external
        view
        returns (uint256 principal, uint256 rewards, PositionState state, uint256 availableAt);
    function positionCount() external view returns (uint256);
    /// @notice Principal in positions not yet completed (Active + Exiting).
    function totalLockedPrincipal() external view returns (uint256);
    function hasActivePositions() external view returns (bool);
    /// @notice True while an exit has been requested but its proceeds have not landed.
    function hasUnmaturedExits() external view returns (bool);
    /// @notice True while exit proceeds sit recoverable in the manager,
    ///         uncompleted — the vault refuses to declare shortfall then.
    function hasMaturedUncompletedExits() external view returns (bool);
}
