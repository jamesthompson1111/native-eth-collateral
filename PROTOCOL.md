# V: target on-chain protocol (not yet implemented)

## Scope

Single-chain Ethereum-first testnet implementation. No mainnet deployment or real funds until contract compilation, adversarial testing, external audit, risk and legal review. No private keys in frontend, code, or environment files. The existing website remains a simulator.

## Proposed contracts

1. **Vault factory and vault:** One borrower-owned vault per term. Five calendar years specified by a reviewed deterministic maturity timestamp. Vault receives native ETH, has a single authoritative creditor queue, and stores current obligations. Only the owner deposits/initiates voluntary collateral repayment/withdraws; withdrawals require zero active claims. No admin, oracle, operator or creditor can seize early. No escape hatch can bypass maturity or lender rights.
2. **Funded offers:** Anyone may propose a token-denominated amount, annual rate, expiry and target vault. Require explicit borrower authorization or a tightly scoped signed standing acceptance policy, and atomic receipt of real lender funds before creating an obligation. Record chain ID, unique offer nonce, lender, immutable maturity, token contract, decimal normalization, principal, rate, and monotonic priority. No loan origination LTV cap. Use an approved test token registry initially rather than permitting hostile ERC-20 contracts. No duplicate/replayed funding.
3. **Loan accounting:** Use well-reviewed arithmetic and ERC-20 handling; simple actual/365 interest on outstanding principal through maturity for v1, prespecified rounding and overflow behavior. Accrued interest before principal on partial repayment. Expose exact quote and maturity debt views. The simulation uses a 25-basis-point repayment fee on voluntary repayment, subject to user approval. Future lenders consent to collateral-funded senior repayments and fee priority at origination.
4. **Direct repayment:** The borrower transfers the original debt token, and debt plus its disclosed fee are paid atomically to the relevant creditor and V. No ETH is moved. Direct payments may repay junior claims because those payments are externally funded; they do not impair senior collateral priority.
5. **Uniswap adapter:** Borrower selects a repayment amount or full payoff for the currently senior loan. Compute the exact debt-token output plus repayment fee. Quote using independently validated pool route and verified token/router addresses. Require the user's explicit maximum ETH input, quote deadline, route validation, and recipient. Wrap only required ETH as needed, perform authenticated exact-output swap with audited Uniswap router interfaces, verify balance delta, send the loan token to creditor and fee recipient, refund unused WETH/ETH into the same vault, then update debt. Atomically revert on insufficient liquidity, failed transfer, over-limit input, or changed loan quote. Prevent reentrancy, arbitrary call routing, approval abuse, malicious tokens, and a borrower using collateral from another vault. A direct-pay fallback remains available. No price feed may initiate seizure or set protocol origination caps.
6. **Maturity enforcement:** Disallow creditor enforcement until maturity. Define deterministic cash-flow priority, collateral liquidation route, minimum output/price protection, stalled settlement recovery, and treatment of accrued interest/dust. The prototype uses non-recourse FIFO with recorded lender shortfalls; this is not yet a finalized legal or economic term. If token liquidity fails, do not forcibly burn collateral or transfer it outside the allocation policy. Consider creditor-approved in-kind recovery or an auction designed to avoid unbounded market-price risk.
7. **Withdrawal/renewal:** With no outstanding debt, release collateral immediately at owner request, even before scheduled maturity. No outstanding offers may create debt without owner acceptance. Renewal closes old offers/nonces and creates a new term only after prior debt is resolved. Withdrawals, funding and repayments need consistent ordering and state changes to prevent race conditions.

## Required testnet acceptance gates

- A lender cannot force foreclosure, a swap, a transfer or a withdrawal before maturity. No oracle price path changes this.
- Multiple offers in USDC and verified test ERC-20 equivalents of WBTC/WSOL fund independently; priority is actual accepted-funding order, not an offer timestamp.
- No artificial LTV cap, but explicit borrower acceptance and funded lender consent are mandatory.
- Partial repayments, accrued-interest rounding, full repayments, fee rounding and exact-output amount reconcile precisely to real ERC-20 balance deltas.
- A collateral-funded junior repayment cannot bypass senior creditors; direct payment can repay a junior without moving vault ETH.
- Exact-output trades enforce maximum input, deadline, route and balance accounting; failure is atomic. Unused input returns to the vault.
- All debt-free withdrawals succeed before maturity. Partial repayment does not unlock free withdrawals if any claim remains.
- Default resolution is FIFO even under price crashes, low liquidity, competing lender calls and token failure. No hidden collateral loss.
- Contract addresses, units and chain IDs are verified. Lender losses, repayment fee and any auction/custody risks are disclosed.
- Fuzz and invariant tests cover reentrancy, token callback/fee-on-transfer behaviors, rounding, replay, front-running, insolvency and gas denial. Independent security audit and formal economics/legal review required before mainnet.

## Decisions reserved for approval

Actual repayment fee and recipient/governance; permissible repayment routes and slippage; whether vault maturity begins on creation or first accepted loan, calendar convention; interest day-count and rounding; non-recourse versus any other recovery rights; how to settle contested or illiquid claims at maturity; token allowlisting and wrapper custody risks; deploy chain and finality; immutable/upgradeable contracts, emergency response and audit.
