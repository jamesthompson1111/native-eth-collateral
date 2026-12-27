// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {UniswapV3SwapAdapter, ISwapRouter02, IQuoterV2} from "../src/adapters/UniswapV3SwapAdapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Mainnet FORK tests for UniswapV3SwapAdapter against the canonical
///         Uniswap V3 deployments — the evidence layer for the adapter fixes
///         (see VERIFICATION.md). These tests are NOT part of the offline
///         suite: set MAINNET_RPC_URL to run them.
///
///           MAINNET_RPC_URL=https://eth.drpc.org \
///             forge test --match-contract UniswapForkTest
///
///         RPC used for the recorded run: https://eth.drpc.org (free public
///         endpoint; archive-capable at the pinned block — publicnode's free
///         endpoint refuses archive requests without a token). Fork block is
///         pinned for reproducibility; quotes below were observed at that
///         block. Without MAINNET_RPC_URL every test here skips, so a plain
///         `forge test` stays green offline.
///
///         What this proves: the corrected (non-view) QuoterV2 interface gets
///         real quotes from the canonical quoter ON-CHAIN; a real exact-output
///         swap settles end-to-end through the deadline-wrapped multicall
///         with refunds; the canonical router enforces the deadline pattern
///         the adapter uses; the exact-input floor holds; and the TWAP band
///         blocks execution against a manipulated spot price.
///         What it does NOT prove: anything about a live deployment (the
///         adapter remains undeployed, LP hold in force), Sepolia behavior,
///         or the wSOL pool (too thin / observation-starved to fork-test the
///         band against; wSOL is controlled by the origination cap instead).
contract UniswapForkTest is Test {
    // Canonical Ethereum mainnet deployments.
    address internal constant ROUTER = 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45; // SwapRouter02
    address internal constant QUOTER = 0x61fFE014bA17989E743c5F6cB21bF9697530B21e; // QuoterV2
    address internal constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address internal constant UNI_FACTORY = 0x1F98431c8aD98523631AE4a59f267346ea31F984;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;

    uint256 internal constant FORK_BLOCK = 26_715_000;

    UniswapV3SwapAdapter internal adapter;
    bool internal noRpc;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            noRpc = true;
            return;
        }
        vm.createSelectFork(rpc, FORK_BLOCK);
        adapter = new UniswapV3SwapAdapter(ROUTER, QUOTER, WETH, UNI_FACTORY);
        adapter.setPoolFee(USDC, 500);
        adapter.setPoolFee(WBTC, 500);
        vm.deal(address(this), 1_000_000 ether);
    }

    modifier forked() {
        if (noRpc) {
            vm.skip(true);
            return;
        }
        _;
    }

    receive() external payable {}

    /// The quoter fix: with the old `view` declarations this call compiled to
    /// STATICCALL and reverted against canonical QuoterV2. It must return the
    /// same value as a direct call to the canonical quoter.
    /// Observed at the pinned block: 10,000 USDC ≈ 6.338 ETH.
    function testFork_QuoteExactOutput_USDC() public forked {
        uint256 quoted = adapter.quoteEthForExactTokens(USDC, 10_000e6);
        (uint256 direct,,,) = IQuoterV2(QUOTER).quoteExactOutputSingle(
            IQuoterV2.QuoteExactOutputSingleParams({
                tokenIn: WETH, tokenOut: USDC, amount: 10_000e6, fee: 500, sqrtPriceLimitX96: 0
            })
        );
        assertEq(quoted, direct, "adapter quote != canonical quoter");
        assertGt(quoted, 1 ether);
        assertLt(quoted, 20 ether);
        emit log_named_uint("quote ETH for 10,000 USDC", quoted);
    }

    function testFork_QuoteExactInput_USDC() public forked {
        uint256 out = adapter.quoteTokensForExactEth(USDC, 1 ether);
        assertGt(out, 500e6);
        assertLt(out, 5_000e6);
        emit log_named_uint("quote USDC for 1 ETH", out);
    }

    function testFork_Quote_WBTC() public forked {
        uint256 quoted = adapter.quoteEthForExactTokens(WBTC, 1e8);
        assertGt(quoted, 5 ether);
        assertLt(quoted, 500 ether);
        emit log_named_uint("quote ETH for 1 WBTC", quoted);
    }

    /// Full exact-output swap through the adapter: tokens delivered exactly,
    /// ETH spent equals the quote (same state), unspent ETH refunded, nothing
    /// stranded in the adapter. Exercises the deadline-wrapped multicall and
    /// the TWAP band on the live USDC pool (must NOT revert unmanipulated).
    function testFork_SwapExactOutput_USDC() public forked {
        uint256 quoted = adapter.quoteEthForExactTokens(USDC, 10_000e6);
        uint256 ethBefore = address(this).balance;
        // On a fork, a freshly deployed contract's address can carry a real
        // mainnet balance (this adapter's deterministic address holds
        // 577021548053172 wei on mainnet). The invariant is that the swap
        // returns the adapter to EXACTLY its pre-swap balance — no ETH the
        // swap touched stays behind.
        uint256 adapterBalBefore = address(adapter).balance;
        uint256 spent = adapter.swapExactEthForTokens{value: 20 ether}(USDC, 10_000e6, 20 ether);
        assertEq(IERC20(USDC).balanceOf(address(this)), 10_000e6, "exact USDC not delivered");
        assertEq(spent, quoted, "spend != same-state quote");
        assertEq(address(this).balance, ethBefore - spent, "refund accounting wrong");
        assertEq(address(adapter).balance, adapterBalBefore, "swap ETH stranded in adapter");
        emit log_named_uint("ETH spent for 10,000 USDC", spent);
    }

    /// The exact-input shortfall path: output must respect the quote-derived
    /// floor (quote less maxSlippageBps) — never an unbounded fill.
    function testFork_SwapExactInput_USDC_FloorRespected() public forked {
        uint256 quoted = adapter.quoteTokensForExactEth(USDC, 1 ether);
        uint256 floor = (quoted * (10_000 - adapter.maxSlippageBps())) / 10_000;
        uint256 out = adapter.swapExactInputEthForTokens{value: 1 ether}(USDC);
        assertEq(IERC20(USDC).balanceOf(address(this)), out);
        assertGe(out, floor, "filled below the slippage floor");
        assertLe(out, quoted, "filled above the same-state quote");
        emit log_named_uint("exact-input USDC out for 1 ETH", out);
        emit log_named_uint("floor (quote - 1%)", floor);
    }

    /// The deadline pattern the adapter uses, proven against the canonical
    /// router directly: a multicall whose deadline has passed reverts.
    function testFork_ExpiredDeadlineReverts() public forked {
        ISwapRouter02 router = ISwapRouter02(ROUTER);
        bytes[] memory calls = new bytes[](1);
        calls[0] = abi.encodeCall(
            ISwapRouter02.exactInputSingle,
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: WETH,
                tokenOut: USDC,
                fee: 500,
                recipient: address(this),
                amountIn: 1 ether,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );
        vm.expectRevert();
        router.multicall{value: 1 ether}(block.timestamp - 1, calls);
    }

    /// TWAP sanity: unmanipulated, spot quote and 30-minute TWAP agree
    /// closely on the deepest pool in DeFi.
    function testFork_TwapAgreesWithSpot_Unmanipulated() public forked {
        uint256 spot = adapter.quoteEthForExactTokens(USDC, 10_000e6);
        uint256 twap = adapter.twapEthForExactTokens(USDC, 10_000e6);
        assertGt(twap, 0);
        assertApproxEqRel(spot, twap, 0.1e18, "spot vs TWAP diverged >10% unmanipulated");
        emit log_named_uint("TWAP ETH for 10,000 USDC", twap);
    }

    /// The band's reason to exist: a whale moves the spot price hard inside
    /// one block (the sandwich setup). The spot quote ratchets up with the
    /// manipulation, but the 30-minute TWAP does not — and the adapter must
    /// refuse to execute even with a huge caller-supplied maxEthIn.
    function testFork_TwapBandBlocksManipulatedExecution() public forked {
        uint256 q0 = adapter.quoteEthForExactTokens(USDC, 10_000e6);
        // Manipulate: dump 3,000 ETH into the WETH/USDC 0.05% pool — enough
        // to shove spot several percent (the band is 2%) without crossing so
        // many ticks that free-tier fork RPCs drown in storage reads.
        ISwapRouter02(ROUTER).exactInputSingle{value: 3_000 ether}(
            ISwapRouter02.ExactInputSingleParams({
                tokenIn: WETH,
                tokenOut: USDC,
                fee: 500,
                recipient: address(0xBAD),
                amountIn: 3_000 ether,
                amountOutMinimum: 0,
                sqrtPriceLimitX96: 0
            })
        );
        uint256 q1 = adapter.quoteEthForExactTokens(USDC, 10_000e6);
        emit log_named_uint("quote before manipulation", q0);
        emit log_named_uint("quote after manipulation", q1);
        assertGt(q1, (q0 * 105) / 100, "manipulation did not move spot >5%");
        vm.expectRevert(bytes("uni: execution deviates beyond TWAP band"));
        adapter.swapExactEthForTokens{value: 1_000 ether}(USDC, 10_000e6, 1_000 ether);
    }
}
