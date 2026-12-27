# Pristine — verification status

**"The code is the enforceability opinion."** These are the receipts anyone can
re-run. No external audit and no outside counsel are planned (owner's
direction: "We don't hire anyone") — the trust load is carried by the layers
below plus conservative staged caps at any launch.

## Reproduce everything

```bash
forge test            # layer 1: unit + fuzz + invariant (55 tests; fork suite skips)
MAINNET_RPC_URL=https://eth.drpc.org \
  forge test --match-contract UniswapForkTest   # layer 1b: mainnet fork tests (8)
script/verify.sh      # layers 1 + 2 (adds the Halmos formal proofs)
pip install halmos    # the open-source prover used for layer 2
```

## Layer 1 — Foundry (all passing, 55/55 offline)

- **Unit / acceptance** (`test/Pristine.t.sol`, 22 tests): every protocol rule
  end-to-end, exact amounts — including surrender refusal before the lockout
  (safe and plain transfers to the vault), surrender-driven waterfalls,
  pending surrenders against staked collateral with escrowed NFTs, and
  shortfall/non-recourse accounting.
- **Claims** (`test/PristineClaims.t.sol`, 13 tests): NFT minting and terms,
  holder-of-record payment, transfer haircut exactness, compounding, fee-claim
  payout, priority surviving transfer, operator transfers, and the surrender
  rules (no haircut on surrender, partial surrender returns the instrument,
  full surrender burns it, pre-lockout surrender refused).
- **Agent wallets** (`test/PristineAgents.t.sol`, 4 tests): a mock
  contract wallet as lender and as borrower end-to-end, ERC-1271 validation,
  single-transaction EIP-2612 permit acceptance.
- **wSOL cap** (`test/PristineWsolCap.t.sol`, 6 tests): the settlement-size
  cap for wSOL-denominated loans — default value, inert until the wSOL token
  is configured, oversized origination reverts (offer left open), loan at
  exactly the cap originates, other tokens unaffected, admin adjustment in
  both directions.
- **Fuzz** (`test/PristineFuzz.t.sol`, 4 properties × 256 runs): accrual math,
  origination fee, repayment splits, waterfall ordering — over randomized
  inputs, checked against independently computed expectations.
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
below: Halmos 0.3.3, bitwuzla solver, per-assertion timeout 300 s, per-check
wall clock capped at 400 s. **Raw output: `verification/halmos-output.txt`.**

**Result summary: 5 of 9 checks PROVEN. 4 checks ended in SOLVER TIMEOUT —
no counterexample was produced for any property, but a timeout is not a
proof, and the table below does not pretend otherwise.** The timed-out
properties are covered by the fuzz, invariant and exact-amount unit layers
instead, as noted per row.

