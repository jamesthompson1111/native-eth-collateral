// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {IStakingManager} from "../src/interfaces/IStakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice ERC-721 claim tests: minting, holder-of-record payment, clean
///         transfers (no fee taken, no claim minted), and priority
///         surviving transfer.
contract PristineClaimsTest is Test, SsvFactoryFixture {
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
        factory = makeSsvFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
    }

    function makeVault(bool zeroServicing_) internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        if (zeroServicing_) factory.setVaultFees(payable(v), 50, 0, 1000);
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
        vm.prank(lender);
        loanId = vault.fundOffer(offerId);
    }

    /// @dev Deposit and immediately cycle the auto-staked tranches back to
    ///      liquid (exit requested in the same block, so zero rewards).
    function depositLiquid(PristineVault vault, uint256 amount) internal {
        vm.prank(borrower);
        vault.deposit{value: amount}();
        IStakingManager manager = vault.stakingManager();
        uint256 n = manager.positionCount();
        bool any;
        for (uint256 i = 0; i < n; i++) {
            (, , IStakingManager.PositionState st,) = manager.getPosition(i);
            if (st == IStakingManager.PositionState.Active) {
                vm.prank(borrower);
                vault.requestStakeExit(i);
                any = true;
            }
        }
        if (any) {
            vm.warp(vm.getBlockTimestamp() + 7 days);
            for (uint256 i = 0; i < n; i++) {
                (, , IStakingManager.PositionState st,) = manager.getPosition(i);
                if (st == IStakingManager.PositionState.Exiting && manager.exitReady(i)) {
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

    function testTransferIsCleanAndConserving() public {
        PristineVault vault = makeVault(true); // servicing zeroed, rate 0: exact math
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        uint256 totalBefore = vault.totalOutstandingDebt();

        transfer(vault, lenderA, lenderB, loanId);

        // The claim moves WHOLE: no slice taken (the transfer haircut was
        // cut, Dec 27, 2026), amount and rank unchanged.
        assertEq(vault.debtOf(loanId), 100_000e6);
        assertEq(vault.holderOf(loanId), lenderB);
        assertEq(priorityOf(vault, loanId), 1);
        // No fee claim is minted: the loan count is unchanged and the fee
        // recipient holds nothing.
        assertEq(vault.loanCount(), 1);
        assertEq(vault.balanceOf(feeRecipient), 0);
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
        // The senior claim (the full 50_000e6 — transfers take no slice)
        // went to its CURRENT holder; the original lender received nothing
        // from the call.
        assertEq(usdc.balanceOf(lenderC), 50_000e6);
        assertEq(usdc.balanceOf(lenderA), aBefore);
        assertEq(vault.debtOf(senior), 0);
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

    function testRepeatedTransfersNeverShrinkClaim() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        transfer(vault, lenderA, lenderB, loanId);
        transfer(vault, lenderB, lenderA, loanId);
        // No compounding, no shrinkage: the claim is intact after a chain
        // of transfers and no fee claims were minted along the way.
        assertEq(vault.debtOf(loanId), 100_000e6);
        assertEq(vault.loanCount(), 1);
        assertEq(vault.balanceOf(feeRecipient), 0);
        assertEq(vault.holderOf(loanId), lenderA);
        // Still fully conserved.
        assertEq(vault.totalOutstandingDebt(), 100_000e6);
    }

    function testTransferMintsNoFeeClaim() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        transfer(vault, lenderA, lenderB, loanId);
        // The protocol takes nothing from a transfer: the fee recipient
        // holds no claim token and is owed nothing by the moved claim.
        assertEq(vault.balanceOf(feeRecipient), 0);
        assertEq(vault.loanCount(), 1);
        assertEq(vault.debtOf(loanId), 100_000e6);
    }

    /// @notice BURN-ON-REPAYMENT (owner-directed, Dec 28, 2026): a claim
    ///         NFT is burned in the same transaction that pays its loan
    ///         in full. This test replaces the pre-ruling
    ///         testTransferOfSettledClaimStaysClean, which asserted the
    ///         old behavior (a settled claim's NFT stayed live and
    ///         transferable) that the ruling abolished.
    function testDirectFullRepaymentBurnsClaim() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 10_000e6, 0);
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_000e6);
        assertEq(vault.debtOf(loanId), 0);
        // The instrument is gone in the same transaction: no live NFT
        // for a settled loan, nothing left to transfer or present.
        uint256 tid = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid);
        assertEq(vault.balanceOf(lenderA), 0);
        assertEq(vault.loanCount(), 1); // the loan record itself remains
    }

    /// @notice Burn-on-repayment, waterfall path: a JUNIOR surrenders and
    ///         the waterfall pays the SENIOR in full — the senior's NFT
    ///         burns in the same transaction even though the senior never
    ///         surrendered anything (owner-directed, Dec 28, 2026).
    function testWaterfallBurnsSeniorClaimPaidInFull() public {
        PristineVault vault = makeVault(true);
        depositLiquid(vault, 100 ether);
        uint256 senior = makeLoan(vault, lenderA, 50_000e6, 0);
        uint256 caller = makeLoan(vault, lenderB, 20_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(uint256(0), uint256(100 ether)));
        // Senior paid in full by the waterfall…
        assertEq(usdc.balanceOf(lenderA), 50_000e6);
        assertEq(vault.debtOf(senior), 0);
        // …and the senior's claim NFT no longer exists.
        uint256 seniorTid = vault.claimTokenId(senior);
        vm.expectRevert();
        vault.ownerOf(seniorTid);
        assertEq(vault.balanceOf(lenderA), 0);
    }

    /// @notice Burn-on-repayment, collateral-funded path: repaying the
    ///         senior claim in full out of collateral burns its NFT in
    ///         the same transaction.
    function testCollateralFullRepaymentBurnsClaim() public {
        PristineVault vault = makeVault(true);
        depositLiquid(vault, 100 ether);
        uint256 loanId = makeLoan(vault, lenderA, 20_000e6, 0);
        vm.prank(borrower);
        vault.repayCollateral(20_000e6, 100 ether);
        assertEq(usdc.balanceOf(lenderA), 20_000e6);
        assertEq(vault.debtOf(loanId), 0);
        uint256 tid = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid);
        assertEq(vault.balanceOf(lenderA), 0);
    }

    /// @notice Partial payments NEVER burn: a partially repaid claim
    ///         keeps its NFT, its holder and its remaining debt.
    function testPartialDirectRepaymentKeepsClaim() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 40_000e6, 0);
        usdc.mint(borrower, 100_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, 15_000e6);
        assertEq(vault.debtOf(loanId), 25_000e6);
        assertEq(vault.ownerOf(vault.claimTokenId(loanId)), lenderA);
        assertEq(vault.holderOf(loanId), lenderA);
    }

    /// @notice Shortfall waterfall: the senior is paid in full (and
    ///         burned); the caller recovers only part of a partial
    ///         surrender, and the UNSURRENDERED remainder keeps its NFT —
    ///         returned to the caller, loan still Active at the reduced
    ///         outstanding. Partial never burns.
    function testShortfallPartialSurrenderKeepsClaim() public {
        PristineVault vault = makeVault(true);
        // 26 ETH covers the senior's ~25.08 ETH full step and only part
        // of the caller's 5_000e6 surrendered slice (~2.51 ETH).
        depositLiquid(vault, 26 ether);
        uint256 senior = makeLoan(vault, lenderA, 50_000e6, 0);
        uint256 caller = makeLoan(vault, lenderB, 20_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(uint256(5_000e6), uint256(100 ether)));
        // Senior paid in full and burned.
        assertEq(usdc.balanceOf(lenderA), 50_000e6);
        uint256 seniorTid = vault.claimTokenId(senior);
        vm.expectRevert();
        vault.ownerOf(seniorTid);
        // Caller recovered something (gate) but not the whole slice; the
        // unsurrendered 15_000e6 remainder is untouched and the NFT is
        // back with the caller.
        assertGt(usdc.balanceOf(lenderB), 0);
        assertLt(usdc.balanceOf(lenderB), 5_000e6);
        assertEq(vault.debtOf(caller), 15_000e6);
        assertEq(vault.holderOf(caller), lenderB);
        assertEq(vault.ownerOf(callerTid), lenderB);
    }

    function testOperatorTransferIsCleanIdentically() public {
        PristineVault vault = makeVault(true);
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 0);
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vault.approve(stranger, tid);
        vm.prank(stranger);
        vault.transferFrom(lenderA, lenderB, tid);
        // An operator/approved move is a plain transfer: the claim arrives
        // whole and no fee claim appears.
        assertEq(vault.debtOf(loanId), 100_000e6);
        assertEq(vault.loanCount(), 1);
        assertEq(vault.holderOf(loanId), lenderB);
    }

    function testTransferPreservesAccruedInterest() public {
        PristineVault vault = makeVault(true); // servicing zeroed; interest still accrues
        uint256 loanId = makeLoan(vault, lenderA, 100_000e6, 1000); // 10%
        vm.warp(vm.getBlockTimestamp() + 365 days); // +10_000e6 interest
        transfer(vault, lenderA, lenderB, loanId);
        // Principal + accrued interest cross the transfer untouched.
        assertEq(vault.debtOf(loanId), 110_000e6);
        assertEq(vault.loanCount(), 1);
    }
    // ------------------------------------------------------- surrender rules
    /// @notice Surrender settles exactly the surrendered amount: no new
    ///         claim is created by it, total claims drop by exactly the
    ///         surrendered amount, and a partial surrender returns the
    ///         instrument with the remainder.
    function testSurrenderReturnsTokenWithRemainder() public {
        PristineVault vault = makeVault(true);
        depositLiquid(vault, 100 ether);
        uint256 loanId = makeLoan(vault, lenderA, 20_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 countBefore = vault.loanCount();
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vault.safeTransferFrom(lenderA, address(vault), tid, abi.encode(uint256(10_000e6)));
        assertEq(vault.loanCount(), countBefore); // surrender mints nothing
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
