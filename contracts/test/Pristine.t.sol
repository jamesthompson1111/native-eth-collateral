// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {TestToken} from "../src/tokens/TestToken.sol";

/// @notice End-to-end acceptance tests for Pristine v1, mapped to the gates in
///         PROTOCOL.md ("Required testnet acceptance gates").
contract PristineTest is Test {
    address internal borrower = address(0xB0B);
    address internal lenderA = address(0xA11CE);
    address internal lenderB = address(0xB0B2);
    address internal lenderC = address(0xCAFE);
    address internal feeRecipient = address(0xFEE);
    address internal stranger = address(0x57A9);

    TestToken internal usdc; // 6 decimals stand-in
    TestToken internal wbtc; // 8 decimals stand-in
    TestToken internal wsol; // 9 decimals stand-in
    TestToken internal rogue; // never allowlisted

    MockSwapAdapter internal adapter;
    PristineFactory internal factory;

    // Mock rates (ETH $2,000; BTC $100,000; SOL $200), wei per token unit x 1e18.
    uint256 internal constant USDC_RATE = 5e26;
    uint256 internal constant WBTC_RATE = 5e29;
    uint256 internal constant WSOL_RATE = 1e26;

    function setUp() public {
        usdc = new TestToken("Pristine Test USDC", "tUSDC", 6);
        wbtc = new TestToken("Pristine Test WBTC", "tWBTC", 8);
        wsol = new TestToken("Pristine Test WSOL", "tWSOL", 9);
        rogue = new TestToken("Rogue Token", "RGT", 18);

        adapter = new MockSwapAdapter();
        adapter.setRate(address(usdc), USDC_RATE);
        adapter.setRate(address(wbtc), WBTC_RATE);
        adapter.setRate(address(wsol), WSOL_RATE);
        // Simulated liquidity inventory for the mock pool.
        usdc.mint(address(adapter), 100_000_000e6);
        wbtc.mint(address(adapter), 100_000e8);
        wsol.mint(address(adapter), 10_000_000e9);

        factory = new PristineFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
        vm.deal(stranger, 100 ether);
        vm.deal(address(this), 100_000 ether);
    }

    // -------------------------------------------------------------- helpers

    function makeVault(uint256 lockout, uint256 exitDelay) internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, lockout, 300, exitDelay);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        factory.setVaultToken(payable(v), address(wbtc), true);
        factory.setVaultToken(payable(v), address(wsol), true);
    }

    function fundLender(address lender, TestToken token, PristineVault vault, uint256 amount) internal {
        token.mint(lender, amount);
        vm.prank(lender);
        token.approve(address(vault), type(uint256).max);
    }

    function propose(address lender, PristineVault vault, TestToken token, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 offerId)
    {
        vm.prank(lender);
        offerId = vault.proposeOffer(address(token), principal, rateBps, block.timestamp + 30 days);
    }

    function accept(PristineVault vault, uint256 offerId) internal returns (uint256 loanId) {
        // The borrower pays the origination fee from their own funds: fund and
        // approve exactly the fee so balance assertions stay exact.
        (, address token, uint256 principal,,,,) = vault.offers(offerId);
        uint256 fee = (principal * vault.originationFeeBps() + 9_999) / 10_000;
        if (fee > 0) {
            TestToken(token).mint(borrower, fee);
            vm.prank(borrower);
            TestToken(token).approve(address(vault), type(uint256).max);
        }
        vm.prank(borrower);
        loanId = vault.acceptOffer(offerId);
    }

    function makeLoan(address lender, PristineVault vault, TestToken token, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 loanId)
    {
        fundLender(lender, token, vault, principal);
        uint256 offerId = propose(lender, vault, token, principal, rateBps);
        loanId = accept(vault, offerId);
    }

    function deposit(PristineVault vault, uint256 amount) internal {
        vm.prank(borrower);
        vault.deposit{value: amount}();
    }

    function statusOf(PristineVault vault, uint256 loanId) internal view returns (uint256) {
        (,,,,,,,, PristineVault.LoanStatus st,,) = vault.loans(loanId);
        return uint256(st);
    }

    function principalOf(PristineVault vault, uint256 loanId) internal view returns (uint256 p) {
        (,, p,,,,,,,,) = vault.loans(loanId);
        return p;
    }

    /// @dev Zero the servicing fee on a vault so waterfall-family tests keep
    ///      exact, servicing-free arithmetic (servicing has its own tests).
    /// @dev Enforcement by surrender: the holder safe-transfers the claim NFT
    ///      to the vault; the amount rides in the data field (0 = full claim),
    ///      optionally with a max-ETH bound as the second word.
    function surrender(PristineVault v, address holder, uint256 loanId, uint256 amount) internal {
        uint256 tid = v.claimTokenId(loanId);
        vm.prank(holder);
        v.safeTransferFrom(holder, address(v), tid, abi.encode(amount));
    }

    function surrenderMaxEth(PristineVault v, address holder, uint256 loanId, uint256 amount, uint256 maxEth)
        internal
    {
        uint256 tid = v.claimTokenId(loanId);
        vm.prank(holder);
        v.safeTransferFrom(holder, address(v), tid, abi.encode(amount, maxEth));
    }

    function zeroServicing(PristineVault vault) internal {
        factory.setVaultFees(payable(address(vault)), 50, 0, 50, 50, 1000, 50);
    }

    // ---------------------------------------------------------------- tests

    function testFactoryWiring() public {
        PristineVault vault = makeVault(1 days, 7 days);
        assertEq(vault.admin(), address(factory));
        assertEq(vault.borrower(), borrower);
        assertEq(address(vault.stakingManager().vault()), address(vault));
        vm.prank(stranger);
        vm.expectRevert();
        factory.setVaultToken(payable(address(vault)), address(usdc), false);
    }

    function testDepositWithdrawRules() public {
        PristineVault vault = makeVault(1 days, 7 days);
        vm.prank(stranger);
        vm.expectRevert("vault: only borrower");
        vault.deposit{value: 1 ether}();

        deposit(vault, 50 ether);
        assertEq(vault.liquidEth(), 50 ether);

        uint256 loanId = makeLoan(lenderA, vault, usdc, 10_000e6, 0);
        vm.prank(borrower);
        vm.expectRevert("vault: outstanding debt");
        vault.withdraw(1 ether);

        // Repay in full directly, then withdrawal unlocks.
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_000e6);
        assertEq(vault.debtOf(loanId), 0);
        vm.prank(borrower);
        vault.withdraw(50 ether);
        assertEq(vault.liquidEth(), 0);
    }

    function testPriorityFollowsAcceptanceNotProposal() public {
        PristineVault vault = makeVault(1 days, 7 days);
        fundLender(lenderA, usdc, vault, 5_000e6);
        fundLender(lenderB, usdc, vault, 7_000e6);
        uint256 offerA = propose(lenderA, vault, usdc, 5_000e6, 0);
        uint256 offerB = propose(lenderB, vault, usdc, 7_000e6, 0);
        uint256 loanB = accept(vault, offerB); // accepted first -> senior
        uint256 loanA = accept(vault, offerA);
        (uint256 seniorId, bool found) = vault.seniorLoanId();
        assertTrue(found);
        assertEq(seniorId, loanB);
        // Proceeds moved atomically at acceptance: the borrower receives the
        // FULL principals (12_000 USDC) and pays the 0.5% origination fees
        // (25 + 35 = 60 USDC) from their own funds in the same transactions.
        assertEq(usdc.balanceOf(borrower), 12_000e6);
        assertEq(usdc.balanceOf(feeRecipient), 60e6);
        assertEq(usdc.balanceOf(lenderA), 0);
        assertEq(usdc.balanceOf(lenderB), 0);
        // Double acceptance is impossible.
        vm.prank(borrower);
        vm.expectRevert("vault: offer not open");
        vault.acceptOffer(offerA);
        assertEq(principalOf(vault, loanA), 5_000e6);
    }

    function testOfferGuards() public {
        PristineVault vault = makeVault(1 days, 7 days);
        // Unallowlisted token cannot even be proposed.
        vm.prank(lenderA);
        vm.expectRevert("vault: token not allowed");
        vault.proposeOffer(address(rogue), 100, 0, block.timestamp + 1 days);
        // Expired offer cannot be accepted.
        fundLender(lenderA, usdc, vault, 1_000e6);
        vm.prank(lenderA);
        uint256 offerId = vault.proposeOffer(address(usdc), 1_000e6, 0, block.timestamp + 1 hours);
        vm.warp(block.timestamp + 2 hours);
        vm.prank(borrower);
        vm.expectRevert("vault: offer expired");
        vault.acceptOffer(offerId);
        // Non-borrower cannot accept.
        uint256 offer2 = propose(lenderA, vault, usdc, 1_000e6, 0);
        vm.prank(stranger);
        vm.expectRevert("vault: only borrower");
        vault.acceptOffer(offer2);
    }

    function testInterestAccrualExactAndRoundedUp() public {
        PristineVault vault = makeVault(1 days, 7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000); // 10%
        vm.warp(block.timestamp + 365 days);
        // Claim: 100_000 principal + 10_000 interest (exact simple actual/365).
        assertEq(vault.debtOf(loanId), 110_000e6);
        // Servicing (0.5%/yr) accrues separately, owed by the borrower to the
        // fee recipient — never part of the lender's claim.
        assertEq(vault.servicingOwedOf(loanId), 500e6);

        // Rounding: 3 units at 1bp for 1 day rounds UP to 1 unit of interest,
        // and the 50bp servicing accrual likewise rounds up to 1 unit.
        PristineVault vault2 = makeVault(1 days, 7 days);
        uint256 tiny = makeLoan(lenderB, vault2, usdc, 3, 1);
        vm.warp(block.timestamp + 1 days);
        assertEq(vault2.debtOf(tiny), 4);
        assertEq(vault2.servicingOwedOf(tiny), 1);
    }

    function testDirectRepayInterestFirstServicingAndFee() public {
        PristineVault vault = makeVault(1 days, 7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000);
        vm.warp(block.timestamp + 365 days); // interest = 10_000e6, servicing = 500e6
        usdc.mint(borrower, 200_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);

        uint256 lenderBefore = usdc.balanceOf(lenderA);
        vm.prank(borrower);
        vault.repayDirect(loanId, 4_000e6);
        // Interest-first: the 4_000e6 lands entirely in the interest bucket
        // (10_000e6 accrued); principal untouched.
        assertEq(principalOf(vault, loanId), 100_000e6);
        assertEq(vault.debtOf(loanId), 106_000e6);
        // The accrued servicing (500e6) was collected from the borrower in the
        // same transaction — the lender's claim is fully settled of it.
        assertEq(vault.servicingOwedOf(loanId), 0);
        // Lender received the payment in full — nothing is ever netted.
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, 4_000e6);
        // Fee recipient: 500e6 origination + 500e6 servicing + 20e6 repayment fee.
        assertEq(usdc.balanceOf(feeRecipient), 1_020e6);
        // Borrower: 100_000e6 proceeds + 200_000e6 minted - (500e6 servicing
        // + 4_000e6 repayment + 20e6 repayment fee).
        assertEq(usdc.balanceOf(borrower), 295_480e6);
    }

    function testDirectRepayJuniorMovesNoEth() public {
        PristineVault vault = makeVault(1 days, 7 days);
        deposit(vault, 20 ether);
        makeLoan(lenderA, vault, usdc, 50_000e6, 0); // senior
        uint256 junior = makeLoan(lenderB, vault, wbtc, 1e8, 0);
        wbtc.mint(borrower, 2e8);
        vm.prank(borrower);
        wbtc.approve(address(vault), type(uint256).max);
        uint256 ethBefore = vault.liquidEth();
        vm.prank(borrower);
        vault.repayDirect(junior, 1e8);
        assertEq(vault.debtOf(junior), 0);
        assertEq(vault.liquidEth(), ethBefore); // no collateral moved
        assertEq(wbtc.balanceOf(lenderB), 1e8);
        // 500_000 origination (0.5% of 1e8 at acceptance) + 500_000 repayment fee.
        assertEq(wbtc.balanceOf(feeRecipient), 1_000_000);
    }

    function testCollateralRepayTargetsSeniorOnly() public {
        PristineVault vault = makeVault(1 days, 7 days);
        deposit(vault, 100 ether);
        uint256 senior = makeLoan(lenderA, vault, usdc, 50_000e6, 0);
        uint256 junior = makeLoan(lenderB, vault, wbtc, 1e8, 0);

        // Max-input guard.
        vm.prank(borrower);
        vm.expectRevert("vault: exceeds max ETH input");
        vault.repayCollateral(10_000e6, 1 wei);

        // Collateral buys the claim amount ONLY — the repayment fee is paid by
        // the borrower in the loan currency, never out of collateral.
        uint256 quote = adapter.quoteEthForExactTokens(address(usdc), 10_000e6);
        vm.prank(borrower);
        vault.repayCollateral(10_000e6, quote);
        assertEq(usdc.balanceOf(lenderA), 10_000e6);
        // 250e6 origination on the senior loan + 50e6 repayment fee.
        assertEq(usdc.balanceOf(feeRecipient), 300e6);
        assertEq(vault.debtOf(senior), 40_000e6);
        assertEq(vault.debtOf(junior), 1e8); // junior untouched
        assertEq(vault.liquidEth(), 100 ether - quote); // exact ETH accounting
    }

    function testCallBeforeLockoutReverts_EvenAfterPriceCrash() public {
        PristineVault vault = makeVault(30 days, 7 days);
        deposit(vault, 100 ether);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 10_000e6, 500);
        // Simulate a violent price move in the mock: collateral now buys 100x less.
        // Nothing in Pristine reads a price to enforce — the call must still revert.
        adapter.setRate(address(usdc), USDC_RATE * 100);
        // Surrender is refused before the lockout: the contract will not
        // accept the instrument, whatever the price does.
        uint256 tid = vault.claimTokenId(loanId);
        vm.prank(lenderA);
        vm.expectRevert();
        vault.safeTransferFrom(lenderA, address(vault), tid, abi.encode(uint256(0)));
        // A plain transfer to the vault is refused at any time, too.
        vm.prank(lenderA);
        vm.expectRevert();
        vault.transferFrom(lenderA, address(vault), tid);
        assertEq(vault.holderOf(loanId), lenderA);
        assertEq(vault.debtOf(loanId), 10_000e6); // debt untouched, no seizure
        assertEq(vault.liquidEth(), 100 ether);
    }

    function testWaterfallJuniorCallPaysSeniorsInFullFirst() public {
        PristineVault vault = makeVault(1 days, 7 days);
        zeroServicing(vault); // servicing has its own tests; keep this math clean
        deposit(vault, 100 ether);
        uint256 senior = makeLoan(lenderA, vault, wbtc, 1e8, 0); // priority 1
        uint256 caller = makeLoan(lenderB, vault, usdc, 30_000e6, 0); // priority 2
        uint256 below = makeLoan(lenderC, vault, wsol, 5e9, 0); // priority 3

        // The caller pays the enforcement fees ON TOP, from its own funds, in
        // each recovered claim's currency: fund the caller for them.
        fundLender(lenderB, wbtc, vault, 500_000); // 0.5% of the senior's 1e8
        usdc.mint(lenderB, 50e6); // 0.5% of the caller's 10_000e6 ask

        vm.warp(block.timestamp + 2 days); // lockout over
        surrenderMaxEth(vault, lenderB, caller, 10_000e6, 100 ether);

        // Senior claim settled IN FULL — creditors are never netted.
        assertEq(wbtc.balanceOf(lenderA), 1e8);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Repaid));
        // Then only the caller's ask, also in full; the caller's balance:
        // 50e6 pre-funded fee money + 10_000e6 ask - 50e6 own enforcement fee.
        assertEq(usdc.balanceOf(lenderB), 10_000e6);
        assertEq(wbtc.balanceOf(lenderB), 0); // its 500_000 went to the fee recipient
        assertEq(principalOf(vault, caller), 20_000e6);
        assertEq(wsol.balanceOf(lenderC), 0); // junior below caller: nothing
        assertEq(vault.debtOf(below), 5e9);
        assertEq(statusOf(vault, below), uint256(PristineVault.LoanStatus.Active));
        // All fees to the one recipient: WBTC 500k origination + 500k enforcement;
        // USDC 150e6 origination (on the caller loan) + 50e6 enforcement.
        assertEq(wbtc.balanceOf(feeRecipient), 1_000_000);
        assertEq(usdc.balanceOf(feeRecipient), 200e6);
    }

    function testSeniorFullCall() public {
        PristineVault vault = makeVault(1 days, 7 days);
        zeroServicing(vault);
        deposit(vault, 100 ether);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 20_000e6, 0);
        usdc.mint(lenderA, 100e6); // caller's own funds for the enforcement fee
        vm.warp(block.timestamp + 2 days);
        surrenderMaxEth(vault, lenderA, loanId, 0, 100 ether); // amount 0 = full claim
        // The surrendered instrument was extinguished with the claim.
        uint256 tid_ = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid_);
        // Claim paid IN FULL (20_000e6); the caller paid the 0.5% enforcement
        // fee (100e6) on top from its own funds (the 100e6 pre-funded above):
        // 100 + 20_000 - 100 = 20_000e6.
        assertEq(usdc.balanceOf(lenderA), 20_000e6);
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        // 100e6 origination at acceptance + 100e6 enforcement fee, one recipient.
        assertEq(usdc.balanceOf(feeRecipient), 200e6);
    }

    function testLoanAcceptedAfterLockoutIsImmediatelyCallable() public {
        PristineVault vault = makeVault(1 days, 7 days);
        deposit(vault, 100 ether);
        vm.warp(block.timestamp + 2 days); // lockout already over, no loans yet
        uint256 loanId = makeLoan(lenderA, vault, usdc, 5_000e6, 0);
        usdc.mint(lenderA, 25e6); // caller's own funds for the enforcement fee
        surrenderMaxEth(vault, lenderA, loanId, 0, 100 ether);
        assertEq(usdc.balanceOf(lenderA), 5_000e6); // 25 pre-funded + 5_000e6 in full - 25e6 fee paid on top
    }

    function testStakingLifecycleRewardsAndExitDelay() public {
        PristineVault vault = makeVault(1 days, 7 days);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 100 ether);
        manager.fundRewards{value: 2 ether}(); // disclosed testnet reward reserve

        vm.prank(borrower);
        vault.stake(32 ether);
        assertEq(vault.liquidEth(), 68 ether);
        assertEq(manager.totalLockedPrincipal(), 32 ether);

        vm.warp(block.timestamp + 365 days);
        vm.prank(borrower);
        vault.requestStakeExit(0);
        // 3% simple on 32 ETH for one year = 0.96 ETH, finalized at exit request.
        (, uint256 rewards,,) = manager.getPosition(0);
        assertEq(rewards, 0.96 ether);

        vm.prank(borrower);
        vm.expectRevert("staking: exit not matured");
        vault.completeStakeExit(0);

        vm.warp(block.timestamp + 7 days);
        vm.prank(borrower);
        vault.completeStakeExit(0);
        // Principal + rewards return, minus the 10% staking spread on the
        // 0.96 ETH of rewards: 0.096 ETH to the one fee recipient.
        assertEq(vault.liquidEth(), 100.864 ether);
        assertEq(feeRecipient.balance, 0.096 ether);
        assertEq(manager.totalLockedPrincipal(), 0);
    }

    function testWithdrawOnlyLiquid() public {
        PristineVault vault = makeVault(1 days, 7 days);
        deposit(vault, 40 ether);
        vm.prank(borrower);
        vault.stake(32 ether);
        vm.prank(borrower);
        vm.expectRevert("vault: insufficient liquid ETH");
        vault.withdraw(9 ether); // staked ETH is not liquid
        vm.prank(borrower);
        vault.withdraw(8 ether);
        assertEq(vault.liquidEth(), 0);
    }

    function testPendingCallAgainstStakedCollateral() public {
        PristineVault vault = makeVault(1 days, 7 days);
        zeroServicing(vault);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 40 ether);
        vm.prank(borrower);
        vault.stake(32 ether); // liquid: 8 ETH
        manager.fundRewards{value: 1 ether}();
        uint256 loanId = makeLoan(lenderA, vault, usdc, 60_000e6, 0); // needs ~30.09 ETH

        vm.warp(block.timestamp + 2 days); // lockout over
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        (bool active,,,,) = vault.pendingCall();
        assertTrue(active);
        // The surrendered NFT is escrowed in the vault while the call pends.
        assertEq(vault.holderOf(loanId), address(vault));
        (, , StakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(StakingManager.PositionState.Exiting));

        // New staking is blocked while the call pends; new junior lending is not.
        vm.prank(borrower);
        vm.expectRevert("vault: pending call blocks staking");
        vault.stake(32 ether);
        uint256 junior = makeLoan(lenderB, vault, usdc, 1_000e6, 0);
        assertEq(vault.debtOf(junior), 1_000e6);

        // Cannot execute before the exit matures.
        vm.expectRevert("vault: exits still pending");
        vault.executePendingCall(1_000 ether);

        usdc.mint(lenderA, 300e6); // caller's own funds for the enforcement fee
        vm.warp(block.timestamp + 7 days);
        vault.executePendingCall(1_000 ether);
        assertEq(usdc.balanceOf(lenderA), 60_000e6); // 300 pre-funded + 60_000e6 in full - 300e6 fee paid on top
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        (bool stillActive,,,,) = vault.pendingCall();
        assertFalse(stillActive);
        // Fully paid: the escrowed instrument was burned at execution.
        uint256 tid_ = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid_);
    }

    function testPendingCallCancelDoesNotRewindExits() public {
        PristineVault vault = makeVault(1 days, 7 days);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 40 ether);
        vm.prank(borrower);
        vault.stake(32 ether);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 60_000e6, 0);
        vm.warp(block.timestamp + 2 days);
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        vm.prank(lenderA);
        vault.cancelPendingCall();
        (bool active,,,,) = vault.pendingCall();
        assertFalse(active);
        // Cancelling returns the escrowed claim NFT to the surrendering holder.
        assertEq(vault.holderOf(loanId), lenderA);
        (, , StakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(StakingManager.PositionState.Exiting)); // not rewound
    }

    function testShortfallIsNonRecourseAndRecorded() public {
        PristineVault vault = makeVault(1 days, 7 days);
        zeroServicing(vault);
        deposit(vault, 1 ether); // far below the ~50.15 ETH the loan would need
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 0);
        uint256 expectedTokens = adapter.quoteTokensForExactEth(address(usdc), 1 ether);
        uint256 enfFee = (expectedTokens * 50 + 9_999) / 10_000; // 0.5%, rounded up

        vm.warp(block.timestamp + 2 days);
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);

        // Got everything there was, IN FULL; the enforcement fee on the
        // recovery was pulled from the caller's own funds on top (here the
        // caller is the payee, funded by the recovery it just received).
        assertEq(usdc.balanceOf(lenderA), expectedTokens - enfFee);
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.ResolvedUnrecovered));
        (,,,,,,,,, uint256 shortfall,) = vault.loans(loanId);
        assertEq(shortfall, 100_000e6 - expectedTokens); // recorded lender loss
        assertEq(vault.debtOf(loanId), 0); // borrower owes nothing further
        assertEq(vault.totalOutstandingDebt(), 0);

        // Debt-free again: fresh deposits withdraw freely.
        deposit(vault, 5 ether);
        vm.prank(borrower);
        vault.withdraw(5 ether);
        assertEq(vault.liquidEth(), 0);
    }

    function testRenewalClosesOldOffersAndRestartsLockout() public {
        PristineVault vault = makeVault(1 days, 7 days);
        fundLender(lenderA, usdc, vault, 1_000e6);
        uint256 offerId = propose(lenderA, vault, usdc, 1_000e6, 0);
        uint256 oldEnd = vault.lockoutEnd();
        vm.warp(block.timestamp + 3 days);
        vm.prank(borrower);
        vault.renewProtectionPeriod();
        assertGt(vault.lockoutEnd(), oldEnd);
        vm.prank(borrower);
        vm.expectRevert("vault: offer from closed period");
        vault.acceptOffer(offerId);
    }

    // ------------------------------------------------------------ fee stack

    function testOriginationFeePaidByBorrowerOnTop() public {
        PristineVault vault = makeVault(1 days, 7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 200_000e6, 0);
        // The borrower receives the FULL principal and owes the full principal;
        // the 0.5% origination fee (1_000e6) was paid from the borrower's own
        // funds in the acceptance transaction — never netted, never collateral.
        assertEq(vault.debtOf(loanId), 200_000e6);
        assertEq(usdc.balanceOf(borrower), 200_000e6);
        assertEq(usdc.balanceOf(feeRecipient), 1_000e6);
        assertEq(usdc.balanceOf(lenderA), 0); // funded the full 200_000e6
    }

    function testServicingFeeAccruesAndRoutesToRecipient() public {
        PristineVault vault = makeVault(1 days, 7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000); // 10%
        vm.warp(block.timestamp + 365 days);
        // Claim: principal + interest only. Servicing is the borrower's
        // separate obligation to the fee recipient.
        assertEq(vault.debtOf(loanId), 110_000e6);
        assertEq(vault.servicingOwedOf(loanId), 500e6);

        usdc.mint(borrower, 200_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 feeBefore = usdc.balanceOf(feeRecipient); // 500e6 origination
        uint256 lenderBefore = usdc.balanceOf(lenderA);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_100e6);
        // The repayment collects the FULL accrued servicing (500e6) from the
        // borrower automatically, plus the repayment fee
        // ceil(10_100e6 * 50 / 10_000) = 50.5e6 — both to the one recipient.
        // The claim payment itself goes to the lender untouched: 10_000e6
        // interest + 100e6 principal.
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, 10_100e6);
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, 550_500_000);
        assertEq(vault.debtOf(loanId), 99_900e6);
        assertEq(vault.servicingOwedOf(loanId), 0);
    }

    function testFeeParamsBoundedRatchetedAndRepointable() public {
        PristineVault vault = makeVault(1 days, 7 days);
        // Initialization: a fresh vault starts exactly AT the hard maximums —
        // 0.5% for every fee, 10% for the staking spread — and the maximums
        // ARE the initial values. Vault creation takes no fee input, so a
        // vault can never be initialized above its maximums.
        assertEq(vault.originationFeeBps(), 50);
        assertEq(vault.servicingFeeBps(), 50);
        assertEq(vault.repaymentFeeBps(), 50);
        assertEq(vault.enforcementFeeBps(), 50);
        assertEq(vault.stakingSpreadBps(), 1_000);
        assertEq(vault.transferFeeBps(), 50);
        assertEq(vault.originationFeeBps(), vault.MAX_ORIGINATION_BPS());
        assertEq(vault.servicingFeeBps(), vault.MAX_SERVICING_BPS());
        assertEq(vault.repaymentFeeBps(), vault.MAX_REPAYMENT_BPS());
        assertEq(vault.enforcementFeeBps(), vault.MAX_ENFORCEMENT_BPS());
        assertEq(vault.stakingSpreadBps(), vault.MAX_STAKING_SPREAD_BPS());
        assertEq(vault.transferFeeBps(), vault.MAX_TRANSFER_FEE_BPS());

        // Above a maximum reverts (on a fresh vault current == maximum, so
        // each of these is simultaneously an over-max and a raise attempt).
        vm.expectRevert("vault: fee above maximum");
        factory.setVaultFees(payable(address(vault)), 51, 50, 50, 50, 1000, 50);
        vm.expectRevert("vault: fee above maximum");
        factory.setVaultFees(payable(address(vault)), 50, 51, 50, 50, 1000, 50);
        vm.expectRevert("vault: fee above maximum");
        factory.setVaultFees(payable(address(vault)), 50, 50, 51, 50, 1000, 50);
        vm.expectRevert("vault: fee above maximum");
        factory.setVaultFees(payable(address(vault)), 50, 50, 50, 51, 1000, 50);
        vm.expectRevert("vault: fee above maximum");
        factory.setVaultFees(payable(address(vault)), 50, 50, 50, 50, 1001, 50);
        vm.expectRevert("vault: fee above maximum");
        factory.setVaultFees(payable(address(vault)), 50, 50, 50, 50, 1000, 51);
        // Only the factory owner (admin path) can change them.
        vm.prank(stranger);
        vm.expectRevert();
        factory.setVaultFees(payable(address(vault)), 50, 50, 50, 50, 1000, 50);

        // Lower the repayment fee to 0.25% and see it applied.
        factory.setVaultFees(payable(address(vault)), 50, 50, 25, 50, 1000, 50);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 10_000e6, 0);
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 feeBefore = usdc.balanceOf(feeRecipient);
        vm.prank(borrower);
        vault.repayDirect(loanId, 1_000e6);
        assertEq(usdc.balanceOf(feeRecipient) - feeBefore, 2_500_000); // 0.25% of 1_000e6

        // Repoint the single recipient: the next origination fee lands there.
        address newRecipient = address(0xBEEF);
        factory.setVaultFeeRecipient(payable(address(vault)), newRecipient);
        makeLoan(lenderB, vault, usdc, 10_000e6, 0);
        assertEq(usdc.balanceOf(newRecipient), 50e6); // 0.5% of 10_000e6
        assertEq(usdc.balanceOf(feeRecipient), feeBefore + 2_500_000); // nothing new here
    }

    /// @notice The fee ratchet, exhaustively: every fee can be lowered
    ///         (including to zero) and no fee can ever be raised — not above
    ///         its maximum, and not back up after a lowering.
    function testFeeRatchetDownwardOnly() public {
        PristineVault vault = makeVault(1 days, 7 days);
        address payable v = payable(address(vault));

        // Lowering every fee works.
        factory.setVaultFees(v, 25, 25, 25, 25, 500, 25);
        assertEq(vault.originationFeeBps(), 25);
        assertEq(vault.servicingFeeBps(), 25);
        assertEq(vault.repaymentFeeBps(), 25);
        assertEq(vault.enforcementFeeBps(), 25);
        assertEq(vault.stakingSpreadBps(), 500);
        assertEq(vault.transferFeeBps(), 25);

        // Raising any single fee back up reverts, one by one.
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 50, 25, 25, 25, 500, 25);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 25, 50, 25, 25, 500, 25);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 25, 25, 50, 25, 500, 25);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 25, 25, 25, 50, 500, 25);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 25, 25, 25, 25, 1000, 25);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 25, 25, 25, 25, 500, 50);

        // Even a one-bp raise reverts.
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 26, 25, 25, 25, 500, 25);

        // Re-setting the current values is allowed (a no-op, not a raise).
        factory.setVaultFees(v, 25, 25, 25, 25, 500, 25);

        // Lowering all the way to zero works — and then nothing can come back.
        factory.setVaultFees(v, 0, 0, 0, 0, 0, 0);
        assertEq(vault.originationFeeBps(), 0);
        assertEq(vault.stakingSpreadBps(), 0);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 1, 0, 0, 0, 0, 0);
        vm.expectRevert("vault: fee can only decrease");
        factory.setVaultFees(v, 0, 0, 0, 0, 0, 1);
    }

    /// @notice The whole stack, one scenario family, one address: origination,
    ///         servicing + repayment fee, enforcement fee (loan currency), and
    ///         the staking spread (ETH) all land on the single feeRecipient.
    function testAllFeesToOneRecipient() public {
        // --- Vault A: the four loan-currency fees.
        PristineVault vaultA = makeVault(1 days, 7 days);
        uint256 loanId = makeLoan(lenderA, vaultA, usdc, 100_000e6, 1000);
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // origination 0.5%
        deposit(vaultA, 100 ether);
        vm.warp(block.timestamp + 365 days); // interest 10_000e6, servicing 500e6
        usdc.mint(borrower, 50_000e6);
        vm.prank(borrower);
        usdc.approve(address(vaultA), type(uint256).max);
        vm.prank(borrower);
        vaultA.repayDirect(loanId, 10_100e6); // +500e6 servicing collected, +50.5e6 repay fee
        assertEq(usdc.balanceOf(feeRecipient), 1_050_500_000);
        // Waterfall the rest (99_900e6 due): the claim is paid IN FULL and the
        // enforcement fee ceil(99_900e6 * 50 / 10_000) = 499.5e6 is pulled
        // from the caller (the lender) on top, into the same pile.
        surrenderMaxEth(vaultA, lenderA, loanId, 0, 1_000 ether);
        assertEq(usdc.balanceOf(feeRecipient), 1_550_000_000);
        // Lender's total take: 10_100e6 direct + 99_900e6 via the waterfall,
        // minus the 499.5e6 enforcement fee it paid from its own funds.
        assertEq(usdc.balanceOf(lenderA), 109_500_500_000);
        assertEq(statusOf(vaultA, loanId), uint256(PristineVault.LoanStatus.Repaid));

        // --- Vault B (same factory, same recipient): the ETH staking spread.
        // Absolute warp targets: the stake happens at t = 1 + 365 days (after
        // vault A's warp), so its year completes at 1 + 2 * 365 days.
        PristineVault vaultB = makeVault(1 days, 7 days);
        StakingManager managerB = vaultB.stakingManager();
        deposit(vaultB, 100 ether);
        managerB.fundRewards{value: 2 ether}();
        vm.prank(borrower);
        vaultB.stake(32 ether);
        vm.warp(1 + 2 * 365 days);
        vm.prank(borrower);
        vaultB.requestStakeExit(0); // rewards finalize at 0.96 ETH
        vm.warp(1 + 2 * 365 days + 7 days);
        vm.prank(borrower);
        vaultB.completeStakeExit(0);
        assertEq(feeRecipient.balance, 0.096 ether); // 10% of 0.96 ETH, in ETH
        assertEq(usdc.balanceOf(feeRecipient), 1_550_000_000); // unchanged by vault B
    }
}