| # | Property | Status |
|---|----------|--------|
| P1 | No ETH leaves a vault except via the waterfall or a debt-free withdrawal | Withdrawal leg PROVEN (`check_NoWithdrawWithDebt`, 4 paths); the full outflow enumeration is architectural (only four functions move vault ETH) and is covered by the ETH-conservation invariant over randomized sequences |
| P2 | Enforcement exists only as surrender, and surrender is refused before the lockout expires, in any state | PROVEN (`check_SurrenderRevertsBeforeLockout`, 8 paths: both safe-transfer surrender and plain transfer to the vault revert pre-lockout, for all loan sizes, amounts and in-lockout times) |
| P2b | Surrender never triggers the transfer haircut | PROVEN (`check_SurrenderSkipsHaircut`, 19 paths: no fee slice is created, the claim drops by exactly the surrendered amount, the instrument returns to the holder) |
| P3 | A junior creditor is never paid while a senior claim is unsatisfied | PROVEN in the zero-collateral form (`check_JuniorPaidNothingWhenCollateralZero`, 47 paths). The fully funded form's check (`check_WaterfallPaysCurrentHolderExact`) hit the solver timeout — covered instead by `testFuzz_WaterfallSeniorFirst` (256 runs) and exact-amount unit tests; partial-collateral form by fuzz + invariant |
| P4 | The waterfall never sells more collateral than the payment requires | NOT PROVEN — its check is the same timed-out `check_WaterfallPaysCurrentHolderExact`. Covered by exact-amount unit tests (the waterfall tests assert the vault's ETH balance to the wei against independently computed quote sums) |
| P5 | Interest + fee accounting conserves value (no creation/destruction beyond defined rounding-up) | NOT PROVEN — `check_AccrualFormulaExact` and `check_OriginationConservation` both hit solver timeouts. Covered by fuzz (`testFuzz_AccrualMath`, `testFuzz_OriginationFee`, `testFuzz_DirectRepaySplit`, 256 runs each, against independently computed expectations) and exact-amount unit tests |
| P6 | Priority order never changes once set | Covered by `invariant_PriorityMatchesRecord` (priority compared against a handler-recorded expectation after every action, including transfers and the slices they mint); the dedicated check is the timed-out one in P8/P9 |
| P7 | The waterfall pays only the current holder of the senior claim token | Covered by unit tests with exact amounts (senior claim transferred pre-surrender: current holder paid in full, original lender paid zero, fee slice paid to the recipient) and the fuzz waterfall property; the formal check is the timed-out `check_WaterfallPaysCurrentHolderExact` |
| P8 | A transfer never changes a claim's priority rank | Covered by `invariant_PriorityMatchesRecord` and claims unit tests; formal check timed out (see P9) |
| P9 | A transfer conserves total claims; the fee recipient's slices total exactly the haircut of every transferred claim, cumulatively | Covered by the invariant suite's transfer-conservation counter (zero violations over all runs) and exact-amount claims unit tests incl. compounding; `check_TransferHaircutConservesAndKeepsRank` hit the solver timeout — NOT proven |
| P10 | Protocol fees never decrease vault collateral (outflows are exhaustively: deposits in, waterfall payments, staking allocation/exit, debt-free withdrawal) | PROVEN for the fee-bearing paths (`check_FeesNeverTouchCollateral`, 90 paths: acceptance moves zero vault ETH; collateral-funded repayment spends exactly the claim quote); the exhaustiveness is architectural + the ETH-conservation invariant |

### A note on solver scoping and timeouts (honest)

Solidity's checked arithmetic emits overflow guards that divide by a symbolic
operand (`(a*b)/b == a`); SMT solvers are notoriously slow on symbolic-divisor
division at 256 bits. The checks therefore keep every multiplication
symbolic-by-constant where the property allows: quantities that enter
products as *parameters* (rates, elapsed times) range over representative
concrete values per proof path, while the *quantities the properties are
about* (principals, balances, payments) remain fully symbolic over their
whole ranges. Even so, the four heaviest checks — the full three-claim
waterfall, the two-transfer haircut chain, and the two accounting-conservation
checks — exceeded a 400 s wall-clock / 300 s per-assertion budget on
bitwuzla. They are reported as timeouts, not proofs. Raising the budget,
splitting the checks further, or moving them to Kontrol are the known routes
to closing them; none has been done yet, and this file will say so until one
has. Fuzz and invariant layers cover the parameter dimensions the proofs
sample. Re-run `script/verify.sh` and check.

## What is NOT verified

- The four timed-out properties above, formally (see the table).
- The Uniswap adapter **deployed** anywhere, or a full vault waterfall
  executed against real pools: the adapter is fork-verified standalone
  against the canonical contracts (layer 1b) but remains undeployed, and
  LP work is on hold by owner direction — see REALITY.md.
- The TWAP band against the wSOL pool specifically (see layer 1b).
- Real beacon-chain staking (v1 staking is escrow + accrual, labeled as such).
- Anything about legal enforceability — per the owner's framing, the code is
  the enforceability opinion, and these artifacts are how anyone checks it.
