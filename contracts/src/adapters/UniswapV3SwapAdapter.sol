// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {TickMath} from "./vendor/TickMath.sol";
import {FullMath} from "./vendor/FullMath.sol";

/// @dev Minimal SwapRouter02 surface (Uniswap V3, canonical deployments).
///      SwapRouter02's param structs carry NO deadline field (unlike the legacy
///      V3 SwapRouter): a deadline exists only when calls are wrapped in
///      `multicall(uint256 deadline, bytes[] data)`, which reverts once
///      `block.timestamp` passes the deadline. Every swap in this adapter is
///      routed through that wrapper.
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
    function multicall(uint256 deadline, bytes[] calldata data) external payable returns (bytes[] memory results);
}

/// @dev Canonical QuoterV2. Its quote functions are NON-VIEW in the deployed
///      contract: a quote internally performs the swap against pool state and
///      unwinds it via the swap callback, so the call tree writes state and a
///      STATICCALL into it reverts. An earlier version of this adapter declared
///      these `view`; that compiled but would have reverted against the real
///      contract. They are declared non-view here and verified against the
///      canonical deployment in the mainnet fork tests
///      (test/UniswapFork.t.sol).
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
        returns (uint256 amountIn, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);

    function quoteExactInputSingle(QuoteExactInputSingleParams memory params)
        external
        returns (uint256 amountOut, uint160 sqrtPriceX96After, uint32 initializedTicksCrossed, uint256 gasEstimate);
}

interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @dev `observe` IS view in canonical V3 pools (it derives the current
///      observation from stored state without writing). Used ONLY as an
///      execution sanity band — see the adapter's TWAP notes.
interface IUniswapV3Pool {
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);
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
///         Execution protections (all verified in test/UniswapFork.t.sol against
///         a pinned mainnet fork; see VERIFICATION.md):
///         - DEADLINE: every swap is wrapped in SwapRouter02
///           `multicall(block.timestamp + swapDeadlineTolerance, …)`, so a
///           settlement transaction that sits in the mempool cannot execute
///           unboundedly late at a stale price.
///         - EXACT-INPUT FLOOR: `swapExactInputEthForTokens` (the terminal
///           shortfall path, which spends the last collateral) derives its
///           `amountOutMinimum` from a fresh quote less `maxSlippageBps` —
///           never zero.
///         - TWAP DEVIATION BAND: before executing, each swap compares the
///           fresh spot quote against the pool's TWAP (`observe`, window
///           `twapWindowSeconds`) and reverts if execution is worse than the
///           TWAP by more than `twapBandBps`. This is an EXECUTION GUARDRAIL
///           ONLY: it bounds what a settlement may pay, the way `maxEthIn`
///           does. It triggers nothing — Pristine has no price-triggered
///           enforcement, liquidation, cap, or seizure, and this check must
///           never be wired into one. It exists because the per-swap bound
///           alone ratchets with a front-runner's manipulated spot price,
///           while a 30-minute TWAP cannot be moved in one block. Cost of the
///           protection: a legitimate settlement may revert during genuine
///           volatility and wait for a later retry — accepted by design.
///           If `observe` reverts (pool observation cardinality too small for
///           the window), the swap reverts too — fail closed; pool
///           configuration must expand cardinality for configured pools.
///           Set `twapWindowSeconds = 0` to disable the check (owner's call,
///           not the default).
///         - `sqrtPriceLimitX96` stays 0 for exact-output on purpose: a binding
///           limit partially fills instead of reverting, and a partial fill
///           would corrupt waterfall accounting. `amountInMaximum` is the
///           bound; it reverts cleanly.
///
///         STATUS: implemented, compiled, and fork-tested against canonical
///         mainnet contracts, NOT deployed. The LP HOLD remains in force (see
///         REALITY.md): no liquidity is provisioned and no vault points at
///         this adapter. Sepolia v1 deploys the MockSwapAdapter and exercises
///         identical vault accounting against it. Deploying this adapter with
///         verified mainnet router/quoter/WETH/factory addresses and per-token
///         pool verification is gated on the owner lifting the LP hold plus
///         the in-house security review and staged rollout — no external
///         audit is planned (see REALITY.md).
contract UniswapV3SwapAdapter is ISwapAdapter, Ownable {
    uint256 public constant BPS = 10_000;

    ISwapRouter02 public immutable router;
    IQuoterV2 public immutable quoter;
    address public immutable weth;
    address public immutable uniswapFactory;

    /// @notice Uniswap pool fee tier per loan token (e.g. 500, 3000, 10000).
    mapping(address => uint24) public poolFee;

    /// @notice TWAP window for the deviation band (seconds). Default 30 minutes.
    ///         0 disables the band check entirely.
    uint32 public twapWindowSeconds = 1_800;
    /// @notice Maximum adverse deviation from TWAP an execution may suffer
    ///         before it reverts (bps). Default 2%.
    uint256 public twapBandBps = 200;
    /// @notice Slippage bound (bps) used to derive the exact-input path's
    ///         minimum-out from its fresh quote. Default 1%.
    uint256 public maxSlippageBps = 100;
    /// @notice Seconds past the executing block a swap transaction may land
    ///         before the router's multicall deadline kills it. Default 120.
    uint256 public swapDeadlineTolerance = 120;

    event PoolFeeSet(address indexed token, uint24 fee);
    event TwapParamsUpdated(uint32 windowSeconds, uint256 bandBps);
    event SlippageUpdated(uint256 maxSlippageBps);
    event DeadlineToleranceUpdated(uint256 toleranceSeconds);

    constructor(address router_, address quoter_, address weth_, address uniswapFactory_) Ownable(msg.sender) {
        require(
            router_ != address(0) && quoter_ != address(0) && weth_ != address(0) && uniswapFactory_ != address(0),
            "uni: zero address"
        );
        router = ISwapRouter02(router_);
        quoter = IQuoterV2(quoter_);
        weth = weth_;
        uniswapFactory = uniswapFactory_;
    }

    function setPoolFee(address token, uint24 fee) external onlyOwner {
        poolFee[token] = fee;
        emit PoolFeeSet(token, fee);
    }

    function setTwapParams(uint32 windowSeconds, uint256 bandBps) external onlyOwner {
        require(bandBps <= 5_000, "uni: band too wide");
        twapWindowSeconds = windowSeconds;
        twapBandBps = bandBps;
        emit TwapParamsUpdated(windowSeconds, bandBps);
    }

    function setMaxSlippageBps(uint256 bps) external onlyOwner {
        require(bps <= 5_000, "uni: slippage bound too wide");
        maxSlippageBps = bps;
        emit SlippageUpdated(bps);
    }

    function setSwapDeadlineTolerance(uint256 toleranceSeconds) external onlyOwner {
        swapDeadlineTolerance = toleranceSeconds;
        emit DeadlineToleranceUpdated(toleranceSeconds);
    }

    function _feeFor(address token) internal view returns (uint24 fee) {
        fee = poolFee[token];
        require(fee != 0, "uni: pool fee not set for token");
    }

    // ------------------------------------------------------------------ quotes

    function quoteEthForExactTokens(address token, uint256 amountOut) external returns (uint256 ethRequired) {
        (ethRequired,,,) = quoter.quoteExactOutputSingle(
            IQuoterV2.QuoteExactOutputSingleParams({
                tokenIn: weth, tokenOut: token, amount: amountOut, fee: _feeFor(token), sqrtPriceLimitX96: 0
            })
        );
    }

    function quoteTokensForExactEth(address token, uint256 ethIn) external returns (uint256 tokensOut) {
        (tokensOut,,,) = quoter.quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams({
                tokenIn: weth, tokenOut: token, amountIn: ethIn, fee: _feeFor(token), sqrtPriceLimitX96: 0
            })
        );
    }

    // ------------------------------------------------------------- TWAP band
    // Sanity check on EXECUTION PRICE ONLY. Nothing in Pristine — and nothing
    // here — reads a price to trigger enforcement, caps, or seizures.

    /// @notice TWAP sqrt price (Q64.96) of the token's configured pool over
    ///         `twapWindowSeconds`. Reverts if the pool is missing or its
    ///         observation buffer cannot serve the window.
    function twapSqrtPriceX96(address token) public view returns (uint160) {
        uint24 fee = _feeFor(token);
        address pool = IUniswapV3Factory(uniswapFactory).getPool(weth, token, fee);
        require(pool != address(0), "uni: pool not found");
        uint32 window = twapWindowSeconds;
        require(window > 0, "uni: TWAP band disabled");
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;
        (int56[] memory tickCumulatives,) = IUniswapV3Pool(pool).observe(secondsAgos);
        int56 delta = tickCumulatives[1] - tickCumulatives[0];
        int56 twapTick = delta / int56(uint56(window));
        // OracleLibrary rounds toward negative infinity for negative deltas.
        if (delta < 0 && delta % int56(uint56(window)) != 0) twapTick--;
        return TickMath.getSqrtPriceAtTick(int24(twapTick));
    }

    /// @dev ETH that `amountOut` of `token` costs at sqrt price `sqrtP`.
    ///      price = (sqrtP / 2^96)^2 = token1/token0 in raw units.
    function _ethAtSqrtPrice(address token, uint256 amountOut, uint160 sqrtP) internal view returns (uint256) {
        if (token < weth) {
            // token is token0: ETH per token unit = sqrtP^2 / 2^192.
            return FullMath.mulDiv(FullMath.mulDiv(amountOut, sqrtP, 1 << 96), sqrtP, 1 << 96);
        }
        // token is token1: ETH per token unit = 2^192 / sqrtP^2.
        return FullMath.mulDiv(FullMath.mulDiv(amountOut, 1 << 96, sqrtP), 1 << 96, sqrtP);
    }

    /// @dev Tokens that `ethIn` buys at sqrt price `sqrtP` (inverse of above).
    function _tokensAtSqrtPrice(address token, uint256 ethIn, uint160 sqrtP) internal view returns (uint256) {
        if (token < weth) {
            return FullMath.mulDiv(FullMath.mulDiv(ethIn, 1 << 96, sqrtP), 1 << 96, sqrtP);
        }
        return FullMath.mulDiv(FullMath.mulDiv(ethIn, sqrtP, 1 << 96), sqrtP, 1 << 96);
    }

    /// @notice ETH `amountOut` of `token` would cost at the pool TWAP.
    function twapEthForExactTokens(address token, uint256 amountOut) external view returns (uint256) {
        return _ethAtSqrtPrice(token, amountOut, twapSqrtPriceX96(token));
    }

    /// @notice Tokens `ethIn` would buy at the pool TWAP.
    function twapTokensForExactEth(address token, uint256 ethIn) external view returns (uint256) {
        return _tokensAtSqrtPrice(token, ethIn, twapSqrtPriceX96(token));
    }

    function _checkTwapExactOutput(address token, uint256 amountOut, uint256 spotEthIn) internal view {
        if (twapWindowSeconds == 0) return;
        uint256 twapEth = _ethAtSqrtPrice(token, amountOut, twapSqrtPriceX96(token));
        require(spotEthIn * BPS <= twapEth * (BPS + twapBandBps), "uni: execution deviates beyond TWAP band");
    }

    function _checkTwapExactInput(address token, uint256 ethIn, uint256 spotTokensOut) internal view {
        if (twapWindowSeconds == 0) return;
        uint256 twapOut = _tokensAtSqrtPrice(token, ethIn, twapSqrtPriceX96(token));
        require(spotTokensOut * BPS >= twapOut * (BPS - twapBandBps), "uni: execution deviates beyond TWAP band");
    }

    // ------------------------------------------------------------------ swaps

    function swapExactEthForTokens(address token, uint256 amountOut, uint256 maxEthIn)
        external
        payable
        returns (uint256 ethSpent)
    {
        uint24 fee = _feeFor(token);
        (uint256 quoted,,,) = quoter.quoteExactOutputSingle(
            IQuoterV2.QuoteExactOutputSingleParams({
                tokenIn: weth, tokenOut: token, amount: amountOut, fee: fee, sqrtPriceLimitX96: 0
            })
        );
        _checkTwapExactOutput(token, amountOut, quoted);

        bytes[] memory calls = new bytes[](2);
        calls[0] = abi.encodeCall(
            ISwapRouter02.exactOutputSingle,
            ISwapRouter02.ExactOutputSingleParams({
                tokenIn: weth,
                tokenOut: token,
                fee: fee,
                recipient: msg.sender, // tokens land directly in the vault
                amountOut: amountOut,
                amountInMaximum: maxEthIn,
                sqrtPriceLimitX96: 0
            })
        );
        calls[1] = abi.encodeCall(ISwapRouter02.refundETH, ());
        uint256 balBefore = address(this).balance - msg.value;
        bytes[] memory results = router.multicall{value: msg.value}(block.timestamp + swapDeadlineTolerance, calls);
        ethSpent = abi.decode(results[0], (uint256));
        uint256 refund = address(this).balance - balBefore;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "uni: refund failed");
        }
    }

    function swapExactInputEthForTokens(address token) external payable returns (uint256 tokensOut) {
        uint24 fee = _feeFor(token);
        (uint256 quotedOut,,,) = quoter.quoteExactInputSingle(
            IQuoterV2.QuoteExactInputSingleParams({
                tokenIn: weth, tokenOut: token, amountIn: msg.value, fee: fee, sqrtPriceLimitX96: 0
            })
        );
        _checkTwapExactInput(token, msg.value, quotedOut);
        // The floor: fresh quote less the protocol slippage bound. Never zero.
        uint256 minOut = (quotedOut * (BPS - maxSlippageBps)) / BPS;
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(
            ISwapRouter02.exactInputSingle,
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: weth,
                tokenOut: token,
                fee: fee,
                recipient: msg.sender,
                amountIn: msg.value,
                amountOutMinimum: minOut,
                sqrtPriceLimitX96: 0
            })
        );
        bytes[] memory results = router.multicall{value: msg.value}(block.timestamp + swapDeadlineTolerance, calls);
        tokensOut = abi.decode(results[0], (uint256));
    }

    receive() external payable {}
}
