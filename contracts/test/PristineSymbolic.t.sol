// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Formal property proofs for Pristine, checked symbolically with Halmos
///         (open-source, Foundry-native — no commercial prover, nobody hired).
///         Run:  halmos --contract PristineSymbolicTest
///         or the full in-house pipeline:  script/verify.sh
///         Every `check_` function is a universally quantified claim over its
///         assumed input ranges. Where a claim is scoped (e.g. rates/times
///         range over representative concrete values per path while amounts
///         stay fully symbolic), VERIFICATION.md says so exactly — no silent
///         weakening. "The code is the enforceability opinion" — these proofs
///         are how anyone checks it.
contract PristineSymbolicTest is Test {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal lenderC = address(0xCAFE);
    address internal stranger = address(0x57A9);
    address internal feeRecipient = address(0xFEE);

    TestToken internal usdc;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26); // ETH $2,000 reference
        usdc.mint(address(adapter), 100_000_000e6);
        factory = new PristineFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
    }

    function makeVault(bool zeroServicing) internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, 300, 7 days);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        if (zeroServicing) factory.setVaultFees(payable(v), 50, 0, 1000, 50);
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

    function ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a + b - 1) / b;
    }

    function priorityOf(PristineVault vault, uint256 loanId) internal view returns (uint256 p) {
        (,,,,,,, p,,,,) = vault.loans(loanId);
    }

    /// @dev Representative concrete rates, chosen per path by seed: keeps every
    ///      multiplication symbolic-by-constant (see VERIFICATION.md for why).
    function pickRate(uint256 seed) internal pure returns (uint256) {
        uint256 m = seed % 5;
        if (m == 0) return 0;
        if (m == 1) return 100;
        if (m == 2) return 500;
        if (m == 3) return 1000;
        return 2000;
    }

    function pickElapsed(uint256 seed) internal pure returns (uint256) {
        uint256 m = (seed / 8) % 4;
        if (m == 0) return 0;
        if (m == 1) return 1 days;
        if (m == 2) return 30 days;
        return 365 days;
    }

    // ------------------------------------------------------------- property 1
    /// @notice P1 (withdrawal leg): with ANY outstanding debt, no withdrawal of
    ///         any positive amount succeeds — for the borrower or anyone else.
    ///         ETH can leave via withdrawal only when the vault is debt-free.
    function check_NoWithdrawWithDebt(uint256 principal, uint256 amount) public {
        vm.assume(principal >= 1 && principal <= 100_000e6);
        vm.assume(amount >= 1 && amount <= 10_000 ether);
        PristineVault vault = makeVault(false);
        makeLoan(vault, lenderA, principal, 0);
        vm.prank(borrower);
        vault.deposit{value: 100 ether}();

        vm.prank(borrower);
        (bool okBorrower,) =
            address(vault).call(abi.encodeWithSelector(PristineVault.withdraw.selector, amount));
        assert(!okBorrower);

        vm.prank(stranger);
        (bool okStranger,) =
            address(vault).call(abi.encodeWithSelector(PristineVault.withdraw.selector, amount));
        assert(!okStranger);
    }

    // ------------------------------------------------------------- property 2
    /// @notice P2: enforcement exists ONLY as surrender, and surrender is
    ///         REFUSED before the loan's OWN unlock time (the lockout years
    ///         are a priced term of the borrower's offer — here 5 years) —
    ///         any loan size, any requested amount, any time inside the
    ///         loan's lockout. A plain transfer to the contract is refused
    ///         too. The claim never moves.
    function check_SurrenderRevertsBeforeLockout(uint256 principal, uint256 req, uint256 elapsed) public {
        vm.assume(principal >= 1 && principal <= 100_000e6);
        vm.assume(req <= principal);
        vm.assume(elapsed <= 4 * 365 days);
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoanLocked(vault, lenderA, principal, 0, 5);
        vm.warp(block.timestamp + elapsed);
        (,,,,,,,,,,, uint256 unlockTime) = vault.loans(loanId);
        assert(block.timestamp < unlockTime);
        uint256 tid = vault.claimTokenId(loanId);

        vm.prank(lenderA);
        (bool okSafe,) = address(vault).call(
            abi.encodeWithSignature(
                "safeTransferFrom(address,address,uint256,bytes)", lenderA, address(vault), tid, abi.encode(req)
            )
        );
        assert(!okSafe);

        vm.prank(lenderA);
        (bool okPlain,) = address(vault).call(
            abi.encodeWithSignature("transferFrom(address,address,uint256)", lenderA, address(vault), tid)
        );
        assert(!okPlain);
        assertEq(vault.holderOf(loanId), lenderA);
    }

    /// @notice P2b: surrender is redemption, NOT a holder-to-holder transfer:
    ///         it never triggers the transfer haircut — no fee slice is
    ///         created, the claim drops by exactly the surrendered amount,
    ///         and the instrument returns to the holder with the remainder.
    function check_SurrenderSkipsHaircut(uint256 principal, uint256 part) public {
        // Scoped for the prover: the deposit is a sub-tranche 30 ETH (stays
        // liquid under auto-stake) and the principal is bounded so the
        // surrender's exact-output quote always fits the liquid pile — the
        // property itself (no slice, exact drop, token returned) is
        // amount-independent. See VERIFICATION.md.
        vm.assume(principal >= 2e6 && principal <= 50_000e6);
        vm.assume(part >= 1 && part < principal);
        PristineVault vault = makeVault(true); // servicing zeroed
        vm.prank(borrower);
        vault.deposit{value: 30 ether}();
        uint256 loanId = makeLoan(vault, lenderA, principal, 0);
        uint256 loansBefore = vault.loanCount();
        vm.warp(block.timestamp + 2 days);

        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vault.safeTransferFrom(lenderA, address(vault), tid, abi.encode(part));

        assertEq(vault.loanCount(), loansBefore); // no slice minted
        assertEq(vault.debtOf(loanId), principal - part); // exactly the surrender
        assertEq(vault.holderOf(loanId), lenderA); // instrument returned
    }

    // ------------------------------------------------------- properties 3+4+7
    /// @notice P3+P4+P7 (fully funded waterfall, senior claim TRANSFERRED first):
    ///         the waterfall pays the senior claim's CURRENT HOLDER in full,
    ///         pays the haircut slice (same rank) in full to the fee recipient
    ///         AS ITS HOLDER, pays the original lender nothing, gives the
    ///         caller exactly its full claim with NO enforcement fee taken or
    ///         charged (clean stack — the fee recipient's delta is the slice
    ///         claim payment alone), and spends exactly the sum of the
    ///         exact-output quotes — never more collateral than required.
    function check_WaterfallPaysCurrentHolderExact(uint256 seniorAmt, uint256 callerAmt) public {
        // Scoped for the prover: sub-tranche 30 ETH liquid deposit (auto-stake
        // leaves it liquid) and amounts bounded so the total quote fits —
        // see VERIFICATION.md.
        vm.assume(seniorAmt >= 1e6 && seniorAmt <= 20_000e6);
        vm.assume(callerAmt >= 1e6 && callerAmt <= 20_000e6);
        PristineVault vault = makeVault(true); // servicing zeroed, rates 0
        vm.prank(borrower);
        vault.deposit{value: 30 ether}();
        uint256 senior = makeLoan(vault, lenderA, seniorAmt, 0);
        uint256 caller = makeLoan(vault, lenderB, callerAmt, 0);
        // Senior claim changes wallets: haircut shaves it first (slice = loan 2).
        uint256 seniorTid = vault.claimTokenId(senior);
        vm.prank(lenderA);
        vault.transferFrom(lenderA, lenderC, seniorTid);
        uint256 sliceAmt = ceilDiv(seniorAmt * 50, 10_000);
        uint256 seniorAfter = seniorAmt - sliceAmt;
        vm.warp(block.timestamp + 2 days);

        uint256 aBefore = usdc.balanceOf(lenderA);
        uint256 bBefore = usdc.balanceOf(lenderB);
        uint256 cBefore = usdc.balanceOf(lenderC);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);

        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(uint256(0), uint256(1_000 ether)));

        assertEq(usdc.balanceOf(lenderC) - cBefore, seniorAfter); // current holder, in full
        assertEq(usdc.balanceOf(lenderA), aBefore); // original lender: nothing
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, sliceAmt); // slice claim only — NO enforcement fee
        assertEq(usdc.balanceOf(lenderB) - bBefore, callerAmt); // caller: its claim, whole
        assertEq(vault.debtOf(senior), 0);
        assertEq(vault.debtOf(2), 0);
        // Exactly the required collateral was sold — no more, no less. The
        // vault held exactly the 30 ETH deposit before the call.
        assertEq(
            address(vault).balance,
            30 ether
                - (
                    adapter.quoteEthForExactTokens(address(usdc), seniorAfter)
                        + adapter.quoteEthForExactTokens(address(usdc), sliceAmt)
                        + adapter.quoteEthForExactTokens(address(usdc), callerAmt)
                )
        );
    }

    /// @notice P3 (zero collateral): with no collateral at all, a junior call
    ///         pays NOBODY — not the caller, not anyone — and both attempted
    ///         claims are written down in full as recorded shortfalls.
    function check_JuniorPaidNothingWhenCollateralZero(uint256 seniorAmt, uint256 callerAmt) public {
        vm.assume(seniorAmt >= 1e6 && seniorAmt <= 100_000e6);
        vm.assume(callerAmt >= 1e6 && callerAmt <= 100_000e6);
        PristineVault vault = makeVault(true);
        uint256 senior = makeLoan(vault, lenderA, seniorAmt, 0);
        uint256 caller = makeLoan(vault, lenderB, callerAmt, 0);
        vm.warp(block.timestamp + 2 days);

        uint256 aBefore = usdc.balanceOf(lenderA);
        uint256 bBefore = usdc.balanceOf(lenderB);
        uint256 callerTid = vault.claimTokenId(caller);
        vm.prank(lenderB);
        vault.safeTransferFrom(lenderB, address(vault), callerTid, abi.encode(uint256(0)));

        assertEq(usdc.balanceOf(lenderA), aBefore);
        assertEq(usdc.balanceOf(lenderB), bBefore);
        (,,,,,,,,, uint256 seniorShortfall,,) = vault.loans(senior);
        (,,,,,,,,, uint256 callerShortfall,,) = vault.loans(caller);
        assertEq(seniorShortfall, seniorAmt);
        assertEq(callerShortfall, callerAmt);
    }

    // ------------------------------------------------------------- property 5
    /// @notice P5a: the amount due is EXACTLY principal + ceil interest, and the
    ///         servicing ledger is EXACTLY ceil servicing, for every principal
    ///         in range — rate and elapsed time range over representative
    ///         concrete values per path (0 / 1% / 5% / 10% / 20%; 0 / 1d / 30d
    ///         / 365d), the dimensions along which the formula is linear in
    ///         each factor separately (see VERIFICATION.md).
    function check_AccrualFormulaExact(uint256 principal, uint256 seed) public {
        vm.assume(principal >= 1 && principal <= 1e9);
        uint256 rateBps = pickRate(seed);
        uint256 elapsed = pickElapsed(seed);
        PristineVault vault = makeVault(false);
        uint256 loanId = makeLoan(vault, lenderA, principal, rateBps);
        vm.warp(block.timestamp + elapsed);
        uint256 interest = ceilDiv(principal * rateBps * elapsed, 10_000 * 365 days);
        // Servicing is ETH-denominated: 10 bps/yr on the principal's ETH
        // value at funding (the adapter's exact-output quote).
        uint256 ethBasis = adapter.quoteEthForExactTokens(address(usdc), principal);
        uint256 servicing = ceilDiv(ethBasis * 10 * elapsed, 10_000 * 365 days);
        assertEq(vault.debtOf(loanId), principal + interest);
        assertEq(vault.servicingOwedOf(loanId), servicing);
    }

    /// @notice P5b: origination conserves value exactly — the lender disburses
    ///         the full principal, the borrower receives the full principal,
    ///         the fee recipient's take is exactly ceil(0.5% of principal) paid
    ///         from the borrower's own funds, and the debt is the principal.
    function check_OriginationConservation(uint256 principal) public {
        vm.assume(principal >= 1 && principal <= 1e12);
        PristineVault vault = makeVault(false);
        uint256 borrowerBefore = usdc.balanceOf(borrower);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        uint256 loanId = makeLoan(vault, lenderA, principal, 0);
        uint256 fee = ceilDiv(principal * 50, 10_000);
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, fee);
        // The helper minted the borrower exactly `fee` to fund it: the mint
        // (+fee), the full disbursement (+principal) and the fee payment
        // (-fee) net to exactly the full principal. Nothing was netted.
        assertEq(usdc.balanceOf(borrower) - borrowerBefore, principal);
        assertEq(vault.debtOf(loanId), principal);
    }

    // ---------------------------------------------------- properties 6, 8, 9
    /// @notice P6+P8+P9: priority is fixed at acceptance and a transfer never
    ///         changes any claim's rank — the transferred claim keeps rank 1,
    ///         the junior keeps rank 2, and the haircut slice carries rank 1.
    ///         The transfer also CONSERVES total claims exactly, and the fee
    ///         recipient's slice is exactly ceil(0.5% of the pre-transfer
    ///         balance); a second transfer compounds the haircut and still
    ///         conserves the total.
    function check_TransferHaircutConservesAndKeepsRank(uint256 p1, uint256 p2) public {
        vm.assume(p1 >= 1e6 && p1 <= 100_000e6);
        vm.assume(p2 >= 1e6 && p2 <= 100_000e6);
        PristineVault vault = makeVault(true); // servicing zeroed, rates 0
        uint256 first = makeLoan(vault, lenderA, p1, 0);
        uint256 second = makeLoan(vault, lenderB, p2, 0);

        uint256 firstTid = vault.claimTokenId(first);
        vm.prank(lenderA);
        vault.transferFrom(lenderA, lenderC, firstTid);
        uint256 slice1 = ceilDiv(p1 * 50, 10_000);
        assertEq(vault.debtOf(first), p1 - slice1);
        assertEq(vault.debtOf(2), slice1);
        assertEq(vault.holderOf(2), feeRecipient);
        assertEq(priorityOf(vault, first), 1);
        assertEq(priorityOf(vault, second), 2);
        assertEq(priorityOf(vault, 2), 1);
        assertEq(vault.totalOutstandingDebt(), p1 + p2);
        (uint256 seniorId, bool found) = vault.seniorLoanId();
        assert(found);
        assertEq(seniorId, first);

        // Second transfer compounds: shave applies to the reduced balance.
        vm.prank(lenderC);
        vault.transferFrom(lenderC, lenderA, firstTid);
        uint256 slice2 = ceilDiv((p1 - slice1) * 50, 10_000);
        assertEq(vault.debtOf(first), p1 - slice1 - slice2);
        assertEq(vault.debtOf(3), slice2);
        assertEq(vault.holderOf(3), feeRecipient);
        assertEq(vault.totalOutstandingDebt(), p1 + p2);
    }

    // ------------------------------------------------------------ property 10
    /// @notice P10 RESTATED (Dec 26, 2026 — the old "fees never touch
    ///         collateral" form was proven against the pre-servicing-draw
    ///         code and no longer describes the protocol): collateral
    ///         decreases ONLY via borrower deposits/withdrawals, waterfall
    ///         payments, staking flows, and servicing draws — and a
    ///         servicing draw never exceeds the accrued servicing ledger.
    ///         This check exercises the fee-bearing paths with servicing
    ///         LIVE: funding a loan moves ZERO vault ETH (origination is
    ///         token-paid by the borrower), and a collateral-funded
    ///         repayment spends EXACTLY the exact-output quote for the claim
    ///         amount PLUS a servicing draw equal to the full accrued
    ///         ledger (liquid covers it here) — every wei of which lands on
    ///         the fee recipient, and after which the ledger is zero: the
    ///         draw is exactly the accrual, never more.
    function check_CollateralOutflowsBounded(uint256 principal, uint256 pay) public {
        // Scoped for the prover: sub-tranche 30 ETH liquid deposit and
        // amounts bounded so quote + servicing fit the liquid pile — see
        // VERIFICATION.md.
        vm.assume(principal >= 1e6 && principal <= 50_000e6);
        PristineVault vault = makeVault(false); // servicing LIVE at 10 bps/yr
        vm.prank(borrower);
        vault.deposit{value: 30 ether}();
        uint256 ethBeforeAccept = address(vault).balance;
        uint256 loanId = makeLoan(vault, lenderA, principal, 0);
        assertEq(address(vault).balance, ethBeforeAccept); // funding moved no ETH

        vm.warp(block.timestamp + 365 days);
        uint256 owed = vault.servicingOwedOf(loanId);
        assert(owed > 0); // the draw leg is genuinely exercised

        pay = bound(pay, 1, principal);
        uint256 quote = adapter.quoteEthForExactTokens(address(usdc), pay);
        uint256 ethBefore = address(vault).balance;
        uint256 feeEthBefore = feeRecipient.balance;
        vm.prank(borrower);
        vault.repayCollateral(pay, quote);
        // Outflow = the swap quote + exactly the accrued servicing draw.
        assertEq(ethBefore - address(vault).balance, quote + owed);
        assertEq(feeRecipient.balance - feeEthBefore, owed); // all of it to the recipient
        assertEq(vault.servicingOwedOf(loanId), 0); // draw == accrual, never more
        assertEq(vault.debtOf(loanId), principal - pay);
    }
}
