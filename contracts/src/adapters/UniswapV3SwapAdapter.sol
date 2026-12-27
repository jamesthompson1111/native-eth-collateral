// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";

/// @dev Minimal SwapRouter02 surface (Uniswap V3, canonical deployments).
interface ISwapRouter02 {
    struct ExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountOut;
        uint256 amountInMaximum;
        uint160 sqrtPriceLimitX96;
    }

    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactOutputSingle(ExactOutputSingleParams calldata params) external payable returns (uint256 amountIn);
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
    function refundETH() external payable;
}

/// @dev QuoterV2 functions are declared `view` here so calls compile to STATICCALL,
///      which is how the quoter is designed to be read.
interface IQuoterV2 {
    struct QuoteExactOutputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amount;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    struct QuoteExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint24 fee;
        uint160 sqrtPriceLimitX96;
    }

    function quoteExactOutputSingle(QuoteExactOutputSingleParams memory params)
        external
        view
        returns (uint256 amountIn, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);

    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        view
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

/// @title UniswapV3SwapAdapter — production-path adapter for Pristine.
/// @notice Real wiring against SwapRouter02 + QuoterV2: exact-output swaps of native
///         ETH (wrapped by the router) into a loan token, with the caller's maximum
///         input enforced by the router itself and unspent ETH refunded to the vault
///         in the same transaction. Route safety in production additionally requires
///         the verified token registry (PROTOCOL §5) — the vault only ever requests
///         allowlisted tokens, and per-token pool fees are set by the adapter owner
///         after verifying the pool exists.
///
///         STATUS: implemented and compiled, NOT deployed in v1. Sepolia has no
///         meaningful Uniswap liquidity for the test tokens, so v1 deploys the
///         MockSwapAdapter and exercises identical vault accounting against it.
///         Deploying this adapter with verified mainnet router/quoter/WETH
///         addresses and per-token pool verification is the documented next step
///         (see REALITY.md) and is gated on the in-house security review and
///         staged rollout — no external audit is planned (see REALITY.md).
contract UniswapV3SwapAdapter is ISwapAdapter, Ownable {
    ISwapRouter02 public immutable router;
    IQuoterV2 public immutable quoter;
    address public immutable weth;

    /// @notice Uniswap pool fee tier per loan token (e.g. 500, 3000, 10000).
    mapping(address => uint24) public poolFee;

    constructor(address router_, address quoter_, address weth_) Ownable(msg.sender) {
        require(router_ != address(0) && quoter_ != address(0) && weth_ != address(0), "uni: zero address");
        router = ISwapRouter02(router_);
        quoter = IQuoterV2(quoter_);
        weth = weth_;
    }

    function setPoolFee(address token, uint24 fee) external onlyOwner {
        poolFee[token] = fee;
    }

    function _feeFor(address token) internal view returns (uint24 fee) {
        fee = poolFee[token];
        require(fee != 0, "uni: pool fee not set for token");
    }

    function quoteEthForExactTokens(address token, uint256 amountOut) external view returns (uint256 ethRequired) {
        (ethRequired,,,) = quoter.quoteExactOutputSingle(
            IQuoterV2.QuoteExactOutputSingleParams({
                tokenIn: weth, tokenOut: token, amount: amountOut, fee: _feeFor(token), sqrtPriceLimitX96: 0
            })
        );
    }

    function swapExactEthForTokens(address token, uint256 amountOut, uint256 maxEthIn)
        external
        payable
        returns (uint256 ethSpent)
    {
        uint256 balBefore = address(this).balance - msg.value;
        ethSpent = router.exactOutputSingle{value: msg.value}(
            ISwapRouter02.ExactOutputSingleParams({
                tokenIn: weth,
                tokenOut: token,
                fee: _feeFor(token),
                recipient: msg.sender, // tokens land directly in the vault
                amountOut: amountOut,
                amountInMaximum: maxEthIn,
                sqrtPriceLimitX96: 0
            })
        );
        router.refundETH();
        uint256 refund = address(this).balance - balBefore;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "uni: refund failed");
        }
    }

    function quoteTokensForExactEth(address token, uint256 ethIn) external view returns (uint256 tokensOut) {
        (tokensOut,,,) = quoter.quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams({
                tokenIn: weth, tokenOut: token, amountIn: ethIn, fee: _feeFor(token), sqrtPriceLimitX96: 0
            })
        );
    }

    function swapExactInputEthForTokens(address token) external payable returns (uint256 tokensOut) {
        tokensOut = router.exactInputSingle{value: msg.value}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: weth,
                tokenOut: token,
                fee: _feeFor(token),
                recipient: msg.sender,
                amountIn: msg.value,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );
    }

    receive() external payable {}
}
