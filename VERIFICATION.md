# Pristine — verification status

**"The code is the enforceability opinion."** These are the receipts anyone can
re-run. No external audit and no outside counsel are planned (owner's
direction: "We don't hire anyone") — the trust load is carried by the layers
below plus conservative staged caps at any launch.

## Reproduce everything

```bash
forge test            # layer 1: unit + fuzz + invariant + panel regressions (119 tests; fork suite skips)
MAINNET_RPC_URL=https://eth.drpc.org \
  forge test --match-contract UniswapForkTest   # layer 1b: mainnet fork tests (8)
script/verify.sh      # layers 1 + 2 (adds the Halmos formal proofs)
pip install halmos    # the open-source prover used for layer 2
```

## Layer 1 — Foundry (all passing, 119/119 offline)

- **Unit / acceptance** (`test/Pristine.t.sol`, 34 tests): every protocol rule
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
  holder-of-record payment, clean transfers (claims move whole — no fee
  taken, nothing minted; the transfer haircut was cut Dec 27, 2026),
  priority surviving transfer, operator transfers, and the surrender
  rules (partial surrender returns the instrument,
  full surrender burns it, pre-unlock surrender refused).
- **Agent wallets** (`test/PristineAgents.t.sol`, 4 tests): a mock
  contract wallet as lender and as borrower end-to-end, ERC-1271 validation,
  single-transaction EIP-2612 permit funding.
- **wSOL cap** (`test/PristineWsolCap.t.sol`, 6 tests): the settlement-size
  cap for wSOL-denominated loans — default value, inert until the wSOL token
  is configured, oversized origination reverts (offer left open), loan at
  exactly the cap originates, other tokens unaffected, admin adjustment in
  both directions.
- **SSV staking** (`test/SsvStakingManager.t.sol`, 22 tests, added Dec 27,
  2026): the production-shaped SSV manager behind the staking seam, tested
  against labeled mocks (SSV Network with exact snapshot validation and
  settle-at-interaction fee accrual; beacon deposit contract that verifies
  deposit roots with the canonical algorithm; EIP-7002 precompile stand-in
  speaking the raw calldata format). Covers registration accounting and
  0x02 credentials, the 4–7 operator policy, harvest crediting with the
  32 ETH activation-balance guard, runway burn-down with top-ups
  sourced ONLY from harvested rewards (collateral principal asserted
  untouched), arrival-based exit readiness (time alone never matures an
  exit), the EIP-7002 trigger firing when the pool can pay its fee and
  being skipped without reverting when it cannot, exit completion paying
  principal + realized rewards with SSV removal sequenced after, a
  short (slashed) sweep paying only what arrived, the seed-remainder
  refund on cluster teardown, the absence of `applyPenalty` (a call
  carrying its selector fails), a full pending-call flow through a
  real `PristineVault` wired to this manager by ABI cast (holder paid in
  full; the 10% spread skimmed from rewards only), and the in-flow
  maintenance suite (7 tests): runway refill as a side effect of reward
  reconciliation and of exit completion with NO keeper call, a ~20M-block
  silence healed back above the liquidation floor by a single ordinary
  reconciliation, harvests chaining from reconciliation (the follow-up
  request fires in-flow, its fee paid only from earlier arrivals), and
  maintenance failure — empty rewards pool, externally desynced snapshot,
  uncoverable precompile fee — never reverting its host flow. These tests prove the
  manager's accounting against the mocks' modeled behavior — they do NOT
  prove anything against the live SSV network, the real deposit contract,
  or beacon state (see "What is NOT verified").
- **Fuzz** (`test/PristineFuzz.t.sol`, 4 properties × 256 runs): accrual math
  (token interest + ETH servicing on the funding-time quote), origination
  fee, repayment splits (claim paid whole; servicing drawn in ETH from
  collateral; no repayment fee), waterfall ordering with no enforcement
  take — over randomized inputs, checked against independently computed
  expectations.
