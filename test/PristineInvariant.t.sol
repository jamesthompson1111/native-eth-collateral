// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {IStakingManager} from "../src/interfaces/IStakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice Handler driving randomized action sequences against one vault, with
///         ghost accounting for every ETH and token unit that crosses the system
///         boundary. Part of Pristine's in-house security review (REALITY.md):
///         these invariants are the always-on complement to the Halmos proofs.
contract PristineHandler is Test {
    PristineVault public vault;
    StakingManager public manager;
    MockSwapAdapter public adapter;
    TestToken public usdc;

    address public borrower = address(0xB0B);
    address public lenderA = address(0xA11CE);
    address public lenderB = address(0xB0B2);
    address public feeRecipient = address(0xFEE);

    // Ghost accounting (system boundary: vault + manager + adapter + feeRecipient).
    uint256 public totalDeposited;
    uint256 public totalWithdrawn;
    uint256 public rewardsFunded;
    uint256 public totalMinted;
    // Expected priority per loan index (acceptance order — one rank per
    // accepted loan; transfers mint nothing), and a counter for fresh
    // acceptances.
    uint256[] public expectedPriority;
    uint256 public nextExpectedPriority = 1;
    // Transfer conservation violations (must stay zero): a transfer may
    // never change the total of claims + servicing ledgers against the
    // vault, and may never mint a new claim.
    uint256 public transferConservationViolations;

    function expectedPriorityCount() external view returns (uint256) {
        return expectedPriority.length;
    }

    function totalClaims() public view returns (uint256 total) {
        uint256 n = vault.loanCount();
        for (uint256 i = 0; i < n; i++) {
            total += vault.debtOf(i) + vault.servicingOwedOf(i);
        }
    }

    constructor() {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), 5e26); // ETH $2,000 reference
        usdc.mint(address(adapter), 100_000_000e6);
        totalMinted = 100_000_000e6;
        // Fixture note (SSV wiring, Dec 27, 2026): this suite's subject
        // is the vault's accounting invariants, and its ghost model is a
        // boundary over {vault, manager, adapter, feeRecipient} that the
        // escrow manager's in-boundary reserve fits exactly. An SSV
        // manager moves staked ETH OUT of that boundary (beacon deposit)
        // and returns it as unattributed arrivals — a different
        // accounting model — so the handler's vault is built directly
        // with an escrow manager, preserving this suite's exact prior
        // semantics. The production SSV path is covered end-to-end by
        // test/SsvWiring.t.sol.
        StakingManager mgr = new StakingManager(300, 7 days);
        vault = new PristineVault(borrower, feeRecipient, address(this), adapter, IStakingManager(address(mgr)));
        mgr.setVault(address(vault));
        manager = mgr;
        vault.setAllowedToken(address(usdc), true);
        vm.deal(borrower, 1_000_000 ether);
        vm.deal(address(this), 1_000_000 ether);
    }

    function _lender(uint256 seed) internal view returns (address) {
        return seed % 2 == 0 ? lenderA : lenderB;
    }

    function deposit(uint256 amt) external {
        amt = bound(amt, 1 ether, 200 ether);
        vm.prank(borrower);
        vault.deposit{value: amt}();
        totalDeposited += amt;
    }

    function makeLoan(uint256 seed, uint256 principal, uint256 rateBps) external {
        principal = bound(principal, 1_000e6, 50_000e6);
        rateBps = bound(rateBps, 0, 2000);
        address lender = _lender(seed);
        usdc.mint(lender, principal);
        totalMinted += principal;
        vm.prank(lender);
        usdc.approve(address(vault), type(uint256).max);
        // The borrower posts the terms; the lender funds them unchanged.
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, 0, block.timestamp + 30 days);
        // No borrower fee leg: the origination fee is netted out of the
        // funding itself, so conservation holds on the lender's mint alone
        // (borrower +P−fee, recipient +fee, lender −P).
        vm.prank(lender);
        vault.fundOffer(offerId);
        expectedPriority.push(nextExpectedPriority++);
    }

    function repayDirect(uint256 seed, uint256 fracBps) external {
        uint256 n = vault.loanCount();
        if (n == 0) return;
        uint256 id = seed % n;
        if (vault.debtOf(id) == 0) return;
        (,,,,,,,, PristineVault.LoanStatus status,,,) = vault.loans(id);
        if (status != PristineVault.LoanStatus.Active) return;
        uint256 due = vault.debtOf(id);
        uint256 pay = bound(fracBps, 1, 10_000) * due / 10_000;
        if (pay == 0) pay = 1;
        // No repayment fee and no token servicing (clean stack): the
        // borrower funds exactly the claim payment; accrued servicing is
        // drawn in ETH from collateral inside the vault (both endpoints of
        // that draw are inside the ETH-conservation boundary).
        usdc.mint(borrower, pay);
        totalMinted += pay;
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(id, pay);
    }

    function repayCollateral(uint256 seed, uint256 fracBps) external {
        (uint256 sid, bool found) = vault.seniorLoanId();
        if (!found) return;
        uint256 due = vault.debtOf(sid);
        if (due == 0) return;
        uint256 pay = bound(fracBps, 1, 10_000) * due / 10_000;
        if (pay == 0) pay = 1;
        // Collateral buys the claim amount only (no repayment fee); accrued
        // servicing is drawn from collateral in ETH before the swap, which
        // the quote-vs-liquid guard below already accounts for only loosely
        // — the vault reverts safely if the draw leaves too little, and a
        // revert here just ends the action.
        uint256 quote = adapter.quoteEthForExactTokens(address(usdc), pay);
        if (quote > vault.liquidEth()) return;
        vm.prank(borrower);
        try vault.repayCollateral(pay, quote) {} catch {}
        seed; // silence unused warning path
    }

    function stake() external {
        (bool active,,,,,) = vault.pendingCall();
        if (active) return;
        if (vault.liquidEth() < 32 ether) return;
        vm.prank(borrower);
        vault.stake(32 ether);
    }

    function requestExit(uint256 seed) external {
        uint256 n = manager.positionCount();
        if (n == 0) return;
        uint256 id = seed % n;
        (,, StakingManager.PositionState state,) = manager.getPosition(id);
        if (state != StakingManager.PositionState.Active) return;
        vm.prank(borrower);
        vault.requestStakeExit(id);
    }

    function completeExit(uint256 seed) external {
        uint256 n = manager.positionCount();
        if (n == 0) return;
        uint256 id = seed % n;
        if (!manager.exitReady(id)) return;
        vm.prank(borrower);
        vault.completeStakeExit(id);
    }

    function fundRewards(uint256 amt) external {
        amt = bound(amt, 1 ether, 50 ether);
        manager.fundRewards{value: amt}();
        rewardsFunded += amt;
    }

    function warp(uint256 secs) external {
        secs = bound(secs, 1 hours, 30 days);
        vm.warp(vm.getBlockTimestamp() + secs);
    }

    /// @notice Enforcement by surrender: the current holder safe-transfers
    ///         the claim NFT to the vault with the amount in the data field.
    function surrenderClaim(uint256 seed, uint256 fracBps) external {
        (bool active,,,,,) = vault.pendingCall();
        if (active) return;
        uint256 n = vault.loanCount();
        if (n == 0) return;
        uint256 id = seed % n;
        (,,,,,,,, PristineVault.LoanStatus status,,, uint256 unlockTime) = vault.loans(id);
        if (status != PristineVault.LoanStatus.Active) return;
        // Per-loan lockout: this claim's own clock gates its surrender
        // (handler loans post 0-year terms, so this rarely binds).
        if (block.timestamp < unlockTime) return;
        uint256 due = vault.debtOf(id);
        if (due == 0) return;
        uint256 req = bound(fracBps, 1, 10_000) * due / 10_000; // 0 = full claim
        // No enforcement fee (clean stack): the surrendering holder needs
        // no funds and no approvals to surrender.
        address holder = vault.holderOf(id);
        uint256 tid = vault.claimTokenId(id);
        vm.prank(holder);
        try vault.safeTransferFrom(holder, address(vault), tid, abi.encode(req)) {} catch {}
    }

    function executePending() external {
        (bool active, uint256 loanId,,,,) = vault.pendingCall();
        if (!active) return;
        loanId; // execution is permissionless and charges nobody anything
        try vault.executePendingCall(type(uint256).max) {} catch {}
    }

    function cancelPending(uint256 seed) external {
        (bool active,,,, address surrenderedBy, uint256 _storedCap) = vault.pendingCall();
        if (!active) return;
        vm.prank(surrenderedBy);
        try vault.cancelPendingCall() {} catch {}
        seed;
    }

    /// @notice Transfer a claim NFT between the two tracked lenders. Claims
    ///         move whole (no transfer fee since Dec 27, 2026); this action
    ///         verifies total claims are conserved and the loan count never
    ///         grows — a transfer mints nothing.
    function transferClaim(uint256 seed) external {
        uint256 n = vault.loanCount();
        if (n == 0) return;
        uint256 id = seed % n;
        (,,,,,,,, PristineVault.LoanStatus status,,,) = vault.loans(id);
        if (status != PristineVault.LoanStatus.Active) return; // settled claims may be burned
        address holder = vault.holderOf(id);
        if (holder != lenderA && holder != lenderB) return; // only tracked holders move here
        address to = holder == lenderA ? lenderB : lenderA;
        uint256 claimsBefore = totalClaims();
        uint256 tid = vault.claimTokenId(id);
        vm.prank(holder);
        vault.transferFrom(holder, to, tid);
        if (totalClaims() != claimsBefore) transferConservationViolations++;
        if (vault.loanCount() != n) transferConservationViolations++;
    }

    function withdraw(uint256 amt) external {
        if (vault.totalOutstandingDebt() != 0) return;
        (bool active,,,,,) = vault.pendingCall();
        if (active) return;
        uint256 liquid = vault.liquidEth();
        if (liquid == 0) return;
        // Withdrawal first draws accrued servicing out of the liquid pile
        // (ETH, capped at the ledger): bound the withdrawal to what remains
        // after that draw so the call cannot revert.
        uint256 servicing = vault.totalServicingOwed();
        uint256 drawable = servicing > liquid ? liquid : servicing;
        uint256 afterDraw = liquid - drawable;
        if (afterDraw == 0) return;
        amt = bound(amt, 1, afterDraw);
        vm.prank(borrower);
        vault.withdraw(amt);
        totalWithdrawn += amt;
    }
}

