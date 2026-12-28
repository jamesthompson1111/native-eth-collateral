// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {ISwapAdapter} from "./interfaces/ISwapAdapter.sol";
import {IStakingManager} from "./interfaces/IStakingManager.sol";
import {SsvStakingManager} from "./SsvStakingManager.sol";
import {VaultInitCodeA, VaultInitCodeB} from "./VaultInitCode.sol";

/// @notice Protocol-level SSV wiring for every staking manager this deployer
///         creates: the SSV network contracts, the beacon deposit contract,
///         the EIP-7002 withdrawal precompile, the operator set every
///         vault's cluster registers with, and the runway policy (blocks of
///         fee burn the in-flow maintenance targets). Chain- and
///         protocol-level constants — NOT per-vault borrower choices; they
///         are fixed when the factory (and therefore this deployer) is
///         created. Operator selection is a protocol decision: every vault
///         created here registers its validators with this operator set,
///         while each vault's manager remains its own cluster owner with
///         its own DKG-provisioned key shares.
struct SsvManagerConfig {
    address ssvNetwork;
    address ssvViews;
    address depositContract;
    address withdrawalPrecompile;
    uint64[] operatorIds;
    uint256 runwayBlocks;
}

/// @title VaultDeployer — vault creation, split out of the factory for EIP-170.
/// @notice PristineVault is feature-dense; embedding its creation code in the
///         factory pushed the factory past the 24,576-byte runtime limit, and
///         the Phase 2 panel fixes pushed the vault's creation code to
///         25,343 bytes — larger than any contract that could embed it whole
///         in its runtime and still fit EIP-170 itself. The creation code is
///         therefore split across two pure data contracts (VaultInitCodeA /
///         VaultInitCodeB, deployed from this contract's constructor, where
///         only the 49,152-byte init-code limit applies). deployVault clones
///         the shared SsvStakingManager implementation (EIP-1167 — identical
///         code, per-vault storage), concatenates the two chunks, appends
///         the ABI-encoded PristineVault constructor arguments, CREATEs the
///         vault, and initializes the manager clone with the protocol SSV
///         wiring, all in one transaction. It holds no funds and keeps no
///         state beyond the implementation, the chunk-contract addresses
///         and the SSV wiring it was created with. The vault that is
///         created is byte-for-byte the PristineVault compiled from
///         src/PristineVault.sol.
contract VaultDeployer {
    address public immutable managerImplementation;
    address public immutable initCodeA;
    address public immutable initCodeB;

    /// @notice The PristineFactory that deployed this deployer (its
    ///         constructor caller). Vault creation is factory-only: a
    ///         standalone deployer call could otherwise mint vaults whose
    ///         `admin` is arbitrary — including a third party — outside
    ///         the factory's borrower bookkeeping (Wonder Full review
    ///         Cash 5 H1).
    address public immutable factory;

    error NotFactory(address caller);

    modifier onlyFactory() {
        if (msg.sender != factory) revert NotFactory(msg.sender);
        _;
    }

    // Protocol SSV wiring (see SsvManagerConfig). The scalar fields are
    // immutable; the operator set is written once by the constructor and
    // never mutated afterwards (Solidity immutables cannot hold arrays).
    address public immutable ssvNetwork;
    address public immutable ssvViews;
    address public immutable depositContract;
    address public immutable withdrawalPrecompile;
    uint256 public immutable runwayBlocks;
    uint64[] internal _operatorIds;

    constructor(address managerImplementation_, SsvManagerConfig memory config) {
        require(managerImplementation_ != address(0), "deployer: zero implementation");
        factory = msg.sender;
        managerImplementation = managerImplementation_;
        ssvNetwork = config.ssvNetwork;
        ssvViews = config.ssvViews;
        depositContract = config.depositContract;
        withdrawalPrecompile = config.withdrawalPrecompile;
        runwayBlocks = config.runwayBlocks;
        for (uint256 i = 0; i < config.operatorIds.length; i++) {
            _operatorIds.push(config.operatorIds[i]);
        }
        initCodeA = address(new VaultInitCodeA());
        initCodeB = address(new VaultInitCodeB());
    }

    /// @notice The operator set every manager created here registers with.
    function operatorIds() external view returns (uint64[] memory) {
        return _operatorIds;
    }

    /// @notice Create one vault + its SSV staking-manager clone. `admin`
    ///         (the factory) becomes the vault's config admin and the
    ///         manager's owner, exactly as in the single-contract design.
    /// @param expectedExitDuration Estimate ONLY, handed to the SSV
    ///        manager: it fills the seam's `availableAt` planning field.
    ///        Exit readiness is arrival-based, never time-based — this
    ///        value gates nothing.
    function deployVault(
        address borrower,
        address feeRecipient,
        address admin,
        ISwapAdapter swapAdapter,
        uint256 expectedExitDuration
    ) external onlyFactory returns (address vaultAddr) {
        address payable managerAddr = payable(Clones.clone(managerImplementation));
        bytes memory initCode = abi.encodePacked(
            VaultInitCodeA(initCodeA).chunk(),
            VaultInitCodeB(initCodeB).chunk(),
            abi.encode(borrower, feeRecipient, admin, swapAdapter, IStakingManager(managerAddr))
        );
        assembly {
            vaultAddr := create(0, add(initCode, 0x20), mload(initCode))
        }
        require(vaultAddr != address(0), "deployer: vault creation failed");
        SsvStakingManager(managerAddr).initialize(
            ssvNetwork,
            ssvViews,
            depositContract,
            withdrawalPrecompile,
            _operatorIds,
            expectedExitDuration,
            runwayBlocks,
            vaultAddr,
            admin
        );
        return vaultAddr;
    }
}
