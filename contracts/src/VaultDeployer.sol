// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ISwapAdapter} from "./interfaces/ISwapAdapter.sol";
import {StakingManager} from "./StakingManager.sol";
import {PristineVault} from "./PristineVault.sol";

/// @title VaultDeployer — vault creation, split out of the factory for EIP-170.
/// @notice PristineVault is feature-dense; embedding its creation code in the
///         factory pushed the factory past the 24,576-byte runtime limit. This
///         deployer holds ONLY the creation logic: it clones the shared
///         StakingManager implementation (EIP-1167 — identical code, per-vault
///         storage), creates the vault, and initializes the manager clone, all
///         in one transaction. It holds no funds and keeps no state beyond the
///         implementation address.
contract VaultDeployer {
    address public immutable managerImplementation;

    constructor(address managerImplementation_) {
        require(managerImplementation_ != address(0), "deployer: zero implementation");
        managerImplementation = managerImplementation_;
    }

    /// @notice Create one vault + its staking-manager clone. `admin` (the
    ///         factory) becomes the vault's config admin and the manager's
    ///         owner, exactly as in the single-contract design.
    function deployVault(
        address borrower,
        address feeRecipient,
        address admin,
        ISwapAdapter swapAdapter,
        uint256 lockoutDuration,
        uint256 stakeRewardBps,
        uint256 stakeExitDelay
    ) external returns (address vaultAddr) {
        address payable managerAddr = payable(Clones.clone(managerImplementation));
        PristineVault vault =
            new PristineVault(borrower, feeRecipient, admin, swapAdapter, StakingManager(managerAddr), lockoutDuration);
        StakingManager(managerAddr).initialize(stakeRewardBps, stakeExitDelay, address(vault), admin);
        return address(vault);
    }
}
