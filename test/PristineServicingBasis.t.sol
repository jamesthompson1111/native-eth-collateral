// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice Owner correction (Dec 27, 2026) — servicing basis tests.
///         The per-loan funding-time basis (principal's ETH value at
///         funding, spot/TWAP-quoted) is DELETED. Servicing is 0.1%/yr on
///         the vault's TOTAL collateral (liquid + staked principal),
///         accruing ONLY while at least one loan is active, as ONE
///         vault-level accrual. These tests pin the four required
///         behaviors: (a) accrual starts at first funding, (b) accrual
///         stops when the last loan closes, (c) concurrent loans do not
///         stack, (d) the basis tracks mid-loan balance changes.
contract PristineServicingBasisTest is Test, SsvFactoryFixture {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal feeRecipient = address(0xFEE);

    TestToken internal usdc;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26);
        usdc.mint(address(adapter), 100_000_000e6);
        factory = makeSsvFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
    }

    function makeVault() internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
    }

    function deposit(PristineVault vault, uint256 amount) internal {
        vm.prank(borrower);
        vault.deposit{value: amount}();
    }

    function makeLoan(address lender, PristineVault vault, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 loanId)
    {
        usdc.mint(lender, principal);
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, 0, vm.getBlockTimestamp() + 30 days);
        vm.prank(lender);
        loanId = vault.fundOffer(offerId);
    }

    function repayAll(PristineVault vault, uint256 loanId) internal {
        uint256 due = vault.debtOf(loanId);
        usdc.mint(borrower, due);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, due);
    }

    /// (a) Accrual starts at first funding: deposits sitting in a vault
    ///     with NO loan accrue zero, however long they sit; the clock
    ///     starts at the funding block, not the deposit block.
    function testServicingStartsAtFirstFunding() public {
        PristineVault vault = makeVault();
        deposit(vault, 10 ether);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.totalServicingOwed(), 0); // pure depositor: no active loan, no accrual
        uint256 loanId = makeLoan(lenderA, vault, 1_000e6, 0);
        assertEq(vault.totalServicingOwed(), 0); // nothing retroactive to the deposit year
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // One year on 10 ETH total collateral at 10 bps = 0.01 ETH exactly.
        assertEq(vault.totalServicingOwed(), 0.01 ether);
        assertEq(vault.servicingOwedOf(loanId), 0.01 ether);
    }

    /// (b) Accrual stops when the last loan closes: after full repayment
    ///     (which draws the ledger), further time adds nothing.
    function testServicingStopsWhenLastLoanCloses() public {
        PristineVault vault = makeVault();
        deposit(vault, 10 ether);
        uint256 loanId = makeLoan(lenderA, vault, 1_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.totalServicingOwed(), 0.01 ether);
        repayAll(vault, loanId); // settlement touch draws the full ledger
        assertEq(vault.totalServicingOwed(), 0);
        assertEq(feeRecipient.balance, 0.01 ether);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.totalServicingOwed(), 0); // no active loan: clock stopped
    }

    /// (c) Two concurrent loans do NOT double-count: same collateral,
    ///     same period — identical accrual to a single-loan vault.
    function testServicingDoesNotStackAcrossLoans() public {
        PristineVault one = makeVault();
        deposit(one, 10 ether);
        makeLoan(lenderA, one, 1_000e6, 0);

        PristineVault two = makeVault();
        deposit(two, 10 ether);
        makeLoan(lenderA, two, 1_000e6, 0);
        makeLoan(lenderB, two, 2_000e6, 0);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(one.totalServicingOwed(), 0.01 ether);
        assertEq(two.totalServicingOwed(), 0.01 ether); // NOT 0.02: one vault-level accrual
    }

    /// (d) The basis tracks balance changes: a mid-loan deposit steps the
    ///     accrual rate up from the deposit block, and a partial
    ///     withdrawal (permitted once debt-free) steps the basis down
    ///     for the next loan.
    function testServicingBasisTracksDepositAndWithdrawal() public {
        PristineVault vault = makeVault();
        deposit(vault, 10 ether);
        uint256 loanId = makeLoan(lenderA, vault, 1_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.totalServicingOwed(), 0.01 ether); // yr 1 on 10 ETH

        deposit(vault, 10 ether); // mid-loan: basis steps up to 20 ETH
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.totalServicingOwed(), 0.01 ether + 0.02 ether); // + yr 2 on 20 ETH

        repayAll(vault, loanId); // draws the 0.03 ETH ledger from collateral
        assertEq(vault.totalServicingOwed(), 0);
        assertEq(feeRecipient.balance, 0.03 ether);
        // Collateral now 20 - 0.03 = 19.97 ETH, debt-free: a partial
        // withdrawal of half the remainder is permitted.
        uint256 half = vault.liquidEth() / 2;
        vm.prank(borrower);
        vault.withdraw(half);
        uint256 basisAfter = vault.totalCollateralEth();
        assertEq(basisAfter, 19.97 ether - half);

        uint256 loan2 = makeLoan(lenderB, vault, 1_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // One year on the reduced basis, rounded up to the wei.
        uint256 expected = (basisAfter * 10 * 365 days + (10_000 * 365 days - 1)) / (10_000 * 365 days);
        assertEq(vault.totalServicingOwed(), expected);
        assertEq(vault.servicingOwedOf(loan2), expected);
        assertLt(vault.totalServicingOwed(), 0.01 ether); // below the old 10 ETH rate
    }
}
