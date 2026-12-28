// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title ISwapAdapter — exact-output ETH -> loan-token swap boundary for Pristine.
/// @notice The vault acquires EXACT amounts of a loan token, paying ETH collateral.
///         No adapter output is ever used as a price oracle: nothing in Pristine reads
///         a price to trigger enforcement, caps, or seizures. Quotes only bound how
///         much ETH a voluntary repayment or a post-lockout waterfall call consumes,
///         and every swap is bounded by a caller-supplied maximum ETH input.
/// @dev The quote functions are deliberately NOT `view`: the canonical production
///      quoter (Uniswap QuoterV2) exposes non-view, state-writing quote functions
///      that revert under STATICCALL, so a `view` declaration here would make the
///      production adapter unusable. Quotes remain read-only in effect — they
///      change no protocol state — but they must be callable with a regular CALL.
interface ISwapAdapter {
    /// @notice Acquire exactly `amountOut` of `token`, delivered to the caller (the vault).
    /// @dev Caller sends ETH with the call (msg.value >= required input). Any unspent ETH
    ///      MUST be refunded to the caller in the same transaction.
    /// @param token Loan-token address.
    /// @param amountOut Exact token amount (smallest units) to acquire.
    /// @param maxEthIn Maximum ETH the caller authorizes for this swap. Revert if exceeded.
    /// @return ethSpent ETH actually consumed.
    function swapExactEthForTokens(address token, uint256 amountOut, uint256 maxEthIn)
        external
        payable
        returns (uint256 ethSpent);

    /// @notice ETH required to acquire exactly `amountOut` of `token` (quote only).
    function quoteEthForExactTokens(address token, uint256 amountOut) external returns (uint256 ethRequired);

    /// @notice Token amount acquirable by spending exactly `ethIn` ETH (quote only).
    /// @dev Used ONLY by terminal shortfall settlement, where the remaining collateral
    ///      cannot cover the next waterfall step in full.
    function quoteTokensForExactEth(address token, uint256 ethIn) external returns (uint256 tokensOut);

    /// @notice Spend ALL ETH sent with the call to acquire as much `token` as possible,
    ///         delivered to the caller. Used only by terminal shortfall settlement.
    /// @dev Implementations MUST bound the output from below: derive a minimum-out
    ///      from a fresh quote and the implementation's slippage bound, and revert
    ///      rather than fill below it. A zero minimum-out on this path — the one
    ///      that spends the last of the collateral — is a critical execution leak
    ///      (sandwich target), not a simplification.
    function swapExactInputEthForTokens(address token) external payable returns (uint256 tokensOut);
}

/// @title ITwapQuoter — optional adapter extension: a TWAP-priced quote.
/// @notice The production Uniswap adapter exposes TWAP quotes derived from
///         the pool's `observe()` accumulators (see
///         `UniswapV3SwapAdapter.twapEthForExactTokens`). Adapters that
///         implement this interface let the vault price long-lived
///         accounting bases (the servicing basis) off the manipulation-
///         resistant TWAP instead of the one-shot spot quote (panel fix
///         #9h, Dec 27, 2026). Adapters without it (the mock) simply do not
///         answer the call, and the vault falls back to the spot quote —
///         whose EXECUTION remains TWAP-band-checked on the production
///         adapter either way.
interface ITwapQuoter {
    /// @notice ETH `amountOut` of `token` would cost at the pool TWAP.
    function twapEthForExactTokens(address token, uint256 amountOut) external view returns (uint256);
}
