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
import {StakingManager} from "./StakingManager.sol";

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
///         - Transferring a claim HAIRCUTS it: the claim's outstanding balance
///           shrinks by the transfer fee (default 0.5%) and the shaved slice is
///           minted to the protocol fee recipient as its own claim at the SAME
///           priority rank. Total claims against the vault are unchanged by a
///           transfer; no cash moves at transfer time. Repeated transfers
///           compound the haircut — claims are sticky by design.
///         - A five-calendar-year (configurable) lender-enforcement lockout runs
///           from vault opening. Before it expires no lender can force a sale,
///           swap, transfer, or withdrawal. THERE IS NO CALL FUNCTION:
///           enforcement is exercised by SURRENDERING the claim NFT to this
///           contract (see `onERC721Received`) — presenting the instrument is
///           the call, and before the lockout ends the contract refuses
///           receipt, so the instrument cannot be presented early. On
///           surrender the waterfall settles every senior claim in full
///           first, then only the surrendering holder's requested amount;
///           juniors below are never paid by that surrender and keep their
///           claims. Surrender is redemption, not a transfer: no haircut.
///         - If liquid ETH cannot cover a surrender and stake is locked, the
///           call pends (the surrendered NFT is escrowed here): validator
///           exits are requested for the deficit, new staking is blocked
///           (new junior lending is not), and anyone may execute once exits land.
///         - If collateral is truly exhausted, unpaid waterfall claims are written
///           down as recorded lender losses. The borrower owes nothing further on
///           them (non-recourse by construction — the code is the enforceability
///           opinion; see REALITY.md and VERIFICATION.md).
///         - COLLATERAL INVARIANT (protocol-wide, owner-directed): no fee is ever
///           taken from the vault's ETH collateral. Origination and servicing are
///           paid by the borrower in the loan currency from the borrower's own
///           funds; the repayment fee is paid by the borrower on top; the
///           enforcement fee is paid by the calling claim holder on top of the
///           recovery, from the caller's own funds; the staking spread comes
///           only out of reward yield; the transfer fee is a claim haircut that
///           moves no cash at all. Collateral ETH moves only via borrower
///           deposits, waterfall payments to creditors, staking allocation/exit,
///           and debt-free withdrawal.
///         - Every fee executes automatically inside its triggering transaction —
///           no admin collection calls, no manual claiming, no off-chain steps.
contract PristineVault is ERC721, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint256 public constant YEAR = 365 days;
    /// @notice Production default: five calendar years (README). Tests pass shorter values.
    uint256 public constant DEFAULT_LOCKOUT = 5 * 365 days;

    // ------------------------------------------------------------- fee stack
    // Protocol fee policy (owner-directed, Dec 26, 2026): every fee starts at
    // its hard maximum — 0.5% across the board, staking spread 10% — and the
    // dial only turns DOWN. `setFeeParams` is a one-way ratchet: a fee can be
    // lowered (to zero) but can never be raised, not even back toward its
    // starting value. The MAX_* constants below are therefore both the
    // initial values and the permanent ceilings. ALL fees route to the single
    // `feeRecipient`. See REALITY.md.
    /// @notice Origination fee (bps of principal), paid by the borrower in the
    ///         loan currency from the borrower's own funds at acceptance.
    uint256 public originationFeeBps = 50; // 0.5%
    /// @notice Servicing fee (bps per year on outstanding principal), owed by
    ///         the borrower to the fee recipient; accrues on its own clock into
    ///         a per-claim ledger and is collected automatically inside the
    ///         borrower's repayment / withdrawal / renewal transactions. It is
    ///         never part of a lender's claim and never netted from collateral.
    uint256 public servicingFeeBps = 50; // 0.5%/yr
    /// @notice Voluntary repayment fee (bps of the amount repaid), paid by the
    ///         borrower on top, in the loan currency (README rule).
    uint256 public repaymentFeeBps = 50; // 0.5%
    /// @notice Enforcement fee (bps of amounts recovered through the waterfall),
    ///         paid by the CALLING claim holder on top of the recovery, from the
    ///         caller's own funds in each recovered claim's currency. Creditors
    ///         always receive their claims in full.
    uint256 public enforcementFeeBps = 50; // 0.5%
    /// @notice Staking spread (bps of staking REWARDS only — never principal).
    uint256 public stakingSpreadBps = 1_000; // 10%
    /// @notice Claim transfer haircut (bps of the claim's outstanding balance):
    ///         on every transfer the claim shrinks by this slice, which is
    ///         minted to the fee recipient as a fee claim at the same rank.
    uint256 public transferFeeBps = 50; // 0.5%

    uint256 public constant MAX_ORIGINATION_BPS = 50; // 0.5% — also the initial value
    uint256 public constant MAX_SERVICING_BPS = 50; // 0.5%/yr — also the initial value
    uint256 public constant MAX_REPAYMENT_BPS = 50; // 0.5% — also the initial value
    uint256 public constant MAX_ENFORCEMENT_BPS = 50; // 0.5% — also the initial value
    uint256 public constant MAX_STAKING_SPREAD_BPS = 1_000; // 10% — also the initial value
    uint256 public constant MAX_TRANSFER_FEE_BPS = 50; // 0.5% — also the initial value

    address public immutable borrower;
    /// @notice The protocol's SINGLE fee recipient: every fee, in every
    ///         currency, routes here. Owner-repointable (see setFeeRecipient).
    address public feeRecipient;
    /// @notice Configuration admin (the factory): token allowlist + fee params
    ///         ONLY. The admin cannot move funds, change loan terms, or call.
    address public immutable admin;
    ISwapAdapter public immutable swapAdapter;
    StakingManager public immutable stakingManager;
    uint256 public immutable lockoutDuration;

    uint256 public lockoutEnd;
    uint256 public epoch;
    uint256 public nextPriority = 1;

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
        uint256 accruedServicing; // servicing ledger owed by borrower to feeRecipient (NOT part of the claim)
        uint256 lastAccrual;
        uint256 rateBps;
        uint256 priority;
        LoanStatus status;
        uint256 shortfall; // recorded lender loss if ResolvedUnrecovered
        uint256 fundedAt;
    }

    struct Offer {
        address lender;
        address token;
        uint256 principal;
        uint256 rateBps;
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
    }

    Loan[] public loans;
    Offer[] public offers;
    PendingCall public pendingCall;

    /// @dev Set only while a claim token is mid-`safeTransferFrom` into this
    ///      contract, so `_update` can distinguish a surrender (allowed, and
    ///      never haircut) from a plain transfer to the contract (refused).
    bool private _inSurrender;

    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event TokenAllowed(address indexed token, bool allowed);
    event OfferProposed(uint256 indexed offerId, address indexed lender, address token, uint256 principal, uint256 rateBps, uint256 expiry);
    event OfferCancelled(uint256 indexed offerId);
    event OfferAccepted(uint256 indexed offerId, uint256 indexed loanId, uint256 priority);
    event DirectRepayment(uint256 indexed loanId, uint256 debtPaid, uint256 feePaid);
    event CollateralRepayment(uint256 indexed loanId, uint256 debtPaid, uint256 feePaid, uint256 ethSpent);
    event CallExecuted(uint256 indexed loanId, address indexed caller, uint256 ethSpent);
    event CallPending(uint256 indexed loanId, address indexed caller, uint256 amount, bool full);
    event CallCancelled(uint256 indexed loanId, address indexed caller);
    event CallSatisfied(uint256 indexed loanId);
    event ShortfallRecorded(uint256 indexed loanId, uint256 amount);
    event ProtectionRenewed(uint256 newLockoutEnd, uint256 newEpoch);
    event OriginationFeePaid(uint256 indexed loanId, address token, uint256 amount);
    event ServicingCollected(uint256 indexed loanId, address token, uint256 amount);
    event TransferHaircut(uint256 indexed sourceLoanId, uint256 indexed feeLoanId, uint256 amount);
    event ClaimPaid(uint256 indexed loanId, address indexed holder, uint256 amount);
    event Staked(uint256 amount, uint256 positionId);
    event StakeExitRequested(uint256 indexed positionId);
    event StakeExitCompleted(uint256 indexed positionId, uint256 principalPaid, uint256 rewardsPaid, uint256 spreadPaid);
    event FeeParamsUpdated(uint256 originationBps, uint256 servicingBps, uint256 repaymentBps, uint256 enforcementBps, uint256 stakingSpreadBps, uint256 transferBps);
    event FeeRecipientUpdated(address newRecipient);
    event FeeForwardFailed(address indexed recipient, uint256 amount);

    modifier onlyBorrower() {
        require(msg.sender == borrower, "vault: only borrower");
        _;
    }

    modifier onlyAdmin() {
        require(msg.sender == admin, "vault: only admin");
        _;
    }

    constructor(
        address borrower_,
        address feeRecipient_,
        address admin_,
        ISwapAdapter swapAdapter_,
        StakingManager stakingManager_,
        uint256 lockoutDuration_
    ) ERC721("Pristine Claim", "PCLM") {
        require(borrower_ != address(0) && feeRecipient_ != address(0), "vault: zero address");
        borrower = borrower_;
        feeRecipient = feeRecipient_;
        admin = admin_;
        swapAdapter = swapAdapter_;
        stakingManager = stakingManager_;
        lockoutDuration = lockoutDuration_;
        // Judgment call (documented in REALITY.md): the README states the lockout
        // begins at vault opening, so it starts at construction, not first loan.
        lockoutEnd = block.timestamp + lockoutDuration_;
        epoch = 0;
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
    function setFeeParams(
        uint256 originationBps,
        uint256 servicingBps,
        uint256 repaymentBps,
        uint256 enforcementBps,
        uint256 stakingSpreadBps_,
        uint256 transferBps
    ) external onlyAdmin {
        _ratchetFee(originationBps, originationFeeBps, MAX_ORIGINATION_BPS);
        _ratchetFee(servicingBps, servicingFeeBps, MAX_SERVICING_BPS);
        _ratchetFee(repaymentBps, repaymentFeeBps, MAX_REPAYMENT_BPS);
        _ratchetFee(enforcementBps, enforcementFeeBps, MAX_ENFORCEMENT_BPS);
        _ratchetFee(stakingSpreadBps_, stakingSpreadBps, MAX_STAKING_SPREAD_BPS);
        _ratchetFee(transferBps, transferFeeBps, MAX_TRANSFER_FEE_BPS);
        originationFeeBps = originationBps;
        servicingFeeBps = servicingBps;
        repaymentFeeBps = repaymentBps;
        enforcementFeeBps = enforcementBps;
        stakingSpreadBps = stakingSpreadBps_;
        transferFeeBps = transferBps;
        emit FeeParamsUpdated(originationBps, servicingBps, repaymentBps, enforcementBps, stakingSpreadBps_, transferBps);
    }

    /// @dev The fee ratchet, applied per fee: the new value must respect the
    ///      hard maximum AND the downward-only rule against the current value.
    function _ratchetFee(uint256 next, uint256 current, uint256 cap) internal pure {
        require(next <= cap, "vault: fee above maximum");
        require(next <= current, "vault: fee can only decrease");
    }

    /// @notice Repoint the single fee recipient for the whole protocol.
    function setFeeRecipient(address newRecipient) external onlyAdmin {
        require(newRecipient != address(0), "vault: zero recipient");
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
    function deposit() external payable onlyBorrower {
        require(msg.value > 0, "vault: empty deposit");
        emit Deposited(msg.sender, msg.value);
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
        require(!pendingCall.active, "vault: pending call");
        _collectAllServicing();
        require(totalOutstandingDebt() == 0, "vault: outstanding debt");
        require(amount <= liquidEth(), "vault: insufficient liquid ETH");
        (bool ok,) = borrower.call{value: amount}("");
        require(ok, "vault: withdrawal failed");
        emit Withdrawn(borrower, amount);
    }

    // ---------------------------------------------------------------- offers

    /// @notice Anyone may propose a funded offer to this vault. Funds move only on
    ///         borrower acceptance (atomic transfer lender -> borrower at accept).
    function proposeOffer(address token, uint256 principal, uint256 rateBps, uint256 expiry)
        external
        returns (uint256 offerId)
    {
        require(allowedToken[token], "vault: token not allowed");
        require(principal > 0, "vault: empty offer");
        require(rateBps <= BPS, "vault: rate too high");
        require(expiry > block.timestamp, "vault: expiry in past");
        offerId = offers.length;
        offers.push(
            Offer({lender: msg.sender, token: token, principal: principal, rateBps: rateBps, expiry: expiry, epoch: epoch, open: true})
        );
        emit OfferProposed(offerId, msg.sender, token, principal, rateBps, expiry);
    }

    function cancelOffer(uint256 offerId) external {
        Offer storage o = offers[offerId];
        require(o.open && msg.sender == o.lender, "vault: not your open offer");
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

    /// @notice Borrower explicitly accepts an offer: the lender disburses the FULL
    ///         principal to the borrower, the borrower pays the origination fee
    ///         from their own funds in the same transaction, the obligation is
    ///         created with the next priority, and the claim NFT is minted to
    ///         the lender. No LTV check of any kind is performed (README rule).
    function acceptOffer(uint256 offerId) external onlyBorrower nonReentrant returns (uint256 loanId) {
        return _acceptOffer(offerId);
    }

    /// @notice Single-transaction acceptance for agent-controlled wallets: the
    ///         borrower presents EIP-2612 permits for BOTH funding legs (the
    ///         lender's disbursement allowance, signed by the lender when it
    ///         proposed; the borrower's own origination-fee allowance) and the
    ///         acceptance completes atomically — no prior approve transactions.
    ///         Permit failures are ignored per leg: a leg with a standing
    ///         allowance still works, and a leg with neither reverts the
    ///         acceptance at its transfer, as it should.
    function acceptOfferWithPermits(uint256 offerId, PermitArgs calldata lenderPermit, PermitArgs calldata borrowerPermit)
        external
        onlyBorrower
        nonReentrant
        returns (uint256 loanId)
    {
        Offer storage o = offers[offerId];
        if (lenderPermit.value > 0) {
            try IERC20Permit(o.token).permit(
                o.lender, address(this), lenderPermit.value, lenderPermit.deadline, lenderPermit.v, lenderPermit.r, lenderPermit.s
            ) {} catch {}
        }
        if (borrowerPermit.value > 0) {
            try IERC20Permit(o.token).permit(
                borrower, address(this), borrowerPermit.value, borrowerPermit.deadline, borrowerPermit.v, borrowerPermit.r, borrowerPermit.s
            ) {} catch {}
        }
        return _acceptOffer(offerId);
    }

    function _acceptOffer(uint256 offerId) internal returns (uint256 loanId) {
        Offer storage o = offers[offerId];
        require(o.open, "vault: offer not open");
        require(o.epoch == epoch, "vault: offer from closed period");
        require(block.timestamp <= o.expiry, "vault: offer expired");
        if (o.token == wsolToken && wsolToken != address(0)) {
            require(o.principal <= wsolLoanCap, "vault: wSOL loan exceeds settlement cap");
        }
        o.open = false;
        uint256 originationFee = _bpsCeil(o.principal, originationFeeBps);
        IERC20(o.token).safeTransferFrom(o.lender, borrower, o.principal);
        if (originationFee > 0) IERC20(o.token).safeTransferFrom(borrower, feeRecipient, originationFee);
        loanId = loans.length;
        loans.push(
            Loan({
                lender: o.lender,
                token: o.token,
                principal: o.principal,
                accruedInterest: 0,
                accruedServicing: 0,
                lastAccrual: block.timestamp,
                rateBps: o.rateBps,
                priority: nextPriority++,
                status: LoanStatus.Active,
                shortfall: 0,
                fundedAt: block.timestamp
            })
        );
        _mint(o.lender, loanId + 1);
        emit OfferAccepted(offerId, loanId, loans[loanId].priority);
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

    /// @notice Servicing accrual: same simple actual/365 convention as interest,
    ///         on outstanding principal, rounded up per touch. Accrues into the
    ///         borrower's servicing ledger — never into the lender's claim.
    function _pendingServicing(Loan storage l) internal view returns (uint256) {
        if (l.principal == 0 || servicingFeeBps == 0) return 0;
        uint256 elapsed = block.timestamp - l.lastAccrual;
        if (elapsed == 0) return 0;
        return Math.ceilDiv(l.principal * servicingFeeBps * elapsed, BPS * YEAR);
    }

    /// @notice Exact current amount due on a claim: principal + accrued interest.
    ///         Servicing is NOT part of the claim (see servicingOwedOf).
    function debtOf(uint256 loanId) public view returns (uint256) {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return 0;
        return l.principal + l.accruedInterest + _pendingInterest(l);
    }

    /// @notice Servicing currently owed by the borrower to the fee recipient on
    ///         this claim (accrued ledger + pending accrual).
    function servicingOwedOf(uint256 loanId) public view returns (uint256) {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return l.accruedServicing;
        return l.accruedServicing + _pendingServicing(l);
    }

    function totalServicingOwed() public view returns (uint256 total) {
        for (uint256 i = 0; i < loans.length; i++) {
            total += servicingOwedOf(i);
        }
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
        l.accruedServicing += _pendingServicing(l);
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
        l.principal -= (applied - toInterest);
        if (l.principal == 0 && l.accruedInterest == 0) {
            l.status = LoanStatus.Repaid;
        }
        _maybeClearPendingCall();
    }

    /// @dev Collect a claim's accrued servicing from the BORROWER's own funds
    ///      into the single fee recipient. Automatic: invoked inside repayment,
    ///      withdrawal and renewal transactions — no separate claiming step.
    function _collectServicing(uint256 loanId) internal returns (uint256 collected) {
        _accrue(loanId);
        Loan storage l = loans[loanId];
        collected = l.accruedServicing;
        if (collected == 0) return 0;
        l.accruedServicing = 0;
        IERC20(l.token).safeTransferFrom(borrower, feeRecipient, collected);
        emit ServicingCollected(loanId, l.token, collected);
    }

    function _collectAllServicing() internal {
        for (uint256 i = 0; i < loans.length; i++) {
            _collectServicing(i);
        }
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

    /// @notice The currently senior active claim: lowest priority number; ties
    ///         (a claim and its own fee slices) break by creation order, so a
    ///         claim always ranks ahead of the slices shaved from it.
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

    /// @notice Direct token repayment of ANY claim (PROTOCOL §4): externally funded
    ///         by the borrower, moves no vault ETH, cannot impair senior
    ///         collateral priority. The payment goes to the claim's CURRENT
    ///         HOLDER. The borrower additionally pays, in the same transaction
    ///         and from their own funds: the claim's accrued servicing (to the
    ///         fee recipient) and the repayment fee on top.
    /// @param debtAmount Amount applied to the claim; servicing and the
    ///        repayment fee are charged on top, never netted out of the payment.
    function repayDirect(uint256 loanId, uint256 debtAmount) external onlyBorrower nonReentrant {
        Loan storage l = loans[loanId];
        require(l.status == LoanStatus.Active, "vault: loan not active");
        uint256 servicing = _collectServicing(loanId);
        _accrue(loanId);
        uint256 due = l.principal + l.accruedInterest;
        uint256 pay = debtAmount > due ? due : debtAmount;
        require(pay > 0, "vault: nothing to pay");
        uint256 applied = _settle(loanId, pay);
        uint256 fee = _bpsCeil(applied, repaymentFeeBps);
        IERC20(l.token).safeTransferFrom(borrower, payeeOf(loanId), applied);
        if (fee > 0) IERC20(l.token).safeTransferFrom(borrower, feeRecipient, fee);
        emit DirectRepayment(loanId, applied, servicing + fee);
    }

    /// @notice Collateral-funded repayment: targets ONLY the currently senior
    ///         claim (PROTOCOL §5) and pays its current holder. Acquires exactly
    ///         the claim amount through the swap adapter as an exact-output swap
    ///         bounded by `maxEthIn` — the repayment fee and the senior claim's
    ///         accrued servicing are paid by the borrower in the loan currency
    ///         from their own funds, never out of collateral.
    function repayCollateral(uint256 debtAmount, uint256 maxEthIn) external onlyBorrower nonReentrant {
        (uint256 sid, bool found) = seniorLoanId();
        require(found, "vault: no active loan");
        Loan storage l = loans[sid];
        uint256 servicing = _collectServicing(sid);
        _accrue(sid);
        uint256 due = l.principal + l.accruedInterest;
        uint256 pay = debtAmount > due ? due : debtAmount;
        require(pay > 0, "vault: nothing to pay");
        uint256 fee = _bpsCeil(pay, repaymentFeeBps);
        uint256 ethNeeded = swapAdapter.quoteEthForExactTokens(l.token, pay);
        require(ethNeeded <= maxEthIn, "vault: exceeds max ETH input");
        require(ethNeeded <= liquidEth(), "vault: insufficient liquid ETH");
        uint256 ethSpent = swapAdapter.swapExactEthForTokens{value: ethNeeded}(l.token, pay, maxEthIn);
        uint256 applied = _settle(sid, pay);
        IERC20(l.token).safeTransfer(payeeOf(sid), applied);
        if (fee > 0) IERC20(l.token).safeTransferFrom(borrower, feeRecipient, fee);
        emit CollateralRepayment(sid, applied, servicing + fee, ethSpent);
    }

    // ---------------------------------------------------------------- staking

    /// @notice Allocate liquid ETH to a validator-sized staking position.
    /// @dev Blocked while a call is pending (README); allowed during the lockout.
    function stake(uint256 amount) external onlyBorrower nonReentrant {
        require(!pendingCall.active, "vault: pending call blocks staking");
        require(amount <= liquidEth(), "vault: insufficient liquid ETH");
        uint256 positionId = stakingManager.stake{value: amount}(amount);
        emit Staked(amount, positionId);
    }

    /// @notice Borrower may request validator exits at any time (PROTOCOL §9).
    function requestStakeExit(uint256 positionId) external onlyBorrower {
        stakingManager.requestExit(positionId);
        emit StakeExitRequested(positionId);
    }

    function completeStakeExit(uint256 positionId) external onlyBorrower {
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
    ///      Surrender is redemption, NOT a holder-to-holder transfer: the
    ///      transfer haircut does NOT apply. The surrendered token is burned
    ///      if the claim is extinguished, returned to the surrendering holder
    ///      if a balance remains, or held in escrow while a call pends
    ///      against staking exits. The surrendering holder pays the
    ///      enforcement fee on top of every recovered amount, from their own
    ///      funds in each recovered claim's currency — so they must hold and
    ///      approve those currencies; if the fee cannot be pulled, the
    ///      surrender reverts whole.
    function onERC721Received(address, address from, uint256 tokenId, bytes calldata data)
        external
        nonReentrant
        returns (bytes4)
    {
        require(msg.sender == address(this), "vault: not a claim surrender");
        require(block.timestamp >= lockoutEnd, "vault: lockout active - surrender refused");
        require(!pendingCall.active, "vault: a call is already pending");
        uint256 loanId = tokenId - 1;
        Loan storage l = loans[loanId];
        require(l.status == LoanStatus.Active, "vault: claim not active");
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
        require(req <= debt, "vault: surrender exceeds claim");

        (uint256[] memory ids, uint256[] memory pays, uint256 totalQuote) = _planWaterfall(loanId, req);
        if (liquidEth() >= totalQuote) {
            require(totalQuote <= maxEthTotal, "vault: exceeds max ETH");
            _executeWaterfall(ids, pays, from, loanId, maxEthTotal);
            emit CallExecuted(loanId, from, totalQuote);
            _settleSurrenderedToken(loanId, from);
        } else if (stakingManager.totalLockedPrincipal() > 0) {
            pendingCall = PendingCall({active: true, loanId: loanId, amount: req, full: full, surrenderedBy: from});
            _requestExitsForDeficit(totalQuote - liquidEth());
            emit CallPending(loanId, from, req, full);
            // The token stays in this contract's custody until execution.
        } else {
            uint256 ethBefore = liquidEth();
            _settleShortfall(ids, pays, maxEthTotal, from, loanId);
            emit CallExecuted(loanId, from, ethBefore - liquidEth());
            _settleSurrenderedToken(loanId, from);
        }
        return this.onERC721Received.selector;
    }

    /// @dev After a surrender executes: burn the instrument if its claim is
    ///      extinguished; return it to the surrendering holder if a balance
    ///      remains. The return leg is a protocol transfer, never haircut.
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
    ///         enforcement fee is charged to the surrendering holder, exactly
    ///         as if the waterfall had run in the surrender transaction.
    function executePendingCall(uint256 maxEthTotal) external nonReentrant {
        require(pendingCall.active, "vault: no pending call");
        _sweepMaturedExits();
        uint256 loanId = pendingCall.loanId;
        address surrenderedBy = pendingCall.surrenderedBy;
        if (debtOf(loanId) == 0) {
            delete pendingCall;
            if (_ownerOf(loanId + 1) == address(this)) _burn(loanId + 1);
            return;
        }
        // Never declare collateral exhausted while a matured exit is still
        // recoverable in the staking manager (PROTOCOL acceptance gate).
        require(!stakingManager.hasMaturedUncompletedExits(), "vault: exit completion failed");
        uint256 req = pendingCall.full ? debtOf(loanId) : Math.min(pendingCall.amount, debtOf(loanId));
        (uint256[] memory ids, uint256[] memory pays, uint256 totalQuote) = _planWaterfall(loanId, req);
        if (liquidEth() >= totalQuote) {
            require(totalQuote <= maxEthTotal, "vault: exceeds max ETH");
            _executeWaterfall(ids, pays, surrenderedBy, loanId, maxEthTotal);
            delete pendingCall;
            emit CallExecuted(loanId, surrenderedBy, totalQuote);
            _settleSurrenderedToken(loanId, surrenderedBy);
        } else if (stakingManager.hasActivePositions()) {
            _requestExitsForDeficit(totalQuote - liquidEth());
        } else if (stakingManager.hasUnmaturedExits()) {
            revert("vault: exits still pending");
        } else {
            uint256 ethBefore = liquidEth();
            _settleShortfall(ids, pays, maxEthTotal, surrenderedBy, loanId);
            delete pendingCall;
            emit CallExecuted(loanId, surrenderedBy, ethBefore - liquidEth());
            _settleSurrenderedToken(loanId, surrenderedBy);
        }
    }

    /// @notice The surrendering holder may cancel its pending call; the
    ///         escrowed claim NFT is returned. Exits already requested are
    ///         NOT rewound (README).
    function cancelPendingCall() external {
        require(pendingCall.active, "vault: no pending call");
        require(msg.sender == pendingCall.surrenderedBy, "vault: only the caller");
        uint256 loanId = pendingCall.loanId;
        emit CallCancelled(loanId, msg.sender);
        delete pendingCall;
        if (_ownerOf(loanId + 1) == address(this)) _transfer(address(this), msg.sender, loanId + 1);
    }

    /// @dev Waterfall plan: every active claim senior to the caller, in full —
    ///      seniority is (priority, creation order), so a claim's own fee slices
    ///      rank with it but behind it — then the caller's requested amount.
    ///      Claims junior to the caller are never in the plan.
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

    /// @dev One waterfall step: acquire exactly the claim amount, settle the claim
    ///      in full, pay the claim's CURRENT HOLDER the full amount, then pull
    ///      the enforcement fee from the caller on top. Creditors are never
    ///      netted; collateral buys claim amounts only.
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
    function _waterfallStep(uint256 id, uint256 pay, address feePayer, uint256 surrenderedId, uint256 budget)
        internal
        returns (uint256 ethSpent)
    {
        Loan storage l = loans[id];
        uint256 value = Math.min(budget, liquidEth());
        ethSpent = swapAdapter.swapExactEthForTokens{value: value}(l.token, pay, value);
        _accrue(id);
        uint256 applied = _settle(id, pay);
        address holder = _surrenderPayee(id, surrenderedId, feePayer);
        IERC20(l.token).safeTransfer(holder, applied);
        emit ClaimPaid(id, holder, applied);
        uint256 enfFee = _bpsCeil(applied, enforcementFeeBps);
        if (enfFee > 0) IERC20(l.token).safeTransferFrom(feePayer, feeRecipient, enfFee);
    }

    function _executeWaterfall(
        uint256[] memory ids,
        uint256[] memory pays,
        address feePayer,
        uint256 surrenderedId,
        uint256 maxEthTotal
    ) internal {
        uint256 budget = maxEthTotal;
        for (uint256 k = 0; k < ids.length; k++) {
            uint256 ethSpent = _waterfallStep(ids[k], pays[k], feePayer, surrenderedId, budget);
            budget -= ethSpent;
        }
    }

    /// @dev Terminal settlement when collateral cannot cover the waterfall: pay
    ///      steps in order while ETH lasts (the last affordable step may be
    ///      partial, bought exact-input), then write down the unpaid remainder
    ///      of every attempted claim as a recorded, non-recourse lender loss.
    ///      Claims junior to the caller are untouched and keep their priority
    ///      (documented in REALITY.md). Enforcement fees are pulled from the
    ///      caller on amounts actually recovered, on top, as in the full path.
    function _settleShortfall(
        uint256[] memory ids,
        uint256[] memory pays,
        uint256 spendCap,
        address feePayer,
        uint256 surrenderedId
    ) internal {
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
                uint256 applied = _settle(id, pays[k]);
                address holder = _surrenderPayee(id, surrenderedId, feePayer);
                IERC20(l.token).safeTransfer(holder, applied);
                emit ClaimPaid(id, holder, applied);
                uint256 enfFee = _bpsCeil(applied, enforcementFeeBps);
                if (enfFee > 0) IERC20(l.token).safeTransferFrom(feePayer, feeRecipient, enfFee);
            } else {
                if (budget > 0) {
                    uint256 tokensOut = swapAdapter.swapExactInputEthForTokens{value: budget}(l.token);
                    spent += budget;
                    if (tokensOut > 0) {
                        _accrue(id);
                        uint256 applied = _settle(id, tokensOut);
                        address holder = _surrenderPayee(id, surrenderedId, feePayer);
                        IERC20(l.token).safeTransfer(holder, applied);
                        emit ClaimPaid(id, holder, applied);
                        uint256 enfFee = _bpsCeil(applied, enforcementFeeBps);
                        if (enfFee > 0) IERC20(l.token).safeTransferFrom(feePayer, feeRecipient, enfFee);
                    }
                }
                // Write off the unpaid remainder of this and every later attempted claim.
                for (uint256 j = k; j < ids.length; j++) {
                    _writeOff(ids[j]);
                }
                return;
            }
        }
    }

    function _writeOff(uint256 loanId) internal {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return;
        _accrue(loanId);
        uint256 remaining = l.principal + l.accruedInterest;
        if (remaining == 0) {
            l.status = LoanStatus.Repaid;
            return;
        }
        l.shortfall = remaining;
        l.principal = 0;
        l.accruedInterest = 0;
        // The borrower's servicing ledger on this claim survives the write-off:
        // it is the borrower's own obligation to the fee recipient, collected
        // automatically at the borrower's next withdrawal/renewal.
        l.status = LoanStatus.ResolvedUnrecovered;
        emit ShortfallRecorded(loanId, remaining);
    }

    function _requestExitsForDeficit(uint256 deficitEth) internal {
        uint256 covered;
        uint256 n = stakingManager.positionCount();
        for (uint256 i = 0; i < n && covered < deficitEth; i++) {
            (uint256 principal,, StakingManager.PositionState state,) = stakingManager.getPosition(i);
            if (state == StakingManager.PositionState.Active) {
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

    /// @notice Debt-free renewal (PROTOCOL §7): closes all unaccepted offers from
    ///         the current period and opens a fresh lockout. Staked ETH must be
    ///         exited and resolved first if any claim existed; with zero debt,
    ///         staking may continue across renewal only if no position is
    ///         mid-exit — v1 keeps it simple and requires no locked stake at
    ///         renewal. Accrued servicing is collected automatically first.
    function renewProtectionPeriod() external onlyBorrower {
        _collectAllServicing();
        require(totalOutstandingDebt() == 0, "vault: outstanding debt");
        require(!pendingCall.active, "vault: pending call");
        require(stakingManager.totalLockedPrincipal() == 0, "vault: stake still locked");
        epoch += 1;
        lockoutEnd = block.timestamp + lockoutDuration;
        emit ProtectionRenewed(lockoutEnd, epoch);
    }

    // ------------------------------------------------------------ claim NFTs

    /// @notice On-chain claim terms: the essentials any holder or marketplace
    ///         needs, straight from contract storage.
    /// @dev Surrender entry points. A safe transfer of a claim token TO this
    ///      contract is a surrender: flag it so `_update` admits it (without
    ///      the haircut), then the receiver callback runs the waterfall — or
    ///      reverts, refusing receipt, before the lockout expires.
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

    /// @dev THE TRANSFER HAIRCUT — hooked into OpenZeppelin's single transfer
    ///      choke point, so EVERY path (transferFrom, both safeTransferFrom
    ///      variants, operator/approved moves) passes through here. There is no
    ///      way to move a claim NFT except through this contract, so there is
    ///      no way around the haircut. Mints (from == 0) and self-transfers
    ///      are exempt. No cash moves: the claim itself shrinks and the slice
    ///      becomes a fee claim (see _applyTransferHaircut).
    function _update(address to, uint256 tokenId, address auth) internal override returns (address) {
        address from = _ownerOf(tokenId);
        // Claims enter this contract ONLY by surrender (safeTransferFrom,
        // flagged); a plain transfer to the contract is refused outright.
        if (to == address(this) && from != address(this) && !_inSurrender) {
            revert("vault: surrender via safeTransferFrom only");
        }
        // The haircut hits holder-to-holder transfers only: mints, burns,
        // self-transfers, and any leg touching this contract (surrender in,
        // protocol return out) are exempt — surrender is redemption.
        if (
            from != address(0) && to != address(0) && from != to && from != address(this) && to != address(this)
        ) {
            _applyTransferHaircut(tokenId - 1);
        }
        return super._update(to, tokenId, auth);
    }

    /// @dev Shave `transferFeeBps` off a claim's outstanding balance —
    ///      proportionally across principal, accrued interest and the servicing
    ///      ledger (remainder to principal, so the shave is exact) — and mint
    ///      the slice to the fee recipient as its own claim at the SAME
    ///      priority rank. Total claims against the vault are unchanged; the
    ///      borrower's total obligation does not drop. Settled claims
    ///      (nothing outstanding) transfer without a haircut.
    function _applyTransferHaircut(uint256 loanId) internal {
        Loan storage l = loans[loanId];
        if (l.status != LoanStatus.Active) return;
        _accrue(loanId);
        uint256 outstanding = l.principal + l.accruedInterest + l.accruedServicing;
        if (outstanding == 0) return;
        uint256 shave = _bpsCeil(outstanding, transferFeeBps);
        if (shave == 0) return;
        uint256 shaveInterest = shave * l.accruedInterest / outstanding;
        uint256 shaveServicing = shave * l.accruedServicing / outstanding;
        uint256 shavePrincipal = shave - shaveInterest - shaveServicing;
        l.principal -= shavePrincipal;
        l.accruedInterest -= shaveInterest;
        l.accruedServicing -= shaveServicing;
        uint256 feeLoanId = loans.length;
        loans.push(
            Loan({
                lender: feeRecipient,
                token: l.token,
                principal: shavePrincipal,
                accruedInterest: shaveInterest,
                accruedServicing: shaveServicing,
                lastAccrual: block.timestamp,
                rateBps: l.rateBps,
                priority: l.priority,
                status: LoanStatus.Active,
                shortfall: 0,
                fundedAt: block.timestamp
            })
        );
        _mint(feeRecipient, feeLoanId + 1);
        emit TransferHaircut(loanId, feeLoanId, shave);
    }
}
