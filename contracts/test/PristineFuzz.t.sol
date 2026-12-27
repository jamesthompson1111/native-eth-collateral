// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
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
        address v = factory.createVault(borrower, 1 days, 300, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        if (zeroServicing_) factory.setVaultFees(payable(v), 50, 0, 50, 50, 1000, 50);
    }

    function makeLoan(PristineVault vault, address lender, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 loanId)
    {
        usdc.mint(lender, principal);
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(lender);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, block.timestamp + 30 days);
        // Borrower pays the origination fee from their own funds.
        uint256 fee = (principal * 50 + 9_999) / 10_000;
        usdc.mint(borrower, fee);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        loanId = vault.acceptOffer(offerId);
    }

    function ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a + b - 1) / b;
    }

    /// @notice debtOf must always equal principal + ceil interest; the servicing
    ///         ledger must always equal ceil servicing — separate books.
    function testFuzz_AccrualMath(uint256 principal, uint256 rateBps, uint256 elapsed) public {
        principal = bound(principal, 1, 1e12);
        rateBps = bound(rateBps, 0, 3000);
        elapsed = bound(elapsed, 0, 5 * 365 days);
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoan(vault, lenderA, principal, rateBps);
        vm.warp(block.timestamp + elapsed);
        uint256 interest = ceilDiv(principal * rateBps * elapsed, 10_000 * 365 days);
        uint256 servicing = ceilDiv(principal * 50 * elapsed, 10_000 * 365 days);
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
    ///         payment reaches the lender IN FULL; the full accrued servicing
    ///         plus the repayment fee go to the recipient, paid by the borrower
    ///         on top; and the amount due falls by exactly the amount applied.
    function testFuzz_DirectRepaySplit(uint256 principal, uint256 rateBps, uint256 elapsed, uint256 repay) public {
        principal = bound(principal, 1e6, 1e11);
        rateBps = bound(rateBps, 0, 3000);
        elapsed = bound(elapsed, 0, 2 * 365 days);
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoan(vault, lenderA, principal, rateBps);
        vm.warp(block.timestamp + elapsed);
        uint256 due = vault.debtOf(loanId);
        repay = bound(repay, 1, due);
        uint256 servicing = ceilDiv(principal * 50 * elapsed, 10_000 * 365 days);
        uint256 expectedFee = ceilDiv(repay * 50, 10_000);

        usdc.mint(borrower, due + servicing + expectedFee + 1e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 lenderBefore = usdc.balanceOf(lenderA);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        vm.prank(borrower);
        vault.repayDirect(loanId, repay);
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, repay);
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, servicing + expectedFee);
        assertEq(vault.debtOf(loanId), due - repay);
        assertEq(vault.servicingOwedOf(loanId), 0);
    }

    /// @notice Waterfall ordering holds for any sizes: the senior is paid IN
    ///         FULL first, the caller receives its full ask, the enforcement
    ///         fees are pulled from the caller on top into the one recipient,
    ///         and a junior below the caller is never touched.
    function testFuzz_WaterfallSeniorFirst(uint256 seniorAmt, uint256 callerAmt, uint256 callerReq) public {
        seniorAmt = bound(seniorAmt, 1e6, 50_000e6);
        callerAmt = bound(callerAmt, 1e6, 50_000e6);
        PristineVault vault = makeVault(true); // servicing zeroed: isolate ordering
        vm.prank(borrower);
        vault.deposit{value: 500 ether}();
        uint256 senior = makeLoan(vault, lenderA, seniorAmt, 0);
        uint256 caller = makeLoan(vault, lenderB, callerAmt, 0);
        uint256 below = makeLoan(vault, lenderC, 7_000e6, 0);
        callerReq = bound(callerReq, 1, callerAmt);
        // Fund the caller for the on-top enforcement fees (senior + its own ask).
        uint256 enfFees = ceilDiv(seniorAmt * 50, 10_000) + ceilDiv(callerReq * 50, 10_000);
        usdc.mint(lenderB, enfFees);

        vm.warp(block.timestamp + 2 days);
        uint256 lenderABefore = usdc.balanceOf(lenderA);
        uint256 lenderBBefore = usdc.balanceOf(lenderB);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(callerReq, uint256(1_000 ether)));

        (,,,,,,,, PristineVault.LoanStatus seniorStatus,,) = vault.loans(senior);
        assertEq(uint256(seniorStatus), uint256(PristineVault.LoanStatus.Repaid));
        assertEq(usdc.balanceOf(lenderA) - lenderABefore, seniorAmt);
        // The caller was pre-funded with exactly enfFees: it ends holding
        // exactly its full ask (fees can exceed the ask when seniors are big —
        // the fee is on the recovery, not capped by the caller's own claim).
        assertEq(usdc.balanceOf(lenderB), callerReq);
        lenderBBefore; // (delta form would underflow in exactly that case)
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, enfFees);
        assertEq(vault.debtOf(below), 7_000e6);
        assertEq(usdc.balanceOf(lenderC), 0);
    }
}
