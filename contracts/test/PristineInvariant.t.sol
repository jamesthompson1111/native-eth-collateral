// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {StakingManager} from "../src/StakingManager.sol";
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
    // Expected priority per loan index (acceptance order; haircut slices carry
    // their source claim's rank), and a counter for fresh acceptances.
    uint256[] public expectedPriority;
    uint256 public nextExpectedPriority = 1;
    // Transfer-haircut conservation violations (must stay zero): a transfer may
    // never change the total of claims + servicing ledgers against the vault.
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
        PristineFactory factory = new PristineFactory(feeRecipient, adapter);
        address v = factory.createVault(borrower, 7 days, 300, 7 days);
        vault = PristineVault(payable(v));
        manager = vault.stakingManager();
        factory.setVaultToken(payable(v), address(usdc), true);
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
        vm.prank(lender);
        uint256 offerId = vault.proposeOffer(address(usdc), principal, rateBps, block.timestamp + 30 days);
        // Borrower pays the origination fee from their own funds.
        uint256 origFee = (principal * 50 + 9_999) / 10_000;
        usdc.mint(borrower, origFee);
        totalMinted += origFee;
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.acceptOffer(offerId);
        expectedPriority.push(nextExpectedPriority++);
    }

    function repayDirect(uint256 seed, uint256 fracBps) external {
        uint256 n = vault.loanCount();
        if (n == 0) return;
        uint256 id = seed % n;
        if (vault.debtOf(id) == 0) return;
        (,,,,,,,, PristineVault.LoanStatus status,,) = vault.loans(id);
        if (status != PristineVault.LoanStatus.Active) return;
        uint256 due = vault.debtOf(id);
        uint256 pay = bound(fracBps, 1, 10_000) * due / 10_000;
        if (pay == 0) pay = 1;
        uint256 fee = (pay * 50 + 9_999) / 10_000; // repaymentFeeBps default 50
        uint256 servicing = vault.servicingOwedOf(id); // collected in full on any repayment
        usdc.mint(borrower, pay + fee + servicing);
        totalMinted += pay + fee + servicing;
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
        // Collateral now buys the claim amount only; the borrower covers the
        // repayment fee and the senior claim's accrued servicing from own funds.
        uint256 fee = (pay * 50 + 9_999) / 10_000;
        uint256 servicing = vault.servicingOwedOf(sid);
        usdc.mint(borrower, fee + servicing);
        totalMinted += fee + servicing;
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 quote = adapter.quoteEthForExactTokens(address(usdc), pay);
        if (quote > vault.liquidEth()) return;
        vm.prank(borrower);
        vault.repayCollateral(pay, quote);
        seed; // silence unused warning path
    }

    function stake() external {
        (bool active,,,,) = vault.pendingCall();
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
        vm.warp(block.timestamp + secs);
    }

    /// @notice Enforcement by surrender: the current holder safe-transfers
    ///         the claim NFT to the vault with the amount in the data field.
    function surrenderClaim(uint256 seed, uint256 fracBps) external {
        if (block.timestamp < vault.lockoutEnd()) return;
        (bool active,,,,) = vault.pendingCall();
        if (active) return;
        uint256 n = vault.loanCount();
        if (n == 0) return;
        uint256 id = seed % n;
        (,,,,,,,, PristineVault.LoanStatus status,,) = vault.loans(id);
        if (status != PristineVault.LoanStatus.Active) return;
        uint256 due = vault.debtOf(id);
        if (due == 0) return;
        uint256 req = bound(fracBps, 1, 10_000) * due / 10_000; // 0 = full claim
        // The surrendering holder pays enforcement fees on top, from its own
        // funds: fund it generously and keep its approval live.
        address holder = vault.holderOf(id);
        usdc.mint(holder, 60_000e6);
        totalMinted += 60_000e6;
        vm.prank(holder);
        usdc.approve(address(vault), type(uint256).max);
        uint256 tid = vault.claimTokenId(id);
        vm.prank(holder);
        try vault.safeTransferFrom(holder, address(vault), tid, abi.encode(req)) {} catch {}
    }

    function executePending() external {
        (bool active, uint256 loanId,,, address surrenderedBy) = vault.pendingCall();
        if (!active) return;
        // Execution charges the enforcement fee to the surrendering holder.
        usdc.mint(surrenderedBy, 60_000e6);
        totalMinted += 60_000e6;
        vm.prank(surrenderedBy);
        usdc.approve(address(vault), type(uint256).max);
        try vault.executePendingCall(type(uint256).max) {} catch {}
    }

    function cancelPending(uint256 seed) external {
        (bool active,,,, address surrenderedBy) = vault.pendingCall();
        if (!active) return;
        vm.prank(surrenderedBy);
        try vault.cancelPendingCall() {} catch {}
        seed;
    }

    /// @notice Transfer a claim NFT between the two tracked lenders. The
    ///         haircut fires inside the vault's transfer hook; this action
    ///         verifies total claims are conserved and records the expected
    ///         priority of any fee slice the haircut mints.
    function transferClaim(uint256 seed) external {
        uint256 n = vault.loanCount();
        if (n == 0) return;
        uint256 id = seed % n;
        (,,,,,,,, PristineVault.LoanStatus status,,) = vault.loans(id);
        if (status != PristineVault.LoanStatus.Active) return; // settled claims may be burned
        address holder = vault.holderOf(id);
        if (holder != lenderA && holder != lenderB) return; // fee slices stay put here
        address to = holder == lenderA ? lenderB : lenderA;
        uint256 claimsBefore = totalClaims();
        uint256 countBefore = n;
        uint256 tid = vault.claimTokenId(id);
        vm.prank(holder);
        vault.transferFrom(holder, to, tid);
        if (totalClaims() != claimsBefore) transferConservationViolations++;
        if (vault.loanCount() > countBefore) {
            (,,,,,,, uint256 prio,,,) = vault.loans(id);
            expectedPriority.push(prio); // the slice carries the source's rank
        }
    }

    function withdraw(uint256 amt) external {
        if (vault.totalOutstandingDebt() != 0) return;
        (bool active,,,,) = vault.pendingCall();
        if (active) return;
        uint256 liquid = vault.liquidEth();
        if (liquid == 0) return;
        // Withdrawal auto-collects all accrued servicing from the borrower.
        uint256 servicing = vault.totalServicingOwed();
        usdc.mint(borrower, servicing);
        totalMinted += servicing;
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        amt = bound(amt, 1, liquid);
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
    ///         every claim — accepted loan or haircut slice — always carries
    ///         the rank the handler recorded for it at creation.
    function invariant_PriorityMatchesRecord() public view {
        PristineVault vault = handler.vault();
        uint256 n = vault.loanCount();
        assertEq(handler.expectedPriorityCount(), n);
        for (uint256 i = 0; i < n; i++) {
            (,,,,,,, uint256 priority,,,) = vault.loans(i);
            assertEq(priority, handler.expectedPriority(i));
        }
    }

    /// @notice Claim transfers conserve total claims against the vault
    ///         (haircut moves value to the fee claim; it never creates or
    ///         destroys obligation).
    function invariant_TransfersConserveClaims() public view {
        assertEq(handler.transferConservationViolations(), 0);
    }

    /// @notice A loan that left Active status (repaid or written off) never
    ///         shows a positive amount due again.
    function invariant_SettledLoansStaySettled() public view {
        PristineVault vault = handler.vault();
        uint256 n = vault.loanCount();
        for (uint256 i = 0; i < n; i++) {
            (,,,,,,,, PristineVault.LoanStatus status,,) = vault.loans(i);
            if (status != PristineVault.LoanStatus.Active) {
                assertEq(vault.debtOf(i), 0);
            }
        }
    }
}
