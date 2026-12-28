// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {PristineVault} from "../src/PristineVault.sol";
import {PristineFactory} from "../src/PristineFactory.sol";
import {StakingManager} from "../src/StakingManager.sol";
import {SsvStakingManager} from "../src/SsvStakingManager.sol";
import {IStakingManager} from "../src/interfaces/IStakingManager.sol";
import {MockSwapAdapter} from "../src/adapters/MockSwapAdapter.sol";
import {ISwapAdapter} from "../src/interfaces/ISwapAdapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {TestToken} from "../src/tokens/TestToken.sol";
import {SsvFactoryFixture} from "./SsvFactoryFixture.sol";

/// @notice End-to-end acceptance tests for Pristine v1, mapped to the gates in
///         PROTOCOL.md ("Required testnet acceptance gates"). Factory-made
///         vaults carry SSV staking managers (the production wiring);
///         the two scenarios whose subject is the escrow model's own
///         simulation mechanics (accrual / exit delay / reward reserve)
///         build their vault directly with an escrow manager instead —
///         see makeEscrowVault.
contract PristineTest is Test, SsvFactoryFixture {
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

        factory = makeSsvFactory(feeRecipient, adapter);
        vm.deal(borrower, 100_000 ether);
        vm.deal(stranger, 100 ether);
        vm.deal(address(this), 100_000 ether);
    }

    // -------------------------------------------------------------- helpers

    function makeVault(uint256 exitDelay) internal returns (PristineVault vault) {
        // The factory argument is now the SSV manager's expected-exit
        // estimate (arrival-based readiness; the value gates nothing).
        address v = factory.createVault(borrower, exitDelay);
        vault = PristineVault(payable(v));
        factory.setVaultToken(payable(v), address(usdc), true);
        factory.setVaultToken(payable(v), address(wbtc), true);
        factory.setVaultToken(payable(v), address(wsol), true);
    }

    /// @dev Direct-construction fixture for the escrow-model scenarios:
    ///      a vault bound to a fresh escrow StakingManager (3% / given
    ///      exit delay), admin = this contract. Used ONLY by the tests
    ///      whose subject is the escrow model's simulation mechanics;
    ///      everything else runs on factory-made SSV vaults.
    function makeEscrowVault(uint256 exitDelay) internal returns (PristineVault vault) {
        StakingManager mgr = new StakingManager(300, exitDelay);
        vault = new PristineVault(borrower, feeRecipient, address(this), adapter, IStakingManager(address(mgr)));
        mgr.setVault(address(vault));
        vault.setAllowedToken(address(usdc), true);
        vault.setAllowedToken(address(wbtc), true);
        vault.setAllowedToken(address(wsol), true);
    }

    /// @dev Direct-construction vault bound to a DriftingAdapter (the
    ///      price worsens 3x after every exact-output swap), for the
    ///      burn-on-settlement scenario; escrow staking manager, admin =
    ///      this contract, servicing zeroed for exact waterfall math.
    function makeDriftVault() internal returns (PristineVault vault) {
        DriftingAdapter drift = new DriftingAdapter(3);
        drift.setRate(address(usdc), USDC_RATE);
        usdc.mint(address(drift), 100_000_000e6);
        StakingManager mgr = new StakingManager(300, 7 days);
        vault = new PristineVault(borrower, feeRecipient, address(this), drift, IStakingManager(address(mgr)));
        mgr.setVault(address(vault));
        vault.setAllowedToken(address(usdc), true);
        vault.setFeeParams(50, 0, 1000);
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
        // Funding needs nothing from the borrower: the origination fee is
        // netted out of the funding itself (owner ruling, Dec 27, 2026).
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
        // On a factory-made SSV vault with no DKG slot provisioned the
        // auto-stake leaves every tranche liquid (stake-on-availability),
        // so there is nothing to cycle; on an escrow vault the cycle
        // below runs as before. The time-based completion only applies
        // to managers whose exits mature with time — an SSV exit
        // completes on arrival, never on a warp, so an SSV position in
        // Exiting state is left for the scenario itself to land.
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
        factory.setVaultFees(payable(address(vault)), 50, 0, 1000);
    }

    // ---------------------------------------------------------------- tests

    function testFactoryWiring() public {
        PristineVault vault = makeVault(7 days);
        assertEq(vault.admin(), address(factory));
        assertEq(vault.borrower(), borrower);
        assertEq(address(ssvManagerOf(vault).vault()), address(vault));
        assertEq(address(ssvManagerOf(vault).ssvNetwork()), address(fixtureSsv));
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
        // Proceeds moved atomically at funding: the lenders disbursed the
        // FULL principals (12_000 USDC); the 0.5% origination fees
        // (25 + 35 = 60 USDC) were netted out of the fundings as they
        // passed through, so the borrower received 12_000 − 60 = 11_940.
        assertEq(usdc.balanceOf(borrower), 11_940e6);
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
        deposit(vault, 50.15 ether); // collateral in place BEFORE funding
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000); // 10%
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // Claim: 100_000 principal + 10_000 interest (exact simple actual/365).
        assertEq(vault.debtOf(loanId), 110_000e6);
        // Servicing (0.1%/yr) accrues separately, in ETH on the vault's
        // TOTAL COLLATERAL (owner correction, Dec 27, 2026): one year on
        // 50.15 ETH of collateral is exactly 0.05015 ETH — never part of
        // the lender's claim.
        assertEq(vault.servicingOwedOf(loanId), 0.05015 ether);

        // Rounding: 3 units at 1bp for 1 day rounds UP to 1 unit of interest.
        // Servicing on vault2's 1 ETH of collateral for one day at
        // 10bps/yr is 2_739_726_027_398 wei (rounded up).
        PristineVault vault2 = makeVault(7 days);
        deposit(vault2, 1 ether);
        uint256 tiny = makeLoan(lenderB, vault2, usdc, 3, 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(vault2.debtOf(tiny), 4);
        assertEq(vault2.servicingOwedOf(tiny), 2_739_726_027_398);
    }

    function testDirectRepayInterestFirstServicingDrawnFromCollateral() public {
        PristineVault vault = makeVault(7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000);
        deposit(vault, 1 ether); // liquid collateral the servicing draw comes from
        vm.warp(vm.getBlockTimestamp() + 365 days); // interest = 10_000e6, servicing = 0.1%/yr on 1 ETH collateral = 0.001 ETH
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
        assertEq(feeRecipient.balance, 0.001 ether);
        assertEq(vault.liquidEth(), 1 ether - 0.001 ether);
        // Lender received the loan-token payment WHOLE — servicing is never
        // netted out of a repayment.
        assertEq(usdc.balanceOf(lenderA) - lenderBefore, 4_000e6);
        // Fee recipient in loan currency: the 500e6 origination ONLY — no
        // servicing in tokens, and no repayment fee (clean stack).
        assertEq(usdc.balanceOf(feeRecipient), 500e6);
        // Borrower: 99_500e6 proceeds (100_000e6 principal net of the
        // 500e6 origination fee taken out of the funding) + 200_000e6
        // minted - 4_000e6 repayment.
        assertEq(usdc.balanceOf(borrower), 295_500e6);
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
        // Escrow-model lifecycle (accrual, exit delay, reward reserve):
        // the escrow fixture is this scenario's subject.
        PristineVault vault = makeEscrowVault(7 days);
        StakingManager manager = StakingManager(payable(address(vault.stakingManager())));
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
        provisionSlot(factory, vault, 0x41, 32 ether);
        seedManager(factory, vault, FIXTURE_SEED);
        deposit(vault, 40 ether); // SSV-staked 32; liquid: 8 ETH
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
        IStakingManager manager = vault.stakingManager();
        provisionSlot(factory, vault, 0x42, 32 ether);
        seedManager(factory, vault, FIXTURE_SEED);
        deposit(vault, 40 ether); // SSV-staked 32; liquid: 8 ETH
        uint256 loanId = makeLoan(lenderA, vault, usdc, 60_000e6, 0); // needs ~30.09 ETH

        vm.warp(vm.getBlockTimestamp() + 2 days); // lockout over
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        (bool active,,,,,) = vault.pendingCall();
        assertTrue(active);
        // The surrendered NFT is escrowed in the vault while the call pends.
        assertEq(vault.holderOf(loanId), address(vault));
        (, , IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Exiting));

        // New staking is blocked while the call pends; new junior lending is not.
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.PendingCallBlocksStaking.selector));
        vault.stake(32 ether);
        uint256 junior = makeLoan(lenderB, vault, usdc, 1_000e6, 0);
        assertEq(vault.debtOf(junior), 1_000e6);

        // Cannot execute before the exit ARRIVES (readiness is
        // arrival-based with the SSV manager; no warp can mature it).
        vm.expectRevert(abi.encodeWithSelector(PristineVault.ExitsStillPending.selector));
        vault.executePendingCall(1_000 ether);

        // The exit sweep lands (principal only) and is reconciled.
        deliverArrival(vault, 0, 32 ether);
        vault.executePendingCall(1_000 ether);
        // Paid IN FULL with NO enforcement fee (clean stack): the caller
        // funded 60_000e6 and ends holding exactly 60_000e6 again.
        assertEq(usdc.balanceOf(lenderA), 60_000e6);
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        (bool stillActive,,,,,) = vault.pendingCall();
        assertFalse(stillActive);
        // Fully paid: the escrowed instrument was burned at execution.
        uint256 tid_ = vault.claimTokenId(loanId);
        vm.expectRevert();
        vault.ownerOf(tid_);
    }

    function testPendingCallCancelDoesNotRewindExits() public {
        PristineVault vault = makeVault(7 days);
        IStakingManager manager = vault.stakingManager();
        provisionSlot(factory, vault, 0x43, 32 ether);
        seedManager(factory, vault, FIXTURE_SEED);
        deposit(vault, 40 ether); // SSV-staked 32; liquid: 8 ETH
        uint256 loanId = makeLoan(lenderA, vault, usdc, 60_000e6, 0);
        vm.warp(vm.getBlockTimestamp() + 2 days);
        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        vm.prank(lenderA);
        vault.cancelPendingCall();
        (bool active,,,,,) = vault.pendingCall();
        assertFalse(active);
        // Cancelling returns the escrowed claim NFT to the surrendering holder.
        assertEq(vault.holderOf(loanId), lenderA);
        (, , IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Exiting)); // not rewound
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

    // ------------------------------------------------- zero-recovery gate

    /// @notice ZERO-RECOVERY GATE (owner-directed, Dec 27, 2026): collateral
    ///         covers the senior claim exactly and nothing more, so a junior
    ///         surrender would pay the junior ZERO. It is REFUSED — the
    ///         junior keeps the instrument, the senior is NOT force-paid,
    ///         no collateral is sold and no shortfall is recorded.
    function testZeroRecoveryFullSurrenderRefused() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        uint256 senior = makeLoan(lenderA, vault, usdc, 40_000e6, 0);
        uint256 junior = makeLoan(lenderB, vault, usdc, 20_000e6, 0);
        uint256 seniorQuote = adapter.quoteEthForExactTokens(address(usdc), 40_000e6);
        deposit(vault, seniorQuote); // exactly the senior's cost, nothing beyond

        uint256 tid = vault.claimTokenId(junior);
        vm.prank(lenderB);
        vm.expectRevert(PristineVault.SurrenderRecoversNothing.selector);
        vault.safeTransferFrom(lenderB, address(vault), tid, abi.encode(uint256(0), uint256(1_000 ether)));

        // Nothing moved: both claims stand in full, the junior still holds
        // the instrument, the collateral is untouched, no shortfall exists.
        assertEq(vault.holderOf(junior), lenderB);
        assertEq(vault.ownerOf(tid), lenderB);
        assertEq(address(vault).balance, seniorQuote);
        assertEq(vault.debtOf(senior), 40_000e6);
        assertEq(vault.debtOf(junior), 20_000e6);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Active));
        assertEq(statusOf(vault, junior), uint256(PristineVault.LoanStatus.Active));
        assertEq(vault.totalShortfall(), 0);
        assertEq(vault.loansShorted(), 0);
        assertEq(usdc.balanceOf(lenderA), 0); // senior not force-paid
        assertEq(usdc.balanceOf(lenderB), 0);
    }

    /// @notice ZERO-RECOVERY GATE, partial surrender: the same refusal
    ///         applies to the payout attributable to the partial amount —
    ///         a partial surrender that would recover zero is refused too.
    function testZeroRecoveryPartialSurrenderRefused() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        uint256 senior = makeLoan(lenderA, vault, usdc, 40_000e6, 0);
        uint256 junior = makeLoan(lenderB, vault, usdc, 20_000e6, 0);
        uint256 seniorQuote = adapter.quoteEthForExactTokens(address(usdc), 40_000e6);
        deposit(vault, seniorQuote); // seniors consume everything

        uint256 tid = vault.claimTokenId(junior);
        vm.prank(lenderB);
        vm.expectRevert(PristineVault.SurrenderRecoversNothing.selector);
        vault.safeTransferFrom(lenderB, address(vault), tid, abi.encode(uint256(10_000e6), uint256(1_000 ether)));

        assertEq(vault.holderOf(junior), lenderB);
        assertEq(vault.debtOf(senior), 40_000e6);
        assertEq(vault.debtOf(junior), 20_000e6);
        assertEq(address(vault).balance, seniorQuote);
        assertEq(vault.totalShortfall(), 0);
        assertEq(vault.loansShorted(), 0);
    }

    /// @notice ZERO-RECOVERY GATE, boundary: ONE ether beyond the senior's
    ///         cost is enough — the junior's surrender executes, recovers
    ///         that ether's worth of tokens, and the unpaid remainder is
    ///         recorded as a shortfall exactly as before the gate existed.
    ///         Partial recovery stays callable; only ZERO is refused.
    function testSmallPartialRecoveryStillExecutes() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        uint256 senior = makeLoan(lenderA, vault, usdc, 40_000e6, 0);
        uint256 junior = makeLoan(lenderB, vault, usdc, 20_000e6, 0);
        uint256 seniorQuote = adapter.quoteEthForExactTokens(address(usdc), 40_000e6);
        deposit(vault, seniorQuote + 1 ether);

        surrenderMaxEth(vault, lenderB, junior, 0, 1_000 ether);

        // Senior paid in full, first.
        assertEq(usdc.balanceOf(lenderA), 40_000e6);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Repaid));
        // Junior recovered the leftover ether's worth — small but > 0 —
        // and the rest is a recorded, non-recourse shortfall.
        uint256 expectedTokens = adapter.quoteTokensForExactEth(address(usdc), 1 ether);
        assertGt(expectedTokens, 0);
        assertEq(usdc.balanceOf(lenderB), expectedTokens);
        assertEq(statusOf(vault, junior), uint256(PristineVault.LoanStatus.ResolvedUnrecovered));
        (,,,,,,,,, uint256 shortfall,,) = vault.loans(junior);
        assertEq(shortfall, 20_000e6 - expectedTokens);
        assertEq(vault.totalShortfall(), 20_000e6 - expectedTokens);
        assertEq(vault.debtOf(junior), 0);
    }

    /// @notice SUPERSEDED by the Wonder Full H-3 fix (Dec 28, 2026).
    ///         This scenario was built for burn-on-settlement: a
    ///         NON-caller claim (the middle) written off by the
    ///         full-shortfall step, its NFT burned unsurrendered. Its
    ///         settlement depended on the zero-recovery gate measuring
    ///         the holder's WALLET delta: lenderB holds both the middle
    ///         claim and the surrendered junior, so the middle leg's
    ///         partial payment passed the postcondition while the
    ///         caller's own (junior) leg recovered exactly zero. The
    ///         Wonder Full review confirmed that masking as the H-3
    ///         flaw, and the gate now measures the caller LEG's own
    ///         settled amount — so this surrender is REFUSED outright
    ///         and nothing settles. (Consequence, recorded in
    ///         REALITY.md: in a single-pass waterfall a non-caller
    ///         senior can only be written off short in a settlement
    ///         whose caller recovers zero, so the corrected gate
    ///         forecloses that shape entirely; the non-caller burn
    ///         machinery remains for settlements that do satisfy the
    ///         gate, and full settlements still burn as before.)
    function testWriteOffBurnsNonCallerClaim() public {
        PristineVault vault = makeDriftVault();
        uint256 senior = makeLoan(lenderA, vault, usdc, 40_000e6, 0);
        uint256 middle = makeLoan(lenderB, vault, usdc, 20_000e6, 0);
        uint256 junior = makeLoan(lenderB, vault, usdc, 20_000e6, 0);
        deposit(vault, 31 ether); // plan quotes at the pre-drift rate: 20 + 10 + 10 = 40 ETH

        uint256 middleTid = vault.claimTokenId(middle);
        assertEq(vault.ownerOf(middleTid), lenderB);
        uint256 juniorTid = vault.claimTokenId(junior);

        // The surrender is refused: the caller's own leg recovers zero
        // once the senior's buy triples the price (the middle step eats
        // the remaining budget and the junior leg buys nothing).
        vm.prank(lenderB);
        vm.expectRevert(PristineVault.SurrenderRecoversNothing.selector);
        vault.safeTransferFrom(lenderB, address(vault), juniorTid, abi.encode(uint256(0), uint256(1_000 ether)));

        // NOTHING settled: no payment, no write-off, no burn — every
        // claim is still Active, every NFT still with its holder, and
        // the collateral is untouched.
        assertEq(usdc.balanceOf(lenderA), 0);
        assertEq(usdc.balanceOf(lenderB), 0);
        assertEq(statusOf(vault, senior), uint256(PristineVault.LoanStatus.Active));
        assertEq(statusOf(vault, middle), uint256(PristineVault.LoanStatus.Active));
        assertEq(statusOf(vault, junior), uint256(PristineVault.LoanStatus.Active));
        assertEq(vault.ownerOf(middleTid), lenderB);
        assertEq(vault.ownerOf(juniorTid), lenderB);
        assertEq(vault.totalShortfall(), 0);
        assertEq(vault.liquidEth(), 31 ether);
    }

    /// @notice ZERO-RECOVERY GATE, pending path: collateral is mostly
    ///         staked, and even liquid + ALL staked principal cannot get
    ///         past the senior claim — the junior's surrender is refused
    ///         BEFORE escrow: no pending call is created and the junior
    ///         keeps the instrument (never escrowed-and-burned).
    function testZeroRecoveryRefusedBeforePendingEscrow() public {
        PristineVault vault = makeVault(7 days);
        zeroServicing(vault);
        deposit(vault, 40 ether); // auto-staked 32; liquid: 8 ETH
        uint256 senior = makeLoan(lenderA, vault, usdc, 100_000e6, 0); // ~50.15 ETH of claim
        uint256 junior = makeLoan(lenderB, vault, usdc, 50_000e6, 0);
        // Senior quote exceeds liquid (8) + locked principal (32) = 40 ETH:
        // even after every exit lands, the junior would recover nothing.
        assertGt(adapter.quoteEthForExactTokens(address(usdc), 100_000e6), 40 ether);

        uint256 tid = vault.claimTokenId(junior);
        vm.prank(lenderB);
        vm.expectRevert(PristineVault.SurrenderRecoversNothing.selector);
        vault.safeTransferFrom(lenderB, address(vault), tid, abi.encode(uint256(0), uint256(1_000 ether)));

        (bool active,,,,,) = vault.pendingCall();
        assertFalse(active); // never pended, never escrowed
        assertEq(vault.holderOf(junior), lenderB);
        assertEq(vault.debtOf(senior), 100_000e6);
        assertEq(vault.debtOf(junior), 50_000e6);
        assertEq(vault.totalShortfall(), 0);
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

    function testOriginationFeeNettedFromFunding() public {
        PristineVault vault = makeVault(7 days);
        // The borrower starts with NO loan tokens and grants the vault NO
        // allowance: funding must require nothing from them (owner ruling,
        // Dec 27, 2026 — the old separate borrower fee pull is gone).
        assertEq(usdc.balanceOf(borrower), 0);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 200_000e6, 0);
        // The lender disbursed exactly the posted principal (200_000e6);
        // the 0.5% origination fee (1_000e6) was netted out of the funding
        // as it passed through the vault, so the borrower received
        // 199_000e6 — while the DEBT stays the full posted principal.
        assertEq(vault.debtOf(loanId), 200_000e6);
        assertEq(usdc.balanceOf(borrower), 199_000e6);
        assertEq(usdc.balanceOf(feeRecipient), 1_000e6);
        assertEq(usdc.balanceOf(lenderA), 0); // funded exactly the full 200_000e6, no more
        // The borrower's token balance and allowance were never touched by
        // the funding: no approval was ever granted or consumed.
        assertEq(usdc.allowance(borrower, address(vault)), 0);
        assertEq(usdc.balanceOf(address(vault)), 0); // nothing pools in the vault
    }

    function testServicingFeeAccruesAndRoutesToRecipient() public {
        PristineVault vault = makeVault(7 days);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 1000); // 10%
        deposit(vault, 1 ether); // liquid collateral for the servicing draw
        vm.warp(vm.getBlockTimestamp() + 365 days);
        // Claim: principal + interest only. Servicing is the borrower's
        // separate ETH obligation to the fee recipient.
        assertEq(vault.debtOf(loanId), 110_000e6);
        assertEq(vault.servicingOwedOf(loanId), 0.001 ether); // 0.1%/yr on the 1 ETH of collateral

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
        assertEq(feeRecipient.balance, 0.001 ether);
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // origination only
        assertEq(vault.debtOf(loanId), 99_900e6);
        assertEq(vault.servicingOwedOf(loanId), 0);
    }

    function testFeeParamsBoundedRatchetedAndRepointable() public {
        PristineVault vault = makeVault(7 days);
        // The clean stack: exactly THREE fees exist — origination 0.5%,
        // servicing 0.1%/yr, staking spread 10%. (There are no
        // repaymentFeeBps / enforcementFeeBps / transferFeeBps accessors at
        // all: those fees were removed, not zeroed.) A fresh vault starts
        // exactly AT the hard maximums, which ARE the initial values. Vault
        // creation takes no fee input, so a vault can never be initialized
        // above its maximums.
        assertEq(vault.originationFeeBps(), 50);
        assertEq(vault.servicingFeeBps(), 10);
        assertEq(vault.stakingSpreadBps(), 1_000);
        assertEq(vault.originationFeeBps(), vault.MAX_ORIGINATION_BPS());
        assertEq(vault.servicingFeeBps(), vault.MAX_SERVICING_BPS());
        assertEq(vault.stakingSpreadBps(), vault.MAX_STAKING_SPREAD_BPS());

        // Above a maximum reverts (on a fresh vault current == maximum, so
        // each of these is simultaneously an over-max and a raise attempt).
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 51, 10, 1000);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 50, 11, 1000);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeAboveMaximum.selector));
        factory.setVaultFees(payable(address(vault)), 50, 10, 1001);
        // Only the factory owner (admin path) can change them.
        vm.prank(stranger);
        vm.expectRevert();
        factory.setVaultFees(payable(address(vault)), 50, 10, 1000);

        // Lower the servicing fee to 0.05%/yr and see it applied: a
        // 10_000e6 loan held a full year with 1 ETH of total collateral
        // (the servicing basis — owner correction, Dec 27, 2026) accrues
        // 1 ETH x 0.05% = 0.0005 ETH of servicing, drawn from collateral
        // on repayment — and NO repayment fee is charged on top, in any
        // currency.
        factory.setVaultFees(payable(address(vault)), 50, 5, 1000);
        uint256 loanId = makeLoan(lenderA, vault, usdc, 10_000e6, 0);
        deposit(vault, 1 ether);
        usdc.mint(borrower, 20_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        uint256 feeUsdcBefore = usdc.balanceOf(feeRecipient);
        vm.prank(borrower);
        vault.repayDirect(loanId, 1_000e6);
        assertEq(feeRecipient.balance, 0.0005 ether); // servicing, in ETH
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
        factory.setVaultFees(v, 25, 5, 500);
        assertEq(vault.originationFeeBps(), 25);
        assertEq(vault.servicingFeeBps(), 5);
        assertEq(vault.stakingSpreadBps(), 500);

        // Raising any single fee back up reverts, one by one.
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 50, 5, 500);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 25, 10, 500);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 25, 5, 1000);

        // Even a one-bp raise reverts.
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 26, 5, 500);

        // Re-setting the current values is allowed (a no-op, not a raise).
        factory.setVaultFees(v, 25, 5, 500);

        // Lowering all the way to zero works — and then nothing can come back.
        factory.setVaultFees(v, 0, 0, 0);
        assertEq(vault.originationFeeBps(), 0);
        assertEq(vault.stakingSpreadBps(), 0);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 1, 0, 0);
        vm.expectRevert(abi.encodeWithSelector(PristineVault.FeeCanOnlyDecrease.selector));
        factory.setVaultFees(v, 0, 0, 1);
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
        vm.warp(vm.getBlockTimestamp() + 365 days); // interest 10_000e6, servicing 0.1 ETH (0.1%/yr on 100 ETH collateral)
        usdc.mint(borrower, 50_000e6);
        vm.prank(borrower);
        usdc.approve(address(vaultA), type(uint256).max);
        vm.prank(borrower);
        vaultA.repayDirect(loanId, 10_100e6); // servicing drawn in ETH, no repay fee
        assertEq(usdc.balanceOf(feeRecipient), 500e6); // tokens: origination only
        assertEq(feeRecipient.balance, 0.1 ether); // servicing, in ETH
        // Waterfall the rest (99_900e6 due): the claim is paid IN FULL and
        // the protocol takes NO enforcement cut — neither pile moves.
        surrenderMaxEth(vaultA, lenderA, loanId, 0, 1_000 ether);
        assertEq(usdc.balanceOf(feeRecipient), 500e6);
        assertEq(feeRecipient.balance, 0.1 ether);
        // Lender's total take: 10_100e6 direct + 99_900e6 via the waterfall,
        // every unit of it — nothing was charged for enforcing.
        assertEq(usdc.balanceOf(lenderA), 110_000e6);
        assertEq(statusOf(vaultA, loanId), uint256(PristineVault.LoanStatus.Repaid));

        // --- Vault B (escrow fixture, same recipient): the ETH staking
        //     spread on ACCRUED yield is the escrow model's mechanics;
        //     the SSV realized-yield version is covered by
        //     testAutoStakedYieldSpreadFromYieldOnly.
        PristineVault vaultB = makeEscrowVault(7 days);
        StakingManager managerB = StakingManager(payable(address(vaultB.stakingManager())));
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
        IStakingManager manager = vault.stakingManager();
        // SSV slots are consumed FIFO and bind the exact signed amount:
        // a 96 ETH slot for the first tranche, a 32 ETH slot for the next.
        provisionSlot(factory, vault, 0x44, 96 ether);
        provisionSlot(factory, vault, 0x45, 32 ether);
        seedManager(factory, vault, FIXTURE_SEED);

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
        provisionSlot(factory, vault, 0x46, 32 ether);
        seedManager(factory, vault, FIXTURE_SEED);
        deposit(vault, 32 ether); // exactly one tranche, fully SSV-staked
        assertEq(vault.liquidEth(), 0);

        vm.prank(borrower);
        vault.requestStakeExit(0);
        // The exit sweep lands with 0.96 ETH of realized yield on top of
        // the 32 ETH principal (SSV rewards are realized-only: yield
        // exists when it arrives, never by accrual).
        deliverArrival(vault, 0, 32.96 ether);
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
        provisionSlot(factory, vault, 0x47, 96 ether);
        seedManager(factory, vault, FIXTURE_SEED);
        deposit(vault, 100 ether); // 96 SSV-staked, 4 liquid
        uint256 loanId = makeLoan(lenderA, vault, usdc, 50_000e6, 0); // needs ~25.075 ETH

        surrenderMaxEth(vault, lenderA, loanId, 0, 1_000 ether);
        (bool active,,,,,) = vault.pendingCall();
        assertTrue(active); // pended: liquid 4 ETH cannot cover the claim

        // The exit sweep lands (principal only) and is reconciled; the
        // pending call can now execute.
        deliverArrival(vault, 0, 96 ether);
        vault.executePendingCall(1_000 ether);
        assertEq(usdc.balanceOf(lenderA), 50_000e6); // paid IN FULL
        assertEq(statusOf(vault, loanId), uint256(PristineVault.LoanStatus.Repaid));
        (bool stillActive,,,,,) = vault.pendingCall();
        assertFalse(stillActive);
    }

    /// @notice SERVICING AGAINST A STAKED POSITION: the draw cannot exceed
    ///         the accrued ledger; with everything staked it first requests
    ///         exits, and once the exit lands the next settlement touch
    ///         draws the full ledger out of the collateral.
    function testServicingDrawAgainstStakedPosition() public {
        PristineVault vault = makeVault(7 days);
        IStakingManager manager = vault.stakingManager();
        provisionSlot(factory, vault, 0x48, 32 ether);
        seedManager(factory, vault, FIXTURE_SEED);
        deposit(vault, 32 ether); // fully SSV-staked; liquid 0
        uint256 loanId = makeLoan(lenderA, vault, usdc, 100_000e6, 0);
        usdc.mint(borrower, 200_000e6);
        vm.prank(borrower);
        usdc.approve(address(vault), type(uint256).max);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        assertEq(vault.servicingOwedOf(loanId), 0.032 ether); // 0.1%/yr on 32 ETH of (staked) collateral

        // First touch: nothing liquid to draw — the loan-token payment still
        // arrives WHOLE, the ledger stays fully owed, and an exit is
        // requested so the draw can complete later.
        vm.prank(borrower);
        vault.repayDirect(loanId, 1_000e6);
        assertEq(usdc.balanceOf(lenderA), 1_000e6);
        assertEq(vault.servicingOwedOf(loanId), 0.032 ether); // nothing drawn yet
        (, , IStakingManager.PositionState st,) = manager.getPosition(0);
        assertEq(uint256(st), uint256(IStakingManager.PositionState.Exiting));

        // Exit lands: the sweep arrives with 0.96 ETH of realized yield
        // on top of principal (spread taken from yield at completion).
        deliverArrival(vault, 0, 32.96 ether);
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

/// @notice Test double whose price worsens after every exact-output swap,
///         simulating the intra-waterfall drift of a real AMM (each buy
///         moves the pool): plan-time quotes price the early steps,
///         later steps re-quote worse. With a fixed price, the
///         zero-recovery projection prices every senior in full and a
///         non-caller write-off cannot occur; this adapter is what makes
///         the full-shortfall step's non-caller write-off reachable.
contract DriftingAdapter is ISwapAdapter {
    using SafeERC20 for IERC20;

    mapping(address => uint256) public ethPerUnitX18; // wei per token unit, scaled by 1e18
    uint256 public immutable driftFactor; // rate multiplier applied after each exact-output swap

    constructor(uint256 driftFactor_) {
        driftFactor = driftFactor_;
    }

    function setRate(address token, uint256 rateX18) external {
        ethPerUnitX18[token] = rateX18;
    }

    function quoteEthForExactTokens(address token, uint256 amountOut) public view returns (uint256) {
        uint256 rate = ethPerUnitX18[token];
        require(rate > 0, "drift: no rate set");
        return (amountOut * rate + 1e18 - 1) / 1e18;
    }

    function swapExactEthForTokens(address token, uint256 amountOut, uint256 maxEthIn)
        external
        payable
        returns (uint256 ethSpent)
    {
        ethSpent = quoteEthForExactTokens(token, amountOut);
        require(ethSpent <= maxEthIn, "drift: exceeds max input");
        require(ethSpent <= msg.value, "drift: insufficient ETH sent");
        IERC20(token).safeTransfer(msg.sender, amountOut);
        uint256 refund = msg.value - ethSpent;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "drift: refund failed");
        }
        ethPerUnitX18[token] *= driftFactor; // the buy moved the pool
    }

    function quoteTokensForExactEth(address token, uint256 ethIn) public view returns (uint256) {
        uint256 rate = ethPerUnitX18[token];
        require(rate > 0, "drift: no rate set");
        return (ethIn * 1e18) / rate;
    }

    function swapExactInputEthForTokens(address token) external payable returns (uint256 tokensOut) {
        tokensOut = quoteTokensForExactEth(token, msg.value);
        if (tokensOut > 0) IERC20(token).safeTransfer(msg.sender, tokensOut);
    }

    receive() external payable {}
}
