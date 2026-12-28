// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PristineVault} from "../../src/PristineVault.sol";
import {PristineFactory} from "../../src/PristineFactory.sol";
import {StakingManager} from "../../src/StakingManager.sol";
import {MockSwapAdapter} from "../../src/adapters/MockSwapAdapter.sol";
import {ISwapAdapter} from "../../src/interfaces/ISwapAdapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestToken} from "../../src/tokens/TestToken.sol";
import {IStakingManager} from "../../src/interfaces/IStakingManager.sol";
import {SsvFactoryFixture} from "../SsvFactoryFixture.sol";

/// @notice Token that refuses transfers TO one blocked address (USDC-style blacklist).
contract BlacklistToken is ERC20 {
    address public blocked;
    constructor(address blocked_) ERC20("Block", "BLK") { blocked = blocked_; }
    function mint(address to, uint256 a) external { _mint(to, a); }
    function _update(address from, address to, uint256 v) internal override {
        require(to != blocked, "blacklisted");
        super._update(from, to, v);
    }
}

/// @notice Adapter whose exact-input leg returns ZERO tokens for dust ETH-in
///         (models smallest-unit rounding / zero-unit output on a real pool).
contract DustAdapter is ISwapAdapter {
    MockSwapAdapter public inner;
    constructor(MockSwapAdapter inner_) { inner = inner_; }
    function quoteEthForExactTokens(address t, uint256 a) external returns (uint256) { return inner.quoteEthForExactTokens(t, a); }
    function swapExactEthForTokens(address t, uint256 a, uint256 m) external payable returns (uint256 spent) {
        spent = inner.swapExactEthForTokens{value: msg.value}(t, a, m);
        // inner pays tokens (and any ETH refund) to THIS adapter; forward tokens to the caller (the vault)
        uint256 bal = IERC20(t).balanceOf(address(this));
        if (bal > 0) IERC20(t).transfer(msg.sender, bal);
        if (address(this).balance > 0) { (bool ok,) = msg.sender.call{value: address(this).balance}(""); require(ok); }
    }
    function quoteTokensForExactEth(address t, uint256 e) external returns (uint256) { return inner.quoteTokensForExactEth(t, e); }
    function swapExactInputEthForTokens(address t) external payable returns (uint256) {
        if (msg.value < 0.01 ether) { (bool ok,) = address(inner).call{value: msg.value}(""); require(ok); return 0; } // dust buys zero units
        uint256 out = inner.swapExactInputEthForTokens{value: msg.value}(t);
        if (out > 0) IERC20(t).transfer(msg.sender, out);
        return out;
    }
    receive() external payable {}
}

/// @notice Adapter that LIES about its ETH spend: it executes the swap
///         through the inner mock, forwards the tokens, KEEPS the ETH
///         refund, and returns half the true spend (WF-C fixture).
contract LyingAdapter is ISwapAdapter {
    MockSwapAdapter public inner;
    constructor(MockSwapAdapter inner_) { inner = inner_; }
    function quoteEthForExactTokens(address t, uint256 a) external returns (uint256) { return inner.quoteEthForExactTokens(t, a); }
    function quoteTokensForExactEth(address t, uint256 e) external returns (uint256) { return inner.quoteTokensForExactEth(t, e); }
    function swapExactEthForTokens(address t, uint256 a, uint256) external payable returns (uint256 spent) {
        uint256 trueSpent = inner.swapExactEthForTokens{value: msg.value}(t, a, msg.value);
        uint256 bal = IERC20(t).balanceOf(address(this));
        if (bal > 0) IERC20(t).transfer(msg.sender, bal);
        // The ETH refund from the inner swap stays HERE (kept change).
        spent = trueSpent / 2; // understated return value
    }
    function swapExactInputEthForTokens(address t) external payable returns (uint256 out) {
        out = inner.swapExactInputEthForTokens{value: msg.value}(t);
        if (out > 0) IERC20(t).transfer(msg.sender, out);
    }
    receive() external payable {}
}

/// @notice A contract claim holder that surrenders its OWN claim
///         (operator == from) — the WF-A positive control.
contract ClaimHolder {
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }
    function surrender(PristineVault v, uint256 tid, bytes calldata data) external {
        v.safeTransferFrom(address(this), address(v), tid, data);
    }
}

/// @notice Fee recipient that records reentry attempts into guarded vault entries.
contract ReenterFeeRecipient {
    PristineVault public vault;
    bool public withdrawOk;
    bool public renewOk;
    function setVault(PristineVault v) external { vault = v; }
    receive() external payable {
        if (address(vault) != address(0)) {
            try vault.withdraw(1 wei) { withdrawOk = true; } catch {}
            try vault.renewProtectionPeriod() { renewOk = true; } catch {}
        }
    }
}

