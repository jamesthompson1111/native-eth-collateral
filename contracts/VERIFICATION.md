# Pristine — verification status

**"The code is the enforceability opinion."** These are the receipts anyone can
re-run. No external audit and no outside counsel are planned (owner's
direction: "We don't hire anyone") — the trust load is carried by the layers
below plus conservative staged caps at any launch.

## Reproduce everything

```bash
forge test            # layer 1: unit + fuzz + invariant (63 tests; fork suite skips)
MAINNET_RPC_URL=https://eth.drpc.org \
  forge test --match-contract UniswapForkTest   # layer 1b: mainnet fork tests (8)
script/verify.sh      # layers 1 + 2 (adds the Halmos formal proofs)
pip install halmos    # the open-source prover used for layer 2
```

## Layer 1 — Foundry (all passing, 63/63 offline)

- **Unit / acceptance** (`test/Pristine.t.sol`, 30 tests): every protocol rule
  end-to-end, exact amounts — including the clean fee stack and its
  downward-only ratchet, servicing drawn in ETH out of collateral (never
  netted, never above the accrued ledger, against staked positions via the
  exit path), deposit auto-staking (tranche split, yield spread from yield
  only), per-loan lockout clocks (two offers at different rates AND
  lockouts, a still-locked senior paid by a junior's call, 0-year terms,
  the 100-year cap), borrower-set terms (only the borrower can post;
  funding cannot alter them), surrender refusal before a claim's own
  unlock time (safe and plain transfers to the vault), surrender-driven
  waterfalls with NO enforcement fee, pending surrenders against staked
  collateral with escrowed NFTs, shortfall/non-recourse accounting, and
  the reputation layer (repayment history reconstructible from events;
  on-chain counters agree).
- **Claims** (`test/PristineClaims.t.sol`, 13 tests): NFT minting and terms,
  holder-of-record payment, transfer haircut exactness, compounding, fee-claim
  payout, priority surviving transfer, operator transfers, and the surrender
  rules (no haircut on surrender, partial surrender returns the instrument,
  full surrender burns it, pre-unlock surrender refused).
- **Agent wallets** (`test/PristineAgents.t.sol`, 4 tests): a mock
  contract wallet as lender and as borrower end-to-end, ERC-1271 validation,
  single-transaction EIP-2612 permit funding.
- **wSOL cap** (`test/PristineWsolCap.t.sol`, 6 tests): the settlement-size
  cap for wSOL-denominated loans — default value, inert until the wSOL token
  is configured, oversized origination reverts (offer left open), loan at
  exactly the cap originates, other tokens unaffected, admin adjustment in
  both directions.
- **Fuzz** (`test/PristineFuzz.t.sol`, 4 properties × 256 runs): accrual math
  (token interest + ETH servicing on the funding-time quote), origination
  fee, repayment splits (claim paid whole; servicing drawn in ETH from
  collateral; no repayment fee), waterfall ordering with no enforcement
  take — over randomized inputs, checked against independently computed
  expectations.

**Test-harness note (found Dec 26, 2026):** under this project's via-IR
pipeline, repeated `block.timestamp` reads in TEST contracts can go stale
across chained `vm.warp` calls (the second `block.timestamp + 365 days`
warp in a sequence silently evaluated against an earlier timestamp —
reproduced in isolation; the contracts' own timestamp reads are ordinary
EVM execution and unaffected). All chained warps in the test suites now
read `vm.getBlockTimestamp()`, which returns the true value; the Halmos
checks use at most one warp each and keep `block.timestamp` (Halmos does
not model the `getBlockTimestamp` cheatcode).
- **Invariants** (`test/PristineInvariant.t.sol`, 6 invariants × 128 runs ×
  32-action sequences, including claim transfers and surrenders): ETH
  conservation across the system boundary, token conservation, no loan tokens
  stranded in the vault, priority exactly as recorded at creation, settled
  claims stay settled, transfers conserve total claims.

## Layer 1b — Mainnet fork tests (`test/UniswapFork.t.sol`, 8/8 passing)

Run against a pinned mainnet fork (block **26,715,000**) via the free public
RPC **https://eth.drpc.org** (archive-capable at that block; publicnode's
free endpoint refuses archive requests without a token — expect occasional
free-tier rate-limit noise on re-runs; the Foundry fork cache makes re-runs
cheap). Without `MAINNET_RPC_URL` set, these tests skip, so the offline
suite above is unaffected. Observed values below are from the recorded run
at the pinned block.

**What they prove** (against the canonical SwapRouter02
`0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45`, QuoterV2
`0x61fFE014bA17989E743c5F6cB21bF9697530B21e`, WETH and the V3 factory):

- **The QuoterV2 fix is real.** The adapter's corrected non-view interface
  gets quotes on-chain identical to a direct canonical-quoter call:
  10,000 USDC = **6.338742519419967953 ETH**; 1 ETH = **1,577.821359 USDC**;
  1 WBTC = **31.352575347645199715 ETH**. (The previous `view` declarations
  would have reverted under STATICCALL — that failure mode is what the fix
  removed; off-chain `eth_call` quoting masked it.)