- **Panel regressions** (`test/verify/VerifyVault.t.sol`, 20 tests;
  `test/verify/VerifySsv.t.sol`, 10 tests; added Dec 27, 2026): every
  CONFIRMED/PARTIAL finding of the five-model panel (plus WF-A/WF-C from
  the sixth review), converted from the Phase-1 PoCs in
  `reviews/panel-2026-12-27/VERIFICATION-CASH.md` into tests asserting
  the FIXED behavior — the stored pending-call cap binding execution,
  permit-funder binding, slice-scoped shortfall write-offs, the
  actual-receipt zero-recovery postcondition, pending-claim repayment,
  open-offer withdrawal blocking, fee-change checkpointing, dust
  servicing deferral, aggregate wSOL cap, holder-only surrender
  (WF-A), balance-delta adapter accounting (WF-C), and on the SSV side
  expectation-bound reconciliation, slot-amount deposit binding, the
  corrected harvest bound, combined-sweep exit completion,
  stake-on-availability deposits, and spread-skimmed EL forwarding.
  Two tests document standing non-fixes: the #8 rank half and the #9d
  full fix are OWNER-DECISION items (see REALITY.md's panel-response
  record), and #9e's gas measurement guards a documented limitation.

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
  lockout + borrower-set terms + Wonder Full fixes + burn-on-settlement +
  netted origination): RE-RUN COMPLETED Dec 28, 2026** — each of the 9
  checks run individually (Halmos 0.3.3, bitwuzla, per-assertion timeout
  300 s, per-check wall cap 1,800 s). Raw output:
  `verification/halmos-rerun-2026-12-28/`. **5 of 9 checks PROVEN**
  (P1 `check_NoWithdrawWithDebt`, P2 `check_SurrenderRevertsBeforeLockout`,
  P2b `check_SurrenderCreatesNothing`, P6+P8+P9
  `check_TransferConservesAndKeepsRank`, P10
  `check_CollateralOutflowsBounded`). **3 checks ended in solver timeout
  with NO counterexample** (P3+P4+P7
  `check_WaterfallPaysCurrentHolderExact`, P5a
  `check_AccrualFormulaExact`, P5b `check_OriginationConservation`) — a
  timeout is not a proof, and those properties are NOT claimed as proven;
  they remain covered by the fuzz, invariant and exact-amount unit layers
  as noted per row. **1 check could not be evaluated in its written form**
  (P3 zero-collateral form, `check_JuniorCallRefusedWhenCollateralZero`):
  Halmos 0.3.3 errors on its `vm.expectRevert(bytes4)` cheatcode
  (unsupported), and an identically-stated re-expression using a low-level
  call + explicit revert-selector assertion timed out in the solver —
  again no counterexample. Its behavior is covered by the concrete
  zero-recovery-gate tests in the unit layer. The earlier Dec 26–27
  attempts (full suite under a 1,500 s harness budget, single-check P10
  under 600 s) produced no verdicts; the per-check runs above supersede
  them.

