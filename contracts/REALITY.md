# Pristine v1 — what is real, what is not

**Status: built, tested (55/55 offline Foundry tests passing — unit, claims,
agent-wallet, wSOL-cap, fuzz and invariant suites — plus 8/8 mainnet fork
tests against the canonical Uniswap contracts; see VERIFICATION.md),
deploy-ready. **DEPLOYED TO SEPOLIA on 2026-12-27** (see the deployment record
below): factory, mock swap adapter, three test tokens and the demo vault are
live on chain 11155111, a complete loan flow (offer → acceptance → claim
NFT) was executed against the live deployment as a smoke test, and the FULL
lifecycle — transfer haircut, repayment, post-lockout surrender waterfall,
partial surrender, and terminal shortfall — was executed live on a dedicated
short-lockout test vault (see the lifecycle section below). No mainnet
anything exists. No real funds are involved anywhere.**

## Sepolia deployment record (2026-12-27)

Deployer: `0x72507af23bD98759824903A3EBb4AdE7877DA0eb` (fresh testnet-only key,
held outside this repo). Funded with 0.655 Sepolia ETH; **0.651226225400548430
ETH remained** after deployment and the smoke test. Broadcast RPC:
`https://sepolia.drpc.org`; read-backs cross-checked against
`https://ethereum-sepolia-rpc.publicnode.com`. All 15 script transactions
landed in blocks **12420661–12420662** with status 0x1.

| Contract | Address | Deploy tx | Gas used |
|---|---|---|---|
| tUSDC (TestToken) | `0xb4fE42EA23aeE427219AB7341139950E8BcDCE3E` | `0x59fac7df30cb2991b2943cb10026553914b6270620d1f29eb6a90b335e80b465` | 3,121,998 |
| tWBTC (TestToken) | `0xA3169fa0723817EF8456eD5C75df54637dF29546` | `0xc9b6d20439c31bfa6f7177c3ffbe07e0c0952e72ccadc1d7acd22c148e12f6b4` | 3,121,998 |
| tWSOL (TestToken) | `0x32f0DFc2d8Ce0428d94cF40D833e67EC849d97F1` | `0x57b7e940cee32fe4f57f1306d1c9776ec8e7572cfce0832e318f6002f7c5aeb9` | 3,121,998 |
| MockSwapAdapter | `0x98CDBfE3DE669289482d0a4a3cd5c1260D382f07` | `0xe7ff48070adb66b6f05a2f64153a4746ddb36a41d102641a3d6132df48ad4204` | 3,797,224 |
| PristineFactory | `0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F` | `0x9d6a0f782ad6259d679943e061ab5b0af6940d4ebc7998052f95fd4f69c360e7` | 49,196,653 |
| DemoVault (via factory) | `0xF2CC03b2DeCceF549F57615226da1AB91e2A66F0` | `0xfd052f62d2f9679fda0e552a2e789ced844450ded1cafd1c02f08da6a6981120` (createVault call) | 36,947,637 |

The remaining 9 script transactions (3 `setRate` calls, 3 adapter liquidity
mints of 100M tUSDC / 100K tWBTC / 10M tWSOL, 3 `setVaultToken` allowlist
calls) all succeeded in the same blocks; full receipts are in
`broadcast/Deploy.s.sol/11155111/run-latest.json`. On-chain read-back verified:
code at all six addresses (vault runtime 22,375 bytes); factory
`feeRecipient` = deployer, `swapAdapter` = the mock adapter above, `owner` =
deployer, `vaultCount` = 1, `vaults(0)` = the demo vault; adapter holds the
minted test-token liquidity; demo vault `borrower` = deployer.

**Live smoke test (2026-12-27):** the full loan path ran against the live
deployment with the deployer acting as lender, borrower and fee recipient:
mint 10,000 tUSDC (`0xb9199a38bd7182daeb517e140e36dddb9999071310dddeb77d4c281fcd8ad631`),
approve (`0x4145dc2f66259a354507a3d04bbae93f37ba9308d93bf52ab857262a2fa51363`),
`proposeOffer` 1,000 tUSDC @ 500 bps (`0x3219084f5bac152a13319613c394f69f991d01d8ad419e0824dcc064ec0a4a8b`),
`acceptOffer` (`0xc5ddd55735ada77137ec39f2105e546565678a831e3f105f18ecf44b329da83a`).
Acceptance disbursed the full 1,000 tUSDC principal, collected the 5 tUSDC
(0.5%) origination fee to the fee recipient, and minted claim NFT tokenId 1 to
the lender. Read-back: `loanCount` = 1, `ownerOf(1)` = deployer,
`debtOf(0)` = 1,000 tUSDC. At the time of this first deployment record, NOT
smoke-tested live: repayment, staking, surrender/waterfall enforcement (the
demo vault carries the production five-year lockout, so enforcement is
unreachable on it by design), and the Uniswap adapter (still undeployed —
LP hold). Repayment and the full surrender/waterfall path were subsequently
exercised live on a dedicated short-lockout test vault — see the next
section.

