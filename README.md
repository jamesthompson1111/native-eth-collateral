# V — Five-year ETH credit

V is a browser-local, private demonstration of an ETH-backed, multi-currency credit marketplace. **This is not a live lending protocol.** No wallet connection, actual deposits, token transfers, oracle feeds, or live Uniswap swaps exist in this version.

## Product rules

- Deposit native ETH into a single vault. The example term is five calendar years, beginning at vault opening. Every accepted loan has the same maturity; an offer accepted later has a shorter remaining term.
- Anyone can propose a loan in USDC, WBTC, or an eligible Ethereum-compatible wrapped SOL token. The borrower explicitly accepts each offer; no unsolicited transaction can impose debt. The illustrative asset balances and token identifiers are not real chain addresses.
- There is no protocol-level origination LTV limit. Lenders assess outstanding senior claims, collateral value, remaining maturity, token price exposure and repayment risk before offering terms. Funding remains subject to actual lender willingness and available tokens in a real protocol.
- Priority is determined by the order of accepted and funded loans. A senior creditor is paid before a subordinate creditor from collateral proceeds. Priority is not reset by partial repayment or changed by price movements.
- Each loan specifies its token, principal and fixed annual rate. This prototype assumes simple actual/365 interest on remaining principal, rounded up to the smallest token unit for payment, with no interest after maturity. Principal and accrued interest are due at maturity; interim payments are optional.
- The borrower can prepay any amount up to the balance. Direct payment in the loan token may repay any creditor. A collateral-funded payment must go to the currently senior creditor, using an exact-output-style swap to acquire only the specified repayment amount plus the repayment fee. Repayments apply to accrued interest before principal.
- The demo charges a 0.25% fee in the repaid loan currency on voluntary repayments, including direct token payments. The rate is illustrative and not an approved commercial fee. The exact-output quote includes a simulated 0.30% pool fee and a borrower-defined maximum ETH input. Quotes and liquidity are synthetic, not tradable or linked to Uniswap.
- The borrower cannot withdraw collateral with outstanding debt but may add ETH at any time and withdraw all remaining ETH immediately when all debts are extinguished.
- A price change cannot trigger enforcement. At maturity, outstanding claims may be enforced, senior-first. The simulation makes a simplifying non-recourse assumption: a shortfall is recorded as a lender loss after collateral is exhausted. No platform fee is charged on simulated default enforcement. This is a design assumption, not a statement of actual legal rights.
- A fully resolved matured vault can start a new five-year term. Cancellation of unaccepted offers on renewal prevents replay against the new term.

## Run and tests

Open `dist/index.html` via a static HTTP server. The application persists demo data only in local browser storage. Reset demo restores sample values. Run `node --test tests/engine.test.cjs`. The Vercel build runs these tests before serving `dist/`.

## Implementation boundary

The engine uses integer token units and BigInt arithmetic. The interface models loan offers, acceptance, interest accrual, both repayment methods, creditor ordering, price shocks, withdrawals, fees, and a maturity settlement simulation. It does not establish real lender funds, secure RPC data, legal enforceability, or transferable claims. The reserve model is a constant-product pool approximation, not a Uniswap V3 router or quotation API. All markets, fees, dates, borrowers, and lenders are mock examples.

The next implementation milestone is a locally testable, then testnet-only smart contract protocol with audited libraries, actual token addresses and funding flows, an authenticated Uniswap exact-output repayment adapter, end-to-end contract tests and a formal audit. See PROTOCOL.md for the initial design and unresolved decisions.
