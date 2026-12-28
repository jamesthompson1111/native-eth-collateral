// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {SsvStakingManager} from "../src/SsvStakingManager.sol";
import {IStakingManager} from "../src/interfaces/IStakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice Wiring tests for the SSV swap (owner-approved Dec 27, 2026):
///         vaults born through the factory carry SsvStakingManager clones
///         — never the escrow manager — and the full deposit → stake →
///         fund → transfer → surrender flow works end to end against the
///         SSV manager (mocked SSV leg, as in the SSV suite). Escrow-model
///         semantics are covered separately by the suites that build
///         escrow vaults directly.
contract SsvWiringTest is SsvFactoryFixture {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal holderC = address(0xCAFE);
    address internal feeRecipient = address(0xFEE);

    TestToken internal usdc;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26); // ETH $2,000 reference
        usdc.mint(address(adapter), 100_000_000e6);
        factory = makeSsvFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
        vm.deal(address(this), 100_000 ether);
    }

    // -------------------------------------------------------------- helpers

    function assertOperatorIds(uint64[] memory got) internal {
        uint64[] memory want = fixtureOperatorIds();
        assertEq(got.length, want.length);
        for (uint256 i = 0; i < want.length; i++) {
            assertEq(got[i], want[i]);
        }
    }

    function makeVault() internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, 35 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        factory.setVaultFees(payable(v), 50, 0, 1000); // servicing zeroed: exact arithmetic
    }

    function deposit(PristineVault vault, uint256 amount) internal {
        vm.prank(borrower);
        vault.deposit{value: amount}();
    }

    function makeLoan(PristineVault vault, address lender, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 loanId)
    {
        usdc.mint(lender, principal);
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        // The borrower posts the terms; the lender funds them unchanged.
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, 0, block.timestamp + 30 days);
        vm.prank(lender);
        loanId = vault.fundOffer(offerId);
    }

    function priorityOf(PristineVault vault, uint256 loanId) internal view returns (uint256 p) {
        (,,,,,,, p,,,,) = vault.loans(loanId);
    }

    function statusOf(PristineVault vault, uint256 loanId) internal view returns (uint256) {
        (,,,,,,,, PristineVault.LoanStatus st,,,) = vault.loans(loanId);
        return uint256(st);
    }

    function surrender(PristineVault vault, address holder, uint256 loanId, uint256 amount, uint256 maxEth) internal {
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(holder);
        vault.safeTransferFrom(holder, address(vault), tid, abi.encode(amount, maxEth));
    }

    // ---------------------------------------------------------------- tests

    /// @notice A factory-made vault's staking manager is an EIP-1167 clone
    ///         of the shared SsvStakingManager implementation — wired to
    ///         the protocol SSV config, owned by the factory, serving this
    ///         vault — and is NOT the escrow manager (different code: the
    ///         clone's runtime is the 45-byte proxy stub, and the address
    ///         answers SSV-only getters).
    function testFactoryVaultHoldsSsvClone() public {
        PristineVault vault = makeVault();
        address managerAddr = address(vault.stakingManager());

        // EIP-1167 clone of the shared implementation.
        assertTrue(managerAddr != address(fixtureManagerImpl));
        bytes memory expectedCode = abi.encodePacked(
            bytes10(0x363d3d373d3d3d363d73), address(fixtureManagerImpl), bytes15(0x5af43d82803e903d91602b57fd5bf3)
        );
        assertEq(managerAddr.code, expectedCode);
        assertEq(factory.deployer().managerImplementation(), address(fixtureManagerImpl));

        // The clone is initialized with the protocol SSV wiring.
        SsvStakingManager manager = ssvManagerOf(vault);
        assertEq(address(manager.ssvNetwork()), address(fixtureSsv));
        assertEq(address(manager.ssvViews()), address(fixtureSsv));
        assertEq(address(manager.depositContract()), address(fixtureBeaconDeposit));
        assertEq(manager.withdrawalPrecompile(), address(fixturePrecompile));
        assertOperatorIds(manager.operatorIds());
        assertEq(manager.runwayBlocks(), FIXTURE_RUNWAY_BLOCKS);
        assertEq(manager.expectedExitDuration(), 35 days);
        assertEq(manager.vault(), address(vault));
        assertEq(manager.owner(), address(factory));

        // The deployer carries the same wiring it initialized the clone with.
        assertEq(factory.deployer().ssvNetwork(), address(fixtureSsv));
        assertOperatorIds(factory.deployer().operatorIds());
    }

    /// @notice Clones are per-vault: two vaults, two managers, and one
    ///         vault's provisioned slots are invisible to the other.
    function testClonesArePerVault() public {
        PristineVault vaultA = makeVault();
        PristineVault vaultB = makeVault();
        assertTrue(address(vaultA.stakingManager()) != address(vaultB.stakingManager()));
        assertEq(ssvManagerOf(vaultA).vault(), address(vaultA));
        assertEq(ssvManagerOf(vaultB).vault(), address(vaultB));

        provisionSlot(factory, vaultA, 0x51, 32 ether);
        assertEq(ssvManagerOf(vaultA).provisionedCount(), 1);
        assertEq(ssvManagerOf(vaultB).provisionedCount(), 0);
    }

    /// @notice Stake-on-availability: with no DKG slot provisioned, a
    ///         tranche-sized deposit does NOT revert and nothing stakes —
    ///         the collateral stays liquid and the ordinary loan flow
    ///         (fund → claim → surrender against liquid collateral) works.
    function testNoSlotDepositStaysLiquidAndLoanFlowWorks() public {
        PristineVault vault = makeVault();
        deposit(vault, 100 ether);
        IStakingManager manager = vault.stakingManager();
        assertEq(manager.positionCount(), 0);
        assertEq(manager.totalLockedPrincipal(), 0);
        assertEq(vault.liquidEth(), 100 ether);

        uint256 loanId = makeLoan(vault, lenderA, 10_000e6, 0);
        assertEq(vault.holderOf(loanId), lenderA);
        assertEq(vault.ownerOf(vault.claimTokenId(loanId)), lenderA);

        surrender(vault, lenderA, loanId, 0, 100 ether);
        assertEq(usdc.balanceOf(lenderA), 10_000e6); // paid in full from liquid collateral
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
    }

    /// @notice The end-to-end flow on the production wiring: deposit
    ///         auto-stakes through the SSV manager (beacon deposit + SSV
    ///         registration against the mocks), two claims are funded, the
    ///         senior claim transfers whole (principal + rank unchanged),
    ///         and the junior's surrender pends against the staked
    ///         position, lands on the exit arrival, and pays the senior
    ///         holder IN FULL before the junior sees a unit.
    function testStakeTransferAndSeniorFirstSurrender() public {
        PristineVault vault = makeVault();
        SsvStakingManager manager = ssvManagerOf(vault);
        provisionSlot(factory, vault, 0x52, 96 ether);
        seedManager(factory, vault, FIXTURE_SEED);

        // Deposit 100 ETH: one 96 ETH SSV position, 4 ETH liquid.
        deposit(vault, 100 ether);
        assertEq(manager.positionCount(), 1);
        assertEq(manager.totalLockedPrincipal(), 96 ether);
        assertEq(vault.liquidEth(), 4 ether);
        // The stake really went through the SSV leg: beacon deposit made
        // and validator registered on the (mock) network.
        assertEq(fixtureBeaconDeposit.depositCount(), 1);
        assertTrue(fixtureSsv.getValidator(address(manager), fixturePubkey(0x52)));

        // Senior (A, priority 1) and junior (B, priority 2) fund.
        uint256 senior = makeLoan(vault, lenderA, 10_000e6, 0);
        uint256 junior = makeLoan(vault, lenderB, 7_000e6, 0);
        assertEq(priorityOf(vault, senior), 1);
        assertEq(priorityOf(vault, junior), 2);

        // Whole-claim transfer of the senior claim A -> C: principal and
        // rank unchanged, holder of record is now C.
        uint256 seniorTid = vault.claimTokenId(senior);
        vm.prank(lenderA);
        vault.transferFrom(lenderA, holderC, seniorTid);
        assertEq(vault.holderOf(senior), holderC);
        assertEq(priorityOf(vault, senior), 1);
        (,, uint256 seniorPrincipal,,,,,,,,,) = vault.loans(senior);
        assertEq(seniorPrincipal, 10_000e6);

        // Junior surrenders in full: needs ~8.5 ETH of collateral value,
        // only 4 is liquid — the call pends and the vault requests the
        // staking exit.
        surrender(vault, lenderB, junior, 0, 1_000 ether);
        (bool active,,,,,) = vault.pendingCall();
        assertTrue(active);
        (, , IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Exiting));
        assertFalse(manager.exitReady(0)); // nothing has arrived yet

        // The exit sweep lands (principal only) and is reconciled; the
        // pending call executes: senior holder C is paid 10,000e6 IN
        // FULL before junior B receives its 7,000e6.
        deliverArrival(vault, 0, 96 ether);
        assertTrue(manager.exitReady(0));
        vault.executePendingCall(1_000 ether);
        assertEq(usdc.balanceOf(holderC), 10_000e6);
        assertEq(usdc.balanceOf(lenderB), 7_000e6);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Repaid));
        assertEq(statusOf(vault, junior), uint256(PristineVault.LoanStatus.Repaid));
        (bool stillActive,,,,,) = vault.pendingCall();
        assertFalse(stillActive);
        assertEq(manager.totalLockedPrincipal(), 0);
    }
}