**Environment note — this Sepolia's gas accounting is NOT mainnet-shaped.**
Contract creation executed through this environment's Sepolia RPC burns
roughly 6.4× the gas the identical init code uses on a local chain or a
mainnet-fork simulation (TestToken: 3,121,998 here vs 488,798 locally), and
blocks carry a 200,000,000 gas limit. Two initial broadcasts failed
out-of-gas at standard Foundry estimates for this reason; the successful
broadcast used `--gas-estimate-multiplier 1500`. Gas *prices* are nominal
(~0.045 gwei), so the total deployment + smoke cost was only ~0.0038 ETH —
but any future Sepolia work here must budget gas *limits* at mainnet
estimates ×10 or more. One stray diagnostic TestToken deployment from the
gas investigation sits at `0xe210C57F19B6A99580382c1bF2ac6bE620a2B2C7`
(tx `0x532e3133275162b4aa19caa82f904823a4ee5db7bf2c025a940f6a75060b0cd0`);
it is not part of the protocol deployment.

**Source verification:** not done. Sepolia Etherscan verification requires an
Etherscan API key (none available); the keyless Blockscout Sepolia endpoint
was unreachable from the build VM. Contract sources remain fully available in
this repo.

## Short-lockout test vault — full lifecycle exercised live (2026-12-27)

The demo vault's five-year lockout makes its enforcement path unreachable by
design, so a second vault was created through the SAME factory with a
900-second lockout — the lockout is a `createVault` parameter, so **no
contract code was changed or redeployed**, and the demo vault is untouched
(factory `vaultCount` is now 2; the demo vault's `lockoutEnd` and `loanCount`
read back unchanged). Test vault: `0xEc51C4001d05BC9BACE02aC7cF78e9590a0B92D9`,
created in tx `0x8e2bdba30208166bd90b821fd163e7ebdc72efcea7cda145f82ceab3086bdb61`
(`createVault(deployer, 900, 300, 7 days)`; `lockoutEnd` = 1798343940).
Actors: borrower = deployer; lender A `0x63676C677578FFD9fEe983eCba0C5F864F59bd38`;
lender B `0x90eaa6F05372D4dcDe6E935171E5f14F1Ea01822`; holder C
`0x800f782561d8b28CBCC1742C690334A9410953c4` — all fresh testnet-only wallets;
the factory's fee recipient is the deployer. Amounts are smaller than a
full-size run because the deployer's Sepolia balance after setup was
~0.49 ETH: the collateral deposit was 0.42 ETH (≈837 tUSDC of mock-adapter
capacity at the 5e26 rate). One setup attempt with an oversized 2.5 ETH
deposit failed `insufficient funds` before any state change and was rerun at
the corrected size; every step below then landed as recorded.

1. **Two loans, senior then junior.** Borrower deposited 0.42 ETH
   (`0xb76002b3ea0e95fea8ab24f8e5144b902679c86559dccf2e09d8b6a734e89170`).
   Loan 0: A, 250 tUSDC @ 2000 bps, priority 1 (propose
   `0x848106b28d578b2c59d08a6d1337edd31fd5a560b848ebfdb757b44418b36d18`,
   accept `0x3c2e4c58a2b64375939749f65f72e053403d9931e425ee4584a5d4b3fdff3c0f`).
   Loan 1: B, 200 tUSDC @ 2500 bps, priority 2 (propose
   `0x6f66e84fb373594d980cab5dac522a0798821ec1df278842b135b2c0093ff0f7`,
   accept `0xbbe3181bc69c9157920e083cf6b120e191a6c15f1382843c609b501e95908405`).
2. **Pre-lockout refusal holds on this vault (step f).** Before expiry, B's
   surrender via `safeTransferFrom` reverted on-chain with
   `vault: lockout active - surrender refused`
   (tx `0x93e750bb352e2e5534d6402d12ed75c3e6faa8dc9db76aa3ceb42ee64478e222`),
   and a plain `transferFrom` of the claim to the vault reverted with
   `vault: surrender via safeTransferFrom only`
   (tx `0xe3f8b6632888bbad2dd9dadf66100d4e8f54ea91ed25e223ccb6f023aded5c91`).
   The claim stayed with B throughout.
3. **Holder-to-holder transfer haircut (step b).** A transferred claim
   tokenId 1 to C (`0x581e63a3aa9bc7c34c5cde4f4e12ebaaadb35ac7a3cd26a51e9fe663df56b704`).
   The claim's principal shrank by exactly 1,250,001 units — the 0.5% ceil of
   the outstanding balance (principal + accrued interest + servicing) — and
   the slice was minted to the fee recipient as fee claim loan 2 at the SAME
   priority rank 1 (`TransferHaircut(0, 2, 1250001)` in the receipt). C became
   the claim's holder and payee.
4. **Partial repayment, interest-first (step c).** `repayDirect(loan 0,
   50 tUSDC)` (`0x08a70323a63c75e53f65aebce8521ab45abd8af0cb0bc2c2419ca6cb8bb51d9d`):
   the payment zeroed the claim's accrued interest first (153 units at
   execution) and cut principal by the remaining 49,999,847; the full
   50 tUSDC went to C, the CURRENT holder, not the original lender; the
   receipt's `DirectRepayment` fee field is 125,003 units = the 0.25%
   repayment fee (125,000) plus 3 units of accrued servicing collected to the
   fee recipient in the same transaction.