- **A real exact-output swap settles end-to-end** through the adapter's
  deadline-wrapped multicall: exactly 10,000 USDC delivered, ETH spent equal
  to the same-state quote to the wei, unspent ETH refunded to the caller,
  adapter balance unchanged by the swap.
- **The deadline pattern binds.** A SwapRouter02 multicall carrying an
  expired deadline reverts on the canonical router — the mechanism every
  adapter swap now travels through.
- **The exact-input floor holds.** Spending 1 ETH returned exactly the
  quoted 1,577.821359 USDC, above the quote-less-1% floor of
  1,562.043145 USDC the adapter enforced as `amountOutMinimum`.
- **The TWAP band blocks manipulated execution.** Unmanipulated, spot and
  30-minute TWAP agree (6.3387 vs 6.3433 ETH per 10,000 USDC). After a
  3,000 ETH dump into the WETH/USDC 0.05% pool moved the spot quote to
  **28.0098 ETH** for the same 10,000 USDC (+342%), the adapter reverted
  with the band error despite a 1,000 ETH caller-supplied maximum — the
  per-swap cap ratchets with a manipulated spot price; the band does not.

**What they do NOT prove:** anything about a live deployment — the adapter
remains undeployed, no vault points at it, and the LP hold is unchanged.
A pinned fork is a snapshot, not the live chain: pool state, TWAP history
and prices at any future deploy time differ and must be re-verified then.
The wSOL pool is not fork-tested for the band (too thin and
observation-starved to be meaningful); wSOL risk is controlled by the
origination cap instead. Fork tests exercise the adapter standalone, not a
full vault waterfall against real pools — the waterfall's accounting is
proven against the mock adapter in layer 1, and a fork-level waterfall run
remains future work for the deployment gate.

## Layer 2 — Halmos formal proofs (`test/PristineSymbolic.t.sol`)

Each `check_*` function is a universally quantified claim: the solver must
discharge it for ALL inputs in the assumed ranges, or produce a
counterexample. Amounts and balances are fully symbolic throughout. Runs
below: Halmos 0.3.3, bitwuzla solver, per-assertion timeout 300 s.
**Raw output: `verification/halmos-output.txt`.**

**Result summary — TWO RUN GENERATIONS, stated separately because they
cover different code:**

- **Pre-Dec-26 code (the previous run): 5 of 9 checks PROVEN** (P1
  withdrawal leg, P2, P2b, P3 zero-collateral form, P10 in its old form);
  4 checks ended in solver timeout. Those proofs were real — for that
  code. They do NOT carry over to the current contracts.
