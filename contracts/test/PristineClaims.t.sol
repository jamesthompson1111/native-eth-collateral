// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice ERC-721 claim tests: minting, holder-of-record payment, the transfer
///         haircut, fee claims, and priority surviving transfer.
contract PristineClaimsTest is Test {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal lenderC = address(0xCAFE);
    address internal feeRecipient = address(0xFEE);
    address internal stranger = address(0x57A9);

    TestToken internal usdc;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26);
        usdc.mint(address(adapter), 100_000_000e6);
        factory = new PristineFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
    }

    function makeVault(bool zeroServicing_) internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, 300, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        if (zeroServicing_) factory.setVaultFees(payable(v), 50, 0, 1000, 50);
    }

    function makeLoan(PristineVault vault, address lender, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 loanId)
    {
        loanId = makeLoanLocked(vault, lender, principal, rateBps, 0);
    }

    function makeLoanLocked(PristineVault vault, address lender, uint256 principal, uint256 rateBps, uint256 lockoutYears)
        internal
        returns (uint256 loanId)
    {
        usdc.mint(lender, principal);
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        // The borrower posts the terms; the lender funds them unchanged.
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, lockoutYears, block.timestamp + 30 days);
        uint256 fee = (principal * 50 + 9_999) / 10_000;
        usdc.mint(borrower, fee);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(lender);
        loanId = vault.fundOffer(offerId);
    }

    /// @dev Deposit and immediately cycle the auto-staked tranches back to
    ///      liquid (exit requested in the same block, so zero rewards).
    function depositLiquid(PristineVault vault, uint256 amount) internal {
        vm.prank(borrower);
        vault.deposit{value: amount}();
        StakingManager manager = vault.stakingManager();
        uint256 n = manager.positionCount();
        bool any;
        for (uint256 i = 0; i < n; i++) {
            (, , StakingManager.PositionState st,) = manager.getPosition(i);
            if (st == StakingManager.PositionState.Active) {
                vm.prank(borrower);
                vault.requestStakeExit(i);
                any = true;
            }
        }
        if (any) {
            vm.warp(vm.getBlockTimestamp() + 7 days);
            for (uint256 i = 0; i < n; i++) {
                (, , StakingManager.PositionState st,) = manager.getPosition(i);
                if (st == StakingManager.PositionState.Exiting) {
                    vm.prank(borrower);
                    vault.completeStakeExit(i);
                }
            }
        }
    }

    function priorityOf(PristineVault vault, uint256 loanId) internal view returns (uint256 p) {
        (,,,,,,, p,,,,) = vault.loans(loanId);
    }

    /// @dev Hoists the token-id read BEFORE the prank (a getter call would
    ///      consume the prank and the transfer would run as the test contract).
    function transfer(PristineVault vault, address from, address to, uint256 loanId) internal {
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(from);
        vault.transferFrom(from, to, tid);
    }

    // ------------------------------------------------------------------ tests

    function testClaimMintedOnFundingWithTerms() public {
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoan(vault, lenderA, 50_000e6, 500);
        assertEq(vault.ownerOf(vault.claimTokenId(loanId)), lenderA);
        assertEq(vault.holderOf(loanId), lenderA);
        assertEq(vault.balanceOf(lenderA), 1);
        // Terms are in storage and exposed through the token metadata.
        (address origLender,, uint256 principal,,,, uint256 rateBps, uint256 priority,,, uint256 fundedAt,) =
            vault.loans(loanId);
        assertEq(origLender, lenderA);
        assertEq(principal, 50_000e6);
        assertEq(rateBps, 500);
        assertEq(priority, 1);
        assertGt(fundedAt, 0);
        string memory uri = vault.tokenURI(vault.claimTokenId(loanId));
        assertGt(bytes(uri).length, 50);
    }

    function testTransferHaircutExactAndConserving() public {
        PristineVault vault = makeVault(true); // servicing zeroed, rate 0: exact math
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        uint256 totalBefore = vault.totalOutstandingDebt();

        transfer(vault, lenderA, lenderB, loanId);

        // Source claim shaved by exactly ceil(0.5% of 100_000e6) = 500e6.
        assertEq(vault.debtOf(loanId), 99_500e6);
        assertEq(vault.holderOf(loanId), lenderB);
        // The slice is its own claim, held by the fee recipient, same rank.
        assertEq(vault.loanCount(), 2);
        uint256 slice = 1;
        assertEq(vault.debtOf(slice), 500e6);
        assertEq(vault.holderOf(slice), feeRecipient);
        assertEq(priorityOf(vault, slice), priorityOf(vault, loanId));
        // Total claims and the borrower's obligation are unchanged.
        assertEq(vault.totalOutstandingDebt(), totalBefore);
    }

    function testTransferChangesWhoGetsPaid() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 40_000e6, 0);
        transfer(vault, lenderA, lenderB, loanId);

        usdc.mint(borrower, 100_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 aBefore = usdc.balanceOf(lenderA);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_000e6);
        assertEq(usdc.balanceOf(lenderB), 10_000e6); // current holder paid
        assertEq(usdc.balanceOf(lenderA), aBefore); // original lender: nothing
    }

    function testWaterfallPaysCurrentHolderNotOriginalLender() public {
        PristineVault vault = makeVault(true);
        depositLiquid(vault, 100 ether);
        uint256 senior = makeLoan(vault, lenderA, 50_000e6, 0);
        uint256 caller = makeLoan(vault, lenderB, 20_000e6, 0);
        // Senior claim moves to a third party before the call.
        transfer(vault, lenderA, lenderC, senior);
        // No enforcement fee (clean stack): the caller needs no extra funds.
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 aBefore = usdc.balanceOf(lenderA);
        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(uint256(0), uint256(100 ether)));
        // The senior claim (49_750e6 after its haircut) went to its CURRENT
        // holder; its 250e6 fee slice went to the fee recipient as a senior
        // claim payment; the original lender received nothing from the call.
        assertEq(usdc.balanceOf(lenderC), 49_750e6);
        assertEq(usdc.balanceOf(lenderA), aBefore);
        assertEq(vault.debtOf(senior), 0);
        assertEq(vault.debtOf(1 + 1), 0); // slice (loan index 2) also settled
    }

    function testPrioritySurvivesTransfer() public {
        PristineVault vault = makeVault(true);
        uint256 first = makeLoan(vault, lenderA, 10_000e6, 0);
        uint256 second = makeLoan(vault, lenderB, 10_000e6, 0);
        transfer(vault, lenderA, lenderC, first);
        assertEq(priorityOf(vault, first), 1);
        assertEq(priorityOf(vault, second), 2);
        (uint256 seniorId, bool found) = vault.seniorLoanId();
        assertTrue(found);
        assertEq(seniorId, first);
    }

    function testHaircutCompoundsAcrossTransfers() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        transfer(vault, lenderA, lenderB, loanId);
        transfer(vault, lenderB, lenderA, loanId);
        // Second shave: ceil(99_500e6 * 50 / 10_000) = 497.5e6.
        assertEq(vault.debtOf(loanId), 99_002_500_000);
        assertEq(vault.loanCount(), 3);
        assertEq(vault.debtOf(1), 500e6);
        assertEq(vault.debtOf(2), 497_500_000);
        assertEq(vault.holderOf(1), feeRecipient);
        assertEq(vault.holderOf(2), feeRecipient);
        // Still fully conserved.
        assertEq(vault.totalOutstandingDebt(), 100_000e6);
    }

    function testFeeClaimPaysOutThroughRepayment() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        transfer(vault, lenderA, lenderB, loanId);
        uint256 slice = 1;
        // The borrower can repay the protocol's fee claim like any claim —
        // the fee recipient is paid as its holder, no claiming step exists.
        usdc.mint(borrower, 10_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        vm.prank(borrower);
        vault.repayDirect(slice, 500e6);
        // 500e6 claim payment to the recipient as holder — and NO repayment
        // fee on top of it (clean stack): the delta is the claim alone.
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, 500e6);
        assertEq(vault.debtOf(slice), 0);
    }

    function testTransferOfSettledClaimHasNoHaircut() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 10_000e6, 0);
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_000e6);
        uint256 countBefore = vault.loanCount();
        transfer(vault, lenderA, lenderB, loanId);
        assertEq(vault.loanCount(), countBefore); // nothing outstanding, no slice
        assertEq(vault.holderOf(loanId), lenderB);
    }

    function testOperatorTransferIsHaircutIdentically() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vault.approve(stranger, tid);
        vm.prank(stranger);
        vault.transferFrom(lenderA, lenderB, tid);
        assertEq(vault.debtOf(loanId), 99_500e6);
        assertEq(vault.debtOf(1), 500e6);
        assertEq(vault.holderOf(1), feeRecipient);
    }

    function testHaircutScalesWithAccruedInterest() public {
        PristineVault vault = makeVault(true); // servicing zeroed; interest still accrues
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 1000); // 10%
        vm.warp(vm.getBlockTimestamp() + 365 days); // +10_000e6 interest
        transfer(vault, lenderA, lenderB, loanId);
        // Outstanding was 110_000e6; the slice is ceil(0.5%) = 550e6 of claims.
        assertEq(vault.debtOf(loanId) + vault.debtOf(1), 110_000e6);
        assertEq(vault.debtOf(1), 550e6);
    }
    // ------------------------------------------------------- surrender rules
    /// @notice Surrender is redemption, NOT a holder-to-holder transfer: no
    ///         haircut, no fee slice, total claims drop by exactly the
    ///         surrendered amount, and a partial surrender returns the
    ///         instrument with the remainder.
    function testSurrenderSkipsHaircutAndReturnsToken() public {
        PristineVault vault = makeVault(true);
        depositLiquid(vault, 100 ether);
        uint256 loanId = makeLoan(vault, lenderA, 20_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 countBefore = vault.loanCount();
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vault.safeTransferFrom(lenderA, address(vault), tid, abi.encode(uint256(10_000e6)));
        assertEq(vault.loanCount(), countBefore); // no fee slice created
        assertEq(vault.debtOf(loanId), 10_000e6); // exactly the surrendered amount settled
        assertEq(vault.holderOf(loanId), lenderA); // instrument returned with the remainder
        assertEq(usdc.balanceOf(lenderA), 10_000e6); // paid in full — no enforcement fee (clean stack)
    }

    /// @notice A full surrender extinguishes the claim and burns the token.
    function testFullSurrenderBurnsToken() public {
        PristineVault vault = makeVault(true);
        depositLiquid(vault, 100 ether);
        uint256 loanId = makeLoan(vault, lenderA, 20_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vault.safeTransferFrom(lenderA, address(vault), tid, abi.encode(uint256(0)));
        assertEq(vault.debtOf(loanId), 0);
        vm.expectRevert();
        vault.ownerOf(tid);
    }

    /// @notice Before the loan's own unlock time the contract REFUSES the
    ///         instrument: both the surrender (safe transfer in) and a plain
    ///         transfer to the vault revert, and the claim stays with its
    ///         holder.
    function testSurrenderRefusedBeforeLockout() public {
        PristineVault vault = makeVault(true);
        // Borrower posted a 1-YEAR lockout term; no warp, so still inside it.
        uint256 loanId = makeLoanLocked(vault, lenderA, 10_000e6, 0, 1);
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vm.expectRevert();
        vault.safeTransferFrom(lenderA, address(vault), tid, abi.encode(uint256(0)));
        vm.prank(lenderA);
        vm.expectRevert();
        vault.transferFrom(lenderA, address(vault), tid);
        assertEq(vault.holderOf(loanId), lenderA);
    }

}