5. **Third loan.** Loan 3: A, 125 tUSDC @ 2000 bps, priority 3 (propose
   `0x5ade550c6d0a7818a4e80e148abe3098c4342db8215fa1ff541a3a6319cc7bbc`,
   accept `0x994d7f69ef6eacd805c16c6fe46af372e92b9689d15b7098091d43e2e7aea838`).
6. **Post-lockout junior surrender — the waterfall (step d).** After the
   900 s lockout expired, B surrendered the JUNIOR claim (loan 1, tokenId 2)
   in full (`0xc2fd2da73d6b54b9f331b0bb35f2f3280da332ce0577b71c0834dbf83816d38a`).
   In one transaction the waterfall paid: the senior claim loan 0 IN FULL to
   its holder C (198,750,954 units including interest accrued to execution),
   the rank-1 fee slice loan 2 in full to the fee recipient, then B's own
   surrendered claim in full. Enforcement fees totaling 2,000,012 units
   (0.5% of each recovery) were pulled from B ON TOP — the fee recipient's
   balance delta matched fee-slice payment + fees exactly (3,250,019 units),
   and B netted its full claim minus those fees. The surrendered tokenId 2
   was burned (`ownerOf` now reverts). Loan 3, junior to the caller, was
   untouched (still Active; lender A's balance delta in the transaction was
   exactly 0).
7. **Partial surrender (step d, second half).** A surrendered 50 tUSDC of
   loan 3 with the amount carried in the transfer's data field
   (`0x0befdb757f5015d91f79d33649f7b8254ef9cc425b832b3732a642f258b51401`):
   A received exactly 49,750,000 units (50 tUSDC minus the 250,000-unit
   enforcement fee), the claim NFT was RETURNED to A, loan 3's priority is
   unchanged at 3, and the claim remains Active with ~75 tUSDC outstanding.
8. **Shortfall (step e).** Loan 4: B, 568,727,441 units @ 2000 bps, priority 4
   (propose `0x714d0b626b168de47a606a03394cacf654111f4c0705ba8f749627eb10acc1ed`,
   accept `0xe1f90dbd8099c280ed6d40fd70e55ddaa2e7c6c9bac37d50eb0e1fbc4cf413d7`).
   Loan 5: A, 250 tUSDC @ 2000 bps, priority 5 (propose
   `0xeb9030a6088480f27b14a1db9af430b742ba753606a2645cc49ea5e84ce4b412`,
   accept `0xdff7d361c631a745f46b0446738759acf795ccfb04b262ed9594f8201796e128`).
   The surrender plan (senior loan 3: 75,000,534 + loan 4: 568,727,528 =
   643,728,062 units) exceeded the vault's collateral capacity (387,485,472
   units at the mock rate). B surrendered loan 4
   (`0x33254871147c84c7fc1d90c91a8d0cc66a8b9d93d522b4e5412f72cb565d9601`):
   senior loan 3 was paid in full to A first; loan 4 recovered what remained
   and its unpaid remainder of **256,242,639 units was recorded as a
   shortfall** (`ShortfallRecorded(4, 256242639)`; loan 4 status
   `ResolvedUnrecovered`; its token burned); loan 5, junior to the caller,
   received nothing and was NOT written off — it remains Active at the full
   250 tUSDC with its priority intact against any future collateral, per
   judgment call 5 below. The vault's liquid ETH ended at exactly 0.

End state of the test vault: loans 0, 1, 2, 3 `Repaid`; loan 4
`ResolvedUnrecovered` (shortfall 256,242,639 units); loan 5 `Active`
(250 tUSDC). Small residual servicing ledgers (11, 12, 1, 8 and 2 units on
loans 0–4) remain as the borrower's obligation to the fee recipient, to be
collected at the borrower's next withdrawal/renewal, per judgment call 9.
Deployer balance after the whole run: 0.070510498191171843 ETH. Still NOT
exercised live anywhere: staking flows and the pending-call path (they need
staked collateral), `repayCollateral`, and renewal — the offline suites cover
them; live Sepolia runs have not.

## What is real (implemented in Solidity, exercised by tests)

