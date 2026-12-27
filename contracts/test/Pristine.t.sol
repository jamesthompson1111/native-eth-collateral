// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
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

    function makeVault(uint256 exitDelay) internal returns (PristineVault vault) {
        address v = factory.createVault(borrower, 300, exitDelay);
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

    /// @dev Test-side bookkeeping: who will fund a given posted offer (the
    ///      offer itself no longer names a lender — funding is open).
    mapping(bytes32 => address) internal offerFunder;

    function _post(address lender, PristineVault vault, TestToken token, uint256 principal, uint256 rateBps, uint256 lockoutYears)
        internal
        returns (uint256 offerId)
    {
        // The BORROWER posts the terms (Jim's rule); the lender only funds.
        vm.prank(borrower);
        offerId = vault.proposeOffer(address(token), principal, rateBps, lockoutYears, block.timestamp + 30 days);
        offerFunder[keccak256(abi.encode(address(vault), offerId))] = lender;
    }

    function propose(address lender, PristineVault vault, TestToken token, uint256 principal, uint256 rateBps)
        internal
        returns (uint256 offerId)
    {
        offerId = _post(lender, vault, token, principal, rateBps, 0);
    }

    function proposeLocked(
        address lender,
        PristineVault vault,
        TestToken token,
        uint256 principal,
        uint256 rateBps,
        uint256 lockoutYears
    ) internal returns (uint256 offerId) {
        offerId = _post(lender, vault, token, principal, rateBps, lockoutYears);
    }

    function accept(PristineVault vault, uint256 offerId) internal returns (uint256 loanId) {
        // The borrower pays the origination fee from their own funds: fund and
        // approve exactly the fee so balance assertions stay exact.
        (address token, uint256 principal,,,,,) = vault.offers(offerId);
        uint256 fee = (principal * vault.originationFeeBps() + 9_999) / 10_000;
        if (fee > 0) {
            TestToken(token).mint(borrower, fee);
            vm.prank(borrower);
            TestToken(token).approve(address(vault), type(uint256).max);
        }
        address funder = offerFunder[keccak256(abi.encode(address(vault), offerId))];
        vm.prank(funder);
        loanId = vault.fundOffer(offerId);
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

    /// @dev Deposit and immediately cycle the auto-staked tranches back to
    ///      liquid (exit requested in the same block as the deposit, so zero
    ///      rewards accrue and no spread is taken): scenarios that are not
    ///      about staking get the full deposit as liquid collateral.
    function depositLiquid(PristineVault vault, uint256 amount) internal {
        deposit(vault, amount);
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

    function statusOf(PristineVault vault, uint256 loanId) internal view returns (uint256) {
        (,,,,,,,, PristineVault.LoanStatus st,,,) = vault.loans(loanId);
        return uint256(st);
    }

    function principalOf(PristineVault vault, uint256 loanId) internal view returns (uint256 p) {
        (,, p,,,,,,,,,) = vault.loans(loanId);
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
        factory.setVaultFees(payable(address(vault)), 50, 0, 1000, 50);
    }

    // ---------------------------------------------------------------- tests

    function testFactoryWiring() public {
        PristineVault vault = makeVault(7 days);
        assertEq(vault.admin(), address(factory));
        assertEq(vault.borrower(), borrower);
        assertEq(address(vault.stakingManager().vault()), address(vault));
        vm.prank(stranger);
        vm.expectRevert();
        factory.setVaultToken(payable(address(vault)), address(usdc), false);
    }

    function testDepositWithdrawRules() public {
        PristineVault vault = makeVault(7 days);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OnlyBorrower.selector));
        vault.deposit{value: 1 ether}();

        deposit(vault, 20 ether); // sub-tranche: stays fully liquid
        assertEq(vault.liquidEth(), 20 ether);

        uint256 loanId = makeLoan(lenderA, vault, usdc, 10_000e6, 0);
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OutstandingDebt.selector));
        vault.withdraw(1 ether);

        // Repay in full directly, then withdrawal unlocks.
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_000e6);
        assertEq(vault.debtOf(loanId), 0);
        vm.prank(borrower);
        vault.withdraw(20 ether);
        assertEq(vault.liquidEth(), 0);
    }

    function testPriorityFollowsAcceptanceNotProposal() public {
        PristineVault vault = makeVault(7 days);
        fundLender(lenderA, usdc, vault, 5_000e6);
        fundLender(lenderB, usdc, vault, 7_000e6);
        uint256 offerA = propose(lenderA, vault, usdc, 5_000e6, 0);
        uint256 offerB = propose(lenderB, vault, usdc, 7_000e6, 0);
        uint256 loanB = accept(vault, offerB); // funded first -> senior
        uint256 loanA = accept(vault, offerA);
        (uint256 seniorId, bool found) = vault.seniorLoanId();
        assertTrue(found);
        assertEq(seniorId, loanB);
        // Proceeds moved atomically at funding: the borrower receives the
        // FULL principals (12_000 USDC) and pays the 0.5% origination fees
        // (25 + 35 = 60 USDC) from their own funds in the same transactions.
        assertEq(usdc.balanceOf(borrower), 12_000e6);
        assertEq(usdc.balanceOf(feeRecipient), 60e6);
        assertEq(usdc.balanceOf(lenderA), 0);
        assertEq(usdc.balanceOf(lenderB), 0);
        // Double funding is impossible.
        vm.prank(lenderA);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OfferNotOpen.selector));
        vault.fundOffer(offerA);
        assertEq(principalOf(vault, loanA), 5_000e6);
    }

    function testOfferGuards() public {
        PristineVault vault = makeVault(7 days);
        // TERMS ARE BORROWER-SET (Jim's rule): a lender cannot post terms
        // into someone else's vault at all.
        vm.prank(lenderA);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OnlyBorrower.selector));
        vault.proposeOffer(address(usdc), 100, 0, 0, block.timestamp + 1 days);
        // Unallowlisted token cannot even be proposed (by the borrower).
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.TokenNotAllowed.selector));
        vault.proposeOffer(address(rogue), 100, 0, 0, block.timestamp + 1 days);
        // Lockout sanity ceiling: 101 years reverts; 100 is allowed.
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.LockoutTooLong.selector));
        vault.proposeOffer(address(usdc), 100, 0, 101, block.timestamp + 1 days);
        // Expired offer cannot be funded.
        fundLender(lenderA, usdc, vault, 1_000e6);
        vm.prank(borrower);
        uint256 offerId = vault.proposeOffer(address(usdc), 1_000e6, 0, 0, block.timestamp + 1 hours);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        vm.prank(lenderA);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OfferExpired.selector));
        vault.fundOffer(offerId);
        // Only the posting borrower can cancel; a cancelled offer cannot fund.
        uint256 offer2 = propose(lenderA, vault, usdc, 1_000e6, 0);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OnlyBorrower.selector));
        vault.cancelOffer(offer2);
        vm.prank(borrower);
        vault.cancelOffer(offer2);
        vm.prank(lenderA);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OfferNotOpen.selector));
        vault.fundOffer(offer2);
    }

    function testInterestAccrualExactAndRoundedUp() public {
        PristineVault vault = makeVault(7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000); // 10%
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // Claim: 100_000 principal + 10_000 interest (exact simple actual/365).
        assertEq(vault.debtOf(loanId), 110_000e6);
        // Servicing (0.1%/yr) accrues separately, in ETH on the principal's
        // ETH value at funding (100_000e6 USDC quoted at 50.15 ETH): one year
        // is exactly 0.05015 ETH — never part of the lender's claim.
        assertEq(vault.servicingOwedOf(loanId), 0.05015 ether);

        // Rounding: 3 units at 1bp for 1 day rounds UP to 1 unit of interest.
        // The ETH servicing basis of a 3-unit loan is the adapter quote
        // (1_504_500_000 wei); one day at 10bps/yr on it is 4_122 wei.
        PristineVault vault2 = makeVault(7 days);
        uint256 tiny = makeLoan(lenderB, vault2, usdc, 3, 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(vault2.debtOf(tiny), 4);
        assertEq(vault2.servicingOwedOf(tiny), 4_122);
    }

    function testDirectRepayInterestFirstServicingDrawnFromCollateral() public {
        PristineVault vault = makeVault(7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000);
        deposit(vault, 1 ether); // liquid collateral the servicing draw comes from
        vm.warp(vm.getBlockTimestamp() + 365 days); // interest = 10_000e6, servicing = 0.05015 ETH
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
        // The accrued servicing was drawn IN ETH OUT OF COLLATERAL in the
        // same transaction — the named exception to the collateral invariant.
        assertEq(vault.servicingOwedOf(loanId), 0);
        assertEq(feeRecipient.balance, 0.05015 ether);
        assertEq(vault.liquidEth(), 1 ether - 0.05015 ether);
        // Lender received the loan-token payment WHOLE — servicing is never
        // netted out of a repayment.
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, 4_000e6);
        // Fee recipient in loan currency: the 500e6 origination ONLY — no
        // servicing in tokens, and no repayment fee (clean stack).
        assertEq(usdc.balanceOf(feeRecipient), 500e6);
        // Borrower: 100_000e6 proceeds + 200_000e6 minted - 4_000e6 repayment.
        assertEq(usdc.balanceOf(borrower), 296_000e6);
    }

    function testDirectRepayJuniorMovesNoEth() public {
        PristineVault vault = makeVault(7 days);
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
        // 500_000 origination (0.5% of 1e8 at acceptance); no repayment fee.
        assertEq(wbtc.balanceOf(feeRecipient), 500_000);
    }

    function testCollateralRepayTargetsSeniorOnly() public {
        PristineVault vault = makeVault(7 days);
        depositLiquid(vault, 100 ether);
        uint256 senior = makeLoan(lenderA, vault, usdc, 50_000e6, 0);
        uint256 junior = makeLoan(lenderB, vault, wbtc, 1e8, 0);

        // Max-input guard.
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.ExceedsMaxEthInput.selector));
        vault.repayCollateral(10_000e6, 1 wei);

        // Collateral buys the claim amount ONLY — the repayment fee is paid by
        // the borrower in the loan currency, never out of collateral.
        uint256 quote = adapter.quoteEthForExactTokens(address(usdc), 10_000e6);
        vm.prank(borrower);
        vault.repayCollateral(10_000e6, quote);
        assertEq(usdc.balanceOf(lenderA), 10_000e6);
        // 250e6 origination on the senior loan; no repayment fee (clean stack).
        assertEq(usdc.balanceOf(feeRecipient), 250e6);
        assertEq(vault.debtOf(senior), 40_000e6);
        assertEq(vault.debtOf(junior), 1e8); // junior untouched
        assertEq(vault.liquidEth(), 100 ether - quote); // exact ETH accounting
    }

    function testCallBeforeLockoutReverts_EvenAfterPriceCrash() public {
        PristineVault vault = makeVault(7 days);
        deposit(vault, 30 ether);
        // The borrower posted a 1-YEAR lockout term on this offer.
        fundLender(lenderA, usdc, vault, 10_000e6);
        uint256 offerId = proposeLocked(lenderA, vault, usdc, 10_000e6, 500, 1);
        uint256 loanId = accept(vault, offerId);
        // Simulate a violent price move in the mock: collateral now buys 100x less.
        // Nothing in Pristine reads a price to enforce — the call must still revert.
        adapter.setRate(address(usdc), USDC_RATE * 100);
        // Surrender is refused before THIS LOAN's unlock time: the contract
        // will not accept the instrument, whatever the price does.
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
        assertEq(vault.liquidEth(), 30 ether);
    }

    function testWaterfallJuniorCallPaysSeniorsInFullFirst() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault); // servicing has its own tests; keep this math clean
        depositLiquid(vault, 100 ether);
        uint256 senior = makeLoan(lenderA, vault, wbtc, 1e8, 0); // priority 1
        uint256 caller = makeLoan(lenderB, vault, usdc, 30_000e6, 0); // priority 2
        uint256 below = makeLoan(lenderC, vault, wsol, 5e9, 0); // priority 3

        // No enforcement fee (clean stack): the caller needs no extra funds
        // and no approvals to surrender — it pays nothing on top.
        vm.warp(vm.getBlockTimestamp() + 2 days); // lockout over
        surrenderMaxEth(vault, lenderB, caller, 10_000e6, 100 ether);

        // Senior claim settled IN FULL — creditors are never netted.
        assertEq(wbtc.balanceOf(lenderA), 1e8);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Repaid));
        // Then only the caller's ask, also in full, with NO protocol cut:
        // the caller ends holding exactly its ask.
        assertEq(usdc.balanceOf(lenderB), 10_000e6);
        assertEq(wbtc.balanceOf(lenderB), 0);
        assertEq(principalOf(vault, caller), 20_000e6);
        assertEq(wsol.balanceOf(lenderC), 0); // junior below caller: nothing
        assertEq(vault.debtOf(below), 5e9);
        assertEq(statusOf(vault, below), uint256(PristineVault.LoanStatus.Active));
        // The only fees in this whole scenario are the origination fees:
        // WBTC 500k (senior loan), USDC 150e6 (caller loan) — nothing was
        // taken from the waterfall recoveries.
        assertEq(wbtc.balanceOf(feeRecipient), 500_000);
        assertEq(usdc.balanceOf(feeRecipient), 150e6);
    }

    function testSeniorFullCall() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        depositLiquid(vault, 100 ether);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 20_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        surrenderMaxEth(vault, lenderA, loanId, 0, 100 ether); // amount 0 = full claim
        // The surrendered instrument was extinguished with the claim.
        uint256 tid_ = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid_);
        // Claim paid IN FULL (20_000e6) with NO enforcement fee taken or
        // charged on top (clean stack): the caller funded the loan with
        // 20_000e6 and ends holding exactly 20_000e6 again.
        assertEq(usdc.balanceOf(lenderA), 20_000e6);
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        // The only fee in the scenario: 100e6 origination at acceptance.
        assertEq(usdc.balanceOf(feeRecipient), 100e6);
    }

    function testZeroLockoutLoanIsImmediatelyCallable() public {
        PristineVault vault = makeVault(7 days);
        deposit(vault, 30 ether);
        // A 0-year lockout term (the helper default): the claim is callable
        // the moment it is funded — the borrower posted that term knowingly.
        uint256 loanId = makeLoan(lenderA, vault, usdc, 5_000e6, 0);
        surrenderMaxEth(vault, lenderA, loanId, 0, 100 ether);
        assertEq(usdc.balanceOf(lenderA), 5_000e6); // claim paid in full, no enforcement fee
    }

    function testStakingLifecycleRewardsAndExitDelay() public {
        PristineVault vault = makeVault(7 days);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 100 ether); // AUTO-STAKED: 96 ETH in one position, 4 liquid
        manager.fundRewards{value: 4 ether}(); // disclosed testnet reward reserve

        assertEq(vault.liquidEth(), 4 ether);
        assertEq(manager.totalLockedPrincipal(), 96 ether);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.prank(borrower);
        vault.requestStakeExit(0);
        // 3% simple on 96 ETH for one year = 2.88 ETH, finalized at exit request.
        (, uint256 rewards,,) = manager.getPosition(0);
        assertEq(rewards, 2.88 ether);

        vm.prank(borrower);
        vm.expectRevert("staking: exit not matured");
        vault.completeStakeExit(0);

        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(borrower);
        vault.completeStakeExit(0);
        // Principal + rewards return, minus the 10% staking spread on the
        // 2.88 ETH of rewards ONLY: 0.288 ETH to the one fee recipient.
        assertEq(vault.liquidEth(), 102.592 ether);
        assertEq(feeRecipient.balance, 0.288 ether);
        assertEq(manager.totalLockedPrincipal(), 0);
    }

    function testWithdrawOnlyLiquid() public {
        PristineVault vault = makeVault(7 days);
        deposit(vault, 40 ether); // auto-staked 32; liquid: 8 ETH
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.InsufficientLiquidEth.selector));
        vault.withdraw(9 ether); // staked ETH is not liquid
        vm.prank(borrower);
        vault.withdraw(8 ether);
        assertEq(vault.liquidEth(), 0);
    }

    function testPendingCallAgainstStakedCollateral() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 40 ether); // auto-staked 32; liquid: 8 ETH
        manager.fundRewards{value: 1 ether}();
        uint256 loanId = makeLoan(lenderA, vault, usdc, 60_000e6, 0); // needs ~30.09 ETH

        vm.warp(vm.getBlockTimestamp() + 2 days); // lockout over
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        (bool active,,,,) = vault.pendingCall();
        assertTrue(active);
        // The surrendered NFT is escrowed in the vault while the call pends.
        assertEq(vault.holderOf(loanId), address(vault));
        (, , StakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(StakingManager.PositionState.Exiting));

        // New staking is blocked while the call pends; new junior lending is not.
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.PendingCallBlocksStaking.selector));
        vault.stake(32 ether);
        uint256 junior = makeLoan(lenderB, vault, usdc, 1_000e6, 0);
        assertEq(vault.debtOf(junior), 1_000e6);

        // Cannot execute before the exit matures.
        vm.expectRevert(abi.encodeWithSelector(PristineVault.ExitsStillPending.selector));
        vault.executePendingCall(1_000 ether);

        vm.warp(vm.getBlockTimestamp() + 7 days);
        vault.executePendingCall(1_000 ether);
        // Paid IN FULL with NO enforcement fee (clean stack): the caller
        // funded 60_000e6 and ends holding exactly 60_000e6 again.
        assertEq(usdc.balanceOf(lenderA), 60_000e6);
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        (bool stillActive,,,,) = vault.pendingCall();
        assertFalse(stillActive);
        // Fully paid: the escrowed instrument was burned at execution.
        uint256 tid_ = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid_);
    }

    function testPendingCallCancelDoesNotRewindExits() public {
        PristineVault vault = makeVault(7 days);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 40 ether); // auto-staked 32; liquid: 8 ETH
        uint256 loanId = makeLoan(lenderA, vault, usdc, 60_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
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
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        deposit(vault, 1 ether); // far below the ~50.15 ETH the loan would need
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 0);
        uint256 expectedTokens = adapter.quoteTokensForExactEth(address(usdc), 1 ether);

        vm.warp(vm.getBlockTimestamp() + 2 days);
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);

        // Got everything there was, IN FULL — there is NO enforcement fee
        // (clean stack): the protocol takes no cut of recoveries.
        assertEq(usdc.balanceOf(lenderA), expectedTokens);
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.ResolvedUnrecovered));
        (,,,,,,,,, uint256 shortfall,,) = vault.loans(loanId);
        assertEq(shortfall, 100_000e6 - expectedTokens); // recorded lender loss
        assertEq(vault.debtOf(loanId), 0); // borrower owes nothing further
        assertEq(vault.totalOutstandingDebt(), 0);

        // Debt-free again: fresh deposits withdraw freely.
        deposit(vault, 5 ether);
        vm.prank(borrower);
        vault.withdraw(5 ether);
        assertEq(vault.liquidEth(), 0);
    }

    function testRenewalClosesOldOffers() public {
        PristineVault vault = makeVault(7 days);
        fundLender(lenderA, usdc, vault, 1_000e6);
        uint256 offerId = propose(lenderA, vault, usdc, 1_000e6, 0);
        assertEq(vault.epoch(), 0);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(borrower);
        vault.renewProtectionPeriod();
        // Renewal advances the epoch and closes old offers — and nothing
        // else: with per-loan lockout clocks there is no vault clock to
        // restart (semantics change, Dec 26, 2026).
        assertEq(vault.epoch(), 1);
        vm.prank(lenderA);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.OfferFromClosedPeriod.selector));
        vault.fundOffer(offerId);
    }

    // ------------------------------------------------------------ fee stack

    function testOriginationFeePaidByBorrowerOnTop() public {
        PristineVault vault = makeVault(7 days);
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
        PristineVault vault = makeVault(7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000); // 10%
        deposit(vault, 1 ether); // liquid collateral for the servicing draw
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // Claim: principal + interest only. Servicing is the borrower's
        // separate ETH obligation to the fee recipient.
        assertEq(vault.debtOf(loanId), 110_000e6);
        assertEq(vault.servicingOwedOf(loanId), 0.05015 ether);

        usdc.mint(borrower, 200_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        uint256 lenderBefore = usdc.balanceOf(lenderA);
        vm.prank(borrower);
        vault.repayDirect(loanId, 10_100e6);
        // The repayment draws the FULL accrued servicing in ETH from
        // collateral automatically. No repayment fee (clean stack), and no
        // servicing is taken in loan tokens: the fee recipient's USDC does
        // not move, its ETH rises by exactly the accrued servicing.
        //
        // The claim payment itself goes to the lender untouched: 10_000e6
        // interest + 100e6 principal.
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, 10_100e6);
        assertEq(feeRecipient.balance, 0.05015 ether);
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // origination only
        assertEq(vault.debtOf(loanId), 99_900e6);
        assertEq(vault.servicingOwedOf(loanId), 0);
    }

    function testFeeParamsBoundedRatchetedAndRepointable() public {
        PristineVault vault = makeVault(7 days);
        // The clean stack: exactly FOUR fees exist — origination 0.5%,
        // servicing 0.1%/yr, staking spread 10%, transfer haircut 0.5%.
        // (There are no repaymentFeeBps / enforcementFeeBps accessors at
        // all: those fees were removed, not zeroed.) A fresh vault starts
        // exactly AT the hard maximums, which ARE the initial values. Vault
        // creation takes no fee input, so a vault can never be initialized
        // above its maximums.
        assertEq(vault.originationFeeBps(), 50);
        assertEq(vault.servicingFeeBps(), 10);
        assertEq(vault.stakingSpreadBps(), 1_000);
        assertEq(vault.transferFeeBps(), 50);
        assertEq(vault.originationFeeBps(), vault.MAX_ORIGINATION_BPS());
        assertEq(vault.servicingFeeBps(), vault.MAX_SERVICING_BPS());
        assertEq(vault.stakingSpreadBps(), vault.MAX_STAKING_SPREAD_BPS());
        assertEq(vault.transferFeeBps(), vault.MAX_TRANSFER_FEE_BPS());

        // Above a maximum reverts (on a fresh vault current == maximum, so
        // each of these is simultaneously an over-max and a raise attempt).
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 51, 10, 1000, 50);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 50, 11, 1000, 50);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 50, 10, 1001, 50);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 50, 10, 1000, 51);
        // Only the factory owner (admin path) can change them.
        vm.prank(stranger);
        vm.expectRevert();
        factory.setVaultFees(payable(address(vault)), 50, 10, 1000, 50);

        // Lower the servicing fee to 0.05%/yr and see it applied: a
        // 10_000e6 loan (ETH basis 5.015 ETH at funding) held a full year
        // accrues 5.015 ETH x 0.05% = 0.0025075 ETH of servicing, drawn from
        // collateral on repayment — and NO repayment fee is charged on top,
        // in any currency.
        factory.setVaultFees(payable(address(vault)), 50, 5, 1000, 50);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 10_000e6, 0);
        deposit(vault, 1 ether);
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        uint256 feeUsdcBefore = usdc.balanceOf(feeRecipient);
        vm.prank(borrower);
        vault.repayDirect(loanId, 1_000e6);
        assertEq(feeRecipient.balance, 0.0025075 ether); // servicing, in ETH
        assertEq(usdc.balanceOf(feeRecipient), feeUsdcBefore); // nothing in tokens

        // Repoint the single recipient: the next origination fee lands there.
        address newRecipient = address(0xBEEF);
        factory.setVaultFeeRecipient(payable(address(vault)), newRecipient);
        makeLoan(lenderB, vault, usdc, 10_000e6, 0);
        assertEq(usdc.balanceOf(newRecipient), 50e6); // 0.5% of 10_000e6
        assertEq(usdc.balanceOf(feeRecipient), feeUsdcBefore); // nothing new here
    }

    /// @notice The fee ratchet, exhaustively: every fee can be lowered
    ///         (including to zero) and no fee can ever be raised — not above
    ///         its maximum, and not back up after a lowering.
    function testFeeRatchetDownwardOnly() public {
        PristineVault vault = makeVault(7 days);
        address payable v = payable(address(vault));

        // Lowering every fee works.
        factory.setVaultFees(v, 25, 5, 500, 25);
        assertEq(vault.originationFeeBps(), 25);
        assertEq(vault.servicingFeeBps(), 5);
        assertEq(vault.stakingSpreadBps(), 500);
        assertEq(vault.transferFeeBps(), 25);

        // Raising any single fee back up reverts, one by one.
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 50, 5, 500, 25);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 25, 10, 500, 25);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 25, 5, 1000, 25);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 25, 5, 500, 50);

        // Even a one-bp raise reverts.
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 26, 5, 500, 25);

        // Re-setting the current values is allowed (a no-op, not a raise).
        factory.setVaultFees(v, 25, 5, 500, 25);

        // Lowering all the way to zero works — and then nothing can come back.
        factory.setVaultFees(v, 0, 0, 0, 0);
        assertEq(vault.originationFeeBps(), 0);
        assertEq(vault.stakingSpreadBps(), 0);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 1, 0, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 0, 0, 0, 1);
    }

    /// @notice The whole clean stack, one scenario family, one address:
    ///         origination (loan currency), servicing (ETH, out of
    ///         collateral) and the staking spread (ETH, out of yield only)
    ///         land on the single feeRecipient — and the repayment and the
    ///         waterfall add NOTHING: no repayment fee, no enforcement fee.
    function testAllFeesToOneRecipient() public {
        // --- Vault A: origination + servicing.
        PristineVault vaultA = makeVault(7 days);
        depositLiquid(vaultA, 100 ether); // fully liquid collateral pile
        uint256 loanId = makeLoan(lenderA, vaultA, usdc, 100_000e6, 1000);
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // origination 0.5%
        vm.warp(vm.getBlockTimestamp() + 365 days); // interest 10_000e6, servicing 0.05015 ETH
        usdc.mint(borrower, 50_000e6);
        vm.prank(borrower);
        usdc.approve(address(vaultA), type(uint256).max);
        vm.prank(borrower);
        vaultA.repayDirect(loanId, 10_100e6); // servicing drawn in ETH, no repay fee
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // tokens: origination only
        assertEq(feeRecipient.balance, 0.05015 ether); // servicing, in ETH
        // Waterfall the rest (99_900e6 due): the claim is paid IN FULL and
        // the protocol takes NO enforcement cut — neither pile moves.
        surrenderMaxEth(vaultA, lenderA, loanId, 0, 1_000 ether);
        assertEq(usdc.balanceOf(feeRecipient), 500e6);
        assertEq(feeRecipient.balance, 0.05015 ether);
        // Lender's total take: 10_100e6 direct + 99_900e6 via the waterfall,
        // every unit of it — nothing was charged for enforcing.
        assertEq(usdc.balanceOf(lenderA), 110_000e6);
        assertEq(statusOf(vaultA, loanId), uint256(PristineVault.LoanStatus.Repaid));

        // --- Vault B (same factory, same recipient): the ETH staking spread.
        PristineVault vaultB = makeVault(7 days);
        StakingManager managerB = vaultB.stakingManager();
        deposit(vaultB, 100 ether); // auto-staked 96 ETH
        managerB.fundRewards{value: 4 ether}();
        vm.warp(vm.getBlockTimestamp() + 365 days);
        vm.prank(borrower);
        vaultB.requestStakeExit(0); // rewards finalize at 2.88 ETH
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 ethBefore = feeRecipient.balance;
        vm.prank(borrower);
        vaultB.completeStakeExit(0);
        assertEq(feeRecipient.balance - ethBefore, 0.288 ether); // 10% of 2.88 ETH
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // unchanged by vault B
    }

    // ------------------------------------------------- auto-stake (Dec 26)

    /// @notice AUTO-STAKE: a deposit stakes every whole 32 ETH tranche the
    ///         liquid balance can form; the sub-tranche remainder stays
    ///         liquid; later deposits top the remainder up into new tranches.
    function testDepositAutoStakesTranches() public {
        PristineVault vault = makeVault(7 days);
        StakingManager manager = vault.stakingManager();

        deposit(vault, 100 ether);
        assertEq(vault.liquidEth(), 4 ether); // remainder only
        assertEq(manager.totalLockedPrincipal(), 96 ether);
        assertEq(manager.positionCount(), 1);
        (uint256 principal,,,) = manager.getPosition(0);
        assertEq(principal, 96 ether);

        deposit(vault, 20 ether); // 4 + 20 = 24 liquid: no full tranche yet
        assertEq(vault.liquidEth(), 24 ether);
        assertEq(manager.positionCount(), 1);

        deposit(vault, 8 ether); // 24 + 8 = 32: one more tranche auto-stakes
        assertEq(vault.liquidEth(), 0);
        assertEq(manager.totalLockedPrincipal(), 128 ether);
        assertEq(manager.positionCount(), 2);
    }

    /// @notice AUTO-STAKE + YIELD: yield accrues on the auto-staked position
    ///         and the 10% spread is taken from the YIELD ONLY — principal
    ///         returns whole.
    function testAutoStakedYieldSpreadFromYieldOnly() public {
        PristineVault vault = makeVault(7 days);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 32 ether); // exactly one tranche, fully staked
        assertEq(vault.liquidEth(), 0);
        manager.fundRewards{value: 2 ether}();

        vm.warp(vm.getBlockTimestamp() + 365 days); // 3% on 32 ETH = 0.96 ETH yield
        vm.prank(borrower);
        vault.requestStakeExit(0);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(borrower);
        vault.completeStakeExit(0);
        assertEq(feeRecipient.balance, 0.096 ether); // 10% of the yield
        assertEq(vault.liquidEth(), 32.864 ether); // 32 principal + 0.864 net yield
    }

    /// @notice ENFORCEMENT AGAINST STAKED COLLATERAL: a surrender against a
    ///         fully-staked position pends, exits are requested, and the
    ///         waterfall pays out in full once the exits land.
    function testSurrenderAgainstFullyStakedCollateralPendsAndCompletes() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 100 ether); // 96 staked, 4 liquid
        manager.fundRewards{value: 1 ether}();
        uint256 loanId = makeLoan(lenderA, vault, usdc, 50_000e6, 0); // needs ~25.075 ETH

        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        (bool active,,,,) = vault.pendingCall();
        assertTrue(active); // pended: liquid 4 ETH cannot cover the claim

        vm.warp(vm.getBlockTimestamp() + 7 days); // exit delay
        vault.executePendingCall(1_000 ether);
        assertEq(usdc.balanceOf(lenderA), 50_000e6); // paid IN FULL
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        (bool stillActive,,,,) = vault.pendingCall();
        assertFalse(stillActive);
    }

    /// @notice SERVICING AGAINST A STAKED POSITION: the draw cannot exceed
    ///         the accrued ledger; with everything staked it first requests
    ///         exits, and once the exit lands the next settlement touch
    ///         draws the full ledger out of the collateral.
    function testServicingDrawAgainstStakedPosition() public {
        PristineVault vault = makeVault(7 days);
        StakingManager manager = vault.stakingManager();
        deposit(vault, 32 ether); // fully staked; liquid 0
        manager.fundRewards{value: 2 ether}();
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 0);
        usdc.mint(borrower, 200_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.servicingOwedOf(loanId), 0.05015 ether);

        // First touch: nothing liquid to draw — the loan-token payment still
        // arrives WHOLE, the ledger stays fully owed, and an exit is
        // requested so the draw can complete later.
        vm.prank(borrower);
        vault.repayDirect(loanId, 1_000e6);
        assertEq(usdc.balanceOf(lenderA), 1_000e6);
        assertEq(vault.servicingOwedOf(loanId), 0.05015 ether); // nothing drawn yet
        (, , StakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(StakingManager.PositionState.Exiting));

        // Exit lands: principal + yield return (spread taken from yield).
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(borrower);
        vault.completeStakeExit(0);
        assertEq(feeRecipient.balance, 0.096 ether); // spread only, so far

        // Second touch draws the whole ledger — never more than accrued.
        uint256 owed = vault.servicingOwedOf(loanId);
        uint256 ethBefore = feeRecipient.balance;
        vm.prank(borrower);
        vault.repayDirect(loanId, 1_000e6);
        assertEq(feeRecipient.balance - ethBefore, owed);
        assertEq(vault.servicingOwedOf(loanId), 0);
    }

    // -------------------------------------------- per-loan lockout (Dec 26)

    /// @notice PER-LOAN LOCKOUT: two offers at different rates AND different
    ///         lockouts on one vault. The short-lockout claim is callable
    ///         after its own unlock; the long-lockout claim still refuses —
    ///         and surrenders once ITS clock runs out.
    function testPerLoanLockoutClocks() public {
        PristineVault vault = makeVault(7 days);
        depositLiquid(vault, 100 ether);
        fundLender(lenderA, usdc, vault, 10_000e6);
        fundLender(lenderB, usdc, vault, 10_000e6);
        uint256 shortOffer = proposeLocked(lenderA, vault, usdc, 10_000e6, 500, 1);
        uint256 longOffer = proposeLocked(lenderB, vault, usdc, 10_000e6, 100, 5);
        uint256 shortLoan = accept(vault, shortOffer);
        uint256 longLoan = accept(vault, longOffer);

        // The funded claims carry the posted terms exactly: rate and unlock.
        (,, uint256 p0,,,, uint256 r0,,,,, uint256 u0) = vault.loans(shortLoan);
        (,, uint256 p1,,,, uint256 r1,,,,, uint256 u1) = vault.loans(longLoan);
        assertEq(p0, 10_000e6);
        assertEq(r0, 500);
        assertEq(r1, 100);
        assertEq(u0, vm.getBlockTimestamp() + 365 days);
        assertEq(u1, vm.getBlockTimestamp() + 5 * 365 days);
        assertEq(p1, 10_000e6);

        // Neither is callable yet.
        uint256 tidLong = vault.claimTokenId(longLoan);
        vm.prank(lenderB);
        vm.expectRevert();
        vault.safeTransferFrom(lenderB, address(vault), tidLong, abi.encode(uint256(0)));

        // After the short clock (1y): the short claim surrenders fine...
        vm.warp(vm.getBlockTimestamp() + 365 days);
        surrenderMaxEth(vault, lenderA, shortLoan, 0, 100 ether);
        assertEq(statusOf(vault, shortLoan), uint256(PristineVault.LoanStatus.Repaid));
        // ...while the long claim (5y) STILL refuses.
        vm.prank(lenderB);
        vm.expectRevert();
        vault.safeTransferFrom(lenderB, address(vault), tidLong, abi.encode(uint256(0)));

        // After its own clock runs out, it surrenders too.
        vm.warp(vm.getBlockTimestamp() + 4 * 365 days);
        surrenderMaxEth(vault, lenderB, longLoan, 0, 100 ether);
        assertEq(statusOf(vault, longLoan), uint256(PristineVault.LoanStatus.Repaid));
    }

    /// @notice A surrender pays SENIORS in full regardless of the seniors'
    ///         own unlock times — being paid by someone else's call was
    ///         never gated by the paid claim's clock.
    function testWaterfallPaysStillLockedSenior() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        depositLiquid(vault, 100 ether);
        fundLender(lenderA, usdc, vault, 20_000e6);
        fundLender(lenderB, usdc, vault, 10_000e6);
        uint256 seniorOffer = proposeLocked(lenderA, vault, usdc, 20_000e6, 0, 5); // locked 5y
        uint256 senior = accept(vault, seniorOffer);
        uint256 juniorOffer = proposeLocked(lenderB, vault, usdc, 10_000e6, 0, 0); // callable now
        uint256 junior = accept(vault, juniorOffer);

        // The junior calls immediately; the still-locked senior is paid IN
        // FULL by the junior's waterfall, and the junior's ask is paid too.
        surrenderMaxEth(vault, lenderB, junior, 5_000e6, 100 ether);
        assertEq(usdc.balanceOf(lenderA), 20_000e6);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Repaid));
        assertEq(usdc.balanceOf(lenderB), 5_000e6);
        assertEq(principalOf(vault, junior), 5_000e6);
    }

    // ------------------------------------------------ reputation (Dec 26)

    event DirectRepayment(uint256 indexed loanId, address indexed borrower, uint256 debtPaid, uint256 servicingEth, bool fullyRepaid);

    /// @notice REPUTATION: a borrower's two-loan history — one repaid in
    ///         full, one shortfall — is fully reconstructible from the
    ///         emitted events alone (borrower, loanId, amounts, outcome on
    ///         every repayment path), and the on-chain counters agree.
    function testReputationHistoryFromEvents() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        deposit(vault, 1 ether); // covers the shortfall loan's partial recovery only

        // Loan 1: repaid in full, directly. The closing payment's event
        // carries borrower, amount and the fullyRepaid outcome flag.
        uint256 loan1 = makeLoan(lenderA, vault, usdc, 10_000e6, 0);
        usdc.mint(borrower, 10_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.expectEmit(true, true, false, true, address(vault));
        emit DirectRepayment(loan1, borrower, 10_000e6, 0, true);
        vm.prank(borrower);
        vault.repayDirect(loan1, 10_000e6);

        // Loan 2: surrendered against 1 ETH of collateral — partial recovery
        // via ClaimPaid, remainder written off via ShortfallRecorded, both
        // carrying the borrower. Scan the raw logs: the pair of events is
        // the complete public record of the outcome.
        uint256 loan2 = makeLoan(lenderB, vault, usdc, 100_000e6, 0);
        uint256 expectedTokens = adapter.quoteTokensForExactEth(address(usdc), 1 ether);
        vm.recordLogs();
        surrenderMaxEth(vault, lenderB, loan2, 0, 1_000 ether);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawPaid;
        bool sawShortfall;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(vault)) continue;
            if (logs[i].topics[0] == keccak256("ClaimPaid(uint256,address,address,uint256,uint256,bool)")) {
                assertEq(uint256(logs[i].topics[1]), loan2);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), borrower);
                (address payee, uint256 amount,, bool fully) = abi.decode(logs[i].data, (address, uint256, uint256, bool));
                assertEq(payee, lenderB);
                assertEq(amount, expectedTokens);
                assertFalse(fully);
                sawPaid = true;
            }
            if (logs[i].topics[0] == keccak256("ShortfallRecorded(uint256,address,uint256)")) {
                assertEq(uint256(logs[i].topics[1]), loan2);
                assertEq(address(uint160(uint256(logs[i].topics[2]))), borrower);
                assertEq(abi.decode(logs[i].data, (uint256)), 100_000e6 - expectedTokens);
                sawShortfall = true;
            }
        }
        assertTrue(sawPaid && sawShortfall);
        assertEq(usdc.balanceOf(lenderB), expectedTokens); // the ClaimPaid leg

        // The on-chain reputation counters tell the same story.
        assertEq(vault.loansTaken(), 2);
        assertEq(vault.loansFullyRepaid(), 1);
        assertEq(vault.loansShorted(), 1);
        assertEq(vault.totalRepaid(), 10_000e6 + expectedTokens);
        assertEq(vault.totalShortfall(), 100_000e6 - expectedTokens);
    }
}
