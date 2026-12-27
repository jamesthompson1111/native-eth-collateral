// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

interface IWETH is IERC20 { function deposit() external payable; function withdraw(uint256) external; }
interface IV3SwapRouter {
    struct ExactOutputSingleParams {
        address tokenIn; address tokenOut; uint24 fee; address recipient;
        uint256 deadline; uint256 amountOut; uint256 amountInMaximum; uint160 sqrtPriceLimitX96;
    }
    function exactOutputSingle(ExactOutputSingleParams calldata p) external payable returns (uint256);
}
interface IEnforcementGuard {
    function maximumInput(address token, uint24 poolFee, uint256 output) external view returns (uint256);
}

/// @notice Unexecuted, unaudited development contract. Liquid native ETH collateral only.
/// @dev Mainnet chain ID is also used on isolated local test chains. Never use with real funds before audit.
contract PristineVault is ReentrancyGuard {
    using SafeERC20 for IERC20;
    uint256 public constant BPS = 10_000;
    uint256 public constant INTEREST_DENOM = BPS * 365 days;
    uint256 public constant REPAY_FEE_BPS = 25; // provisional.
    uint32 public constant MAX_APR_BPS = 100_000;
    address public immutable borrower;
    address public immutable feeRecipient;
    IWETH public immutable weth;
    IV3SwapRouter public immutable router;
    IEnforcementGuard public immutable guard;
    uint64 public enforcementAt;
    uint256 public head;
    uint256 public tail;
    uint256 public loanCount;
    uint256 public activeCount;

    struct Terms { uint32 rateBps; uint64 revision; bool active; }
    struct Loan {
        address lender; address token; uint128 principal; uint32 rateBps; uint64 lastAt;
        uint256 interestNumerator; uint256 paid; uint256 previous; uint256 next; bool active;
    }
    struct Call { uint256 amount; uint256 paidAtRequest; bool full; bool active; }
    mapping(address => Terms) public terms;
    mapping(address => uint24) public poolFee;
    mapping(uint256 => Loan) public loans;
    mapping(uint256 => Call) public calls;
    mapping(address => mapping(address => uint256)) public claimable;
    address[] public eligibleTokens;

    event TermsSet(address indexed token, uint32 rateBps, uint64 revision, bool active);
    event Funded(uint256 indexed id, address indexed lender, address indexed token, uint256 amount, uint32 rateBps);
    event Paid(uint256 indexed id, uint256 amount, uint256 fee, uint256 ethSpent);
    event CallRequested(uint256 indexed id, uint256 amount, bool full);
    event CallCancelled(uint256 indexed id);
    event WaterfallStep(uint256 indexed requestId, uint256 indexed paidLoanId, uint256 amount, uint256 ethSpent);
    event Claimed(address indexed token, address indexed claimant, address indexed recipient, uint256 amount);
    event Withdrawn(uint256 amount);
    event ProtectionRenewed(uint64 enforcementAt);
    error Unauthorized();
    error InvalidTerms();
    error InvalidAmount();
    error NoCollateral();
    error NotCallable();
    error InvalidCall();
    error InsufficientLiquidEth();
    error SwapMismatch();
    error WrongChain();
    error Expired();
    error NotDebtFree();
    error UnsupportedToken();

    modifier onlyBorrower() { if(msg.sender != borrower) revert Unauthorized(); _; }

    constructor(address owner_, address feeRecipient_, IWETH weth_, IV3SwapRouter router_, IEnforcementGuard guard_, address[] memory tokens, uint24[] memory fees) {
        if (block.chainid != 1) revert WrongChain();
        if (owner_ == address(0) || feeRecipient_ == address(0) || address(weth_).code.length == 0 ||
            address(router_).code.length == 0 || address(guard_).code.length == 0 || tokens.length == 0 || tokens.length != fees.length) revert InvalidTerms();
        borrower = owner_;
        feeRecipient = feeRecipient_;
        weth = weth_; router = router_; guard = guard_;
        for (uint256 i; i < tokens.length; ++i) {
            address t = tokens[i];
            if(t.code.length == 0 || t == address(weth_) || poolFee[t] != 0 ||
               !(fees[i] == 100 || fees[i] == 500 || fees[i] == 3000 || fees[i] == 10000)) revert UnsupportedToken();
            eligibleTokens.push(t); poolFee[t] = fees[i];
        }
        enforcementAt = fiveYearsFrom(uint64(block.timestamp));
    }

    receive() external payable {}
    function deposit() external payable { if(msg.value == 0) revert InvalidAmount(); }

    // Gregorian calendar calculation; preserves time of day and clamps Feb 29 to Feb 28.
    function leap(uint256 y) private pure returns(bool) { return y % 4 == 0 && (y % 100 != 0 || y % 400 == 0); }
    function monthDays(uint256 y, uint256 m) private pure returns(uint256) {
        if (m == 2) return leap(y) ? 29 : 28;
        if (m == 4 || m == 6 || m == 9 || m == 11) return 30;
        return 31;
    }
    function fiveYearsFrom(uint64 timestamp) public pure returns(uint64) {
        uint256 daysLeft = uint256(timestamp) / 1 days;
        // Finite calendar bound for predictable constructor/view gas.
        if(daysLeft > 365_242) revert InvalidTerms();
        uint256 year = 1970;
        while(daysLeft >= (leap(year) ? 366 : 365)) { daysLeft -= leap(year) ? 366 : 365; ++year; }
        uint256 month = 1;
        while(daysLeft >= monthDays(year,month)) { daysLeft -= monthDays(year,month); ++month; }
        uint256 target = year + 5;
        uint256 offset;
        for(uint256 y=1970; y<target; ++y) offset += leap(y) ? 366 : 365;
        for(uint256 m=1; m<month; ++m) offset += monthDays(target,m);
        offset += Math.min(daysLeft,monthDays(target,month)-1);
        return uint64(offset * 1 days + uint256(timestamp) % 1 days);
    }
    function setRate(address token, uint32 rateBps) external onlyBorrower nonReentrant {
        if(poolFee[token]==0) revert UnsupportedToken();
        if(rateBps > MAX_APR_BPS) revert InvalidTerms();
        if(address(this).balance==0) revert NoCollateral();
        Terms storage t=terms[token]; t.rateBps=rateBps; ++t.revision; t.active=true;
        emit TermsSet(token,t.rateBps,t.revision,true);
    }
    function pause(address token) external onlyBorrower nonReentrant {
        if(poolFee[token]==0) revert UnsupportedToken();
        Terms storage t=terms[token]; ++t.revision; t.active=false;
        emit TermsSet(token,t.rateBps,t.revision,false);
    }
    function _pauseAll() private {
        for(uint256 i; i<eligibleTokens.length; ++i){
            address token=eligibleTokens[i]; Terms storage t=terms[token];
            ++t.revision; t.active=false; emit TermsSet(token,t.rateBps,t.revision,false);
        }
    }
    /// @notice The borrower already authorized open-ended funding by posting an active rate.
    /// @dev Transfer of the lender's token to borrower and creation of debt are atomic.
    function fund(address token, uint128 amount, uint32 expectedRate, uint64 expectedRevision) external nonReentrant returns(uint256 id) {
        if(amount==0 || msg.sender==borrower) revert InvalidAmount();
        Terms memory t=terms[token];
        if(!t.active || t.rateBps!=expectedRate || t.revision!=expectedRevision) revert InvalidTerms();
        if(address(this).balance==0) revert NoCollateral();
        IERC20 asset=IERC20(token);
        uint256 before_=asset.balanceOf(borrower);
        asset.safeTransferFrom(msg.sender,borrower,amount);
        if(asset.balanceOf(borrower)-before_!=amount) revert SwapMismatch();
        id=++loanCount; loans[id]=Loan(msg.sender,token,amount,t.rateBps,uint64(block.timestamp),0,0,tail,0,true);
        if(tail!=0) loans[tail].next=id;
        else head=id;
        tail=id; ++activeCount; emit Funded(id,msg.sender,token,amount,t.rateBps);
    }
    function _numerator(Loan storage l) private view returns(uint256) {
        return l.interestNumerator + uint256(l.principal)*l.rateBps*(block.timestamp-l.lastAt);
    }
    function outstanding(uint256 id) public view returns(uint256) {
        Loan storage l=loans[id]; if(!l.active) return 0;
        return uint256(l.principal)+Math.ceilDiv(_numerator(l),INTEREST_DENOM);
    }
    function _close(uint256 id) private {
        Loan storage l=loans[id];
        if(l.previous!=0) loans[l.previous].next=l.next; else head=l.next;
        if(l.next!=0) loans[l.next].previous=l.previous; else tail=l.previous;
        l.active=false; --activeCount;
        calls[id].active=false;
    }
    function _recordPayment(uint256 id,uint256 amount,uint256 fee,uint256 ethSpent) private {
        Loan storage l=loans[id]; if(amount==0 || amount>outstanding(id)) revert InvalidAmount();
        uint256 n=_numerator(l); uint256 i=Math.ceilDiv(n,INTEREST_DENOM); uint256 payInterest=Math.min(i,amount);
        l.interestNumerator=payInterest>=i ? 0 : n-payInterest*INTEREST_DENOM;
        l.principal-=uint128(amount-payInterest); l.lastAt=uint64(block.timestamp); l.paid+=amount;
        claimable[l.lender][l.token]+=amount;
        if(fee!=0) claimable[feeRecipient][l.token]+=fee;
        if(l.principal==0 && l.interestNumerator==0) _close(id);
        else if(calls[id].active && callRemaining(id)==0) calls[id].active=false;
        emit Paid(id,amount,fee,ethSpent);
    }
    function repaymentFee(uint256 amount) public pure returns(uint256) { return Math.mulDiv(amount,REPAY_FEE_BPS,BPS,Math.Rounding.Ceil); }

    /// @notice Anybody may pay a loan with its original token; no collateral moves. Amount is raw token units.
    function repayDirect(uint256 id,uint256 amount) external nonReentrant {
        Loan storage l=loans[id]; if(amount==0 || amount>outstanding(id)) revert InvalidAmount();
        uint256 fee=repaymentFee(amount); IERC20 token=IERC20(l.token);
        uint256 balance=token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender,address(this),amount+fee);
        if(token.balanceOf(address(this))-balance!=amount+fee) revert SwapMismatch();
        _recordPayment(id,amount,fee,0);
    }

    function _swap(address token,uint256 output,uint256 maxEth,uint256 deadline) private returns(uint256 spent) {
        if(block.timestamp>deadline) revert Expired();
        if(maxEth==0 || maxEth>address(this).balance) revert InsufficientLiquidEth();
        uint256 wethBefore=weth.balanceOf(address(this)); uint256 debtBefore=IERC20(token).balanceOf(address(this));
        weth.deposit{value:maxEth}(); IERC20(address(weth)).forceApprove(address(router),maxEth);
        spent=router.exactOutputSingle(IV3SwapRouter.ExactOutputSingleParams(address(weth),token,poolFee[token],address(this),deadline,output,maxEth,0));
        IERC20(address(weth)).forceApprove(address(router),0);
        if(spent==0 || spent>maxEth || weth.balanceOf(address(this))!=wethBefore+maxEth-spent ||
           IERC20(token).balanceOf(address(this))!=debtBefore+output) revert SwapMismatch();
        if(maxEth>spent) weth.withdraw(maxEth-spent);
    }
    function repayFromCollateral(uint256 id,uint256 amount,uint256 maxEth,uint256 deadline) external onlyBorrower nonReentrant {
        if(id!=head || amount==0 || amount>outstanding(id)) revert InvalidAmount();
        uint256 fee=repaymentFee(amount); uint256 spent=_swap(loans[id].token,amount+fee,maxEth,deadline);
        _recordPayment(id,amount,fee,spent);
    }
    /// @notice A lender may request all or part of its own claim only after lockout.
    function requestCall(uint256 id,uint256 amount,bool full) external nonReentrant {
        if(block.timestamp<enforcementAt) revert NotCallable();
        Loan storage l=loans[id];
        if(!l.active || l.lender!=msg.sender || calls[id].active) revert InvalidCall();
        uint256 due=outstanding(id); if(full) amount=due;
        if(amount==0 || amount>due) revert InvalidAmount();
        calls[id]=Call(amount,l.paid,full,true); emit CallRequested(id,amount,full);
    }
    function callRemaining(uint256 id) public view returns(uint256) {
        Call storage c=calls[id]; Loan storage l=loans[id]; if(!c.active || !l.active) return 0;
        if(c.full) return outstanding(id);
        uint256 paidSince=l.paid-c.paidAtRequest;
        return paidSince>=c.amount ? 0 : Math.min(c.amount-paidSince,outstanding(id));
    }
    function cancelCall(uint256 id) external nonReentrant {
        if(loans[id].lender!=msg.sender || !calls[id].active) revert InvalidCall();
        calls[id].active=false; emit CallCancelled(id);
    }
    /// @notice Resumable FIFO; anyone can execute an authorized request, one bounded step at a time.
    /// @dev Never sells more than senior debt or the caller's remaining request. No foreclosure fee.
    function processCall(uint256 requestId,uint256 maxPayment,uint256 maxEth,uint256 deadline) external nonReentrant {
        if(block.timestamp<enforcementAt) revert NotCallable();
        uint256 remaining=callRemaining(requestId); uint256 id=head;
        if(remaining==0 || id==0 || id>requestId) revert InvalidCall();
        uint256 amount=Math.min(outstanding(id),maxPayment);
        if(id==requestId) amount=Math.min(amount,remaining);
        if(amount==0) revert InvalidAmount();
        address token=loans[id].token;
        // Caller cannot evade objective guard by supplying a large slippage limit.
        uint256 guarded=guard.maximumInput(token,poolFee[token],amount);
        uint256 cap=Math.min(maxEth,Math.min(guarded,address(this).balance));
        uint256 spent=_swap(token,amount,cap,deadline);
        _recordPayment(id,amount,0,spent);
        emit WaterfallStep(requestId,id,amount,spent);
    }
    /// @notice Pull payment avoids a blocked recipient preventing the entire creditor queue settling.
    function claim(address token,address recipient,uint256 amount) external nonReentrant {
        if(recipient==address(0)||recipient==address(this)||amount==0||amount>claimable[msg.sender][token]) revert InvalidAmount();
        claimable[msg.sender][token]-=amount; IERC20 asset=IERC20(token);
        uint256 before_=asset.balanceOf(recipient); asset.safeTransfer(recipient,amount);
        if(asset.balanceOf(recipient)-before_!=amount) revert SwapMismatch();
        emit Claimed(token,msg.sender,recipient,amount);
    }
    function withdraw(uint256 amount) external onlyBorrower nonReentrant {
        if(activeCount!=0) revert NotDebtFree();
        if(amount==0||amount>address(this).balance) revert InvalidAmount();
        if(amount==address(this).balance) _pauseAll();
        (bool ok,)=payable(borrower).call{value:amount}(""); if(!ok) revert SwapMismatch();
        emit Withdrawn(amount);
    }
    function renewProtection() external onlyBorrower nonReentrant {
        if(activeCount!=0||block.timestamp<enforcementAt) revert NotDebtFree();
        _pauseAll(); enforcementAt=fiveYearsFrom(uint64(block.timestamp)); emit ProtectionRenewed(enforcementAt);
    }
}