- **PristineVault** — the full product rule set from README.md/PROTOCOL.md:
  native-ETH-only collateral; borrower-gated deposits/withdrawals; offers proposed
  by anyone and funded atomically only on explicit borrower acceptance; **no
  origination LTV cap**; priority strictly by acceptance order, never reset;
  simple actual/365 interest rounded up per accrual, applied interest-first;
  0.5% voluntary-repayment fee in the loan currency, paid by the borrower on
  top; direct repayment of any creditor; collateral-funded repayment of the
  senior creditor only, via exact-output swaps bounded by a caller-set maximum
  ETH input; a five-year (parameterized) enforcement lockout from vault opening
  during which **no lender can force anything and no price is read anywhere**;
  post-lockout enforcement by surrender with a senior-first waterfall (seniors
  in full, then only the surrendering holder's ask, juniors below untouched);
  pending surrenders against staked collateral with exit requests, staking
  freeze, and junior lending still open; terminal shortfall settlement that
  records per-loan lender losses
  and zeroes the borrower's obligation (non-recourse accounting); debt-free
  renewal that closes old offers and restarts the lockout.
- **Enforcement by surrender — there is NO call function.** A lender enforces
  by safe-transferring their claim NFT to the vault contract; the transfer's
  receiver callback runs the enforcement waterfall in the same transaction.
  In the owner's framing: **presenting the instrument is the call; the
  contract won't accept it before the lockout ends.** Before the lockout
  expires the contract REFUSES receipt — any transfer of a claim NFT to the
  contract reverts — so the instrument physically cannot be presented early.
  The amount rides in the transfer's data field (empty/`0` = the full claim;
  a second word bounds the ETH the waterfall may spend). Surrender is
  redemption/extinguishment, NOT a holder-to-holder transfer, so the transfer
  haircut does NOT apply to it. The surrendered token is burned when its claim
  is extinguished, returned to the surrendering holder when a balance remains,
  and held in escrow by the vault while a surrender pends against staking
  exits (cancelling the pending call returns it). A senior claim settled by
  someone else's surrender keeps its token; its claim settles to zero on the
  record.
- **ERC-721 claims** — every accepted loan mints a claim NFT (the vault itself
  is the registry; tokenId = loanId + 1) to the lender, carrying the claim's
  terms (vault, currency, principal, rate, priority rank, funding time) in
  contract storage, exposed through on-chain metadata. **All payments —
  repayments and waterfall recoveries — pay the claim's CURRENT HOLDER**, and
  only the current holder may surrender a claim for enforcement. Priority is
  bound to the claim,
  never to a wallet. **Transferring a claim haircuts it**: the claim's
  outstanding balance shrinks by the transfer fee (default 0.5%) inside the
  transfer itself — every transfer path passes through the token contract's
  single transfer hook, so there is no way around it and no cash, allowance
  or second step is needed — and the shaved slice is minted to the fee
  recipient as its own claim at the SAME priority rank, collectable through
  the normal repayment/waterfall paths. Total claims against the vault are
  unchanged by a transfer; the borrower's obligation does not drop. Repeated
  transfers compound the haircut — a deliberate transfer tax; claims are
  sticky. (An earlier design charged the transfer fee as a currency pull from
  the transferee, and before that as ETH attached to the transfer; both were
  superseded by the owner's final mechanism — the claim itself pays.)
- **Agent-controlled wallets are first-class users.** There are no EOA
  assumptions anywhere: no `tx.origin` checks, no logic that breaks when
  `msg.sender` is a contract, and **no signatures anywhere in the core
  protocol** — authorization is on-chain state (borrower address, claim
  ownership) only, so smart accounts, ERC-4337 wallets, multisigs and agent
  EOAs all work identically. Every action is a single atomic contract call;
  there are no UI-only steps and no human-only gates. For funding legs,
  `acceptOfferWithPermits` additionally accepts EIP-2612 permits for both
  legs so acceptance stays single-transaction where a loan currency supports
  permits (EOA/agent-EOA signers; contract-wallet signers use standing
  allowances, which every agent framework already handles, or batch
  approve+call in one UserOperation). A complete event stream (offers,
  funding, claims minted/transferred with haircut, per-claim waterfall
  payments, repayments, servicing collection, staking moves) lets an agent
  reconstruct full protocol state from logs alone. Verified by tests: a mock
  contract wallet acts as lender (funds, holds, transfers a claim) and as
  borrower (opens a vault, deposits, accepts, repays) end-to-end, plus an
  ERC-1271 validation mock and the permit acceptance path. The borrower's
  vault position itself is NOT tokenized in v1 — vaults stay account-based;
  a vault-position NFT is a documented next step, not a silent omission.
- **Contract sizing** — the vault is feature-dense; creation is split so every
  contract fits EIP-170 with margin: the factory (2,297 B runtime) deploys a
  VaultDeployer (24,186 B — 390 B under the limit) which creates vaults
  (22,104 B) and per-vault staking managers as EIP-1167 clones of one shared
  implementation (identical code, per-vault storage). (The Dec 26 fee-ratchet
  change initially pushed the VaultDeployer 404 B OVER the limit with inline
  per-fee revert strings; the checks were factored into a single shared
  `_ratchetFee` helper, which brought the vault below even its pre-change
  size.)
- **PristineFactory** — creates vaults + staking managers; its owner is the vaults'
  admin for the token allowlist only. The admin cannot move funds.
- **Fee stack** — six protocol fees, and **all routed to a single
  `feeRecipient` address** — every currency alike ("all eth to one address").
  On Sepolia the recipient is the deployer/operator; it is a parameter the
  owner can repoint at any time. Every fee executes automatically inside its
  triggering transaction — no admin collection calls, no manual claiming, no
  off-chain steps. **Fee policy (owner-directed, Dec 26, 2026): every fee is
  0.5% and the staking spread is 10%. Those values are BOTH the initial
  values every vault starts with AND the hard on-chain maximums — and the
  dial only turns down: `setFeeParams` is a one-way ratchet, so a fee can be
  lowered (to zero) by the protocol owner through the factory but can never
  be raised, not even back up after a lowering. Fees can never go up.**
  (This supersedes the original loose bounds — 5%/5%/5%/10%/50%/10% — and
  raises the servicing and repayment defaults from 0.25% to 0.5%.) The
  already-deployed Sepolia contracts predate this policy and keep their
  creation-time code and settings (0.25%/yr servicing, 0.25% repayment, the
  old bounds, two-way setters); nothing was redeployed, and the new policy
  governs all future deployments. Values:
  - *Origination* — 0.5% of principal (hard maximum 0.5%), paid by the BORROWER in the
    loan currency from the borrower's own funds in the acceptance transaction.
    The lender disburses the full principal and the borrower receives it in
    full; the fee is a separate pull, never netted from proceeds.
  - *Servicing* — 0.5% per year on outstanding principal (hard maximum 0.5%/yr),
    accruing on its own clock (same actual/365, rounded up) into a per-claim
    ledger owed by the borrower to the fee recipient. It is **never part of a
    lender's claim** and is never taken out of any payment: it is collected
    automatically from the borrower inside their repayment, withdrawal and
    renewal transactions. Claim payments apply interest → principal.
    Parameter changes apply prospectively: accruals checkpoint under the old
    rate first.
  - *Repayment* — 0.5% in the loan currency (hard maximum 0.5%) on voluntary
    repayments, both paths, paid by the borrower ON TOP (the README rule,
    parameterized). On the collateral-funded path, collateral buys the claim
    amount only; the fee is pulled from the borrower's own tokens.
  - *Enforcement* — 0.5% of amounts recovered through the waterfall (hard
    maximum 0.5%), paid by the SURRENDERING claim holder ON TOP of the recovery, from
    the surrendering holder's own funds in each recovered claim's currency.
    Creditors always receive their claims in full; the fee cannot shrink what
    a creditor is owed or jump the queue, and if the surrendering holder
    cannot pay it the surrender reverts whole. (Surrendering holders must hold
    and approve the currencies of the claims senior to them — that is the
    honest cost of the on-top design.) **The README
    charged zero here — this fee is a deliberate, owner-directed change,
    disclosed as such.** An earlier build deducted it from recoveries; the
    owner's collateral rule below superseded that.
  - *Staking spread* — 10% of staking rewards (hard maximum 10%), taken only out of
    reward YIELD at exit completion, never out of staked principal. If the
    forward to the recipient fails, the ETH stays in the vault as collateral
    and a `FeeForwardFailed` event is emitted — a failed fee transfer can
    never brick an exit or a pending call.
  - *Transfer haircut* — 0.5% of a claim's outstanding balance (hard maximum
    0.5%) on every claim-NFT transfer, taken as a slice of the claim itself and
    minted to the fee recipient as a fee claim at the same rank (see the
    claims bullet above). No cash moves at transfer time.
