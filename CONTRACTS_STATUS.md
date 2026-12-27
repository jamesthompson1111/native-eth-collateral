# Development and security status

**Do not deploy with real assets.** Ethereum mainnet (chain ID 1) is the only intended production network. All tests run in an isolated simulated EVM with chain ID 1, no live keys, wallet assets or blockchain submissions. The browser dashboard remains a simulation.

## Contract implementation
- Borrower-posted fixed APR, open-ended funding while active, transaction-order creditor seniority, revision-bound lender acceptance.
- Five **calendar years** before lender enforcement; simple actual/365 token interest accrues to actual repayment; no forced price-triggered liquidation.
- Direct original-token repayment, senior-only borrower collateral repayment using Uniswap v3 exact-output ABI and max ETH/deadline/refund checks.
- Any lender can request a partial/full call after lockout. Independent authenticated requests are processed with bounded senior-first steps. Anyone may process an existing request; cannot skip the head. No new platform fee on enforcement. Paid tokens accrue in recipient-owned pull-payment credits, segregated from native collateral.
- ETH withdrawals require zero active loans; full withdrawal or optional debt-free renewal pauses posted rates.
- Fixed token configurations and minimum liquidity parameters; explicit mainnet router/factory/WETH references based on [official Uniswap deployment docs](https://developers.uniswap.org/docs/protocols/v3/deployments/v3-ethereum-deployments).
- Experimental 30-minute v3 TWAP with current and historical liquidity threshold and an illustrative 150-basis-point deviation tolerance on lender forced swaps; not an audited price guard. Only single-hop WETH routes; if liquidity is insufficient, steps can be reduced and debt remains outstanding.

## Unimplemented gates
1. **Native staking**: Do not route funds into a staking operator yet. Actual implementation must use vault-controlled execution-layer withdrawal credentials; correctly authenticate validator deposit and signing data, enforce validator operator duties and MEV routing, and verify consensus-backed balances, rewards, penalties and exits. Ethereum execution-layer exit triggers are described in [EIP-7002](https://eips.ethereum.org/EIPS/eip-7002); withdrawal timing is not guaranteed. No borrower-controlled withdrawal credential or arbitrary unstake transfer may bypass the creditor waterfall. Model exit queue, slashing, and lender-call continuity across multiple validators; test consensus proof correctness and failure cases. The browser implementation models this only.
2. **Security and economics**: Independent Solidity audit and fuzz/invariant tests; TWAP pool-selection and manipulation resistance, slippage limits, token contract addresses and custody/upgrade risks, handling blacklisting, illiquid markets and unfair/self-dealing calls. No automated deficiency forgiveness is in the development contracts because production recourse treatment is not approved.
3. **Mainnet-fork tests**: Verified factory/router/WETH code hashes, verified approved token addresses (never assume wrapped SOL exists in an acceptable form), deep enough historical Uniswap pools, ETH wrapping/refund paths, real tokens and multi-step calls. Existing mock contracts are not mainnet-fork tests.
4. **Frontend integration**: Wallet connection and chain-1 enforcement, safe signing and transaction preview, raw token denominations, rate revision, quote expiry and limits, direct lender funding and claim receipt; no automatic contract deployment or signing.
5. **Production launch**: Independent audit, legal and economic review, code verification, deployment review, explicit approval and documented operations before real funds. Name requires trademark clearance.