/// @notice Invariants over the handler's randomized sequences.
contract PristineInvariantTest is Test {
    PristineHandler internal handler;

    function setUp() public {
        handler = new PristineHandler();
        targetContract(address(handler));
    }

    /// @notice ETH is conserved across the system boundary: everything inside
    ///         {vault, manager, adapter, feeRecipient} came from deposits or the
    ///         rewards reserve, minus exactly what the borrower withdrew.
    function invariant_EthConservation() public view {
        uint256 inside = address(handler.vault()).balance + address(handler.manager()).balance
            + address(handler.adapter()).balance + handler.feeRecipient().balance;
        assertEq(inside, handler.totalDeposited() + handler.rewardsFunded() - handler.totalWithdrawn());
    }

    /// @notice Loan tokens never strand in the vault: every token flow passes
    ///         through to lender, borrower, or the fee recipient.
    function invariant_VaultHoldsNoLoanTokens() public view {
        assertEq(handler.usdc().balanceOf(address(handler.vault())), 0);
    }

    /// @notice Token conservation: balances across all participants equal the
    ///         total minted (fees redistribute, they never create or destroy).
    function invariant_TokenConservation() public view {
        TestToken usdc = handler.usdc();
        uint256 total = usdc.balanceOf(handler.borrower()) + usdc.balanceOf(handler.lenderA())
            + usdc.balanceOf(handler.lenderB()) + usdc.balanceOf(handler.feeRecipient())
            + usdc.balanceOf(address(handler.adapter())) + usdc.balanceOf(address(handler.vault()));
        assertEq(total, handler.totalMinted());
    }

    /// @notice Priority is assigned in acceptance order and never changes:
    ///         every claim always carries the rank the handler recorded for
    ///         it at creation.
    function invariant_PriorityMatchesRecord() public view {
        PristineVault vault = handler.vault();
        uint256 n = vault.loanCount();
        assertEq(handler.expectedPriorityCount(), n);
        for (uint256 i = 0; i < n; i++) {
            (,,,,,,, uint256 priority,,,,) = vault.loans(i);
            assertEq(priority, handler.expectedPriority(i));
        }
    }

    /// @notice Claim transfers conserve total claims against the vault
    ///         (a transfer moves the claim whole; it never creates or
    ///         destroys obligation, and never mints a new claim).
    function invariant_TransfersConserveClaims() public view {
        assertEq(handler.transferConservationViolations(), 0);
    }

    /// @notice A loan that left Active status (repaid or written off) never
    ///         shows a positive amount due again.
    function invariant_SettledLoansStaySettled() public view {
        PristineVault vault = handler.vault();
        uint256 n = vault.loanCount();
        for (uint256 i = 0; i < n; i++) {
            (,,,,,,,, PristineVault.LoanStatus status,,,) = vault.loans(i);
            if (status != PristineVault.LoanStatus.Active) {
                assertEq(vault.debtOf(i), 0);
            }
        }
    }
}