- **THE COLLATERAL INVARIANT (named design invariant, owner-directed): "fees
  never come out of the collateral."** No fee is ever deducted from a vault's
  ETH collateral. Collateral balance changes ONLY via: borrower deposits,
  waterfall payments to creditors, staking allocation/exit, and debt-free
  withdrawal. Every fee above is funded from someone's own pocket (borrower,
  caller, transferee's claim, or reward yield) — this rule drove the final
  shape of the origination, servicing, enforcement and transfer fees, and it
  is one of the formally stated properties in VERIFICATION.md (P10).
- **wSOL settlement-size cap (owner-approved interim policy, Dec 26, 2026:
  cap, don't drop)** — Ethereum-mainnet wrapped SOL is the protocol's weak
  leg: its largest Uniswap V3 pool holds ≈ $235K TVL, two orders of magnitude
  thinner than the USDC/WBTC pools, so a large wSOL claim could not be
  settled by the waterfall at any sane price. Rather than dropping wSOL as a
  loan currency, origination of wSOL-denominated loans is capped: a vault
  rejects acceptance of a wSOL offer whose principal exceeds `wsolLoanCap`
  (default **250 wSOL**, 9 decimals — ≈ $15K at the ~$60 reference price in
  force when the policy was set, ~6% of the main pool's TVL). The cap binds
  principal only, only for the configured wSOL token, is enforced at offer
  acceptance (where the exposure is created), and is admin-adjustable
  through the factory exactly like the fee parameters, so it tracks measured
  pool depth. It is inert until `wsolToken` is configured with the canonical
  wSOL address. Covered by `test/PristineWsolCap.t.sol` (6 tests).
- **Tests & verification** — 56 offline Foundry tests (unit/acceptance, ERC-721
  claims, agent-wallet, wSOL cap, fuzz, invariant) covering every behavior
  above with exact amounts, 8 mainnet fork tests against the canonical
  Uniswap contracts (below), plus a Halmos formal-verification layer over the
  core properties. Full status, scopes and reproduction commands:
  **VERIFICATION.md**. Run: `forge test`, or everything via
  `script/verify.sh`.

## What is still simulated or mocked — plainly

- **Swap liquidity.** Sepolia runs use `MockSwapAdapter`: operator-set constant
  prices and pre-funded test-token inventory behind the same `ISwapAdapter`
  interface the vault uses in production. It proves the accounting, not a market.
  `UniswapV3SwapAdapter` is implemented against the real SwapRouter02/QuoterV2
  contracts and, since Dec 26, 2026, **fork-verified against the canonical
  mainnet deployments** (`test/UniswapFork.t.sol`, pinned block 26,715,000 —
  see VERIFICATION.md for exactly what that does and doesn't prove). The
  research pass over the adapter (the Uniswap brief in the project notes)
  found three real defects, all now fixed and fork-proven:
  (1) **QuoterV2 was declared `view`** — canonical QuoterV2 quote functions
  are non-view and state-writing, so the old declarations would have reverted
  under STATICCALL against the real contract; the interface (and
  `ISwapAdapter`'s quote functions) are now non-view, and the fork tests get
  real quotes on-chain (10,000 USDC = 6.3387 ETH at the pinned block).
  (2) **Swaps carried no deadline** — SwapRouter02's param structs have no
  deadline field; every adapter swap is now wrapped in
  `multicall(block.timestamp + tolerance, …)`, the only deadline the router
  enforces, and the fork tests prove the canonical router kills an expired
  one. (3) **The exact-input shortfall path had `amountOutMinimum = 0`** —
  the spend-the-last-collateral path now derives its floor from a fresh
  quote less a 1% slippage bound, never zero.
  Two further hardening changes came with the fixes: a **TWAP deviation
  band** (30-minute pool TWAP via `observe()`; an execution that would fill
  more than 2% worse than TWAP reverts) — an **execution guardrail only**,
  in the same family as `maxEthIn`: it bounds what a settlement may pay and
  **triggers nothing**; Pristine has no price-triggered enforcement and this
  check is not wired into any enforcement path — and the vault's redundant
  per-step re-quoting in the waterfall was removed (steps now spend against
  the remaining aggregate budget, decremented by actual spend). The fork
  tests include a live manipulation case: a 3,000 ETH dump moved the spot
  quote for 10,000 USDC from 6.34 ETH to 28.01 ETH and the adapter refused
  to execute. The adapter remains **NOT deployed** — Sepolia has no real
  liquidity for these tokens, no vault points at it, and mainnet deployment
  is gated on the in-house security review and staged rollout described
  below (no external audit is planned). SwapRouter02 remains the execution
  target (no Universal Router migration).
  **LP HOLD (owner-directed, pending the owner's word): all
  liquidity-pool work is paused** — no LP positions, no liquidity
  provisioning, no pool build-out. The fixes above are adapter code and
  tests only; nothing about pools moves until the owner lifts the hold.
- **Staking.** `StakingManager` escrows ETH in 32-ETH-unit positions and accrues
  the README's illustrative 3% simple rate with a 7-day exit delay. It makes **no
  beacon-chain deposits**, holds no signing keys, and verifies no consensus state.
  Rewards are paid from a pre-funded reserve (`fundRewards`) — if the reserve is
  short, exits revert rather than underpay, and a pending call refuses to declare
  shortfall while a matured exit is uncompleted. Real validator integration
  (withdrawal credentials, operator architecture, beacon proofs, slashing/MEV
  accounting) is a separate component, reviewed in-house, per PROTOCOL.md §8. The manager also
  carries a clearly-labeled `applyPenalty` lab function for simulating consensus
  penalties; it must be removed for production.
- **Loan tokens.** `TestToken`s are permissionless-mint Sepolia stand-ins labeled
  "Pristine Test … (Sepolia)". They are not USDC/WBTC/WSOL. Production requires
  the verified token registry and wrapper-risk review in PROTOCOL.md.
- **Interest accrual rounding.** Interest rounds up to the smallest unit at each
  accrual touch, so many small touches can accrue a few units more than one
  touch over the same period (lender-favorable dust). Disclosed here and in code.

## Judgment calls where the spec was silent or reserved

1. **Lockout start**: README says the lockout begins at vault opening → starts at
   vault construction, not first loan (PROTOCOL.md listed this as reserved; the
   README's wording governed).
2. **Loan proceeds**: at acceptance, lender funds transfer directly to the
   borrower (they are loan proceeds, not collateral). The vault never custodies
   loan tokens except transiently inside a repayment/surrender.
3. **Fee levels and recipient**: PROTOCOL.md left fee levels/recipient "subject
   to approval"; the owner approved the six-fee stack documented above, with a
   single `feeRecipient` for the whole protocol (the deployer on Sepolia,
   repointable by the owner). **Mainnet intent (recorded Dec 26, 2026):** the
   owner created a dedicated Pristine wallet,
   `0x77efa13fd649f658ed7b6529ea816ddf292bb83e`, which is the intended MAINNET
   `feeRecipient` and operator address — that is where all protocol fees are
   meant to land at mainnet. This is documentation of intent only: the Sepolia
   deployment configuration is unchanged, and the testnet deployer/operator
   stays as-is on testnet. Fee levels were revised by the owner on Dec 26,
   2026: all fees 0.5% and the staking spread 10%, as both initial values and
   hard maximums, adjustable downward only (see the fee-stack bullet above);
   the deployed Sepolia contracts keep their original settings.
4. **Enforcement fee is an owner-directed change from the README**: the README
   charged no platform fee on waterfall enforcement; the owner directed 0.5%
   of recoveries. Under the owner's collateral invariant it is charged to the
   surrendering claim holder ON TOP of the recovery, from their own funds —
   creditors are paid in full and the claim is extinguished in full. (An
   earlier build deducted it from the recovery; the collateral rule
   superseded that, and the change is recorded here rather than silently
   folded in.)
5. **Shortfall scope**: a terminal waterfall writes down only the claims it
   attempted (seniors + caller). Claims junior to the caller are **not** written
   off — they keep priority against any collateral the borrower later adds.
6. **Staking parameters are fixed at vault creation** (factory remains manager
   owner; no post-hoc tuning), and renewal requires zero locked stake.
7. **One pending call** at a time (per the prototype rule), and a pending call is
   auto-satisfied if direct repayments zero the surrendered claim's debt (the
   escrowed instrument is then burned).
8. **Fee-claim rank ties**: haircut slices carry the source claim's priority
   rank, as directed. Within a rank, claims pay in creation order (a claim
   before its own slices) rather than strict pro-rata — the closest simpler
   rule, chosen because a caller's request is denominated against their own
   claim; the deviation from pro-rata is disclosed here per the brief.
9. **Servicing as a separate ledger**: the collateral invariant forbids taking
   servicing out of claim payments or collateral, so servicing accrues as the
   borrower's own obligation to the fee recipient and is collected
   automatically inside the borrower's repayment/withdrawal/renewal
   transactions. A waterfall does not collect it (the borrower isn't a party
   to a lender's surrender); it survives claim settlement and write-off until the
   borrower's next such transaction, and it blocks nothing but the borrower's
   own exit transactions, where it is collected first.
10. **Vault position stays account-based in v1**: tokenizing the borrower's
    vault position was optional in the brief; the claim side carries the
    transferability the design needs, and a position NFT is a documented
    next step rather than half-built surface.

## Remaining path to mainnet (none of this is done)

**No external audit and no outside counsel are planned — the owner's direction
is "We don't hire anyone."** That is stated plainly, not dressed up: the trust
load is carried instead by the in-house route below and by conservative staged
caps at launch. PROTOCOL.md's audit/legal gates are superseded by this
direction; this file is the record of that change.

1. ~~Fund the testnet deployer → deploy to Sepolia~~ **Done 2026-12-27** (see
   the deployment record at the top of this file). Still open in this step:
   verify sources on a Sepolia explorer (blocked on an Etherscan API key —
   see the record) and run the acceptance gates from PROTOCOL.md against the
   live testnet deployment. (The fuzz, invariant and formal layers
   PROTOCOL.md asked for as future work now exist — see VERIFICATION.md.)
2. **In-house security review** (the substitute for an external audit, per the
   owner's direction): an operator-run review of the full codebase; heavy
   Foundry fuzz + invariant testing on the waterfall/interest/shortfall
   accounting (in the suite, always on); Halmos formal proofs of the core
   properties, published in this repo (VERIFICATION.md) so anyone can re-run
   and check them; adversarial token behavior (fee-on-transfer, callback,
   reentrant tokens) kept out by the allowlist and reviewed as a class.
3. Deploy `UniswapV3SwapAdapter` with verified mainnet router/quoter/WETH
   addresses and per-token pool verification; integrate the real token registry
   (actual USDC/WBTC/wrapped-SOL contracts and wrapper custody review).
4. Real staking: validator operator architecture, withdrawal credentials,
   beacon-state proofs for balances/rewards/penalties (PROTOCOL.md §8–9).
5. **Enforceability**: the owner's framing governs — *"The code is the
   enforceability opinion."* No outside counsel will opine on non-recourse
   shortfall treatment, waterfall enforceability, lender licensing exposure,
   or the "Pristine" name. What the protocol does is what the contracts do;
   the published proofs are how anyone checks it.
6. **Staged launch caps**: initial mainnet deployment, if it ever happens,
   carries conservative per-vault and aggregate value caps, raised in stages
   as the live system earns confidence — the caps, not a firm's letter, are
   the risk control.
7. Only then: a mainnet decision, made by a human, with real funds — out of
   scope for this build.

## Front ends — landing page, API, AI interface (added 2026-12-27)

Three pieces were built against the live Sepolia deployment above. All three
are in this repo; none of them custodies keys, and none touches mainnet.

- **Landing page — `web/`** (plain static HTML/CSS, no JavaScript, no build
  step). Live at **https://pristine-cash.vercel.app** (Vercel project
  `pristine-cash`, `prj_T9ob75pQsmPZ24ecHQbHqlcgZ9dN`, Jim's personal team;
  production deployment `dpl_HnbQekyD2QochswbtrHsGcFoYbs9`). Pages:
  `index.html` (what it is, how it works, the locked fee table, the proof
  stack with the Halmos timeouts stated, the Sepolia addresses labeled
  TESTNET) and `docs.html` (API + MCP overview). **Copy correction
  2026-12-27:** the fees section previously stated "Fees never come out of
  the collateral." That was wrong per Jim's design correction (Dec 26,
  23:08 ET): servicing (0.1%/yr) IS taken in ETH out of the collateral —
  it is the named exception; all other fees never touch collateral. The
  line now reads "Fees never come out of the collateral — except
  servicing: a tenth a year, taken in ETH. It's the only one." Redeployed
  (production deployment `dpl_5nq3NmaLKGmDBzaravLppjdkgRAF`) and verified
  in the live HTML. **Copy flip 2026-12-27:** per Jim's direction (Dec 26,
  23:11 ET) the same line was rewritten to state what the fees are,
  positively, instead of leading with the negation: it now reads "One fee
  comes out of the collateral: servicing, a tenth a year, taken in ETH.
  Every other fee is paid on top — your collateral is otherwise
  untouched." Same facts (servicing is the only fee drawn from collateral,
  0.1%/yr, in ETH). Redeployed (production deployment
  `dpl_Are1NoixFwKevDZ6WQqDQzb9F5PQ`) and verified in the live HTML.
  **Remaining step:**
  pristine.cash still resolves nowhere — pointing the Porkbun DNS at this
  Vercel project is deliberately not done yet (owner's word).
- **REST API — `api/`** (Node, ethers v6; run: `cd api && npm install &&
  npm start`; env `RPC_URL`, `FACTORY_ADDRESS`, `PORT`). Read endpoints
  (`/protocol`, `/vaults`, `/vaults/:address`, `…/offers`, `…/loans`,
  `…/loans/:loanId`, `…/claims/:tokenId`, `…/fees`) read live Sepolia state;
  transaction endpoints (`POST /tx/propose-offer`, `…/accept-offer`,
  `…/repay-direct`, `…/transfer-claim`, `…/surrender`) return UNSIGNED
  payloads for a wallet to sign. An optional demo-execution mode
  (`DEMO_EXECUTE=1` + `DEMO_SIGNER_KEY_FILE`, off by default, testnet key
  only) can sign and send; with it off, `execute: true` is refused with a
  403. OpenAPI spec: `api/openapi.yaml`; curl examples: `api/README.md`.
  Verified 2026-12-27 against the live deployment: protocol/vault/loan/
  claim reads match the deployment record (loan 0: 1,000 tUSDC principal,
  deployer holds claim #1); all five builders' payloads decode to the exact
  contract calls; demo gating verified (403 when off). **The API is not
  deployed anywhere yet — it runs locally.** Note the default public RPC
  (sepolia.drpc.org) rejects large JSON-RPC batches and wide `eth_getLogs`
  ranges; `api/src/chain.js` disables batching and halves log ranges
  adaptively.
- **AI interface (MCP) — `mcp/`** (Node, `@modelcontextprotocol/sdk`, stdio;
  run: `cd mcp && npm install && npm start`). Thirteen tools —
  `pristine_protocol_info`, `pristine_list_vaults`, `pristine_get_vault`,
  `pristine_list_offers`, `pristine_list_loans`, `pristine_get_loan`,
  `pristine_get_claim`, `pristine_get_fees`, and action tools
  `pristine_propose_offer`, `pristine_accept_offer`, `pristine_repay_direct`,
  `pristine_transfer_claim`, `pristine_surrender` — all chain logic imported
  from `api/src/chain.js`. Action tools return unsigned payloads by default;
  with demo mode on (`DEMO_EXECUTE=1` + `DEMO_SIGNER_KEY_FILE`) they can
  execute with a testnet-only key. Verified end-to-end 2026-12-27 with a
  test MCP client: 13 tools listed, reads match chain state, and one live
  demo write — `pristine_propose_offer` (10 tUSDC @ 500 bps on the demo
  vault) executed in tx
  `0xed5fd8c21b10454daa96d2fb34812f7edafd4acb306332cb4fd4f3a0c448f6df`,
  creating offerId 1, confirmed open by a follow-up read.

Two facts these builds surfaced, recorded plainly:

- **The factory now has a second vault** —
  `0xEc51C4001d05BC9BACE02aC7cF78e9590a0B92D9`, borrower = deployer,
  `lockoutDuration` = 900 seconds. It is the short-lockout enforcement-test
  vault created by the parallel testing work, not part of the deployment
  record above; `vaultCount` on the factory therefore reads 2, and the API
  and MCP enumerate both vaults correctly.
- **The Sepolia deployment predates the locked fee policy.** The contracts
  deployed above carry the earlier fee generation (live reads: origination
  50, servicing **25**, repayment **25**, enforcement 50, staking spread
  1000, transfer 50 bps; on-chain maximums 500/500/500/1000/5000/1000). The
  current source in this repo carries the owner's locked policy — the
  clean stack: origination 0.5% (50 bps), servicing 0.1%/yr (10 bps),
  claim transfer 0.5% (50 bps), staking spread 10% (1000 bps), with the
  repayment and enforcement fees cut entirely — and the maximums equal to
  those values so the dials only turn down. The API and MCP report live
  on-chain values, so they show the deployed generation's numbers; the
  landing page's fee table shows the locked policy and its testnet section
  discloses this difference. The locked policy governs every future
  deployment; nothing already deployed was altered. (The landing page's
  fee table was updated to this clean stack and redeployed to production
  on 2026-12-27.)
