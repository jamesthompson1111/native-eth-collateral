// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";

/// @title MockSwapAdapter — deterministic test double for the Uniswap adapter.
/// @notice SIMULATED LIQUIDITY. Prices are operator-set constants and inventory is
///         whatever test tokens were transferred in. This adapter exists so the
///         protocol's exact-output accounting can be tested end to end on Sepolia;
///         it is NOT a market and must never be used with real value. The production
///         path is UniswapV3SwapAdapter (see REALITY.md).
contract MockSwapAdapter is ISwapAdapter, Ownable {
    using SafeERC20 for IERC20;

    /// @notice Wei of ETH per smallest token unit, scaled by 1e18.
    mapping(address => uint256) public ethPerUnitX18;
    /// @notice Simulated pool fee in basis points (README's illustrative 0.30% = 30).
    uint256 public poolFeeBps = 30;

    constructor() Ownable(msg.sender) {}

    function setRate(address token, uint256 rateX18) external onlyOwner {
        ethPerUnitX18[token] = rateX18;
    }

    function setPoolFeeBps(uint256 bps) external onlyOwner {
        require(bps <= 10_000, "fee too high");
        poolFeeBps = bps;
    }

    function quoteEthForExactTokens(address token, uint256 amountOut) public view returns (uint256) {
        uint256 rate = ethPerUnitX18[token];
        require(rate > 0, "mock: no rate set");
        uint256 base = Math.ceilDiv(amountOut * rate, 1e18);
        return Math.ceilDiv(base * (10_000 + poolFeeBps), 10_000);
    }

    function swapExactEthForTokens(address token, uint256 amountOut, uint256 maxEthIn)
        external
        payable
        returns (uint256 ethSpent)
    {
        ethSpent = quoteEthForExactTokens(token, amountOut);
        require(ethSpent <= maxEthIn, "mock: exceeds max input");
        require(ethSpent <= msg.value, "mock: insufficient ETH sent");
        require(IERC20(token).balanceOf(address(this)) >= amountOut, "mock: insufficient liquidity");
        IERC20(token).safeTransfer(msg.sender, amountOut);
        uint256 refund = msg.value - ethSpent;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            require(ok, "mock: refund failed");
        }
    }

    function quoteTokensForExactEth(address token, uint256 ethIn) public view returns (uint256) {
        uint256 rate = ethPerUnitX18[token];
        require(rate > 0, "mock: no rate set");
        uint256 net = (ethIn * 10_000) / (10_000 + poolFeeBps);
        return (net * 1e18) / rate;
    }

    function swapExactInputEthForTokens(address token) external payable returns (uint256 tokensOut) {
        tokensOut = quoteTokensForExactEth(token, msg.value);
        require(IERC20(token).balanceOf(address(this)) >= tokensOut, "mock: insufficient liquidity");
        if (tokensOut > 0) IERC20(token).safeTransfer(msg.sender, tokensOut);
    }

    receive() external payable {}
}
