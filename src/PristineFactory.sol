// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ISwapAdapter} from "./interfaces/ISwapAdapter.sol";
import {PristineVault} from "./PristineVault.sol";
import {VaultDeployer, SsvManagerConfig} from "./VaultDeployer.sol";

/// @title PristineFactory — creates borrower vaults and holds the protocol-admin role.
/// @notice The factory (its owner) is each vault's `admin`: it manages ONLY the
///         loan-token allowlist and fee parameters. It holds no funds and cannot
///         move collateral, alter loans, or force any action in a vault.
///         Creation itself is delegated to a VaultDeployer (deployed in this
///         constructor) so no contract exceeds the EIP-170 runtime limit; each
///         vault's staking manager is an EIP-1167 clone of one shared
///         SsvStakingManager implementation, owned by this factory and
///         initialized at creation with the protocol SSV wiring this factory
///         was created with (network contracts, operator set, runway
///         policy — see VaultDeployer's SsvManagerConfig).
contract PristineFactory is Ownable {
    address public immutable feeRecipient;
    ISwapAdapter public immutable swapAdapter;
    VaultDeployer public immutable deployer;

    address[] public vaults;

    event VaultCreated(address indexed vault, address indexed borrower, address stakingManager);

    /// @param managerImplementation_ The shared SsvStakingManager
    ///        implementation every vault's manager is cloned from
    ///        (EIP-1167). Deployed by the caller and passed in: embedding
    ///        its creation code here, on top of the VaultDeployer's (which
    ///        carries the vault init-code chunks), would push this
    ///        factory's own creation code past the EIP-3860 init-code
    ///        limit of 49,152 bytes — the same size pressure that split
    ///        vault creation into the VaultDeployer, one level up.
    /// @param ssvConfig Protocol SSV wiring handed to the VaultDeployer:
    ///        every staking manager created through this factory is an
    ///        SsvStakingManager clone initialized with it (SSV wiring,
    ///        owner-approved Dec 27, 2026).
    constructor(
        address feeRecipient_,
        ISwapAdapter swapAdapter_,
        address managerImplementation_,
        SsvManagerConfig memory ssvConfig
    ) Ownable(msg.sender) {
        require(feeRecipient_ != address(0), "factory: zero fee recipient");
        require(managerImplementation_ != address(0), "factory: zero implementation");
        feeRecipient = feeRecipient_;
        swapAdapter = swapAdapter_;
        deployer = new VaultDeployer(managerImplementation_, ssvConfig);
    }

    /// @notice Create a vault for `borrower` with its own SSV staking
    ///         manager. There is NO vault-wide lockout parameter (superseded
    ///         Dec 26, 2026): the lockout is a priced term of each
    ///         borrower-posted offer, in years, capped at
    ///         PristineVault.MAX_LOCKOUT_YEARS.
    /// @param expectedExitDuration Expected full-exit duration estimate for
    ///        the SSV manager's planning field (the SSV suite's research
    ///        default is 35 days). ESTIMATE ONLY: exit readiness is
    ///        arrival-based; this value gates nothing.
    function createVault(address borrower, uint256 expectedExitDuration) external returns (address vaultAddr) {
        vaultAddr = deployer.deployVault(borrower, feeRecipient, address(this), swapAdapter, expectedExitDuration);
        PristineVault vault = PristineVault(payable(vaultAddr));
        vaults.push(vaultAddr);
        emit VaultCreated(vaultAddr, borrower, address(vault.stakingManager()));
    }

    /// @notice Allowlist a loan token on a vault created by this factory.
    function setVaultToken(address payable vault, address token, bool allowed) external onlyOwner {
        PristineVault(vault).setAllowedToken(token, allowed);
    }

    /// @notice Lower a vault's fee stack (hard maximums + downward-only
    ///         ratchet enforced inside the vault; fees can never be raised).
    ///         The clean stack has exactly three fees: origination, servicing,
    ///         staking spread.
    function setVaultFees(
        address payable vault,
        uint256 originationBps,
        uint256 servicingBps,
        uint256 stakingSpreadBps
    ) external onlyOwner {
        PristineVault(vault).setFeeParams(originationBps, servicingBps, stakingSpreadBps);
    }

    /// @notice Repoint a vault's single fee recipient.
    function setVaultFeeRecipient(address payable vault, address recipient) external onlyOwner {
        PristineVault(vault).setFeeRecipient(recipient);
    }

    /// @notice Configure a vault's wSOL settlement-size cap (see PristineVault).
    function setVaultWsolCap(address payable vault, address token, uint256 cap) external onlyOwner {
        PristineVault(vault).setWsolCap(token, cap);
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }
}
