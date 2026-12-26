# V — ETH collateral protocol (simulation)

Private proof of concept for a single ETH vault that can reserve credit for multiple market adapters without double-pledging collateral. No wallet interaction, real transactions, chain integration, or actual lending. Prices, balances, and market names are hypothetical. Demo state is stored in the browser only.

## Product direction

V targets five-year ETH-backed, bullet-maturity loans with negotiated token-denominated rates, no interim payments or price-triggered liquidations, and creditor priority based on on-chain origination order. This future architecture is not implemented in the current simulator. The prototype and its risk-control tests still model the original shared credit-limit concept described below.

## Run

Serve dist/ with an ordinary static HTTP server and open index.html. Run automated tests with `node --test tests/engine.test.cjs`. No dependencies or network services.

## First prototype

- Collateral quantities are integer micro-ETH, dollar amounts are integer cents, and integer arithmetic uses BigInt for intermediate products.
- A reservation is counted against the global credit limit immediately. Settlement converts pending debt to active debt without increasing total committed exposure. Cancellation frees reserved capacity.
- Illustrative aggregate origination limit: 40% of spot collateral value. Illustrative active-debt liquidation risk: 65%. These are demo assumptions, not recommended production parameters.
- An oracle stale flag blocks withdrawals, new reservations and settlement; deposits, repayments and cancellation remain possible.
- Price shocks preview the changed collateral ratio/health without mutating the vault. The demo only flags liquidation risk; it does not liquidate assets.
- All balances and actions are local and user-editable. The ledger is not tamper-resistant.

## Target protocol architecture (not implemented)

1. Canonical Ethereum vault holds ETH or WETH and owns the only authoritative capacity ledger. Use per-vault IDs, amounts, nonces, expiries and authenticated adapter identifiers.
2. Risk controller computes borrowing power with independent price freshness/deviation checks, asset haircuts, active + pending exposure, per-market limits, debt ceiling, fees/interest, and emergency pause rules. No downstream system may create obligations not reserved by this ledger.
3. Reservation lifecycle: reserve -> authenticated settlement proof -> active -> repayment; cancel/expire pending reservations only after excluding a valid in-flight settlement. Finality and replay prevention are essential. Credit limits cannot be derived independently by destination chains.
4. Market adapters consume authenticated, finality-aware, one-time authorizations. An adapter must obtain a settlement acknowledgement before making an enforceable credit extension. Reconciliation must preserve uniqueness through duplicate, delayed and reordered messages; fail closed on uncertainty. Never assume a generic bridge proves every credit or repayment claim.
5. Lender funding: start with a capped mock or testnet ERC-20 liquidity pool, separate from collateral. Credit capacity is not cash; real lending requires liquidity, pricing, lender consent and enforceable closeout rules.
6. Liquidation: specify competing price feeds, stale/depeg policy, liquidation incentive, amount limits, execution route, slippage, settlement finality, bad-debt waterfall and accountable governance. A displayed risk estimate must not be represented as a guaranteed liquidation price.
7. Test on one chain first. Next, add one permissioned test adapter on a second test network; then test bridge failure/reorgs, conflicting proofs, pause, insolvency, and recovery. Cross-chain messaging introduces substantial trust and latency assumptions.
8. Run independent audit, economic stress analysis and legal/regulatory review before considering mainnet or real assets. No production deployment until all are approved.

## Acceptance gates for testnet

- Concurrent reservations cannot exceed the global cap even across adapters.
- Replays, forged adapter calls, expired nonces and out-of-order settlements are rejected.
- Withdrawal and new settlement cannot violate the up-to-date global risk limit.
- A stale/deviant price cannot authorize new exposure; repayment remains available.
- A confirmed repayment is applied once, only after verified settlement.
- Cancellation cannot release capacity while authorized settlement can still arrive.
- Liquidation/bad-debt and recovery rules are tested with adverse price and message failures.
- Funding ledger reconciles with actual token balances and outstanding debts.
- All high-risk operations have events and monitoring; there is no mainnet path in the test release.
