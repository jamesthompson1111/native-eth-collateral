// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Fuzz layer of Pristine's in-house security review (see REALITY.md):
///         the waterfall / interest / servicing / fee accounting is verified
///         against independently computed expectations over randomized inputs,
///         not just hand-picked examples.
contract PristineFuzzTest is Test {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal lenderC = address(0xCAFE);
    address internal feeRecipient = address(0xFEE);

    TestToken internal usdc;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    uint256 internal constant USDC_RATE = 5e26; // ETH $2,000 reference

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), USDC_RATE);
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
        usdc.mint(lender, principal);
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        // The borrower posts the terms; the lender funds them unchanged.
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, 0, block.timestamp + 30 days);
        // Borrower pays the origination fee from their own funds.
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

    function ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a + b - 1) / b;
    }

    /// @notice debtOf must always equal principal + ceil interest; the servicing
    ///         ledger must always equal ceil ETH servicing on the principal's
    ///         ETH value at funding (10 bps/yr) — separate books, separate
    ///         denominations.
    function testFuzz_AccrualMath(uint256 principal, uint256 rateBps, uint256 elapsed) public {
        principal = bound(principal, 1, 1e12);
        rateBps = bound(rateBps, 0, 3000);
        elapsed = bound(elapsed, 0, 5 * 365 days);
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoan(vault, lenderA, principal, rateBps);
        vm.warp(vm.getBlockTimestamp() + elapsed);
        uint256 interest = ceilDiv(principal * rateBps * elapsed, 10_000 * 365 days);
        uint256 ethBasis = adapter.quoteEthForExactTokens(address(usdc), principal);
        uint256 servicing = ceilDiv(ethBasis * 10 * elapsed, 10_000 * 365 days);
        assertEq(vault.debtOf(loanId), principal + interest);
        assertEq(vault.servicingOwedOf(loanId), servicing);
    }

    /// @notice Origination fee is always ceil(0.5% of principal), paid by the
    ///         borrower on top; the borrower receives and owes the full principal.
    function testFuzz_OriginationFee(uint256 principal) public {
        principal = bound(principal, 1, 1e12);
        PristineVault vault = makeVault(false);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        uint256 borrowerBefore = usdc.balanceOf(borrower);
        uint256 loanId = makeLoan(vault, lenderA, principal, 0);
        uint256 expectedFee = ceilDiv(principal * 50, 10_000);
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, expectedFee);
        // The helper minted the borrower exactly the fee to fund it; the
        // disbursement was the full principal and the fee left the borrower's
        // own balance: net delta = fee minted + principal - fee = principal.
        assertEq(usdc.balanceOf(borrower) - borrowerBefore, principal);
        assertEq(vault.debtOf(loanId), principal);
    }

    /// @notice Direct repayment splits are exact for any amount: the claim
    ///         payment reaches the lender IN FULL (never netted); the accrued
    ///         servicing is drawn in ETH out of collateral to the recipient
    ///         (never in loan tokens — there is NO repayment fee, clean
    ///         stack); and the amount due falls by exactly the amount applied.
    function testFuzz_DirectRepaySplit(uint256 principal, uint256 rateBps, uint256 elapsed, uint256 repay) public {
        principal = bound(principal, 1e6, 1e11);
        rateBps = bound(rateBps, 0, 3000);
        elapsed = bound(elapsed, 0, 2 * 365 days);
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoan(vault, lenderA, principal, rateBps);
        uint256 ethBasis = adapter.quoteEthForExactTokens(address(usdc), principal);
        uint256 servicing = ceilDiv(ethBasis * 10 * elapsed, 10_000 * 365 days);
        // Collateral for the servicing draw (sub-tranche at these sizes, so
        // it stays liquid and the draw completes in the repay transaction).
        vm.prank(borrower);
        vault.deposit{value: servicing + 1 ether}();
        vm.warp(vm.getBlockTimestamp() + elapsed);
        uint256 due = vault.debtOf(loanId);
        repay = bound(repay, 1, due);

        usdc.mint(borrower, due + 1e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 lenderBefore = usdc.balanceOf(lenderA);
        uint256 feeTokensBefore = usdc.balanceOf(feeRecipient);
        uint256 feeEthBefore = feeRecipient.balance;
        vm.prank(borrower);
        vault.repayDirect(loanId, repay);
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, repay); // paid whole
        assertEq(usdc.balanceOf(feeRecipient), feeTokensBefore); // no token fee at all
        assertEq(feeRecipient.balance - feeEthBefore, servicing); // servicing in ETH
        assertEq(vault.debtOf(loanId), due - repay);
        assertEq(vault.servicingOwedOf(loanId), 0);
    }

    /// @notice Waterfall ordering holds for any sizes: the senior is paid IN
    ///         FULL first, the caller receives its full ask with NO
    ///         enforcement fee taken or charged (clean stack), and a junior
    ///         below the caller is never touched.
    function testFuzz_WaterfallSeniorFirst(uint256 seniorAmt, uint256 callerAmt, uint256 callerReq) public {
        seniorAmt = bound(seniorAmt, 1e6, 50_000e6);
        callerAmt = bound(callerAmt, 1e6, 50_000e6);
        PristineVault vault = makeVault(true); // servicing zeroed: isolate ordering
        depositLiquid(vault, 500 ether);
        uint256 senior = makeLoan(vault, lenderA, seniorAmt, 0);
        uint256 caller = makeLoan(vault, lenderB, callerAmt, 0);
        uint256 below = makeLoan(vault, lenderC, 7_000e6, 0);
        callerReq = bound(callerReq, 1, callerAmt);

        vm.warp(vm.getBlockTimestamp() + 2 days);
        uint256 lenderABefore = usdc.balanceOf(lenderA);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(callerReq, uint256(1_000 ether)));

        (,,,,,,,, PristineVault.LoanStatus seniorStatus,,,) = vault.loans(senior);
        assertEq(uint256(seniorStatus), uint256(PristineVault.LoanStatus.Repaid));
        assertEq(usdc.balanceOf(lenderA) - lenderABefore, seniorAmt);
        // The caller ends holding exactly its full ask — nothing was taken
        // from the recovery and nothing was charged on top.
        assertEq(usdc.balanceOf(lenderB), callerReq);
        assertEq(usdc.balanceOf(feeRecipient), feeBefore); // zero enforcement take
        assertEq(vault.debtOf(below), 7_000e6);
        assertEq(usdc.balanceOf(lenderC), 0);
    }
}