- **Current code (clean stack + ETH servicing + auto-stake + per-loan
  lockout + borrower-set terms, Dec 26, 2026): FV RE-RUN PENDING.** The
  re-run was attempted twice on Dec 26–27: the full suite under a 1,500 s
  harness budget and a single-check run of the restated P10 under 600 s.
  Both hit their harness timeouts with **no check verdicts produced** (the
  new code's symbolic surface — the auto-stake loop in `deposit`, the
  servicing accrual's adapter quote, the funding flow — is substantially
  heavier than the old code's). No counterexample was produced for any
  property either; but a timeout is not a proof, and **no property below
  is claimed as proven against the current code.** Every property is
  covered in the meantime by the fuzz, invariant and exact-amount unit
  layers, as noted per row. Closing the FV gap needs a larger budget, a
  split of the heavy checks (isolating `deposit`'s auto-stake from the
  properties that don't concern it), or Kontrol — none has been done yet.

| # | Property | Status |
|---|----------|--------|
| P1 | No ETH leaves a vault except via the waterfall or a debt-free withdrawal | Proven against the pre-Dec-26 code (`check_NoWithdrawWithDebt`); re-run pending. Covered by the ETH-conservation invariant over randomized sequences |
| P2 | Enforcement exists only as surrender, and surrender is refused before the claim's own unlock time (per-loan lockout), in any state | Check updated to the per-loan form (5-year offer term); proven against the pre-Dec-26 code in its vault-lockout form; re-run pending. Covered by exact-amount unit tests incl. the two-clock scenario |
| P2b | Surrender never triggers the transfer haircut | Proven against the pre-Dec-26 code (`check_SurrenderSkipsHaircut`); the check was re-scoped for the prover (sub-tranche 30 ETH liquid deposit; principal ≤ 50,000 USDC so the quote fits — the property is amount-independent); re-run pending |
| P3 | A junior creditor is never paid while a senior claim is unsatisfied | Proven in the zero-collateral form against the pre-Dec-26 code. The fully funded form (`check_WaterfallPaysCurrentHolderExact`, now asserting NO enforcement fee — the fee recipient's delta is the haircut-slice claim alone — and re-scoped to amounts ≤ 20,000 USDC against a 30 ETH liquid deposit) timed out in the earlier run and its re-run is pending — covered by `testFuzz_WaterfallSeniorFirst` (256 runs) and exact-amount unit tests; partial-collateral form by fuzz + invariant |
| P4 | The waterfall never sells more collateral than the payment requires | NOT PROVEN — its check is `check_WaterfallPaysCurrentHolderExact` (see P3). Covered by exact-amount unit tests (the waterfall tests assert the vault's ETH balance to the wei against independently computed quote sums) |
| P5 | Interest + fee accounting conserves value (no creation/destruction beyond defined rounding-up) | NOT PROVEN — `check_AccrualFormulaExact` (its servicing expectation is now the ETH formula: 10 bps/yr on the funding-time adapter quote) and `check_OriginationConservation` timed out in the earlier run; re-run pending. Covered by fuzz (`testFuzz_AccrualMath`, `testFuzz_OriginationFee`, `testFuzz_DirectRepaySplit`, 256 runs each, against independently computed expectations) and exact-amount unit tests |
| P6 | Priority order never changes once set | Covered by `invariant_PriorityMatchesRecord` (priority compared against a handler-recorded expectation after every action, including transfers and the slices they mint); the dedicated check is the timed-out one in P8/P9 |
| P7 | The waterfall pays only the current holder of the senior claim token | Covered by unit tests with exact amounts (senior claim transferred pre-surrender: current holder paid in full, original lender paid zero, fee slice paid to the recipient as its holder) and the fuzz waterfall property; the formal check is `check_WaterfallPaysCurrentHolderExact` (see P3) |
| P8 | A transfer never changes a claim's priority rank | Covered by `invariant_PriorityMatchesRecord` and claims unit tests; formal check timed out (see P9) |
| P9 | A transfer conserves total claims; the fee recipient's slices total exactly the haircut of every transferred claim, cumulatively | Covered by the invariant suite's transfer-conservation counter (zero violations over all runs) and exact-amount claims unit tests incl. compounding; `check_TransferHaircutConservesAndKeepsRank` hit the solver timeout — NOT proven |
| P10 | **RESTATED (Dec 26, 2026).** Old form — "protocol fees never decrease vault collateral" — was proven against the pre-servicing-draw code and **no longer describes the protocol; it is not claimed for the current code.** New form: collateral decreases ONLY via borrower deposits/withdrawals, waterfall payments, staking flows, and servicing draws, and a servicing draw never exceeds the accrued servicing ledger | Restated check `check_CollateralOutflowsBounded` (funding moves zero vault ETH; a collateral-funded repayment spends exactly the claim quote PLUS a servicing draw equal to the full accrued ledger — every wei of it to the fee recipient — after which the ledger is zero). Re-run attempted (600 s single-check budget) — solver timeout, NO verdict; re-run pending with a larger budget. Covered meanwhile by fuzz (`testFuzz_DirectRepaySplit`: recipient token delta zero, ETH delta exactly the accrued servicing, across randomized inputs), the invariant ETH-conservation boundary (the draw's endpoints are both inside it), and exact-amount unit tests (`testDirectRepayInterestFirstServicingDrawnFromCollateral`, `testServicingDrawAgainstStakedPosition`, `testAllFeesToOneRecipient`) |

### A note on solver scoping and timeouts (honest)

Solidity's checked arithmetic emits overflow guards that divide by a symbolic
operand (`(a*b)/b == a`); SMT solvers are notoriously slow on symbolic-divisor
division at 256 bits. The checks therefore keep every multiplication
symbolic-by-constant where the property allows: quantities that enter
products as *parameters* (rates, elapsed times) range over representative
concrete values per proof path, while the *quantities the properties are
about* (principals, balances, payments) remain fully symbolic over their
whole ranges. In the earlier run, the four heaviest checks — the full
three-claim waterfall, the two-transfer haircut chain, and the two
accounting-conservation checks — exceeded a 400 s wall-clock / 300 s
per-assertion budget on bitwuzla. In the Dec 26–27 re-run against the
current code, the symbolic surface grew (auto-stake inside `deposit`,
servicing accrual through the adapter quote, the borrower-post/funding
flow) and NO check completed within a 1,500 s full-suite budget or a
600 s single-check budget. All of these are reported as timeouts, not
proofs. Raising the budget, splitting the checks further (in particular
isolating the auto-stake loop from properties that don't concern it), or
moving them to Kontrol are the known routes to closing them; none has
been done yet, and this file will say so until one has. Fuzz and
invariant layers cover the parameter dimensions the proofs sample.
Re-run `script/verify.sh` and check.

## What is NOT verified

- Formally, against the current (Dec 26, 2026) code: everything in layer 2
  (see the result summary — proofs exist for the pre-Dec-26 code only, and
  the re-run is pending). The four properties that timed out even in the
  earlier run (P4, P5, P9, and the fully funded form of P3/P7) remain
  unproven in any generation.
- The Uniswap adapter **deployed** anywhere, or a full vault waterfall
  executed against real pools: the adapter is fork-verified standalone
  against the canonical contracts (layer 1b) but remains undeployed, and
  LP work is on hold by owner direction — see REALITY.md.
- The TWAP band against the wSOL pool specifically (see layer 1b).
- Real beacon-chain staking (v1 staking is escrow + accrual, labeled as such).
- Anything about legal enforceability — per the owner's framing, the code is
  the enforceability opinion, and these artifacts are how anyone checks it.