| # | Property | Status |
|---|----------|--------|
| P1 | No ETH leaves a vault except via the waterfall or a debt-free withdrawal | **PROVEN against the current code** Dec 28, 2026 (`check_NoWithdrawWithDebt`). Also covered by the ETH-conservation invariant over randomized sequences |
| P2 | Enforcement exists only as surrender, and surrender is refused before the claim's own unlock time (per-loan lockout), in any state | **PROVEN against the current code** Dec 28, 2026 (`check_SurrenderRevertsBeforeLockout`, per-loan form). Also covered by exact-amount unit tests incl. the two-clock scenario |
| P2b | Surrender mints nothing and settles exactly the surrendered amount | Check restated Dec 27, 2026 for the transfer haircut's removal (`check_SurrenderCreatesNothing` — nothing minted, exact drop, instrument returned); proven against the pre-Dec-26 code in its earlier form (`check_SurrenderSkipsHaircut`); the check was re-scoped for the prover (sub-tranche 30 ETH liquid deposit; principal ≤ 50,000 USDC so the quote fits — the property is amount-independent); **PROVEN against the current code** Dec 28, 2026 |
| P3 | A junior creditor is never paid while a senior claim is unsatisfied | **Check restated Dec 27, 2026** for the zero-recovery gate: the zero-collateral form (`check_JuniorCallRefusedWhenCollateralZero`) now asserts the surrender is REFUSED with `SurrenderRecoversNothing` and nothing is written down — the pre-gate form (both claims written down in full) described superseded behavior. Dec 28, 2026 re-run: the written check could not be evaluated by Halmos 0.3.3 (unsupported `expectRevert(bytes4)` cheatcode — harness error, not a counterexample); an identically-stated low-level-call re-expression timed out in the solver, again with no counterexample. NOT claimed as proven against the current code; covered by the concrete zero-recovery-gate unit tests. (It was proven in the zero-collateral form against the pre-Dec-26 code.) The fully funded form (`check_WaterfallPaysCurrentHolderExact`, now asserting the fee recipient's delta is ZERO — no enforcement fee and no transfer fee — and re-scoped to amounts ≤ 20,000 USDC against a 30 ETH liquid deposit) timed out again in the Dec 28, 2026 re-run (1,596 s, no counterexample) — covered by `testFuzz_WaterfallSeniorFirst` (256 runs) and exact-amount unit tests; partial-collateral form by fuzz + invariant |
| P4 | The waterfall never sells more collateral than the payment requires | NOT PROVEN — its check is `check_WaterfallPaysCurrentHolderExact` (see P3). Covered by exact-amount unit tests (the waterfall tests assert the vault's ETH balance to the wei against independently computed quote sums) |
| P5 | Interest + fee accounting conserves value (no creation/destruction beyond defined rounding-up) | NOT PROVEN — `check_AccrualFormulaExact` (its servicing expectation is now the ETH formula: 10 bps/yr on the funding-time adapter quote) and `check_OriginationConservation` timed out again in the Dec 28, 2026 re-run (979 s and 307 s, no counterexamples). Covered by fuzz (`testFuzz_AccrualMath`, `testFuzz_OriginationFee`, `testFuzz_DirectRepaySplit`, 256 runs each, against independently computed expectations) and exact-amount unit tests |
| P6 | Priority order never changes once set | **PROVEN against the current code** Dec 28, 2026 via `check_TransferConservesAndKeepsRank` (see P9). Also covered by `invariant_PriorityMatchesRecord` (priority compared against a handler-recorded expectation after every action, including transfers) |
| P7 | The waterfall pays only the current holder of the senior claim token | Covered by unit tests with exact amounts (senior claim transferred pre-surrender: current holder paid in full, original lender paid zero) and the fuzz waterfall property; the formal check is `check_WaterfallPaysCurrentHolderExact` (see P3) |
| P8 | A transfer never changes a claim's priority rank | Covered by `invariant_PriorityMatchesRecord` and claims unit tests; formal check timed out (see P9) |
| P9 | A transfer conserves total claims exactly and moves the claim whole — amount and rank unchanged, and no claim is minted by a transfer | Covered by the invariant suite's transfer-conservation counter (zero violations over all runs) and exact-amount claims unit tests; `check_TransferConservesAndKeepsRank` (restated Dec 27, 2026 for the haircut's removal; its predecessor `check_TransferHaircutConservesAndKeepsRank` hit the solver timeout) — **PROVEN against the current code** Dec 28, 2026 (covers P6, P8 and P9 jointly) |
| P10 | **RESTATED (Dec 26, 2026).** Old form — "protocol fees never decrease vault collateral" — was proven against the pre-servicing-draw code and **no longer describes the protocol; it is not claimed for the current code.** New form: collateral decreases ONLY via borrower deposits/withdrawals, waterfall payments, staking flows, and servicing draws, and a servicing draw never exceeds the accrued servicing ledger | Restated check `check_CollateralOutflowsBounded` (funding moves zero vault ETH; a collateral-funded repayment spends exactly the claim quote PLUS a servicing draw equal to the full accrued ledger — every wei of it to the fee recipient — after which the ledger is zero). **PROVEN against the current code** Dec 28, 2026 (808 s solver time). Also covered by fuzz (`testFuzz_DirectRepaySplit`: recipient token delta zero, ETH delta exactly the accrued servicing, across randomized inputs), the invariant ETH-conservation boundary (the draw's endpoints are both inside it), and exact-amount unit tests (`testDirectRepayInterestFirstServicingDrawnFromCollateral`, `testServicingDrawAgainstStakedPosition`, `testAllFeesToOneRecipient`) |

### Fee monotonicity — PROVEN (added Dec 28, 2026)

`test/PristineSymbolicFees.t.sol` — the formal proof behind the public
claim that fees can only ever go down, with ownership retained (no
renounce). The fees start at their hard maximums (origination 50 bps =
0.5%, servicing 10 bps = 0.1%/yr, staking spread 1,000 bps = 10%) and the
only setter is the factory owner's `setVaultFees`, which ratchets each fee
independently. All five checks PROVEN against the current code on
Dec 28, 2026 (Halmos 0.3.3, bitwuzla, same solver settings; raw output in
`verification/halmos-rerun-2026-12-28/`):

| # | Property | Check | Result |
|---|----------|-------|--------|
| F-a1 | A call raising the origination fee above its current setting always reverts, state unchanged | `check_FeeOriginationRaiseReverts` | **PROVEN** |
| F-a2 | Same, servicing fee | `check_FeeServicingRaiseReverts` | **PROVEN** |
| F-a3 | Same, staking spread | `check_FeeStakingSpreadRaiseReverts` | **PROVEN** |
| F-b | For every successful call, fee-after ≤ fee-before for all three fees, landing exactly on the values passed | `check_FeeSuccessfulCallsMonotone` | **PROVEN** (per-call statement — the property as specified; an earlier two-successive-calls formulation exceeded solver tractability on this harness, two runs killed mid-solve with no verdict) |
| F-c | After any two calls with arbitrary values (each succeeding or reverting), every fee is still ≤ its hard maximum | `check_FeesNeverAboveHardMax` | **PROVEN** |

Sequences of any length follow by induction: the initial values equal the
maximums (F-c base), and no successful call can raise any fee (F-b), so no
sequence of calls can push a fee up or past its cap. The Sol program
enforces the same rule in its fee setter; this proof covers the EVM
contracts.

### A note on solver scoping and timeouts (honest)

Solidity's checked arithmetic emits overflow guards that divide by a symbolic
operand (`(a*b)/b == a`); SMT solvers are notoriously slow on symbolic-divisor
division at 256 bits. The checks therefore keep every multiplication
symbolic-by-constant where the property allows: quantities that enter
products as *parameters* (rates, elapsed times) range over representative
concrete values per proof path, while the *quantities the properties are
about* (principals, balances, payments) remain fully symbolic over their
whole ranges. In the earlier run, the four heaviest checks — the full
three-claim waterfall, the two-transfer conservation chain, and the two
accounting-conservation checks — exceeded a 400 s wall-clock / 300 s
per-assertion budget on bitwuzla. In the Dec 26–27 re-run against the
current code, the symbolic surface grew (auto-stake inside `deposit`,
servicing accrual through the adapter quote, the borrower-post/funding
flow) and NO check completed within a 1,500 s full-suite budget or a
600 s single-check budget. The Dec 28, 2026 re-run therefore ran every
check individually with a 1,800 s wall cap per check: five checks
completed as proofs (including the restated P10, at 808 s of solver time,
and the transfer-conservation chain that had timed out in every earlier
attempt), three still timed out, and one could not be evaluated in its
written form (see the result summary). All timeouts are reported as
timeouts, not proofs. Raising the budget further, splitting the remaining
heavy checks further (in particular isolating the auto-stake loop from
properties that don't concern it), or moving them to Kontrol are the
known routes to closing the rest; none has been done yet, and this file
will say so until one has. Fuzz and invariant layers cover the parameter
dimensions the proofs sample.
Re-run `script/verify.sh` and check.

## What is NOT verified

- Formally, against the current code: the layer-2 properties whose checks
  ended in solver timeout in the Dec 28, 2026 re-run — P3/P4/P7 (the fully
  funded waterfall check), P5a and P5b (the accounting-conservation
  checks) — and the P3 zero-collateral form, whose written check Halmos
  0.3.3 cannot evaluate (unsupported cheatcode) and whose re-expression
  timed out. No counterexample was produced for any of them; they are
  covered by the fuzz, invariant and exact-amount unit layers, and they
  are NOT claimed as proven. (P1, P2, P2b, P6, P8, P9, P10 and the five
  fee-monotonicity checks ARE proven against the current code — see the
  result summary and the fee table above.)
- The Uniswap adapter **deployed** anywhere, or a full vault waterfall
  executed against real pools: the adapter is fork-verified standalone
  against the canonical contracts (layer 1b) but remains undeployed, and
  LP work is on hold by owner direction — see REALITY.md.
- The TWAP band against the wSOL pool specifically (see layer 1b).
- Real beacon-chain staking: the DEPLOYED staking path is still the escrow
  manager (labeled as such). The SSV manager is built and unit-tested
  against labeled mocks (layer 1) but has never run against the live SSV
  network, the real deposit contract, or a Hoodi/mainnet validator; the
  layer-2 Halmos properties do not cover it — they are stated against the
  vault/escrow code only (the Dec 28, 2026 re-run above is that vault
  code).
- Anything about legal enforceability — per the owner's framing, the code is
  the enforceability opinion, and these artifacts are how anyone checks it.
