// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ISwapAdapter} from "./interfaces/ISwapAdapter.sol";
import {StakingManager} from "./StakingManager.sol";
import {PristineVault} from "./PristineVault.sol";
import {VaultDeployer} from "./VaultDeployer.sol";

/// @title PristineFactory — creates borrower vaults and holds the protocol-admin role.
/// @notice The factory (its owner) is each vault's `admin`: it manages ONLY the
///         loan-token allowlist and fee parameters. It holds no funds and cannot
///         move collateral, alter loans, or force any action in a vault.
///         Creation itself is delegated to a VaultDeployer (deployed in this
///         constructor) so no contract exceeds the EIP-170 runtime limit; each
///         vault's staking manager is an EIP-1167 clone of one shared
///         implementation, owned by this factory — so reward rate and exit
///         delay are fixed at creation for the life of the vault.
contract PristineFactory is Ownable {
    address public immutable feeRecipient;
    ISwapAdapter public immutable swapAdapter;
    VaultDeployer public immutable deployer;

    address[] public vaults;

    event VaultCreated(address indexed vault, address indexed borrower, address stakingManager);

    constructor(address feeRecipient_, ISwapAdapter swapAdapter_) Ownable(msg.sender) {
        require(feeRecipient_ != address(0), "factory: zero fee recipient");
        feeRecipient = feeRecipient_;
        swapAdapter = swapAdapter_;
        StakingManager managerImplementation = new StakingManager(0, 0);
        deployer = new VaultDeployer(address(managerImplementation));
    }

    /// @notice Create a vault for `borrower` with its own staking manager.
    ///         There is NO vault-wide lockout parameter (superseded Dec 26,
    ///         2026): the lockout is a priced term of each borrower-posted
    ///         offer, in years, capped at PristineVault.MAX_LOCKOUT_YEARS.
    /// @param stakeRewardBps Illustrative staking reward rate (README default 300 = 3%).
    /// @param stakeExitDelay Illustrative staking exit delay (README default 7 days).
    function createVault(address borrower, uint256 stakeRewardBps, uint256 stakeExitDelay)
        external
        returns (address vaultAddr)
    {
        vaultAddr = deployer.deployVault(borrower, feeRecipient, address(this), swapAdapter, stakeRewardBps, stakeExitDelay);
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
    ///         The clean stack has exactly four fees: origination, servicing,
    ///         staking spread, transfer haircut.
    function setVaultFees(
        address payable vault,
        uint256 originationBps,
        uint256 servicingBps,
        uint256 stakingSpreadBps,
        uint256 transferBps
    ) external onlyOwner {
        PristineVault(vault).setFeeParams(originationBps, servicingBps, stakingSpreadBps, transferBps);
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
