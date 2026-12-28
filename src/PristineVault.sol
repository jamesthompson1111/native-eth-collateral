// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {IERC20Permit} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import {ISwapAdapter} from "./interfaces/ISwapAdapter.sol";
import {IStakingManager} from "./interfaces/IStakingManager.sol";

/// @title PristineVault — one borrower's native-ETH collateral vault.
/// @notice Implements the README/PROTOCOL rule set exactly:
///         - Collateral is native ETH only. The borrower adds ETH at any time and
///           may withdraw only while completely debt-free.
///         - Anyone may propose a funded ERC-20 loan offer; the borrower must
///           explicitly accept it. There is NO origination LTV cap. Priority is
///           the order of acceptance and never resets for the life of a claim.
///         - Interest is a fixed annual rate per loan, simple actual/365 on
///           remaining principal, rounded up to the smallest unit, applied
///           interest-first on repayment.
///         - Every accepted loan mints an ERC-721 CLAIM (this contract is the
///           claim registry; tokenId = loanId + 1) to the lender. All payments —
///           repayments and waterfall recoveries alike — pay the CURRENT HOLDER
///           of the claim token, never a stale address. Priority is bound to
///           the claim, not the wallet.
///         - Claims transfer whole (owner-directed, Dec 27, 2026): a transfer
///           moves the claim exactly as it stands — amount and priority rank
///           unchanged, no slice taken, no fee claim minted. There is NO
///           transfer fee. (An earlier design haircut every transfer by 0.5%
///           into a fee claim for the protocol; the owner cut it — see
///           REALITY.md.)
///         - The enforcement lockout is a PRICED TERM OF EACH OFFER
///           (owner-directed, Dec 26, 2026): the borrower posts lockout years
///           alongside the rate, and each funded claim carries its own unlock
///           time (funding time + lockout years; 0 years allowed, 100 max).
///           There is no vault-wide clock. Before a claim's own unlock time
///           its holder cannot force a sale. THERE IS NO CALL FUNCTION:
///           enforcement is exercised by SURRENDERING the claim NFT to this
///           contract (see `onERC721Received`) — presenting the instrument is
///           the call, and before that claim's unlock time the contract
///           refuses receipt, so the instrument cannot be presented early. On
///           surrender the waterfall settles every senior claim in full
///           first (seniors are paid regardless of their own unlock times),
///           then only the surrendering holder's requested amount; juniors
///           below are never paid by that surrender and keep their claims.
///         - If liquid ETH cannot cover a surrender and stake is locked, the
///           call pends (the surrendered NFT is escrowed here): validator
///           exits are requested for the deficit, new staking is blocked
///           (new junior lending is not), and anyone may execute once exits land.
///         - If collateral is truly exhausted, unpaid waterfall claims are written
///           down as recorded lender losses. The borrower owes nothing further on
///           them (non-recourse by construction — the code is the enforceability
///           opinion; see REALITY.md and VERIFICATION.md).
///         - COLLATERAL INVARIANT (protocol-wide, owner-directed): no fee EXCEPT
///           SERVICING is ever taken from the vault's ETH collateral — servicing
///           (0.1%/yr, drawn in ETH out of collateral, capped at its accrual) is
///           the one named exception, per the owner's rule: "The servicing fee
///           is always us taking ETH — it's always out of collateral."
///           Origination is netted out of the funding itself as it passes
///           through the vault: the lender disburses the full posted
///           principal, the fee is routed to the recipient out of that
///           funding, and the borrower receives the remainder — it is paid
///           from no separate borrower funds (owner ruling, Dec 27, 2026);
///           the staking spread comes only out of reward
///           yield. There is no repayment fee, no enforcement fee, and no
///           transfer fee. Collateral
///           ETH moves only via borrower deposits, servicing draws (≤ accrued
///           servicing), waterfall payments to creditors, staking
///           allocation/exit, and debt-free withdrawal.
///         - Every fee executes automatically inside its triggering transaction —
///           no admin collection calls, no manual claiming, no off-chain steps.
contract PristineVault is ERC721, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant YEAR = 365 days;
    /// @notice SUPERSEDED (Dec 26, 2026): there is no vault-wide default
    ///         lockout anymore — the lockout is a priced term of each offer
    ///         (see Offer.lockoutYears and MAX_LOCKOUT_YEARS).

    // ------------------------------------------------------------- fee stack
    // Protocol fee policy — THE CLEAN STACK (owner-directed, Dec 26, 2026;
    // transfer haircut CUT by the owner Dec 27, 2026): exactly THREE fees
    // exist. "Half a percent to open, a tenth a year, ten percent of the
    // staking yield. Nothing else." There is NO repayment fee, NO
    // enforcement fee, and NO transfer fee: repaying costs the borrower
    // nothing beyond the debt and accrued servicing, the waterfall pays
    // creditors with no protocol cut of recoveries, and claims transfer
    // whole. Every fee starts at its hard maximum and the dial only turns
    // DOWN: `setFeeParams` is a one-way ratchet — a fee can be lowered
    // (to zero) but never raised, not even back toward its starting value.
    // The MAX_* constants below are therefore both the initial values and
    // the permanent ceilings. ALL fees route to the single `feeRecipient`.
    // See REALITY.md.
    /// @notice Origination fee (bps of principal), netted out of the funding
    ///         at acceptance: the lender disburses the full posted principal,
    ///         the fee is routed to the fee recipient as the funding passes
    ///         through the vault, and the borrower receives principal − fee.
    ///         The debt is the full posted principal.
    uint256 public originationFeeBps = 50; // 0.5%
    /// @notice Servicing fee (bps per year on the vault's TOTAL COLLATERAL
    ///         balance — liquid ETH plus staked principal — in native ETH;
    ///         owner correction, Dec 27, 2026: the loans have the entire
    ///         collateral available, so the entire collateral is the basis),
    ///         owed by the borrower to the fee recipient. It accrues ONLY
    ///         while at least one loan is active, as ONE vault-level accrual
    ///         (never stacked per loan), into a single ETH ledger, and is
    ///         drawn IN ETH OUT OF THE BORROWER'S COLLATERAL automatically
    ///         inside the borrower's repayment / withdrawal / renewal
    ///         transactions (the named exception to the collateral
    ///         invariant — see REALITY.md). It is never part of a lender's
    ///         claim and is never netted from a loan-token payment. (The
    ///         earlier per-loan funding-time basis — the principal's ETH
    ///         value at funding, spot- or TWAP-quoted — is DELETED: no
    ///         adapter quote is read anywhere in servicing.)
    uint256 public servicingFeeBps = 10; // 0.1%/yr
    /// @notice Staking spread (bps of staking REWARDS only — never principal).
    uint256 public stakingSpreadBps = 1_000; // 10%

    uint256 public constant MAX_ORIGINATION_BPS = 50; // 0.5% — also the initial value
    uint256 public constant MAX_SERVICING_BPS = 10; // 0.1%/yr — also the initial value
    uint256 public constant MAX_STAKING_SPREAD_BPS = 1_000; // 10% — also the initial value

    address public immutable borrower;
    /// @notice The protocol's SINGLE fee recipient: every fee, in every
    ///         currency, routes here. Owner-repointable (see setFeeRecipient).
    address public feeRecipient;
    /// @notice Configuration admin (the factory): token allowlist + fee params
    ///         ONLY. The admin cannot move funds, change loan terms, or call.
    address public immutable admin;
    ISwapAdapter public immutable swapAdapter;
    IStakingManager public immutable stakingManager;

    /// @notice Sanity ceiling on an offer's lockout term (owner-directed,
    ///         Dec 26, 2026): at most 100 years; no protocol minimum — a
    ///         0-year lockout is a legitimate term a borrower may post.
    uint256 public constant MAX_LOCKOUT_YEARS = 100;

    uint256 public epoch;
    uint256 public nextPriority = 1;

    /// @notice Panel fix #9i dust threshold: a servicing shortfall at or
    ///         below this much ETH never triggers a staking exit on its
    ///         own (an exit's own cost scale — EIP-7002 fees plus SSV burn
    ///         over the exit queue — dwarfs it). The ledger amount stays
    ///         owed and is collected at the next liquid touch.
    uint256 internal constant SERVICING_EXIT_DUST = 0.01 ether;

    mapping(address => bool) public allowedToken;

    enum LoanStatus {
        Active,
        Repaid,
        ResolvedUnrecovered
    }

    struct Loan {
        address lender; // ORIGINAL lender (informational; payee is the claim holder)
        address token;
        uint256 principal;
        uint256 accruedInterest;
        uint256 accruedServicing; // RETIRED (owner correction, Dec 27, 2026): servicing is a single vault-level ledger now (see `servicingLedger`); this field is kept only to preserve the loans() tuple shape and is always 0
        uint256 lastAccrual;
        uint256 rateBps;
        uint256 priority;
        LoanStatus status;
        uint256 shortfall; // recorded lender loss if ResolvedUnrecovered
        uint256 fundedAt;
        uint256 unlockTime; // this claim's own lockout end (funding time + the offer's lockout years)
    }

    /// @notice A borrower's posted terms. THE TERM SHEET (owner-directed,
    ///         Dec 26, 2026) is exactly four fields — currency (token),
    ///         amount (principal), rate (rateBps), lockout years
    ///         (lockoutYears). Nothing else is a term: expiry/epoch/open are
    ///         posting mechanics, and the funder is whoever funds the offer,
    ///         recorded on the loan at funding — never a term.
    struct Offer {
        address token;
        uint256 principal;
        uint256 rateBps;
        uint256 lockoutYears;
        uint256 expiry;
        uint256 epoch;
        bool open;
    }

    struct PendingCall {
        bool active;
        uint256 loanId;
        uint256 amount; // requested amount at filing (capped by live debt at execution)
        bool full; // true = call tracks the loan's full outstanding debt
        address surrenderedBy; // holder who surrendered the claim (its NFT is escrowed here)
        uint256 maxEthTotal; // the SURRENDERING holder's ETH spend cap, stored at filing
            // (panel fix #1, Dec 27, 2026): execution spends against THIS cap —
            // never a cap supplied by whoever happens to execute the call.
    }

    Loan[] public loans;
    Offer[] public offers;
    PendingCall public pendingCall;

    /// @notice VAULT-LEVEL SERVICING LEDGER (owner correction, Dec 27,
    ///         2026): accrued, not-yet-drawn servicing in ETH wei, drawn
    ///         from collateral at settlement touches. There is exactly ONE
    ///         ledger per vault — servicing accrues on the vault's total
    ///         collateral (liquid + staked principal) at `servicingFeeBps`,
    ///         only while at least one loan is active, and never stacks
    ///         across loans. `_servicingCheckpoint` is the timestamp of the
    ///         last accrual checkpoint; every collateral-changing touch
    ///         point checkpoints accrual on the pre-change balance first,
    ///         so the basis tracks deposits and withdrawals while a loan
    ///         is active.
    uint256 public servicingLedger;
    uint256 internal _servicingCheckpoint;

    /// @notice REPUTATION counters (owner-directed, Dec 26, 2026): the public
    ///         on-chain summary of this borrower's history — reputation is
    ///         the protocol's underwriting layer. `totalRepaid` and
    ///         `totalShortfall` are raw loan-token unit sums across the
    ///         vault's tokens (indicative; per-loan truth lives in `loans`
    ///         and in the repayment events).
    uint256 public loansTaken;
    uint256 public loansFullyRepaid;
    uint256 public loansShorted;
    uint256 public totalRepaid;
    uint256 public totalShortfall;

    /// @dev Set only while a claim token is mid-`safeTransferFrom` into this
    ///      contract, so `_update` can distinguish a surrender (allowed) from
    ///      a plain transfer to the contract (refused).
    bool private _inSurrender;

    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event TokenAllowed(address indexed token, bool allowed);
    event OfferProposed(
        uint256 indexed offerId, address indexed borrower, address token, uint256 principal, uint256 rateBps, uint256 lockoutYears, uint256 expiry
    );
    event OfferCancelled(uint256 indexed offerId);
    event OfferFunded(uint256 indexed offerId, uint256 indexed loanId, address indexed funder, uint256 priority, uint256 unlockTime);
    /// @notice REPUTATION LAYER (owner-directed, Dec 26, 2026): every repayment
    ///         path emits a complete public record — borrower, loan, amounts,
    ///         outcome — so a borrower's full history is reconstructible from
    ///         logs alone. `fullyRepaid` marks the payment that closed the loan.
    event DirectRepayment(uint256 indexed loanId, address indexed borrower, uint256 debtPaid, uint256 servicingEth, bool fullyRepaid);
    event CollateralRepayment(
        uint256 indexed loanId, address indexed borrower, uint256 debtPaid, uint256 servicingEth, uint256 ethSpent, bool fullyRepaid
    );
    event CallExecuted(uint256 indexed loanId, address indexed caller, uint256 ethSpent);
    event CallPending(uint256 indexed loanId, address indexed caller, uint256 amount, bool full);
    event CallCancelled(uint256 indexed loanId, address indexed caller);
    event CallSatisfied(uint256 indexed loanId);
    event ShortfallRecorded(uint256 indexed loanId, address indexed borrower, uint256 amount);
    event ProtectionRenewed(uint256 newEpoch);
    event OriginationFeePaid(uint256 indexed loanId, address token, uint256 amount);
    /// @notice Servicing settled: `ethAmount` wei drawn from the vault's ETH
    ///         collateral to the fee recipient (the DirectRepayment /
    ///         CollateralRepayment events' third field is this same ETH draw).
    event ServicingCollected(uint256 indexed loanId, uint256 ethAmount);
    event ClaimPaid(
        uint256 indexed loanId, address indexed borrower, address payee, uint256 amount, uint256 ethSpent, bool fullyRepaid
    );
    event Staked(uint256 amount, uint256 positionId);
    event StakeExitRequested(uint256 indexed positionId);
    event StakeExitCompleted(uint256 indexed positionId, uint256 principalPaid, uint256 rewardsPaid, uint256 spreadPaid);
    event FeeParamsUpdated(uint256 originationBps, uint256 servicingBps, uint256 stakingSpreadBps);
    event FeeRecipientUpdated(address newRecipient);
    event FeeForwardFailed(address indexed recipient, uint256 amount);

    // Custom errors (gas- and size-efficient; names mirror the failure).
    error OnlyBorrower();
    error OnlyAdmin();
    error ZeroAddress();
    error FeeAboveMaximum();
    error FeeCanOnlyDecrease();
    error ZeroRecipient();
    error EmptyDeposit();
    error PendingCallActive();
    error OutstandingDebt();
    error InsufficientLiquidEth();
    error WithdrawalFailed();
    error TokenNotAllowed();
    error EmptyOffer();
    error RateTooHigh();
    error LockoutTooLong();
    error ExpiryInPast();
    error OfferNotOpen();
    error OfferFromClosedPeriod();
    error OfferExpired();
    error WsolCapExceeded();
    error LoanNotActive();
    error NothingToPay();
    error NoActiveLoan();
    error ExceedsMaxEthInput();
    error PendingCallBlocksStaking();
    error NotAClaimSurrender();
    error CallAlreadyPending();
    error ClaimNotActive();
    error LoanLockoutActive();
    error SurrenderExceedsClaim();
    error SurrenderRecoversNothing();
    error ExceedsMaxEth();
    error NoPendingCall();
    error ExitCompletionFailed();
    error ExitsStillPending();
    error OnlyTheCaller();
    error StakeStillLocked();
    error SurrenderViaSafeTransferOnly();
    error PermitFailed();
    error FunderNotAuthorized();
    error OpenOffersExist();
    error ClaimPaymentFailed(uint256 loanId);
    error StakeFailed();
    error SurrenderNotHolderInitiated();

    modifier onlyBorrower() {
        require(msg.sender == borrower, OnlyBorrower());
        _;
    }

    modifier onlyAdmin() {
        require(msg.sender == admin, OnlyAdmin());
        _;
    }

    constructor(
        address borrower_,
        address feeRecipient_,
        address admin_,
        ISwapAdapter swapAdapter_,
        IStakingManager stakingManager_
    ) ERC721("Pristine Claim", "PCLM") {
        require(borrower_ != address(0) && feeRecipient_ != address(0), ZeroAddress());
        borrower = borrower_;
        feeRecipient = feeRecipient_;
        admin = admin_;
        swapAdapter = swapAdapter_;
        stakingManager = stakingManager_;
        epoch = 0;
        _servicingCheckpoint = block.timestamp;
    }

    // ------------------------------------------------------------------ admin

    /// @notice Allowlist management (PROTOCOL §2: approved token registry, no hostile
    ///         ERC-20s). Admin cannot touch funds or loan terms.
    function setAllowedToken(address token, bool allowed) external onlyAdmin {
        allowedToken[token] = allowed;
        emit TokenAllowed(token, allowed);
    }

    /// @notice Lower the fee stack. DOWNWARD-ONLY RATCHET (fee policy,
    ///         Dec 26, 2026): every new value must be at or below BOTH its
    ///         hard maximum (the MAX_* constants, which are also the initial
    ///         values) and its current value — a fee can be lowered or left
    ///         unchanged, never raised, not even back up after a lowering.
    ///         Changes apply prospectively: interest/servicing accruals
    ///         checkpoint under the rate in force at each accrual touch
    ///         (disclosed in REALITY.md).
    function setFeeParams(uint256 originationBps, uint256 servicingBps, uint256 stakingSpreadBps_)
        external
        onlyAdmin
    {
        _ratchetFee(originationBps, originationFeeBps, MAX_ORIGINATION_BPS);
        _ratchetFee(servicingBps, servicingFeeBps, MAX_SERVICING_BPS);
        _ratchetFee(stakingSpreadBps_, stakingSpreadBps, MAX_STAKING_SPREAD_BPS);
        // Panel fix #9f (Dec 27, 2026): checkpoint every loan's accruals
        // under the OLD rates BEFORE the new values apply, so a fee change
        // never reprices an uncheckpointed interval retroactively. The
        // vault-level servicing accrual checkpoints the same way.
        _accrueServicing();
        for (uint256 i = 0; i < loans.length; i++) {
            _accrue(i);
        }
        originationFeeBps = originationBps;
        servicingFeeBps = servicingBps;
        stakingSpreadBps = stakingSpreadBps_;
        emit FeeParamsUpdated(originationBps, servicingBps, stakingSpreadBps_);
    }

    /// @dev The fee ratchet, applied per fee: the new value must respect the
    ///      hard maximum AND the downward-only rule against the current value.
    function _ratchetFee(uint256 next, uint256 current, uint256 cap) internal pure {
        require(next <= cap, FeeAboveMaximum());
        require(next <= current, FeeCanOnlyDecrease());
    }

    /// @notice Repoint the single fee recipient for the whole protocol.
    function setFeeRecipient(address newRecipient) external onlyAdmin {
        require(newRecipient != address(0), ZeroRecipient());
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(newRecipient);
    }

    // ------------------------------------------------------- wSOL size cap
    /// @notice Settlement-size cap for wrapped-SOL loans (owner-approved
    ///         interim policy, Dec 26, 2026: cap, don't drop). Ethereum-mainnet
    ///         wSOL liquidity is roughly two orders of magnitude thinner than
    ///         USDC/WBTC (largest V3 pool ≈ $235K TVL — see the Uniswap brief
    ///         in the project notes), so a large wSOL claim could not be
    ///         settled by the waterfall at any sane price. The cap binds
    ///         where the exposure is created — at loan origination (offer
    ///         acceptance) — on principal only, only for the configured wSOL
    ///         token, and is admin-adjustable like the fee parameters as pool
    ///         depth changes. Default 250 wSOL (9 decimals) ≈ $15K at the
    ///         ~$60 reference price in force when the policy was set: a
    ///         low-five-figure ceiling, ~6% of the main pool's TVL. Inert
    ///         until `wsolToken` is configured.
    address public wsolToken;
    uint256 public wsolLoanCap = 250 * 1e9; // 250 wSOL, 9 decimals
    event WsolCapUpdated(address indexed token, uint256 cap);

    /// @notice Configure the wSOL settlement-size cap (token + max principal).
    function setWsolCap(address token, uint256 cap) external onlyAdmin {
        wsolToken = token;
        wsolLoanCap = cap;
        emit WsolCapUpdated(token, cap);
    }

    // ------------------------------------------------------------- collateral

    /// @notice Deposit native ETH collateral. Only the borrower deposits (PROTOCOL §1).
    /// @dev AUTO-STAKE (owner-directed, Dec 26, 2026): ALL collateral is
    ///      automatically staked — after every deposit, the vault stakes
    ///      every whole 32 ETH tranche its liquid balance can form, leaving
    ///      only the sub-tranche remainder liquid. While a call is pending,
    ///      deposits stay liquid: that ETH is the pending waterfall's
    ///      funding, and staking is blocked then anyway.
    function deposit() external payable onlyBorrower nonReentrant {
        require(msg.value > 0, EmptyDeposit());
        // Servicing checkpoint on the PRE-deposit balance (msg.value is
        // already credited to this contract when the call runs, so it is
        // excluded explicitly): the new ETH joins the basis only from now.
        _accrueServicingOn(totalCollateralEth() - msg.value);
        emit Deposited(msg.sender, msg.value);
        _autoStake();
    }

    /// @dev Stake every whole validator tranche the liquid balance can form
    ///      (positions capped at the manager's 2,048 ETH maximum). No-op
    ///      while a call is pending.
    function _autoStake() internal {
        if (pendingCall.active) return;
        uint256 unit = stakingManager.VALIDATOR_UNIT();
        uint256 maxPos = stakingManager.MAX_POSITION();
        uint256 liquid = liquidEth();
        while (liquid >= unit) {
            uint256 amount = (liquid / unit) * unit;
            if (amount > maxPos) amount = maxPos;
            // Panel fix #9m (Dec 27, 2026): stake-on-availability. With the
            // SSV manager wired in, a tranche that forms before any DKG slot
            // is provisioned must NOT revert the borrower's deposit — the
            // tranche simply stays liquid until a slot exists. Only the
            // NoValidatorProvisioned failure is swallowed this way; any
            // other staking failure still reverts the deposit.
            try stakingManager.stake{value: amount}(amount) returns (uint256 positionId) {
                emit Staked(amount, positionId);
                liquid -= amount;
            } catch (bytes memory err) {
                if (err.length >= 4 && bytes4(err) == bytes4(keccak256("NoValidatorProvisioned()"))) {
                    break; // no slot yet: leave the tranche liquid
                }
                revert StakeFailed();
            }
        }
    }

    /// @dev True while any posted offer is still open (panel fix #8 scan).
    function _hasOpenOffers() internal view returns (bool) {
        for (uint256 i = 0; i < offers.length; i++) {
            if (offers[i].open) return true;
        }
        return false;
    }

    /// @notice ETH arrives here from staking exits and adapter refunds.
    receive() external payable {}

    /// @notice Liquid ETH held directly by the vault (staked ETH sits in the manager).
    function liquidEth() public view returns (uint256) {
        return address(this).balance;
    }

    /// @notice Withdraw liquid collateral. Requires zero outstanding debt on every
    ///         claim (PROTOCOL §7) — available even during the lockout when
    ///         debt-free. Any accrued servicing is collected from the borrower
    ///         automatically in the same transaction before ETH moves.
    function withdraw(uint256 amount) external onlyBorrower nonReentrant {
        require(!pendingCall.active, PendingCallActive());
        _accrueServicing();
        _collectAllServicing();
        require(totalOutstandingDebt() == 0, OutstandingDebt());
        // Panel fix #8, collateral half (Dec 27, 2026): while any offer is
        // open, the collateral those offers were posted against cannot be
        // withdrawn — a lender funding a live offer must find the vault as
        // shown. (The rank half of #8 is an owner-decision item, not
        // implemented: priority remains acceptance order.)
        require(!_hasOpenOffers(), OpenOffersExist());
        require(amount <= liquidEth(), InsufficientLiquidEth());
        (bool ok,) = borrower.call{value: amount}("");
        require(ok, WithdrawalFailed());
        emit Withdrawn(borrower, amount);
    }

    // ---------------------------------------------------------------- offers

    /// @notice THE BORROWER POSTS THE TERMS (owner-directed, Dec 26, 2026:
    ///         "It's always the borrower setting the terms"). Only this
    ///         vault's borrower may post an offer, and the offer carries
    ///         exactly the four-field term sheet: currency (token), amount
    ///         (principal), rate (rateBps), lockout years (lockoutYears).
    ///         A lender's only counterparty action is FUNDING the posted
    ///         terms as-is — terms cannot be altered at funding, by anyone.
    function proposeOffer(address token, uint256 principal, uint256 rateBps, uint256 lockoutYears, uint256 expiry)
        external
        onlyBorrower
        returns (uint256 offerId)
    {
        require(allowedToken[token], TokenNotAllowed());
        require(principal > 0, EmptyOffer());
        require(rateBps <= BPS, RateTooHigh());
        require(lockoutYears <= MAX_LOCKOUT_YEARS, LockoutTooLong());
        require(expiry > block.timestamp, ExpiryInPast());
        offerId = offers.length;
        offers.push(
            Offer({
                token: token,
                principal: principal,
                rateBps: rateBps,
                lockoutYears: lockoutYears,
                expiry: expiry,
                epoch: epoch,
                open: true
            })
        );
        emit OfferProposed(offerId, borrower, token, principal, rateBps, lockoutYears, expiry);
    }

    /// @notice Only the borrower who posted an offer may cancel it while open.
    function cancelOffer(uint256 offerId) external onlyBorrower {
        Offer storage o = offers[offerId];
        require(o.open, OfferNotOpen());
        o.open = false;
        emit OfferCancelled(offerId);
    }

    /// @notice EIP-2612 permit bundle for one funding leg of an acceptance.
    ///         A zero `value` skips that leg (participant uses a standing
    ///         allowance instead). Permits are an OPTIONAL convenience for
    ///         agent signers — the protocol itself uses no signatures anywhere.
    struct PermitArgs {
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice FUND a borrower-posted offer, exactly on its posted terms: the
    ///         caller (the lender) disburses the FULL posted principal into
    ///         the vault; the origination fee is netted out of that funding
    ///         as it passes through — routed to the fee recipient in the
    ///         same transaction — and the borrower receives principal − fee.
    ///         The obligation is the FULL posted principal, created with
    ///         the next priority and its own unlock time (now + the posted
    ///         lockout years), and the claim NFT is minted to the funder.
    ///         Funding requires nothing from the borrower beyond their
    ///         posted offer: no fee payment, no allowance, no signature.
    ///         Funding cannot alter any term. No LTV check of any kind is
    ///         performed (README rule).
    function fundOffer(uint256 offerId) external nonReentrant returns (uint256 loanId) {
        return _fundOffer(offerId, msg.sender);
    }

    /// @notice Single-transaction funding for agent-controlled wallets: the
    ///         caller presents an EIP-2612 permit for the funder's
    ///         disbursement allowance, signed by the funder, and the funding
    ///         completes atomically — no prior approve transactions. There
    ///         is NO borrower permit leg: the origination fee is netted out
    ///         of the funding itself (owner ruling, Dec 27, 2026), so the
    ///         borrower signs and pays nothing at funding.
    /// @dev Panel fix #2 (Dec 27, 2026): the funder is BOUND to the caller.
    ///      Either the caller IS the funder, or the caller presents a
    ///      funder permit that actually verifies — a third party can no
    ///      longer settle funding out of a victim's standing allowance by
    ///      naming them. A presented permit (value > 0) that fails REVERTS
    ///      the funding instead of being swallowed; with no permit
    ///      presented (value == 0) funding works off a standing allowance,
    ///      as before.
    function fundOfferWithPermits(
        uint256 offerId,
        address funder,
        PermitArgs calldata funderPermit
    ) external nonReentrant returns (uint256 loanId) {
        Offer storage o = offers[offerId];
        bool funderPermitOk;
        uint256 permitAllowance;
        if (funderPermit.value > 0) {
            // Wonder Full fix (Dec 28, 2026 — review H-1): the permit is
            // bound to THIS funding. (a) Its value must cover the full
            // posted principal — a permit signed for a smaller amount (for
            // a different, cheaper offer, or another purpose entirely)
            // cannot fund this one. (b) The permit must have actually
            // TAKEN EFFECT: EIP-2612 sets the allowance to exactly the
            // permit value, so the post-permit allowance must equal it —
            // a token whose `permit` silently no-ops on a bad signature
            // (and would otherwise "verify" against a standing allowance)
            // fails here. (c) After the funding pull, the allowance must
            // have been consumed by at least the principal (checked
            // below): the disbursement provably rode on THIS permit, not
            // on an unrelated standing allowance.
            require(funderPermit.value >= o.principal, PermitFailed());
            if (!_permitOk(o.token, funder, funderPermit)) revert PermitFailed();
            require(IERC20(o.token).allowance(funder, address(this)) == funderPermit.value, PermitFailed());
            permitAllowance = funderPermit.value;
            funderPermitOk = true;
        }
        require(msg.sender == funder || funderPermitOk, FunderNotAuthorized());
        loanId = _fundOffer(offerId, funder);
        if (funderPermitOk && permitAllowance != type(uint256).max) {
            // (An unlimited permit is exempt from the delta check: ERC-20
            // allowance accounting deliberately does not decrement an
            // infinite allowance, and the funder's own signed value being
            // unbounded is itself the binding.)
            require(
                permitAllowance - IERC20(o.token).allowance(funder, address(this)) >= o.principal, PermitFailed()
            );
        }
    }

    /// @dev One EIP-2612 permit attempt (panel fix #2): true iff the permit
    ///      verified. Callers revert on a presented-but-failed permit.
    function _permitOk(address token, address owner_, PermitArgs calldata p) internal returns (bool) {
        try IERC20Permit(token).permit(owner_, address(this), p.value, p.deadline, p.v, p.r, p.s) {
            return true;
        } catch {
            return false;
        }
    }

    function _fundOffer(uint256 offerId, address funder) internal returns (uint256 loanId) {
        // Servicing checkpoint BEFORE this loan exists: if it is the first
        // active loan, accrual starts from this block with a clean clock;
        // if others are active, the elapsed interval is priced on the
        // current total collateral.
        _accrueServicing();
        Offer storage o = offers[offerId];
        require(o.open, OfferNotOpen());
        require(o.epoch == epoch, OfferFromClosedPeriod());
        require(block.timestamp <= o.expiry, OfferExpired());
        if (o.token == wsolToken && wsolToken != address(0)) {
            // Panel fix #9l (Dec 27, 2026): the cap binds the AGGREGATE
            // outstanding wSOL principal across all active loans of this
            // vault, not each offer individually.
            uint256 outstandingWsol;
            for (uint256 i = 0; i < loans.length; i++) {
                if (loans[i].status == LoanStatus.Active && loans[i].token == wsolToken) {
                    outstandingWsol += loans[i].principal;
                }
            }
            require(o.principal + outstandingWsol <= wsolLoanCap, WsolCapExceeded());
        }
        o.open = false;
        // Origination is netted out of the funding as it passes through
        // (owner ruling, Dec 27, 2026): the funder disburses exactly the
        // posted principal into the vault, the fee is routed to the fee
        // recipient, and the borrower receives principal − fee — all in
        // this one transaction, nothing pulled from the borrower. The
        // loan's principal (the repayment obligation) stays the posted
        // principal; the fee is a funding haircut, not a reduction.
        uint256 originationFee = _bpsCeil(o.principal, originationFeeBps);
        IERC20(o.token).safeTransferFrom(funder, address(this), o.principal);
        if (originationFee > 0) IERC20(o.token).safeTransfer(feeRecipient, originationFee);
        IERC20(o.token).safeTransfer(borrower, o.principal - originationFee);
        loanId = loans.length;
        uint256 unlockTime = block.timestamp + o.lockoutYears * YEAR;
        loans.push(
            Loan({
                lender: funder,
                token: o.token,
                principal: o.principal,
                accruedInterest: 0,
                accruedServicing: 0,
                lastAccrual: block.timestamp,
                rateBps: o.rateBps,
                priority: nextPriority++,
                status: LoanStatus.Active,
                shortfall: 0,
                fundedAt: block.timestamp,
                unlockTime: unlockTime
            })
        );
        loansTaken += 1;
        _mint(funder, loanId + 1);
        emit OfferFunded(offerId, loanId, funder, loans[loanId].priority, unlockTime);
        if (originationFee > 0) emit OriginationFeePaid(loanId, o.token, originationFee);
    }

    // ------------------------------------------------------------- accounting

    function _pendingInterest(Loan storage l) internal view returns (uint256) {
        if (l.principal == 0 || l.rateBps == 0) return 0;
        uint256 elapsed = block.timestamp - l.lastAccrual;
        if (elapsed == 0) return 0;
        // Simple actual/365, rounded UP to the smallest token unit (README).
        return Math.ceilDiv(l.principal * l.rateBps * elapsed, BPS * YEAR);
    }

    /// @notice Total collateral backing this vault, in native ETH: liquid
    ///         ETH held here plus principal locked in the staking manager.
    ///         This is the servicing basis (owner correction, Dec 27, 2026:
    ///         "the loans have the entire collateral available").
    function totalCollateralEth() public view returns (uint256) {
        return liquidEth() + stakingManager.totalLockedPrincipal();
    }

    /// @notice True while at least one funded loan is still Active.
    function _hasActiveLoan() internal view returns (bool) {
        for (uint256 i = 0; i < loans.length; i++) {
            if (loans[i].status == LoanStatus.Active) return true;
        }
        return false;
    }

    /// @notice Servicing accrual (owner correction, Dec 27, 2026): same
    ///         simple actual/365 convention as interest, but on the vault's
    ///         TOTAL COLLATERAL balance, accruing ONLY while at least one
    ///         loan is active — one vault-level accrual, never per loan.
    ///         Servicing is denominated in ETH and drawn from ETH
    ///         collateral, never from loan-token amounts. It accrues into
    ///         the borrower's single servicing ledger — never into any
    ///         lender's claim. No adapter quote (spot or TWAP) is read.
    function _pendingServicing() internal view returns (uint256) {
        if (servicingFeeBps == 0) return 0;
        uint256 elapsed = block.timestamp - _servicingCheckpoint;
        if (elapsed == 0 || !_hasActiveLoan()) return 0;
        return Math.ceilDiv(totalCollateralEth() * servicingFeeBps * elapsed, BPS * YEAR);
    }

    /// @dev Checkpoint the vault-level servicing accrual on the CURRENT
    ///      total collateral, then restart the clock. Touch points call
    ///      this BEFORE changing the collateral balance or the active-loan
    ///      set, so each interval is priced on the balance that was
    ///      actually in place while it ran.
    function _accrueServicing() internal {
        _accrueServicingOn(totalCollateralEth());
    }

    function _accrueServicingOn(uint256 basisEth) internal {
        uint256 elapsed = block.timestamp - _servicingCheckpoint;
        if (elapsed > 0) {
            if (servicingFeeBps > 0 && _hasActiveLoan()) {
                servicingLedger += Math.ceilDiv(basisEth * servicingFeeBps * elapsed, BPS * YEAR);
            }
            _servicingCheckpoint = block.timestamp;
        }
    }

    /// @notice Exact current amount due on a claim: principal + accrued interest.
    ///         Servicing is NOT part of the claim (see servicingOwedOf).
    function debtOf(uint256 loanId) public view returns (uint256) {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return 0;
        return l.principal + l.accruedInterest + _pendingInterest(l);
    }

    /// @notice Servicing currently owed by the borrower to the fee
    ///         recipient, in ETH wei. Servicing is a SINGLE vault-level
    ///         obligation (owner correction, Dec 27, 2026) — it is not
    ///         attributed per claim, so this accessor reports the vault
    ///         total for any loan id; `totalServicingOwed` is the same
    ///         amount. The ledger survives claim settlement and write-off
    ///         until the borrower's next settlement touch draws it.
    function servicingOwedOf(uint256) public view returns (uint256) {
        return totalServicingOwed();
    }

    function totalServicingOwed() public view returns (uint256) {
        return servicingLedger + _pendingServicing();
    }

    function totalOutstandingDebt() public view returns (uint256 total) {
        for (uint256 i = 0; i < loans.length; i++) {
            total += debtOf(i);
        }
    }

    function loanCount() external view returns (uint256) {
        return loans.length;
    }

    /// @notice The claim token id for a loan (ERC-721 tokenId = loanId + 1).
    function claimTokenId(uint256 loanId) public pure returns (uint256) {
        return loanId + 1;
    }

    /// @notice Current holder of a claim NFT (raw token ownership).
    function holderOf(uint256 loanId) public view returns (address) {
        return ownerOf(loanId + 1);
    }

    /// @notice The address the protocol PAYS for a claim: the current holder —
    ///         except while the claim is surrendered into a pending call, when
    ///         the token sits in this contract's custody and payments route to
    ///         the surrendering holder.
    function payeeOf(uint256 loanId) public view returns (address) {
        if (pendingCall.active && pendingCall.loanId == loanId) return pendingCall.surrenderedBy;
        return ownerOf(loanId + 1);
    }

    function _accrue(uint256 loanId) internal {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return;
        l.accruedInterest += _pendingInterest(l);
        l.lastAccrual = block.timestamp;
    }

    /// @dev Applies `pay` to an already-accrued claim. Payment order: accrued
    ///      interest first, then principal. Servicing is a separate ledger and
    ///      is never taken out of claim payments. Returns the amount applied.
    function _settle(uint256 loanId, uint256 pay) internal returns (uint256 applied) {
        Loan storage l = loans[loanId];
        uint256 due = l.principal + l.accruedInterest;
        applied = pay > due ? due : pay;
        uint256 toInterest = applied > l.accruedInterest ? l.accruedInterest : applied;
        l.accruedInterest -= toInterest;
        uint256 toPrincipal = applied - toInterest;
        if (toPrincipal > 0) {
            l.principal -= toPrincipal;
        }
        if (l.principal == 0 && l.accruedInterest == 0) {
            l.status = LoanStatus.Repaid;
            loansFullyRepaid += 1;
            // BURN-ON-REPAYMENT (owner-directed, Dec 28, 2026): a claim
            // NFT is burned in the same transaction that pays its loan in
            // full, on EVERY payment path, whoever holds it — a senior
            // paid in full by someone else's surrender no longer leaves a
            // live NFT outstanding for a settled loan. `_settle` is the
            // single choke point every payment path funnels through
            // (direct repayment, collateral-funded repayment, waterfall
            // steps, shortfall full steps), so the burn lives here.
            // Partial payments never reach this branch: any outstanding
            // keeps the instrument alive. Idempotent — a token already
            // burned (or never minted) is skipped, never a revert.
            _burnClaim(loanId);
        }
        totalRepaid += applied;
        _maybeClearPendingCall();
    }

    /// @dev Burn a loan's claim NFT if it still exists. The vault IS the
    ///      ERC-721 contract, so the burn is unilateral: no holder
    ///      presentation or approval is required. Never reverts.
    function _burnClaim(uint256 loanId) internal {
        uint256 tokenId = loanId + 1;
        if (_ownerOf(tokenId) != address(0)) _burn(tokenId);
    }

    /// @dev Settle a claim's accrued servicing IN ETH OUT OF THE BORROWER'S
    ///      COLLATERAL, to the single fee recipient (owner-directed rule,
    ///      Dec 26, 2026: "The servicing fee is always us taking ETH — it's
    ///      always out of collateral."). Servicing is the ONE named exception
    ///      to the fees-never-touch-collateral invariant, and the draw is
    ///      capped at the accrued servicing ledger — never more. Draws come
    ///      from liquid ETH; if liquid ETH cannot cover the ledger (the
    ///      collateral is staked), exits are requested for the deficit and
    ///      the remainder stays owed until a later settlement touch draws it.
    ///      Automatic: invoked inside repayment, withdrawal and renewal
    ///      transactions — no separate claiming step. A failed forward never
    ///      bricks the host transaction: the ledger is restored and the
    ///      failure is emitted.
    /// @return drawn ETH actually drawn and forwarded to the fee recipient.
    function _collectServicing(uint256 loanId) internal returns (uint256 drawn) {
        // Vault-level collection (owner correction, Dec 27, 2026): the
        // single servicing ledger is accrued to now and drawn; `loanId`
        // is the triggering claim, carried into the event only.
        _accrueServicing();
        uint256 owed = servicingLedger;
        if (owed == 0) return 0;
        drawn = Math.min(owed, liquidEth());
        if (drawn > 0) {
            servicingLedger = owed - drawn;
            (bool ok,) = feeRecipient.call{value: drawn}("");
            if (!ok) {
                servicingLedger = owed;
                emit FeeForwardFailed(feeRecipient, drawn);
                drawn = 0;
            } else {
                emit ServicingCollected(loanId, drawn);
            }
        }
        if (drawn < owed && stakingManager.totalLockedPrincipal() > 0) {
            // Collateral is staked: start exits so the remainder of the
            // ledger becomes drawable once they land. Panel fix #9i
            // (Dec 27, 2026): a DUST shortfall must not force the exit of
            // a whole 32 ETH position — below the dust threshold the
            // remainder simply stays in the ledger (it persists by design)
            // and is drawn at the next liquid settlement touch.
            if (owed - drawn > SERVICING_EXIT_DUST) {
                _requestExitsForDeficit(owed - drawn);
            }
        }
    }

    function _collectAllServicing() internal {
        // One vault-level ledger: a single draw, attributed to no claim
        // (loanId sentinel type(uint256).max in the event).
        _collectServicing(type(uint256).max);
    }

    /// @dev Percentage fee, rounded up to the smallest unit (protocol-favorable dust,
    ///      consistent with the interest rounding rule).
    function _bpsCeil(uint256 amount, uint256 bps) internal pure returns (uint256) {
        if (amount == 0 || bps == 0) return 0;
        return Math.ceilDiv(amount * bps, BPS);
    }

    function _maybeClearPendingCall() internal {
        if (pendingCall.active && debtOf(pendingCall.loanId) == 0) {
            uint256 loanId = pendingCall.loanId;
            emit CallSatisfied(loanId);
            delete pendingCall;
            // The claim was satisfied while surrendered: extinguish the
            // escrowed instrument.
            if (_ownerOf(loanId + 1) == address(this)) _burn(loanId + 1);
        }
    }

    /// @notice The currently senior active claim: lowest priority number;
    ///         ties (impossible since the haircut's removal — priorities are
    ///         unique per acceptance) break by creation order.
    function seniorLoanId() public view returns (uint256 id, bool found) {
        uint256 best = type(uint256).max;
        for (uint256 i = 0; i < loans.length; i++) {
            if (loans[i].status == LoanStatus.Active && loans[i].priority < best) {
                best = loans[i].priority;
                id = i;
                found = true;
            }
        }
    }

    // ------------------------------------------------------------- repayments

    /// @notice Direct token repayment of ANY claim (PROTOCOL §4): the loan-token
    ///         payment is externally funded by the borrower and goes WHOLE to
    ///         the claim's CURRENT HOLDER — servicing is never netted out of
    ///         it. The claim's accrued servicing is settled in the same
    ///         transaction by drawing ETH from the borrower's collateral (the
    ///         named exception; see _collectServicing). There is NO repayment
    ///         fee (clean stack, Dec 26, 2026): repaying costs nothing beyond
    ///         the debt itself and the accrued servicing.
    /// @param debtAmount Amount applied to the claim; servicing is drawn from
    ///        collateral in ETH, never netted out of the payment.
    function repayDirect(uint256 loanId, uint256 debtAmount) external onlyBorrower nonReentrant {
        Loan storage l = loans[loanId];
        require(l.status == LoanStatus.Active, LoanNotActive());
        uint256 servicing = _collectServicing(loanId);
        _accrue(loanId);
        uint256 due = l.principal + l.accruedInterest;
        uint256 pay = debtAmount > due ? due : debtAmount;
        require(pay > 0, NothingToPay());
        // Panel fix #9c (Dec 27, 2026): cache the payee BEFORE _settle —
        // settling a pending claim clears the pending call and burns the
        // escrowed NFT inside _settle, after which payeeOf would resolve
        // ownerOf on a burned token and revert, bricking the repayment.
        address payee = payeeOf(loanId);
        uint256 applied = _settle(loanId, pay);
        IERC20(l.token).safeTransferFrom(borrower, payee, applied);
        emit DirectRepayment(loanId, borrower, applied, servicing, l.status == LoanStatus.Repaid);
    }

    /// @notice Collateral-funded repayment: targets ONLY the currently senior
    ///         claim (PROTOCOL §5) and pays its current holder. Acquires exactly
    ///         the claim amount through the swap adapter as an exact-output swap
    ///         bounded by `maxEthIn` — the senior claim's accrued servicing is
    ///         drawn in ETH from collateral first (the named exception; see
    ///         _collectServicing). There is NO repayment fee (clean
    ///         stack, Dec 26, 2026).
    function repayCollateral(uint256 debtAmount, uint256 maxEthIn) external onlyBorrower nonReentrant {
        (uint256 sid, bool found) = seniorLoanId();
        require(found, NoActiveLoan());
        Loan storage l = loans[sid];
        uint256 servicing = _collectServicing(sid);
        _accrue(sid);
        uint256 due = l.principal + l.accruedInterest;
        uint256 pay = debtAmount > due ? due : debtAmount;
        require(pay > 0, NothingToPay());
        uint256 ethNeeded = swapAdapter.quoteEthForExactTokens(l.token, pay);
        require(ethNeeded <= maxEthIn, ExceedsMaxEthInput());
        require(ethNeeded <= liquidEth(), InsufficientLiquidEth());
        // WF-C: ethSpent is the vault's measured balance delta, not the
        // adapter's returned value (see _waterfallStep).
        uint256 ethBeforeSwap = address(this).balance;
        swapAdapter.swapExactEthForTokens{value: ethNeeded}(l.token, pay, maxEthIn);
        uint256 ethSpent = ethBeforeSwap - address(this).balance;
        address payee = payeeOf(sid); // cached before _settle (panel fix #9c)
        uint256 applied = _settle(sid, pay);
        IERC20(l.token).safeTransfer(payee, applied);
        emit CollateralRepayment(sid, borrower, applied, servicing, ethSpent, l.status == LoanStatus.Repaid);
    }

    // ---------------------------------------------------------------- staking

    /// @notice Allocate liquid ETH to a validator-sized staking position.
    /// @dev Blocked while a call is pending (README); allowed during the lockout.
    function stake(uint256 amount) external onlyBorrower nonReentrant {
        require(!pendingCall.active, PendingCallBlocksStaking());
        require(amount <= liquidEth(), InsufficientLiquidEth());
        uint256 positionId = stakingManager.stake{value: amount}(amount);
        emit Staked(amount, positionId);
    }

    /// @notice Borrower may request validator exits at any time (PROTOCOL §9).
    function requestStakeExit(uint256 positionId) external onlyBorrower {
        stakingManager.requestExit(positionId);
        emit StakeExitRequested(positionId);
    }

    function completeStakeExit(uint256 positionId) external onlyBorrower nonReentrant {
        _accrueServicing(); // checkpoint on the pre-exit balance before rewards land
        (uint256 principalPaid, uint256 rewards) = stakingManager.completeExit(positionId);
        uint256 spread = _forwardSpread(rewards);
        emit StakeExitCompleted(positionId, principalPaid, rewards, spread);
    }

    /// @dev Skim the staking spread (a % of rewards ONLY — never of principal)
    ///      to the single fee recipient. A failed forward never bricks the exit
    ///      or a pending call: the ETH stays in the vault as collateral and the
    ///      failure is emitted.
    function _forwardSpread(uint256 rewards) internal returns (uint256 spread) {
        spread = _bpsCeil(rewards, stakingSpreadBps);
        if (spread == 0) return 0;
        (bool ok,) = feeRecipient.call{value: spread}("");
        if (!ok) emit FeeForwardFailed(feeRecipient, spread);
    }

    // ------------------------------------------------------- calls / waterfall

    /// @notice THERE IS NO CALL FUNCTION. Enforcement is exercised by
    ///         SURRENDERING the claim NFT to this contract: the holder
    ///         safe-transfers the claim token here, and `onERC721Received`
    ///         runs the enforcement waterfall in the same transaction.
    ///         Presenting the instrument IS the call — and before the lockout
    ///         expires the contract REFUSES receipt, so the instrument
    ///         physically cannot be presented early.
    /// @dev The surrender amount rides in the transfer's data field:
    ///      empty data or abi.encode(0) = the full claim;
    ///      abi.encode(amount) = a partial surrender of `amount`;
    ///      abi.encode(amount, maxEthTotal) additionally bounds the ETH the
    ///      waterfall may spend (per-call safeguard, PROTOCOL §6).
    ///      The surrendered token is burned
    ///      if the claim is extinguished, returned to the surrendering holder
    ///      if a balance remains, or held in escrow while a call pends
    ///      against staking exits. The surrendering holder pays NOTHING on
    ///      top: there is no enforcement fee (clean stack, Dec 26, 2026), so
    ///      surrender needs no token approvals or extra funds from the holder.
    /// @dev ZERO-RECOVERY GATE (owner-directed, Dec 27, 2026): a surrender
    ///      executes only if the surrendering holder would recover MORE THAN
    ///      ZERO from the waterfall. If the collateral covers only the
    ///      seniors (or less) — the caller would get nothing — receipt is
    ///      REFUSED with `SurrenderRecoversNothing`: the claim stays with
    ///      the holder, no collateral is sold, no other position is touched
    ///      and no shortfall is recorded. Any recovery above zero, however
    ///      partial, remains callable. There is NO full-payment gate.
    function onERC721Received(address operator, address from, uint256 tokenId, bytes calldata data)
        external
        nonReentrant
        returns (bytes4)
    {
        require(msg.sender == address(this), NotAClaimSurrender());
        // WF-A (Dec 27, 2026): surrender is strictly HOLDER-initiated. An
        // approvalForAll operator (e.g. a marketplace) must not be able to
        // safe-transfer someone else's claim in here and force a surrender
        // or write-off the holder never initiated — receipt is refused
        // unless the transfer's operator IS the holder surrendering it.
        require(operator == from, SurrenderNotHolderInitiated());
        require(!pendingCall.active, CallAlreadyPending());
        uint256 loanId = tokenId - 1;
        Loan storage l = loans[loanId];
        require(l.status == LoanStatus.Active, ClaimNotActive());
        // PER-LOAN LOCKOUT (owner-directed, Dec 26, 2026): surrender
        // eligibility is governed by THIS claim's own unlock time — the
        // lockout years the borrower posted on the offer it was funded
        // under. There is no vault-wide clock. (Being PAID by another
        // claim's surrender was never gated and is not gated now: the
        // waterfall pays seniors regardless of their own unlock times.)
        require(block.timestamp >= l.unlockTime, LoanLockoutActive());
        _accrueServicing(); // checkpoint before the waterfall spends collateral
        uint256 debt = debtOf(loanId);
        if (debt == 0) {
            _burn(tokenId); // presenting a settled instrument extinguishes it
            return this.onERC721Received.selector;
        }
        uint256 amount;
        uint256 maxEthTotal = type(uint256).max;
        if (data.length >= 64) (amount, maxEthTotal) = abi.decode(data, (uint256, uint256));
        else if (data.length >= 32) amount = abi.decode(data, (uint256));
        bool full = amount == 0;
        uint256 req = full ? debt : amount;
        require(req <= debt, SurrenderExceedsClaim());

        (uint256[] memory ids, uint256[] memory pays, uint256 totalQuote) = _planWaterfall(loanId, req);
        if (liquidEth() >= totalQuote) {
            // Paid in full by construction: the caller's recovery is `req`,
            // which is > 0 — the zero-recovery gate below cannot bind.
            require(totalQuote <= maxEthTotal, ExceedsMaxEth());
            uint256 callerApplied = _executeWaterfall(ids, pays, from, loanId, maxEthTotal);
            // Panel fix #6 postcondition (see the shortfall branch): the
            // gate is the caller LEG's actual receipt, measured, not
            // projected — and (Wonder Full H-3 fix) the leg's own settled
            // amount, not the holder's wallet delta.
            _requireCallerReceived(callerApplied);
            emit CallExecuted(loanId, from, totalQuote);
            _settleSurrenderedToken(loanId, from);
        } else if (stakingManager.totalLockedPrincipal() > 0) {
            // ZERO-RECOVERY GATE — pending path (owner-directed, Dec 27,
            // 2026): refuse BEFORE escrow if the math already proves the
            // caller would recover nothing. Eventual collateral is bounded
            // below by liquid ETH plus all staking principal (Active +
            // Exiting positions return their principal; rewards only add),
            // so if even that cannot get past the senior claims, the
            // caller's payout is provably zero and the surrender is refused
            // outright — the token is never escrowed. If the bound leaves
            // the caller something, the call pends as before and
            // `executePendingCall` re-applies the gate at completion time
            // with then-current numbers.
            require(
                _callerRecoveryTokens(ids, pays, liquidEth() + stakingManager.totalLockedPrincipal(), maxEthTotal) > 0,
                SurrenderRecoversNothing()
            );
            // Panel fix #1: the holder's cap is STORED with the call — the
            // executor of a pending call supplies no cap of their own.
            pendingCall = PendingCall({
                active: true,
                loanId: loanId,
                amount: req,
                full: full,
                surrenderedBy: from,
                maxEthTotal: maxEthTotal
            });
            _requestExitsForDeficit(totalQuote - liquidEth());
            emit CallPending(loanId, from, req, full);
            // The token stays in this contract's custody until execution.
        } else {
            // ZERO-RECOVERY GATE (owner-directed, Dec 27, 2026): a surrender
            // executes only if the surrendering holder would recover MORE
            // THAN ZERO from the waterfall. If the collateral covers only
            // the seniors (or less), receipt is REFUSED — the claim stays
            // with the holder, no collateral is sold, no position is
            // touched, no shortfall is recorded. Any recovery above zero,
            // however partial, remains callable and settles exactly as
            // before (shortfall recording included).
            require(_callerRecoveryTokens(ids, pays, liquidEth(), maxEthTotal) > 0, SurrenderRecoversNothing());
            uint256 ethBefore = liquidEth();
            // Panel fix #6 (Dec 27, 2026): the gate is a final POSTCONDITION
            // on the caller's actual token receipt — the projection above
            // is only a pre-check. Settlement can still deliver zero (a
            // dust exact-input leg buying zero units, sequential swaps
            // moving the price): if the caller actually received nothing,
            // the WHOLE surrender reverts — claim, seniors and collateral
            // all untouched, no write-off recorded.
            uint256 callerApplied = _settleShortfall(ids, pays, maxEthTotal, from, loanId);
            _requireCallerReceived(callerApplied);
            emit CallExecuted(loanId, from, ethBefore - liquidEth());
            _settleSurrenderedToken(loanId, from);
        }
        return this.onERC721Received.selector;
    }

    /// @dev Panel fix #6's binding gate, as corrected by the Wonder Full
    ///      review (H-3, Dec 28, 2026): the gate is the CALLER LEG's own
    ///      settled amount — what the surrendering claim's own waterfall
    ///      step actually paid its holder, returned by
    ///      `_executeWaterfall` / `_settleShortfall`. The previous form
    ///      compared the holder's whole wallet balance across settlement,
    ///      so a holder who ALSO held a senior claim in the same token
    ///      was credited by their senior leg in the same transaction and
    ///      the gate passed even when the surrendered leg itself
    ///      recovered exactly zero (dust exact-input leg, sequential
    ///      price movement) — the surrender then settled terminally on a
    ///      recovery that never happened. `_payClaim` transfers exactly
    ///      the settled amount and reverts if the transfer fails, so a
    ///      positive leg amount IS the caller's actual receipt.
    function _requireCallerReceived(uint256 callerApplied) internal pure {
        require(callerApplied > 0, SurrenderRecoversNothing());
    }

    /// @dev After a surrender executes: burn the instrument if its claim is
    ///      extinguished; return it to the surrendering holder if a balance
    ///      remains. The return leg is a plain protocol transfer.
    function _settleSurrenderedToken(uint256 loanId, address surrenderedBy) internal {
        uint256 tokenId = loanId + 1;
        if (debtOf(loanId) == 0) {
            // May already have been burned by `_maybeClearPendingCall` when
            // the settlement zeroed the claim mid-waterfall.
            if (_ownerOf(tokenId) == address(this)) _burn(tokenId);
        } else {
            _transfer(address(this), surrenderedBy, tokenId);
        }
    }

    /// @notice Complete a call that pended against staking exits, once the
    ///         exits have landed (callable by anyone — it can only complete a
    ///         surrender already made; it cannot initiate enforcement). The
    ///         waterfall runs exactly as if it had run in the surrender
    ///         transaction — no enforcement fee, as everywhere (clean stack).
    /// @dev Panel fix #1 (Dec 27, 2026): the ETH spend cap is the one the
    ///      SURRENDERING HOLDER set at filing, stored in `pendingCall` —
    ///      the executor supplies none. (The legacy parameter is retained
    ///      for ABI compatibility and is IGNORED.) Budget exhaustion
    ///      reverts and leaves the call pending; it is never treated as
    ///      collateral exhaustion and never triggers a write-off.
    function executePendingCall(uint256) external nonReentrant {
        require(pendingCall.active, NoPendingCall());
        _accrueServicing(); // checkpoint before exits sweep / waterfall spends
        _sweepMaturedExits();
        uint256 loanId = pendingCall.loanId;
        address surrenderedBy = pendingCall.surrenderedBy;
        uint256 maxEthTotal = pendingCall.maxEthTotal; // the holder's stored cap
        if (debtOf(loanId) == 0) {
            delete pendingCall;
            if (_ownerOf(loanId + 1) == address(this)) _burn(loanId + 1);
            return;
        }
        // Never declare collateral exhausted while a matured exit is still
        // recoverable in the staking manager (PROTOCOL acceptance gate).
        require(!stakingManager.hasMaturedUncompletedExits(), ExitCompletionFailed());
        uint256 req = pendingCall.full ? debtOf(loanId) : Math.min(pendingCall.amount, debtOf(loanId));
        (uint256[] memory ids, uint256[] memory pays, uint256 totalQuote) = _planWaterfall(loanId, req);
        Loan storage l = loans[loanId];
        if (liquidEth() >= totalQuote) {
            require(totalQuote <= maxEthTotal, ExceedsMaxEth());
            uint256 callerApplied = _executeWaterfall(ids, pays, surrenderedBy, loanId, maxEthTotal);
            _requireCallerReceived(callerApplied);
            delete pendingCall;
            emit CallExecuted(loanId, surrenderedBy, totalQuote);
            _settleSurrenderedToken(loanId, surrenderedBy);
        } else if (stakingManager.hasActivePositions()) {
            _requestExitsForDeficit(totalQuote - liquidEth());
        } else if (stakingManager.hasUnmaturedExits()) {
            revert ExitsStillPending();
        } else if (_callerRecoveryTokens(ids, pays, liquidEth(), maxEthTotal) == 0) {
            // ZERO-RECOVERY GATE at completion + panel fix #9a (Dec 27,
            // 2026): recovery has fallen to zero since the surrender
            // pended, so the call can never execute — but it must not
            // HOSTAGE the single pending slot either. The call is cleared
            // and the escrowed instrument returned to the surrendering
            // holder, exactly as a holder cancellation would leave things
            // (exits already requested are not rewound). Nothing settles,
            // no collateral is sold, no shortfall is recorded.
            delete pendingCall;
            emit CallCancelled(loanId, surrenderedBy);
            if (_ownerOf(loanId + 1) == address(this)) _transfer(address(this), surrenderedBy, loanId + 1);
        } else {
            uint256 ethBefore = liquidEth();
            // Panel fix #6 postcondition, as in `onERC721Received`: if the
            // caller ACTUALLY receives zero from settlement, the whole
            // execution reverts — the call stays pending (panel fix #1:
            // never a write-off on a failed execution), and the holder may
            // cancel or retry if prices recover.
            uint256 callerApplied = _settleShortfall(ids, pays, maxEthTotal, surrenderedBy, loanId);
            _requireCallerReceived(callerApplied);
            delete pendingCall;
            emit CallExecuted(loanId, surrenderedBy, ethBefore - liquidEth());
            _settleSurrenderedToken(loanId, surrenderedBy);
        }
    }

    /// @notice The surrendering holder may cancel its pending call; the
    ///         escrowed claim NFT is returned. Exits already requested are
    ///         NOT rewound (README).
    function cancelPendingCall() external {
        require(pendingCall.active, NoPendingCall());
        require(msg.sender == pendingCall.surrenderedBy, OnlyTheCaller());
        uint256 loanId = pendingCall.loanId;
        emit CallCancelled(loanId, msg.sender);
        delete pendingCall;
        if (_ownerOf(loanId + 1) == address(this)) _transfer(address(this), msg.sender, loanId + 1);
    }

    /// @dev Waterfall plan: every active claim senior to the caller, in full —
    ///      seniority is (priority, creation order) — then the caller's
    ///      requested amount. Claims junior to the caller are never in the plan.
    /// @dev NOT `view`: adapter quotes are non-view calls (the canonical
    ///      QuoterV2 quote functions write state; see ISwapAdapter). The plan
    ///      itself changes no protocol state — it only reads claims and sums
    ///      the per-step quotes the aggregate `maxEthTotal` check needs.
    function _planWaterfall(uint256 callerLoanId, uint256 callerReq)
        internal
        returns (uint256[] memory ids, uint256[] memory pays, uint256 totalQuote)
    {
        uint256 callerPriority = loans[callerLoanId].priority;
        uint256 count;
        for (uint256 p = 1; p <= callerPriority; p++) {
            for (uint256 i = 0; i < loans.length; i++) {
                if (loans[i].status != LoanStatus.Active || loans[i].priority != p) continue;
                if (p == callerPriority && i >= callerLoanId) continue;
                count++;
            }
        }
        ids = new uint256[](count + 1);
        pays = new uint256[](count + 1);
        uint256 n;
        for (uint256 p = 1; p <= callerPriority; p++) {
            for (uint256 i = 0; i < loans.length; i++) {
                if (loans[i].status != LoanStatus.Active || loans[i].priority != p) continue;
                if (p == callerPriority && i >= callerLoanId) continue;
                ids[n] = i;
                pays[n] = debtOf(i);
                totalQuote += swapAdapter.quoteEthForExactTokens(loans[i].token, pays[n]);
                n++;
            }
        }
        ids[n] = callerLoanId;
        pays[n] = callerReq;
        totalQuote += swapAdapter.quoteEthForExactTokens(loans[callerLoanId].token, callerReq);
    }

    /// @dev Zero-recovery projection for the surrender gate, in TOKEN
    ///      units (panel fix #6, Dec 27, 2026): the caller's projected
    ///      token receipt — the ETH budget remaining for the CALLER's own
    ///      waterfall step after every senior step is paid in full, given
    ///      `availableEth` of collateral and the caller's `spendCap`
    ///      (maxEthTotal), converted through the adapter's exact-input
    ///      quote. The caller is always the LAST plan entry. Projecting in
    ///      ETH was the defect: a positive ETH remainder can still buy
    ///      zero token units. If the remaining budget covers the caller's
    ///      step in full, the projection is the requested amount itself
    ///      (the exact-output leg delivers it by construction). This
    ///      projection is a PRE-CHECK only — the binding gate is the
    ///      postcondition on the caller's actual receipt after settlement
    ///      (see `onERC721Received` / `executePendingCall`). NOT `view`:
    ///      adapter quotes are non-view calls (see `_planWaterfall`).
    function _callerRecoveryTokens(
        uint256[] memory ids,
        uint256[] memory pays,
        uint256 availableEth,
        uint256 spendCap
    ) internal returns (uint256) {
        uint256 budget = Math.min(availableEth, spendCap);
        for (uint256 k = 0; k + 1 < ids.length; k++) {
            uint256 ethNeeded = swapAdapter.quoteEthForExactTokens(loans[ids[k]].token, pays[k]);
            if (budget < ethNeeded) return 0;
            budget -= ethNeeded;
        }
        if (budget == 0) return 0;
        uint256 callerId = ids[ids.length - 1];
        uint256 callerQuote = swapAdapter.quoteEthForExactTokens(loans[callerId].token, pays[ids.length - 1]);
        if (budget >= callerQuote) return pays[ids.length - 1];
        return swapAdapter.quoteTokensForExactEth(loans[callerId].token, budget);
    }

    /// @dev One waterfall step: acquire exactly the claim amount, settle the claim
    ///      in full, and pay the claim's CURRENT HOLDER the full amount. There
    ///      is NO enforcement fee (clean stack, Dec 26, 2026): the protocol
    ///      takes no cut of recoveries, and the surrendering holder pays
    ///      nothing on top. Creditors are never netted; collateral buys claim
    ///      amounts only.
    /// @dev Payee for a claim inside a surrender-driven waterfall: the
    ///      surrendered claim's token sits in this contract's custody, so its
    ///      payee is the surrendering holder; every other claim pays its
    ///      current holder as usual.
    function _surrenderPayee(uint256 id, uint256 surrenderedId, address surrenderedBy) internal view returns (address) {
        return id == surrenderedId ? surrenderedBy : holderOf(id);
    }

    /// @dev No per-step re-quote here: `_planWaterfall` already quoted every
    ///      step for the aggregate `maxEthTotal` check, and a same-transaction
    ///      re-quote reads identical state — it buys nothing the router's
    ///      `amountInMaximum` doesn't already enforce, at a full simulated
    ///      swap of gas per step. Instead the step is funded with the
    ///      REMAINING waterfall budget (capped at liquid ETH) as both the
    ///      value sent and the swap's maximum input; the adapter refunds the
    ///      unspent remainder in the same transaction, and the step returns
    ///      the ETH actually spent so the budget decrements by reality, not
    ///      by a stale quote. Sequential steps move the pool price, so a
    ///      later step may legitimately cost more than its plan-time quote;
    ///      the shared remaining budget absorbs that, and if the budget truly
    ///      runs out the router reverts the surrender (the holder retries
    ///      with a higher `maxEthTotal`) rather than overspending it.
    /// @dev Pay one waterfall claim, catching a failing token transfer
    ///      (panel fix #9d MITIGATION ONLY, Dec 27, 2026): if the payee's
    ///      token refuses the payment (e.g. the holder is blacklisted by
    ///      the token issuer), the surrender aborts with a named error
    ///      and the whole transaction reverts — the blocked claim is left
    ///      un-settled and Active and no step's effects persist. This
    ///      does NOT unfreeze junior surrenders behind a blocked senior:
    ///      deferring a senior's payment would change the waterfall's
    ///      seniority rule, which is an OWNER-DECISION item (see
    ///      REALITY.md). The low-level call keeps return-value semantics
    ///      equivalent to SafeERC20 (success + empty-or-true return).
    function _payClaim(uint256 id, address holder, uint256 applied) internal {
        Loan storage l = loans[id];
        (bool ok, bytes memory ret) =
            address(l.token).call(abi.encodeWithSelector(IERC20.transfer.selector, holder, applied));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), ClaimPaymentFailed(id));
    }

    function _waterfallStep(uint256 id, uint256 pay, address surrenderedBy, uint256 surrenderedId, uint256 budget)
        internal
        returns (uint256 ethSpent, uint256 applied)
    {
        Loan storage l = loans[id];
        uint256 value = Math.min(budget, liquidEth());
        // WF-C (Dec 27, 2026): the step's ETH spend is measured from the
        // vault's OWN balance delta across the adapter call — never from
        // the adapter's returned value. An adapter that understates its
        // spend (or keeps the change) can no longer inflate the remaining
        // waterfall budget; the budget decrements by reality.
        uint256 ethBefore = address(this).balance;
        swapAdapter.swapExactEthForTokens{value: value}(l.token, pay, value);
        ethSpent = ethBefore - address(this).balance;
        _accrue(id);
        // Cache the payee BEFORE _settle (panel fix #9c pattern, extended
        // Dec 28, 2026): a step that settles the claim in full now burns
        // its NFT inside _settle, after which holderOf would revert.
        address holder = _surrenderPayee(id, surrenderedId, surrenderedBy);
        applied = _settle(id, pay);
        _payClaim(id, holder, applied);
        emit ClaimPaid(id, borrower, holder, applied, ethSpent, l.status == LoanStatus.Repaid);
    }

    /// @dev Returns the CALLER LEG's own settled amount (Wonder Full fix,
    ///      Dec 28, 2026 — review H-3): the zero-recovery gate binds on
    ///      what the surrendering claim's own step actually paid its
    ///      holder, never on the holder's wallet delta (see the gate in
    ///      `onERC721Received`).
    function _executeWaterfall(
        uint256[] memory ids,
        uint256[] memory pays,
        address surrenderedBy,
        uint256 surrenderedId,
        uint256 maxEthTotal
    ) internal returns (uint256 callerApplied) {
        uint256 budget = maxEthTotal;
        for (uint256 k = 0; k < ids.length; k++) {
            (uint256 ethSpent, uint256 applied) = _waterfallStep(ids[k], pays[k], surrenderedBy, surrenderedId, budget);
            if (ids[k] == surrenderedId) callerApplied = applied;
            budget -= ethSpent;
        }
    }

    /// @dev Terminal settlement when collateral cannot cover the waterfall: pay
    ///      steps in order while ETH lasts (the last affordable step may be
    ///      partial, bought exact-input), then write down the unpaid remainder
    ///      of every attempted claim as a recorded, non-recourse lender loss.
    ///      Claims junior to the caller are untouched and keep their priority
    ///      (documented in REALITY.md). No enforcement fee is taken on amounts
    ///      recovered here either (clean stack, Dec 26, 2026).
    /// @dev Returns the CALLER LEG's own settled amount (Wonder Full fix,
    ///      Dec 28, 2026 — review H-3), exactly as `_executeWaterfall`
    ///      does: the amount the surrendering claim's own step paid its
    ///      holder (0 when its step was never reached or bought nothing).
    function _settleShortfall(
        uint256[] memory ids,
        uint256[] memory pays,
        uint256 spendCap,
        address surrenderedBy,
        uint256 surrenderedId
    ) internal returns (uint256 callerApplied) {
        uint256 spent;
        for (uint256 k = 0; k < ids.length; k++) {
            uint256 id = ids[k];
            Loan storage l = loans[id];
            uint256 budget = Math.min(liquidEth(), spendCap - spent);
            uint256 ethNeeded = swapAdapter.quoteEthForExactTokens(l.token, pays[k]);
            if (budget >= ethNeeded && ethNeeded > 0) {
                swapAdapter.swapExactEthForTokens{value: ethNeeded}(l.token, pays[k], ethNeeded);
                spent += ethNeeded;
                _accrue(id);
                // Payee cached before _settle: a full step burns the
                // claim NFT inside _settle (Dec 28, 2026).
                address holder = _surrenderPayee(id, surrenderedId, surrenderedBy);
                uint256 applied = _settle(id, pays[k]);
                if (id == surrenderedId) callerApplied = applied;
                _payClaim(id, holder, applied);
                emit ClaimPaid(id, borrower, holder, applied, ethNeeded, l.status == LoanStatus.Repaid);
            } else {
                uint256 appliedHere;
                if (budget > 0) {
                    uint256 tokensOut = swapAdapter.swapExactInputEthForTokens{value: budget}(l.token);
                    spent += budget;
                    if (tokensOut > 0) {
                        _accrue(id);
                        // Payee cached before _settle (burn-on-repayment,
                        // Dec 28, 2026): if the partial buy happens to
                        // cover the claim in full, its NFT burns inside
                        // _settle and holderOf would revert after it.
                        address holder = _surrenderPayee(id, surrenderedId, surrenderedBy);
                        appliedHere = _settle(id, tokensOut);
                        if (id == surrenderedId) callerApplied = appliedHere;
                        _payClaim(id, holder, appliedHere);
                        emit ClaimPaid(id, borrower, holder, appliedHere, budget, l.status == LoanStatus.Repaid);
                    }
                }
                // Write off the unpaid remainder of this and every later
                // attempted claim — with one correction (panel fix #5,
                // Dec 27, 2026): the SURRENDERING claim is written down by
                // only its surrendered slice (the requested amount less
                // what it just recovered). The unsurrendered remainder of
                // a partially surrendered claim keeps its debt and its
                // rank, exactly as in the liquid path — it is NOT
                // extinguished by someone else's shortfall arithmetic.
                // Senior steps the waterfall attempted in full keep the
                // full write-off, as before.
                for (uint256 j = k; j < ids.length; j++) {
                    if (ids[j] == surrenderedId) {
                        uint256 recovered = j == k ? appliedHere : 0;
                        _writeOffSlice(ids[j], pays[j] > recovered ? pays[j] - recovered : 0);
                    } else {
                        _writeOff(ids[j]);
                    }
                }
                return callerApplied;
            }
        }
    }

    /// @dev Panel fix #5 (Dec 27, 2026): write down ONLY `amount` of a
    ///      claim (interest-first, mirroring `_settle`'s application
    ///      order), recording that
    ///      amount as a non-recourse shortfall. The claim stays Active
    ///      with its remaining debt and its rank unless the slice was its
    ///      whole remaining debt, in which case it resolves exactly as a
    ///      full write-off does. Used for the surrendering claim in a
    ///      shortfall settlement, whose unsurrendered remainder is not
    ///      the waterfall's to extinguish.
    function _writeOffSlice(uint256 loanId, uint256 amount) internal {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active || amount == 0) return;
        _accrue(loanId);
        uint256 remaining = l.principal + l.accruedInterest;
        uint256 amt = amount > remaining ? remaining : amount;
        if (amt == 0) return;
        uint256 toInterest = amt > l.accruedInterest ? l.accruedInterest : amt;
        l.accruedInterest -= toInterest;
        uint256 toPrincipal = amt - toInterest;
        if (toPrincipal > 0) {
            l.principal -= toPrincipal;
        }
        l.shortfall += amt;
        totalShortfall += amt;
        if (l.principal == 0 && l.accruedInterest == 0) {
            l.status = LoanStatus.ResolvedUnrecovered;
            loansShorted += 1;
            // BURN-ON-SETTLEMENT (owner-directed, Dec 28, 2026 — extends
            // burn-on-repayment): a settled loan leaves NO claim NFT,
            // whether it settled by full payment or by write-off. The
            // loss record lives in loan state + ShortfallRecorded, not
            // in a lingering token. Idempotent; in the surrender flow
            // the token is in this contract's custody here and
            // `_settleSurrenderedToken` tolerates its absence.
            _burnClaim(loanId);
        }
        emit ShortfallRecorded(loanId, borrower, amt);
    }

    function _writeOff(uint256 loanId) internal {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return;
        _accrue(loanId);
        uint256 remaining = l.principal + l.accruedInterest;
        if (remaining == 0) {
            l.status = LoanStatus.Repaid;
            _burnClaim(loanId); // zeroed outstanding resolves as Repaid: burn (Dec 28, 2026)
            return;
        }
        l.shortfall = remaining;
        l.principal = 0;
        l.accruedInterest = 0;
        // If this was the last active loan, vault-level servicing stops
        // accruing from here (accrual is gated on an active loan); the
        // borrower's accrued servicing ledger survives the write-off:
        // it is the borrower's own obligation to the fee recipient, drawn
        // from collateral at the borrower's next withdrawal/renewal.
        l.status = LoanStatus.ResolvedUnrecovered;
        loansShorted += 1;
        totalShortfall += remaining;
        // BURN-ON-SETTLEMENT (owner-directed, Dec 28, 2026 — supersedes
        // the burn job's boundary call): a written-off claim's NFT burns
        // in the same transaction, whoever holds it — including a
        // NON-caller senior written off by the full-shortfall step,
        // whose holder never surrendered anything. A claim NFT exists
        // exactly while its loan has outstanding balance; the loss
        // record lives in loan state + the ShortfallRecorded event.
        _burnClaim(loanId);
        emit ShortfallRecorded(loanId, borrower, remaining);
    }

    function _requestExitsForDeficit(uint256 deficitEth) internal {
        uint256 covered;
        uint256 n = stakingManager.positionCount();
        for (uint256 i = 0; i < n && covered < deficitEth; i++) {
            (uint256 principal,, IStakingManager.PositionState state,) = stakingManager.getPosition(i);
            if (state == IStakingManager.PositionState.Active) {
                stakingManager.requestExit(i);
                covered += principal;
            }
        }
    }

    function _sweepMaturedExits() internal {
        uint256 n = stakingManager.positionCount();
        for (uint256 i = 0; i < n; i++) {
            if (stakingManager.exitReady(i)) {
                try stakingManager.completeExit(i) returns (uint256 principalPaid, uint256 rewards) {
                    uint256 spread = _forwardSpread(rewards);
                    emit StakeExitCompleted(i, principalPaid, rewards, spread);
                } catch {}
            }
        }
    }

    // ---------------------------------------------------------------- renewal

    /// @notice Debt-free renewal (PROTOCOL §7): closes all unfunded offers from
    ///         the current period by advancing the epoch. SEMANTICS CHANGED
    ///         (Dec 26, 2026): with per-loan lockout clocks there is no vault
    ///         clock to restart — renewal no longer extends any protection;
    ///         each claim's unlock time is fixed at its funding. Staked ETH
    ///         must be exited and resolved first if any claim existed; with
    ///         zero debt, staking may continue across renewal only if no
    ///         position is mid-exit — v1 keeps it simple and requires no
    ///         locked stake at renewal. Accrued servicing is drawn
    ///         automatically first.
    function renewProtectionPeriod() external onlyBorrower nonReentrant {
        _collectAllServicing();
        require(totalOutstandingDebt() == 0, OutstandingDebt());
        require(!pendingCall.active, PendingCallActive());
        require(stakingManager.totalLockedPrincipal() == 0, StakeStillLocked());
        epoch += 1;
        emit ProtectionRenewed(epoch);
    }

    // ------------------------------------------------------------ claim NFTs

    /// @notice On-chain claim terms: the essentials any holder or marketplace
    ///         needs, straight from contract storage.
    /// @dev Surrender entry points. A safe transfer of a claim token TO this
    ///      contract is a surrender: flag it so `_update` admits it, then the
    ///      receiver callback runs the waterfall — or reverts, refusing
    ///      receipt, before the lockout expires.
    function safeTransferFrom(address from, address to, uint256 tokenId, bytes memory data) public override {
        if (to == address(this)) {
            _inSurrender = true;
            super.safeTransferFrom(from, to, tokenId, data);
            _inSurrender = false;
        } else {
            super.safeTransferFrom(from, to, tokenId, data);
        }
    }

    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId);
        Loan storage l = loans[tokenId - 1];
        return string(
            abi.encodePacked(
                "data:application/json;utf8,{\"name\":\"Pristine Claim #",
                Strings.toString(tokenId),
                "\",\"vault\":\"",
                Strings.toHexString(address(this)),
                "\",\"currency\":\"",
                Strings.toHexString(l.token),
                "\",\"principal\":",
                Strings.toString(l.principal),
                ",\"rateBps\":",
                Strings.toString(l.rateBps),
                ",\"priority\":",
                Strings.toString(l.priority),
                ",\"fundedAt\":",
                Strings.toString(l.fundedAt),
                "}"
            )
        );
    }

    /// @dev OpenZeppelin's single transfer choke point. Its only protocol
    ///      job is the surrender gate: claims enter this contract ONLY by
    ///      surrender (safeTransferFrom, flagged); a plain transfer to the
    ///      contract is refused outright. Holder-to-holder transfers are
    ///      otherwise untouched — claims move whole, with their amount and
    ///      priority rank unchanged and no fee taken (owner-directed,
    ///      Dec 27, 2026: the transfer haircut is cut).
    function _update(address to, uint256 tokenId, address auth) internal override returns (address) {
        address from = _ownerOf(tokenId);
        // Claims enter this contract ONLY by surrender (safeTransferFrom,
        // flagged); a plain transfer to the contract is refused outright.
        if (to == address(this) && from != address(this) && !_inSurrender) {
            revert SurrenderViaSafeTransferOnly();
        }
        return super._update(to, tokenId, auth);
    }
}