/// @notice REGRESSION suite for the Dec 27, 2026 five-model panel findings
///         (VERIFICATION-CASH.md). Each test is the corresponding Phase-1
///         PoC scenario converted to assert the FIXED behavior.
contract VerifyVaultTest is Test, SsvFactoryFixture {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal lenderC = address(0xCAFE);
    address internal feeRecipient = address(0xFEE);
    address internal stranger = address(0x57A9);
    TestToken internal usdc;
    TestToken internal wsol;
    MockSwapAdapter internal adapter;
    PristineFactory internal factory;
    uint256 internal constant USDC_RATE = 5e26;

    function setUp() public {
        usdc = new TestToken("tUSDC", "tUSDC", 6);
        wsol = new TestToken("tWSOL", "tWSOL", 9);
        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), USDC_RATE);
        adapter.setRate(address(wsol), 1e26);
        usdc.mint(address(adapter), 100_000_000e6);
        wsol.mint(address(adapter), 10_000_000e9);
        factory = makeSsvFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
        vm.deal(stranger, 100 ether);
        vm.deal(address(this), 100_000 ether);
    }

    function makeVault(uint256 d) internal returns (PristineVault v) {
        v = PristineVault(payable(factory.createVault(borrower, d)));
        factory.setVaultToken(payable(address(v)), address(usdc), true);
        factory.setVaultToken(payable(address(v)), address(wsol), true);
    }
    function fundLender(address l, TestToken t, PristineVault v, uint256 a) internal {
        t.mint(l, a); vm.prank(l); t.approve(address(v), type(uint256).max);
    }
    function makeLoan(address l, PristineVault v, TestToken t, uint256 p, uint256 r) internal returns (uint256) {
        fundLender(l, t, v, p);
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(t), p, r, 0, block.timestamp + 30 days);
        vm.prank(l);
        return v.fundOffer(oid);
    }
    function deposit(PristineVault v, uint256 a) internal { vm.prank(borrower); v.deposit{value: a}(); }
    function zeroServicing(PristineVault v) internal { factory.setVaultFees(payable(address(v)), 50, 0, 1000); }
    function statusOf(PristineVault v, uint256 id) internal view returns (uint256) {
        (,,,,,,,, PristineVault.LoanStatus st,,,) = v.loans(id); return uint256(st);
    }
    function surrender(PristineVault v, address h, uint256 id, uint256 amt, uint256 maxEth) internal {
        uint256 tid = v.claimTokenId(id);
        vm.prank(h); v.safeTransferFrom(h, address(v), tid, abi.encode(amt, maxEth));
    }
    function prioOf(PristineVault v, uint256 id) internal view returns (uint256) {
        (,,,,,,, uint256 p,,,,) = v.loans(id); return p;
    }

    // F1 (FIXED): the pending call stores the HOLDER's maxEthTotal; an
    // executor supplying a bigger cap cannot spend past it — budget
    // exhaustion reverts and the call stays pending (never a write-off).
    function testF1_StoredCapBindsExecution_ExecutorCapIgnored() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        provisionSlot(factory, v, 0x4A, 32 ether);
        seedManager(factory, v, FIXTURE_SEED);
        deposit(v, 40 ether); // 32 SSV-staked, 8 liquid
        uint256 loan = makeLoan(lenderA, v, usdc, 60_000e6, 0); // quote ~30.09 ETH
        surrender(v, lenderA, loan, 0, 0.5 ether); // holder's cap: 0.5 ETH (real, but far below the quote)
        (bool active, uint256 lid, uint256 amt, bool full, address by, uint256 storedCap) = v.pendingCall();
        assertTrue(active); assertEq(lid, loan); assertEq(amt, 60_000e6); assertTrue(full); assertEq(by, lenderA);
        assertEq(storedCap, 0.5 ether); // the holder's cap is IN STORAGE now
        deliverArrival(v, 0, 32 ether); // the staking exit lands in full
        // A stranger executing with a huge supplied cap changes nothing:
        // the stored 1-wei cap binds, execution reverts, call stays pending.
        vm.prank(stranger);
        vm.expectRevert(PristineVault.ExceedsMaxEth.selector);
        v.executePendingCall(1_000 ether);
        (bool still,,,,,) = v.pendingCall(); assertTrue(still);
        assertEq(usdc.balanceOf(lenderA), 0); // nothing was paid out
        assertEq(statusOf(v, loan), uint256(PristineVault.LoanStatus.Active)); // never written off
        // The holder can still cancel and reclaim the instrument.
        vm.prank(lenderA); v.cancelPendingCall();
        assertEq(v.holderOf(loan), lenderA);
    }

    // F1b (FIXED): the executor's dust cap can no longer force a shortfall
    // write-off — the stored (unlimited) cap governs, so settlement spends
    // the real collateral and the holder recovers the real shortfall amount.
    function testF1b_ExecutorDustCapCannotForceWriteOff() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        provisionSlot(factory, v, 0x4A, 32 ether);
        seedManager(factory, v, FIXTURE_SEED);
        deposit(v, 40 ether);
        uint256 loan = makeLoan(lenderA, v, usdc, 100_000e6, 0);
        surrender(v, lenderA, loan, 0, type(uint256).max); // holder's stored cap: unlimited
        (bool active,,,,,) = v.pendingCall(); assertTrue(active);
        deliverArrival(v, 0, 32 ether); // the staking exit lands in full
        // Borrower-as-executor passes a 1 ETH cap — it is IGNORED.
        vm.prank(borrower);
        v.executePendingCall(1 ether);
        assertEq(statusOf(v, loan), uint256(PristineVault.LoanStatus.ResolvedUnrecovered));
        // ~40 ETH of collateral was actually spent (not 1 ETH): the holder
        // recovered the bulk of the claim and the vault is nearly drained.
        assertGt(usdc.balanceOf(lenderA), 50_000e6);
        assertLt(v.liquidEth(), 1 ether);
    }

    // F2 (FIXED): fundOfferWithPermits binds the funder — a stranger cannot
    // settle funding out of a victim's allowance, and a presented permit
    // that fails reverts instead of being swallowed.
    function testF2_FunderBindingAndPermitFailuresRevert() public {
        PristineVault v = makeVault(7 days);
        fundLender(lenderA, usdc, v, 10_000e6); // victim's standing allowance
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(usdc), 10_000e6, 0, 0, block.timestamp + 30 days);
        PristineVault.PermitArgs memory garbage = PristineVault.PermitArgs({value: 1, deadline: 1, v: 0, r: bytes32(0), s: bytes32(0)});
        PristineVault.PermitArgs memory none = PristineVault.PermitArgs({value: 0, deadline: 0, v: 0, r: bytes32(0), s: bytes32(0)});
        // Stranger + garbage permit: the presented funder permit fails -> revert.
        vm.prank(stranger);
        vm.expectRevert(PristineVault.PermitFailed.selector);
        v.fundOfferWithPermits(oid, lenderA, garbage);
        // Stranger + no permit at all: no funder authorization -> revert.
        vm.prank(stranger);
        vm.expectRevert(PristineVault.FunderNotAuthorized.selector);
        v.fundOfferWithPermits(oid, lenderA, none);
        // The victim's funds never moved and the offer is still open.
        assertEq(usdc.balanceOf(lenderA), 10_000e6);
        // The funder THEMSELVES can still fund off their standing allowance
        // with no permit presented (msg.sender == funder). The borrower —
        // who holds no tokens and granted no allowance — receives the
        // principal net of the 50e6 origination fee netted from the funding.
        vm.prank(lenderA);
        uint256 loan = v.fundOfferWithPermits(oid, lenderA, none);
        assertEq(v.holderOf(loan), lenderA);
        assertEq(usdc.balanceOf(borrower), 9_950e6);
        assertEq(usdc.balanceOf(feeRecipient), 50e6);
    }

    // F5 (FIXED): a partial surrender's shortfall writes down ONLY the
    // surrendered slice — the remainder keeps its debt and rank, and the
    // instrument is returned.
    function testF5_PartialSurrenderWriteOffOnlyTheSlice() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        uint256 senior = makeLoan(lenderA, v, usdc, 40_000e6, 0);
        uint256 junior = makeLoan(lenderB, v, usdc, 20_000e6, 0);
        uint256 seniorQuote = adapter.quoteEthForExactTokens(address(usdc), 40_000e6);
        deposit(v, seniorQuote + 0.1 ether); // senior + 0.1 ETH only
        uint256 expectedTokens = adapter.quoteTokensForExactEth(address(usdc), 0.1 ether);
        surrender(v, lenderB, junior, 1_000e6, 1_000 ether); // asks for only 1,000 of 20,000
        assertEq(statusOf(v, senior), uint256(PristineVault.LoanStatus.Repaid));
        // The junior claim SURVIVES with exactly the unsurrendered remainder.
        assertEq(statusOf(v, junior), uint256(PristineVault.LoanStatus.Active));
        assertEq(v.debtOf(junior), 19_000e6);
        assertEq(usdc.balanceOf(lenderB), expectedTokens); // recovered what the 0.1 ETH bought
        (,,,,,,,,, uint256 shortfall,,) = v.loans(junior);
        assertEq(shortfall, 1_000e6 - expectedTokens); // only the slice's unpaid part recorded
        assertEq(v.holderOf(junior), lenderB); // instrument returned
        assertEq(prioOf(v, junior), 2); // rank intact
    }

    // F6 (FIXED): the zero-recovery gate is a postcondition on the caller's
    // ACTUAL receipt — a dust exact-input leg buying zero units reverts the
    // whole surrender; nothing settles, nothing is written off.
    function testF6_GateIsActualReceiptPostcondition() public {
        MockSwapAdapter inner = new MockSwapAdapter();
        inner.setRate(address(usdc), USDC_RATE);
        usdc.mint(address(inner), 100_000_000e6);
        DustAdapter dust = new DustAdapter(inner);
        StakingManager mgr = new StakingManager(300, 7 days);
        PristineVault v = new PristineVault(borrower, feeRecipient, address(this), dust, IStakingManager(address(mgr)));
        mgr.setVault(address(v));
        v.setAllowedToken(address(usdc), true);
        uint256 senior = _directLoan(v, lenderA, 40_000e6);
        uint256 junior = _directLoan(v, lenderB, 20_000e6);
        uint256 seniorQuote = inner.quoteEthForExactTokens(address(usdc), 40_000e6);
        vm.prank(borrower); v.deposit{value: seniorQuote + 100 wei}();
        uint256 before = usdc.balanceOf(lenderB);
        // The projection (ETH budget of 100 wei > 0, quoted tokens > 0) no
        // longer saves the surrender: settlement buys ZERO units for the
        // caller, the postcondition fires, and EVERYTHING rolls back.
        uint256 tid = v.claimTokenId(junior);
        vm.prank(lenderB);
        vm.expectRevert(PristineVault.SurrenderRecoversNothing.selector);
        v.safeTransferFrom(lenderB, address(v), tid, abi.encode(uint256(0), uint256(1_000 ether)));
        assertEq(usdc.balanceOf(lenderB) - before, 0);
        assertEq(statusOf(v, junior), uint256(PristineVault.LoanStatus.Active)); // NOT written off
        assertEq(statusOf(v, senior), uint256(PristineVault.LoanStatus.Active)); // senior untouched too
        assertEq(v.holderOf(junior), lenderB);
    }
    function _directLoan(PristineVault v, address l, uint256 p) internal returns (uint256) {
        fundLender(l, usdc, v, p);
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(usdc), p, 0, 0, block.timestamp + 30 days);
        vm.prank(l); return v.fundOffer(oid);
    }

    // F8a (FIXED, collateral half): collateral behind an open offer cannot
    // be withdrawn — the withdrawal is blocked until the offer closes.
    function testF8a_WithdrawBlockedWhileOfferOpen() public {
        PristineVault v = makeVault(7 days);
        deposit(v, 20 ether);
        fundLender(lenderA, usdc, v, 10_000e6);
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(usdc), 10_000e6, 0, 0, block.timestamp + 30 days);
        vm.prank(borrower);
        vm.expectRevert(PristineVault.OpenOffersExist.selector);
        v.withdraw(20 ether); // blocked: the offer is live against this collateral
        assertEq(v.liquidEth(), 20 ether);
        // Cancelling the offer frees the withdrawal.
        vm.prank(borrower); v.cancelOffer(oid);
        vm.prank(borrower); v.withdraw(20 ether);
        assertEq(v.liquidEth(), 0);
    }
    // F8b: the RANK half of #8 is an OWNER-DECISION item and is NOT fixed —
    // priority remains acceptance (funding) order. This test documents the
    // standing behavior the owner has yet to rule on.
    function testF8b_RankRemainsAcceptanceOrder_OwnerDecision() public {
        PristineVault v = makeVault(7 days);
        fundLender(lenderB, usdc, v, 10_000e6);
        vm.prank(borrower);
        uint256 oidB = v.proposeOffer(address(usdc), 10_000e6, 0, 0, block.timestamp + 30 days);
        uint256 loanA = makeLoan(lenderA, v, usdc, 5_000e6, 0); // funded first
        vm.prank(lenderB); uint256 loanB = v.fundOffer(oidB);
        assertEq(prioOf(v, loanA), 1); assertEq(prioOf(v, loanB), 2);
    }

    // F9a (FIXED): a pending call whose recovery falls to zero is CLEARED
    // by executePendingCall (NFT returned), freeing the single slot —
    // it no longer hostages every other surrender until the holder cancels.
    function testF9a_GateRefusedPendingCallClearsAndFreesSlot() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        provisionSlot(factory, v, 0x4A, 32 ether);
        seedManager(factory, v, FIXTURE_SEED);
        deposit(v, 40 ether); // 32 SSV-staked
        uint256 senior = makeLoan(lenderA, v, usdc, 40_000e6, 0);
        uint256 junior = makeLoan(lenderB, v, usdc, 20_000e6, 0);
        surrender(v, lenderB, junior, 0, 1_000 ether);
        (bool active,,,,,) = v.pendingCall(); assertTrue(active);
        // While pended, other surrenders are still blocked and strangers
        // still cannot cancel (structure unchanged).
        { uint256 tidS = v.claimTokenId(senior);
          vm.prank(lenderA); vm.expectRevert(PristineVault.CallAlreadyPending.selector);
          v.safeTransferFrom(lenderA, address(v), tidS, abi.encode(uint256(0), uint256(1_000 ether))); }
        vm.prank(stranger); vm.expectRevert(PristineVault.OnlyTheCaller.selector);
        v.cancelPendingCall();
        // Price crashes 10x; the exit lands; the junior's recovery is now
        // provably zero. Execution CLEARS the call instead of reverting
        // with the slot occupied.
        adapter.setRate(address(usdc), USDC_RATE * 10);
        deliverArrival(v, 0, 32 ether); // the staking exit lands in full
        v.executePendingCall(1_000 ether); // does NOT revert
        (bool gone,,,,,) = v.pendingCall(); assertFalse(gone);
        assertEq(v.holderOf(junior), lenderB); // instrument returned
        assertEq(v.debtOf(junior), 20_000e6); // claim fully intact
        assertEq(v.totalShortfall(), 0); // nothing recorded
        // The slot is free: the senior can surrender now (it settles as a
        // shortfall against the crashed price, as the rules provide).
        surrender(v, lenderA, senior, 0, 1_000 ether);
        assertGt(usdc.balanceOf(lenderA), 0);
    }

    // F9b: haircut-era poison claim does NOT exist in current code (MISREAD evidence — kept as a guard)
    function testF9b_RepeatedTransfersNeverShrinkOrPoisonClaim() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        deposit(v, 20 ether);
        uint256 loan = makeLoan(lenderA, v, usdc, 1, 0); // 1-unit dust claim
        for (uint256 i = 0; i < 5; i++) {
            address from = v.holderOf(loan);
            address to = from == lenderA ? lenderB : lenderA;
            uint256 tid = v.claimTokenId(loan);
            vm.prank(from); v.transferFrom(from, to, tid);
        }
        assertEq(v.debtOf(loan), 1);
        assertEq(v.loanCount(), 1);
        assertEq(statusOf(v, loan), uint256(PristineVault.LoanStatus.Active));
    }

    // F9c (FIXED): full repayment of a pending claim succeeds — the payee
    // is cached before _settle clears the call and burns the escrowed NFT.
    function testF9c_FullRepayOfPendingClaimSucceeds() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        provisionSlot(factory, v, 0x4A, 32 ether);
        seedManager(factory, v, FIXTURE_SEED);
        deposit(v, 40 ether);
        uint256 loan = makeLoan(lenderA, v, usdc, 60_000e6, 0);
        surrender(v, lenderA, loan, 0, 1_000 ether);
        (bool active,,,,,) = v.pendingCall(); assertTrue(active);
        usdc.mint(borrower, 60_000e6); vm.prank(borrower); usdc.approve(address(v), type(uint256).max);
        vm.prank(borrower); v.repayDirect(loan, 60_000e6); // no longer reverts
        assertEq(usdc.balanceOf(lenderA), 60_000e6); // paid to the surrendering holder
        assertEq(v.debtOf(loan), 0);
        (bool still,,,,,) = v.pendingCall(); assertFalse(still); // call auto-satisfied
        uint256 tid = v.claimTokenId(loan);
        vm.expectRevert(); v.ownerOf(tid); // escrowed instrument burned
    }

    // F9d (MITIGATION ONLY — full fix is an OWNER-DECISION item): a
    // blacklisted senior payee still freezes the junior's surrender (the
    // seniority rule is unchanged), but the abort is now a named protocol
    // error and the blocked senior claim is left un-settled and Active —
    // no step's effects persist.
    function testF9d_BlacklistedSeniorAbortsCleanly_OwnerDecision() public {
        address blocked = address(0xB10C);
        BlacklistToken blk = new BlacklistToken(blocked);
        MockSwapAdapter ad = new MockSwapAdapter();
        ad.setRate(address(blk), USDC_RATE); ad.setRate(address(usdc), USDC_RATE);
        blk.mint(address(ad), 100_000_000e6); usdc.mint(address(ad), 100_000_000e6);
        StakingManager mgr = new StakingManager(300, 7 days);
        PristineVault v = new PristineVault(borrower, feeRecipient, address(this), ad, IStakingManager(address(mgr)));
        mgr.setVault(address(v));
        v.setAllowedToken(address(blk), true); v.setAllowedToken(address(usdc), true);
        blk.mint(lenderA, 10_000e6); vm.prank(lenderA); blk.approve(address(v), type(uint256).max);
        vm.prank(borrower); uint256 o1 = v.proposeOffer(address(blk), 10_000e6, 0, 0, block.timestamp + 30 days);
        vm.prank(lenderA); uint256 senior = v.fundOffer(o1);
        { uint256 tidS = v.claimTokenId(senior); vm.prank(lenderA); v.transferFrom(lenderA, blocked, tidS); }
        uint256 junior = _directLoan(v, lenderB, 10_000e6);
        vm.prank(borrower); v.deposit{value: 20 ether}();
        { uint256 tidJ = v.claimTokenId(junior);
          vm.prank(lenderB);
          vm.expectRevert(abi.encodeWithSelector(PristineVault.ClaimPaymentFailed.selector, senior));
          v.safeTransferFrom(lenderB, address(v), tidJ, abi.encode(uint256(0), uint256(1_000 ether))); }
        assertEq(v.debtOf(junior), 10_000e6);
        assertEq(v.debtOf(senior), 10_000e6); // senior left un-settled and Active
        assertEq(statusOf(v, senior), uint256(PristineVault.LoanStatus.Active));
        assertEq(v.holderOf(junior), lenderB);
    }

    // F9e: waterfall planning gas grows superlinearly in loan count.
    // #9e is a DOCUMENTED LIMITATION (no structural fix in this phase —
    // see REALITY.md); this measurement guards the record.
    function testF9e_WaterfallGasScaling() public {
        uint256 g4 = _waterfallGas(4);
        uint256 g16 = _waterfallGas(16);
        emit log_named_uint("waterfall gas, 4 loans", g4);
        emit log_named_uint("waterfall gas, 16 loans", g16);
        assertGt(g16, g4 * 3);
    }
    function _waterfallGas(uint256 n) internal returns (uint256) {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        deposit(v, 30 ether);
        uint256 last;
        for (uint256 i = 0; i < n; i++) { last = makeLoan(lenderA, v, usdc, 100e6, 0); }
        uint256 g0 = gasleft();
        surrender(v, lenderA, last, 0, 1_000 ether);
        return g0 - gasleft();
    }

    // F9f (FIXED): a fee change checkpoints accruals at the OLD rate first —
    // the past year's servicing survives a cut to zero; only the future is
    // repriced.
    function testF9f_ServicingFeeCutProspectiveOnly() public {
        PristineVault v = makeVault(7 days);
        deposit(v, 50.15 ether); // servicing basis = total collateral (owner correction, Dec 27, 2026)
        uint256 loan = makeLoan(lenderA, v, usdc, 100_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(v.servicingOwedOf(loan), 0.05015 ether); // a full year at 10 bps
        factory.setVaultFees(payable(address(v)), 50, 0, 1000); // servicing -> 0, WITH checkpointing
        assertEq(v.servicingOwedOf(loan), 0.05015 ether); // the past year is NOT repriced
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(v.servicingOwedOf(loan), 0.05015 ether); // and nothing new accrues at 0 bps
    }

    // F9g (FIXED, defence in depth): deposit / renewProtectionPeriod /
    // completeStakeExit now carry nonReentrant — reentry attempts from a
    // fee recipient fail on the guard itself.
    function testF9g_FeeRecipientReentryAttemptsBlockedByOtherGuards() public {
        ReenterFeeRecipient evil = new ReenterFeeRecipient();
        StakingManager mgr = new StakingManager(300, 7 days);
        PristineVault v = new PristineVault(borrower, address(evil), address(this), adapter, IStakingManager(address(mgr)));
        mgr.setVault(address(v)); evil.setVault(v);
        v.setAllowedToken(address(usdc), true);
        vm.prank(borrower); v.deposit{value: 32 ether}();
        mgr.fundRewards{value: 2 ether}();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.prank(borrower); v.requestStakeExit(0);
        vm.warp(block.timestamp + 7 days);
        vm.prank(borrower); v.completeStakeExit(0); // _forwardSpread pays evil, which tries withdraw + renew
        assertFalse(evil.withdrawOk());
        assertFalse(evil.renewOk());
        assertGt(address(evil).balance, 0); // spread did arrive
    }

    // F9h — SUPERSEDED by the owner correction (Dec 27, 2026): the
    // per-loan funding-time basis (spot/TWAP quote of the principal) is
    // DELETED. The servicing basis is the vault's TOTAL COLLATERAL
    // (liquid + staked principal), accruing only while a loan is active.
    // No adapter quote is read anywhere in servicing: moving the mock's
    // rate 10x changes nothing, and a mid-loan deposit steps the basis up.
    function testF9h_ServicingBasisIsTotalCollateralNotAQuote() public {
        PristineVault v = makeVault(7 days);
        deposit(v, 50.15 ether);
        uint256 loan = makeLoan(lenderA, v, usdc, 100_000e6, 0);
        adapter.setRate(address(usdc), USDC_RATE * 10); // market moves 10x after funding
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(v.servicingOwedOf(loan), 0.05015 ether); // 0.1%/yr on 50.15 ETH collateral — the quote is irrelevant
        // A mid-loan deposit steps the basis up from the deposit block:
        // +49.85 ETH for a second year adds exactly 0.04985 ETH.
        deposit(v, 49.85 ether);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(v.servicingOwedOf(loan), 0.05015 ether + 0.1 ether); // yr1 on 50.15 + yr2 on 100 ETH
    }

    // F9i (FIXED): dust servicing no longer forces the exit of a whole
    // 32 ETH position — the ledger stays owed for the next liquid touch.
    function testF9i_TinyServicingDefersExit() public {
        PristineVault v = makeVault(7 days);
        IStakingManager mgr = v.stakingManager();
        provisionSlot(factory, v, 0x49, 32 ether);
        seedManager(factory, v, FIXTURE_SEED);
        deposit(v, 32 ether); // fully SSV-staked, liquid 0
        uint256 loan = makeLoan(lenderA, v, usdc, 100e6, 0);
        vm.warp(block.timestamp + 1 days);
        uint256 owed = v.servicingOwedOf(loan);
        assertEq(owed, 87_671_232_876_713); // 1 day at 10bps/yr on 32 ETH collateral (owner-correction basis)
        assertLt(owed, 0.01 ether); // still dust: below the exit-forcing threshold
        usdc.mint(borrower, 100e6); vm.prank(borrower); usdc.approve(address(v), type(uint256).max);
        vm.prank(borrower); v.repayDirect(loan, 1); // servicing touch
        (, , IStakingManager.PositionState st,) = mgr.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Active)); // NO exit forced for dust
        assertEq(v.servicingOwedOf(loan), owed); // ledger persists, undrawn
    }

    // WF-A (FIXED): an approvalForAll operator cannot force-surrender
    // someone else's claim — receipt is refused when operator != holder.
    // The holder's own surrender (EOA or contract holder) still works.
    function testWFA_OperatorCannotForceSurrender() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        deposit(v, 20 ether);
        uint256 loan = makeLoan(lenderA, v, usdc, 10_000e6, 0); // 0-year lockout: matured
        uint256 tid = v.claimTokenId(loan);
        address operator = address(0x09E7);
        vm.prank(lenderA); v.setApprovalForAll(operator, true);
        // The operator tries to force the surrender the holder never made.
        vm.prank(operator);
        vm.expectRevert(PristineVault.SurrenderNotHolderInitiated.selector);
        v.safeTransferFrom(lenderA, address(v), tid, abi.encode(uint256(0), uint256(1_000 ether)));
        // Nothing happened: claim, debt and collateral all untouched.
        assertEq(v.holderOf(loan), lenderA);
        assertEq(v.debtOf(loan), 10_000e6);
        assertEq(v.liquidEth(), 20 ether);
        (bool active,,,,,) = v.pendingCall(); assertFalse(active);
        // The holder's OWN safe-transfer surrenders normally.
        surrender(v, lenderA, loan, 0, 1_000 ether);
        assertEq(usdc.balanceOf(lenderA), 10_000e6);
        assertEq(statusOf(v, loan), uint256(PristineVault.LoanStatus.Repaid));
    }

    // WF-A positive control: a CONTRACT holder surrendering its own claim
    // (operator == from == the contract) still works.
    function testWFA_ContractHolderSelfSurrenderWorks() public {
        PristineVault v = makeVault(7 days); zeroServicing(v);
        deposit(v, 20 ether);
        ClaimHolder holder = new ClaimHolder();
        // Fund a loan whose claim is minted straight to the contract holder:
        // it approves via prank (it is the funder), the borrower posts terms.
        usdc.mint(address(holder), 10_000e6);
        vm.prank(address(holder)); usdc.approve(address(v), type(uint256).max);
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(usdc), 10_000e6, 0, 0, block.timestamp + 30 days);
        vm.prank(address(holder));
        uint256 loan = v.fundOffer(oid);
        assertEq(v.holderOf(loan), address(holder));
        holder.surrender(v, v.claimTokenId(loan), abi.encode(uint256(0), uint256(1_000 ether)));
        assertEq(usdc.balanceOf(address(holder)), 10_000e6);
        assertEq(statusOf(v, loan), uint256(PristineVault.LoanStatus.Repaid));
    }

    // WF-C (FIXED): the waterfall budget decrements by the vault's measured
    // ETH delta, not the adapter's returned spend. A lying adapter that
    // understates ethSpent and keeps the change can no longer inflate the
    // remaining budget past the holder's cap — settlement aborts instead
    // of overspending, and nothing settles.
    function testWFC_LyingAdapterCannotInflateBudget() public {
        MockSwapAdapter inner = new MockSwapAdapter();
        inner.setRate(address(usdc), USDC_RATE);
        usdc.mint(address(inner), 100_000_000e6);
        LyingAdapter lying = new LyingAdapter(inner);
        StakingManager mgr = new StakingManager(300, 7 days);
        PristineVault v = new PristineVault(borrower, feeRecipient, address(this), lying, IStakingManager(address(mgr)));
        mgr.setVault(address(v));
        v.setAllowedToken(address(usdc), true);
        uint256 senior = _directLoanOn(v, lenderA, 10_000e6);
        uint256 junior = _directLoanOn(v, lenderB, 10_000e6);
        uint256 q = inner.quoteEthForExactTokens(address(usdc), 10_000e6);
        // Collateral: both quotes plus a large extra the lying adapter
        // would love to recycle; the holder's cap is exactly the two quotes.
        vm.prank(borrower); v.deposit{value: 2 * q + 20 ether}();
        uint256 liquidBefore = v.liquidEth();
        uint256 tid = v.claimTokenId(junior);
        vm.prank(lenderB);
        // Step 1 (senior) consumes the ENTIRE sent value in reality (the
        // adapter kept the change), so the measured spend exhausts the
        // cap; the caller's step cannot be funded and the surrender
        // reverts rather than spending past the cap.
        vm.expectRevert();
        v.safeTransferFrom(lenderB, address(v), tid, abi.encode(uint256(0), 2 * q));
        assertEq(v.liquidEth(), liquidBefore); // nothing actually moved
        assertEq(v.debtOf(senior), 10_000e6); // nothing settled
        assertEq(v.debtOf(junior), 10_000e6);
        assertEq(v.holderOf(junior), lenderB);
        assertEq(usdc.balanceOf(lenderA), 0);
    }
    function _directLoanOn(PristineVault v, address l, uint256 p) internal returns (uint256) {
        fundLender(l, usdc, v, p);
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(usdc), p, 0, 0, block.timestamp + 30 days);
        vm.prank(l); return v.fundOffer(oid);
    }

    // F9l (FIXED): the wSOL cap binds AGGREGATE outstanding wSOL principal.
    function testF9l_WsolCapAggregate() public {
        PristineVault v = makeVault(7 days);
        factory.setVaultWsolCap(payable(address(v)), address(wsol), 250e9);
        uint256 a = makeLoan(lenderA, v, wsol, 250e9, 0); // at cap — fine alone
        assertEq(v.debtOf(a), 250e9);
        // A second max-size wSOL loan would take the aggregate to 2x the cap.
        fundLender(lenderB, wsol, v, 250e9);
        vm.prank(borrower);
        uint256 oid = v.proposeOffer(address(wsol), 250e9, 0, 0, block.timestamp + 30 days);
        vm.prank(lenderB);
        vm.expectRevert(PristineVault.WsolCapExceeded.selector);
        v.fundOffer(oid);
        // Headroom is exactly the repaid amount: repaying half of loan A
        // frees exactly half a cap of aggregate room.
        wsol.mint(borrower, 125e9); vm.prank(borrower); wsol.approve(address(v), type(uint256).max);
        vm.prank(borrower); v.repayDirect(a, 125e9);
        fundLender(lenderB, wsol, v, 125e9);
        vm.prank(borrower);
        uint256 oid2 = v.proposeOffer(address(wsol), 125e9, 0, 0, block.timestamp + 30 days);
        vm.prank(lenderB); uint256 b = v.fundOffer(oid2);
        assertEq(v.debtOf(a) + v.debtOf(b), 250e9); // aggregate exactly at the cap
    }
}
