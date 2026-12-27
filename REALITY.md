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

**Code-generation note:** this run — like the deployment above — exercised
the PRE-clean-stack contracts: six fees (including the 0.25% repayment fee
and 0.5% enforcement fee visible in the amounts below), lender-proposed
offers, and a vault-wide lockout. The clean stack, borrower-set terms,
per-loan lockout, ETH servicing and auto-stake documented further down
govern the NEXT deployment; nothing in this section was re-run against
them, and nothing was redeployed.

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
  native-ETH-only collateral; borrower-gated deposits/withdrawals; **all
  collateral auto-stakes on deposit** (see the staking bullet below); offers
  are **posted by the borrower** on the borrower's own four-field terms and
  **funded** by a lender exactly as posted (see the term-sheet bullet below);
  **no origination LTV cap**; priority strictly by funding order, never reset;
  simple actual/365 interest rounded up per accrual, applied interest-first;
  **no repayment fee** (cut entirely, Dec 26, 2026); direct repayment of any
  creditor; collateral-funded repayment of the senior creditor only, via
  exact-output swaps bounded by a caller-set maximum ETH input; a **per-loan
  enforcement lockout** — each claim's own unlock time is set at funding from
  the lockout years on the borrower's posted terms — during which **no lender
  can force anything and no price is read anywhere**; post-unlock enforcement
  by surrender with a senior-first waterfall (seniors in full, then only the
  surrendering holder's ask, juniors below untouched); pending surrenders
  against staked collateral with exit requests, staking freeze, and junior
  lending still open; terminal shortfall settlement that records per-loan
  lender losses and zeroes the borrower's obligation (non-recourse
  accounting); debt-free renewal that closes old-epoch offers (with per-loan
  clocks there is no vault clock for renewal to restart — semantics change,
  Dec 26, 2026).
- **Enforcement by surrender — there is NO call function.** A lender enforces
  by safe-transferring their claim NFT to the vault contract; the transfer's
  receiver callback runs the enforcement waterfall in the same transaction.
  In the owner's framing: **presenting the instrument is the call; the
  contract won't accept it before that claim's lockout ends.** Before a
  claim's own unlock time the contract REFUSES receipt — any transfer of a
  claim NFT to the contract reverts — so the instrument physically cannot be
  presented early. (Being PAID by another claim's surrender was never gated:
  the waterfall pays seniors in full regardless of their own unlock times.)
  The amount rides in the transfer's data field (empty/`0` = the full claim;
  a second word bounds the ETH the waterfall may spend). Surrender is
  redemption/extinguishment, NOT a holder-to-holder transfer, so the transfer
  haircut does NOT apply to it. The surrendered token is burned when its claim
  is extinguished, returned to the surrendering holder when a balance remains,
  and held in escrow by the vault while a surrender pends against staking
  exits (cancelling the pending call returns it). A senior claim settled by
  someone else's surrender keeps its token; its claim settles to zero on the
  record.
- **ERC-721 claims** — every funded loan mints a claim NFT (the vault itself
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
  the normal repayment/waterfall paths. The haircut shaves principal +
  interest only: the source claim's accrued servicing ledger stays whole
  with the source claim, and the slice accrues its own servicing on its
  pro-rata share of the claim's ETH basis. Total claims against the vault are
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
  `fundOfferWithPermits` additionally accepts EIP-2612 permits for both
  legs so funding stays single-transaction where a loan currency supports
  permits (EOA/agent-EOA signers; contract-wallet signers use standing
  allowances, which every agent framework already handles, or batch
  approve+call in one UserOperation). A complete event stream (offers,
  funding, claims minted/transferred with haircut, per-claim waterfall
  payments, repayments, servicing collection, staking moves) lets an agent
  reconstruct full protocol state from logs alone. Verified by tests: a mock
  contract wallet acts as lender (funds, holds, transfers a claim) and as
  borrower (opens a vault, deposits, posts terms, repays) end-to-end, plus an
  ERC-1271 validation mock and the permit funding path. The borrower's
  vault position itself is NOT tokenized in v1 — vaults stay account-based;
  a vault-position NFT is a documented next step, not a silent omission.
- **Contract sizing** — the vault is feature-dense; creation is split so every
  contract fits EIP-170 with margin: the factory (2,158 B runtime) deploys a
  VaultDeployer (23,503 B — 1,073 B under the limit) which creates vaults
  (21,493 B) and per-vault staking managers as EIP-1167 clones of one shared
  implementation (identical code, per-vault storage). (The Dec 26 changes —
  clean stack, ETH servicing, auto-stake, per-loan lockout, reputation
  counters — initially pushed the VaultDeployer ~838 B OVER the limit; the
  vault's revert strings were converted to custom errors, which brought
  every contract back under with over 1 KB of margin on the deployer.)
- **PristineFactory** — creates vaults + staking managers; its owner is the
  vaults' admin for the token allowlist, the fee ratchet, the fee recipient
  and the wSOL cap. The admin cannot move funds.
- **Borrower-set terms — the term sheet is exactly four fields**
  (owner-directed, Dec 26, 2026). The owner's rule, verbatim: **"It's always
  the borrower setting the terms."** A borrower posts the terms they are
  willing to borrow on, bound to their vault; a lender's only counterparty
  action is FUNDING those terms unchanged — funding takes no term parameters
  and cannot alter amount, rate or lockout. The term sheet, verbatim as the
  owner defined it: **currency, amount, rate, lockout years.** That is the
  complete term sheet; nothing else is a term. The offer struct carries
  exactly those four (loan token, principal, rateBps, lockoutYears) plus
  posting mechanics (expiry, epoch, open flag) — the earlier `lender` field
  was stripped: who funds an offer is recorded on the loan at funding, never
  a term. The lockout is a priced term of each offer, in the owner's
  framing: "u can set that period in years along with the rate" — at
  funding, the claim's unlock time = funding time + lockout years × 365
  days; 0 years is a legitimate term, 100 years is the sanity cap (posting
  above it reverts), and there is no protocol minimum. The deployed Sepolia
  vaults predate all of this (vault-wide 5-year demo lockout / 900-second
  test vault, lender-proposed offers) and keep their creation-time code.
- **Reputation is a protocol feature** (owner-directed, Dec 26, 2026). The
  owner's framing, verbatim: **"All repayments are public so the borrower
  can gain rep."** Repayment history is a public, first-class record:
  every repayment path (direct, collateral-funded, waterfall claim payment,
  shortfall write-off) emits a complete event carrying borrower, loanId,
  amounts and outcome (`fullyRepaid` marks the closing payment), so any
  indexer can reconstruct a borrower's full history from logs alone. The
  vault also keeps on-chain counters (`loansTaken`, `loansFullyRepaid`,
  `loansShorted`, `totalRepaid`, `totalShortfall` — the two totals are raw
  loan-token unit sums across the vault's tokens, indicative; per-loan truth
  is in `loans` and the events). Reputation is the protocol's underwriting
  layer: it is how a no-liquidation, no-credit-check market underwrites,
  and it is what lets proven borrowers borrow beyond their collateral's
  market value.
- **Fee stack — THE CLEAN STACK (owner-directed, Dec 26, 2026)** — exactly
  FOUR protocol fees, all routed to a single `feeRecipient` address. The
  owner's one-sentence model, verbatim: **"Half a percent to open, a tenth
  a year, half a percent when a claim changes hands, ten percent of the
  staking yield. Nothing else."** Every fee executes automatically inside
  its triggering transaction — no admin collection calls, no manual
  claiming, no off-chain steps. **The four values are BOTH the initial
  values every vault starts with AND the hard on-chain maximums — and the
  dial only turns down: `setFeeParams` is a one-way ratchet, so a fee can
  be lowered (to zero) by the protocol owner through the factory but can
  never be raised, not even back up after a lowering. Fees can never go
  up.** (This supersedes the original six-fee stack and its loose bounds —
  5%/5%/5%/10%/50%/10%. The repayment fee and the enforcement fee were CUT
  entirely on Dec 26, 2026 — removed from the code, not zeroed: no storage,
  no setters, no events. Servicing was cut from 0.5%/yr to 0.1%/yr the same
  day, and the owner settled its cap explicitly: 0.1%/yr is the welded
  ceiling — initial value = maximum = 10 bps.) The already-deployed Sepolia
  contracts predate this policy and keep their creation-time code and
  settings (0.5% origination / 0.25%/yr servicing / 0.25% repayment / 0.5%
  enforcement / 10% spread / 0.5% haircut, two-way setters inside the old
  bounds); the Dec 26–27 live Sepolia runs used that pre-cut code. Nothing
  was redeployed; the clean stack governs all future deployments. Values:
  - *Origination* — 0.5% of principal (50 bps; hard maximum 50 bps), paid by
    the BORROWER in the loan currency from the borrower's own funds in the
    funding transaction. The lender disburses the full principal and the
    borrower receives it in full; the fee is a separate pull, never netted
    from proceeds.
  - *Servicing* — 0.1% per year (10 bps/yr; hard maximum 10 bps/yr — the
    welded ceiling). The owner's rule, verbatim: **"The servicing fee is
    always us taking ETH — it's always out of collateral."** Servicing is
    denominated and collected **in ETH, drawn out of the borrower's
    collateral** — it is the one named exception to the collateral invariant
    below. Mechanics: at funding, the loan records a servicing basis = the
    principal's ETH value at the swap adapter's exact-output quote (the
    protocol's own execution price; on the mock adapter this includes its
    0.3% pool-fee markup). Servicing accrues on that basis at 10 bps/yr
    (actual/365, rounded up) into a per-claim ETH ledger; the basis scales
    pro-rata as principal settles and moves pro-rata to haircut slices. The
    ledger is **never part of a lender's claim** and is never netted out of
    any loan-token payment — repayments arrive whole. At the settlement
    moments (direct repayment, collateral-funded repayment, withdrawal,
    renewal) the accrued servicing is drawn from the vault's liquid ETH to
    the fee recipient, capped at the accrued amount — the draw never
    exceeds the ledger. If liquid ETH is short because collateral is
    staked, the draw takes what is liquid and requests staking exits for
    the deficit; the remainder stays in the ledger and is drawn at the next
    settlement touch after the exits land. A waterfall does not collect it
    (the borrower isn't a party to a lender's surrender); it survives claim
    settlement and write-off until the borrower's next settlement touch.
    Parameter changes apply prospectively: accruals checkpoint under the
    old rate first.
  - *Staking spread* — 10% of staking rewards (1000 bps; hard maximum 1000
    bps), taken only out of reward YIELD at exit completion, never out of
    staked principal. If the forward to the recipient fails, the ETH stays
    in the vault as collateral and a `FeeForwardFailed` event is emitted —
    a failed fee transfer can never brick an exit or a pending call.
  - *Transfer haircut* — 0.5% of a claim's outstanding principal + interest
    (50 bps; hard maximum 50 bps) on every holder-to-holder claim-NFT
    transfer, taken as a slice of the claim itself and minted to the fee
    recipient as a fee claim at the same rank (see the claims bullet above).
    No cash moves at transfer time. Surrender is redemption, not a
    transfer: no haircut on surrender.
  - *Repayment fee — CUT (Dec 26, 2026).* Repaying costs nothing beyond the
    debt itself and the accrued servicing. Removed from all repay paths.
  - *Enforcement fee — CUT (Dec 26, 2026).* The waterfall pays creditors
    per the waterfall with NO protocol cut of recoveries, and the
    surrendering holder pays nothing on top. (This supersedes judgment
    call 4 below: the fee was an owner-directed addition in an earlier
    build, removed by the same owner.)
- **THE COLLATERAL INVARIANT (named design invariant, owner-directed,
  restated Dec 26, 2026): no fee except servicing may touch collateral, and
  servicing's draw is capped by its 0.1%/yr accrual.** Collateral ETH moves
  ONLY via: borrower deposits, servicing draws (≤ accrued servicing),
  waterfall payments to creditors, staking allocation/exit, and debt-free
  withdrawal. Origination is paid by the borrower in the loan currency from
  the borrower's own funds; the staking spread comes only out of reward
  yield; the transfer fee is a claim haircut that moves no cash at all.
  The restated invariant is formally stated in VERIFICATION.md (P10,
  restated — the earlier "fees never touch collateral" form was proven
  against the pre-servicing-draw code and no longer describes the
  protocol).
- **wSOL settlement-size cap (owner-approved interim policy, Dec 26, 2026:
  cap, don't drop)** — Ethereum-mainnet wrapped SOL is the protocol's weak
  leg: its largest Uniswap V3 pool holds ≈ $235K TVL, two orders of magnitude
  thinner than the USDC/WBTC pools, so a large wSOL claim could not be
  settled by the waterfall at any sane price. Rather than dropping wSOL as a
  loan currency, origination of wSOL-denominated loans is capped: a vault
  rejects funding of a wSOL offer whose principal exceeds `wsolLoanCap`
  (default **250 wSOL**, 9 decimals — ≈ $15K at the ~$60 reference price in
  force when the policy was set, ~6% of the main pool's TVL). The cap binds
  principal only, only for the configured wSOL token, is enforced at offer
  funding (where the exposure is created), and is admin-adjustable
  through the factory exactly like the fee parameters, so it tracks measured
  pool depth. It is inert until `wsolToken` is configured with the canonical
  wSOL address. Covered by `test/PristineWsolCap.t.sol` (6 tests).
- **Tests & verification** — 63 offline Foundry tests (unit/acceptance, ERC-721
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
- **Staking.** **ALL collateral is automatically staked (owner-directed,
  Dec 26, 2026):** when a borrower deposits ETH into a vault, the vault
  routes every whole 32 ETH tranche the liquid balance can form into the
  `StakingManager` in the same transaction (one position per deposit batch,
  capped at the manager's 2,048 ETH position maximum); the sub-tranche
  remainder stays liquid. Enforcement against staked collateral runs through
  the pending-call/exit path, and servicing draws reach staked collateral
  via exit requests (see the fee bullet). `StakingManager` escrows ETH in
  32-ETH-unit positions and accrues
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

1. **Lockout start** — SUPERSEDED (Dec 26, 2026): the original call (lockout
   begins at vault opening, from construction) is gone. The lockout is now a
   priced term of each borrower-posted offer: each claim's clock starts at
   its own funding, runs for the offer's stated lockout years, and no
   vault-wide clock exists. See the term-sheet bullet above.
2. **Loan proceeds**: at funding, lender funds transfer directly to the
   borrower (they are loan proceeds, not collateral). The vault never custodies
   loan tokens except transiently inside a repayment/surrender.
3. **Fee levels and recipient**: PROTOCOL.md left fee levels/recipient "subject
   to approval"; the owner approved the fee stack documented above, with a
   single `feeRecipient` for the whole protocol (the deployer on Sepolia,
   repointable by the owner). **Mainnet intent (recorded Dec 26, 2026):** the
   owner created a dedicated Pristine wallet,
   `0x77efa13fd649f658ed7b6529ea816ddf292bb83e`, which is the intended MAINNET
   `feeRecipient` and operator address — that is where all protocol fees are
   meant to land at mainnet. This is documentation of intent only: the Sepolia
   deployment configuration is unchanged, and the testnet deployer/operator
   stays as-is on testnet. Fee levels were settled by the owner on Dec 26,
   2026 as the CLEAN STACK: origination 0.5%, servicing 0.1%/yr, transfer
   haircut 0.5%, staking spread 10% — as both initial values and hard
   maximums, adjustable downward only — with the repayment and enforcement
   fees cut entirely (see the fee-stack bullet above); the deployed Sepolia
   contracts keep their original settings.
4. **Enforcement fee — added, then REMOVED, both owner-directed**: an earlier
   build charged 0.5% of waterfall recoveries (first deducted from the
   recovery, then on top from the surrendering holder's own funds). On
   Dec 26, 2026 the owner cut the enforcement fee entirely as part of the
   clean stack: the waterfall now pays creditors with no protocol cut and
   the surrendering holder pays nothing on top. This call is superseded;
   it is kept here so the history isn't silently folded away.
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
9. **Servicing as a separate ETH ledger, drawn from collateral**: the owner's
   Dec 26, 2026 correction ("The servicing fee is always us taking ETH —
   it's always out of collateral") inverted this call's original premise.
   Servicing accrues as the borrower's own ETH obligation to the fee
   recipient (on the principal's ETH value at funding) and is drawn out of
   the borrower's collateral at the borrower's repayment/withdrawal/renewal
   transactions — never netted out of a claim payment. A waterfall does not
   collect it (the borrower isn't a party to a lender's surrender); it
   survives claim settlement and write-off until the borrower's next such
   transaction, and it blocks nothing but the borrower's own exit
   transactions, where it is drawn first. Servicing is the named exception
   to the collateral invariant; see the fee-stack bullet for the full
   mechanics.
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
  contract calls; demo gating verified (403 when off). **At that
  verification the API was not deployed anywhere — it ran locally; see the
  Dec 27, 2026 public read API launch note below for the production
  hosting configuration.** Note the default public RPC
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
- **FOLLOW-UP FLAGGED (Dec 26, 2026, not done in this run):** the API and
  MCP tool descriptions — and the endpoint/tool names themselves
  (`propose-offer` / `accept-offer`, `pristine_propose_offer` /
  `pristine_accept_offer`) — still speak the pre-correction flow, in which
  a lender proposed terms and the borrower accepted them. Per the owner's
  rule ("It's always the borrower setting the terms"), the wording needs a
  pass to match the protocol as it now stands: **the borrower posts terms,
  the lender funds them** (`proposeOffer` is borrower-only and carries the
  four-field term sheet including lockout years; the counterparty call is
  `fundOffer` / `fundOfferWithPermits`). The API/MCP were NOT rebuilt in
  the Dec 26 fee/terms run — they still target the deployed Sepolia
  generation's ABI, which is consistent with the note below, but the
  descriptions should not be read as the protocol's current semantics.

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

**Public read API launch configuration (Dec 27, 2026).** The REST API's
read `GET` routes (`/protocol`, `/vaults…` including
offers/loans/claims/fees, and `GET /profile/:address`) are now gated by a
**public read key** — public by design, published in `api/README.md`,
`api/openapi.yaml`, `web/docs.html`, and on the terms page
(`web/terms.html`), which always carries the current key. Current key:
`pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea`, sent as
`x-api-key` or `Authorization: Bearer <key>`; missing/wrong is 401
(timing-safe comparison). Rotation is env-led via `PUBLIC_READ_API_KEY`.
The key is read-only: presenting it on a profile mutation
(link/challenge/verify/unlink) is rejected 403 before normal handling,
and it is never accepted by `/tx/*` or `/auth/*`. `/health` stays public;
`/auth/*` session/OAuth behavior is unchanged (its Bearer is a session
JWT, not the read key). In-memory fixed-window rate limiting (no new
dependencies): **120 requests/minute per public key and 120/minute per
client IP** (env overrides `PUBLIC_READ_KEY_RATE_LIMIT_PER_MINUTE` /
`PUBLIC_READ_IP_RATE_LIMIT_PER_MINUTE`); excess is 429 with
`Retry-After`. Public production base URL:
**https://pristine-cash.147-182-162-151.sslip.io** — the launch
configuration is hosting on the Proof of Wubs droplet (147.182.162.151)
via systemd + Caddy HTTPS, being stood up separately (parent/integration
step; not deployed by the API change itself). Tests:
`api/test/public-read-api.test.mjs` (`cd api && npm test`) covers key
success (both headers), 401s, the 403 write rejection, and the rate
limiter. Instagram sign-in stays **unconfigured/503** (no Meta app), as
recorded below.

## Borrower profiles, Instagram link + Instagram sign-in (Dec 27, 2026)

Added to `api/` and `mcp/` at the owner's direction (linking is OPTIONAL,
off-chain only — no contract changes, nothing redeployed):

- **Profile layer — `api/src/profiles.js` (REAL).** A record keyed by
  wallet address: `{ address, socials: { instagram: { handle, igUserId,
  status, linkedAt, updatedAt } | null }, updatedAt }`, stored in
  `api/data/profiles.json` (JSON file store, created on first write,
  gitignored; `PROFILES_FILE` overrides). The `socials` object is generic
  so other networks slot in without a schema change.
- **Status levels (honest).** `claimed` = the wallet signed the canonical
  link message (EIP-191 personal_sign) binding address + handle — proves
  the wallet claims the handle. `verified` additionally requires the
  bio-code flow: `POST …/instagram/challenge` issues a 30-minute code,
  `POST …/instagram/verify` runs a PLUGGABLE bio checker. **The default
  checker is a STUB that reports "unavailable"** (reading a bio needs
  Instagram access the API does not have): verify returns
  `verification: "unavailable"` and the link stays `claimed`. A unit test
  with a working stub checker proves the `verified` upgrade path,
  including storing the checker's `igUserId`. Nothing fakes `verified`.
- **Endpoints (REAL, tested).** `GET /profile/:address` (on-chain rep +
  socials), `POST /profile/:address/instagram/link`,
  `POST …/challenge`, `POST …/verify`, `DELETE …/instagram` (wallet
  signature over the canonical unlink message, or an IG session for the
  same address). Writes are signed-message based only — the API still
  never custodies keys.
- **Reputation read (REAL, with a deployment caveat).** `chain.js` gained
  `getBorrowerRep(address)`: it aggregates the vault counters
  (`loansTaken`, `loansFullyRepaid`, `loansShorted`, `totalRepaid`,
  `totalShortfall`) across the borrower's vaults using a minimal ABI
  fragment. **The deployed Sepolia vaults predate the counters**, so for
  existing borrowers the profile honestly returns `reputation: null`,
  `reputationAvailable: false`, and a `reputationNote` saying so
  (verified live against the deployer-borrower profile). The counters
  exist in the current source and will read live on the next deployment.
- **Instagram sign-in — `api/src/auth.js` (REAL flow, UNCONFIGURED in
  practice).** `GET /auth/instagram` 302s to Instagram's OAuth authorize
  URL; `GET /auth/instagram/callback` exchanges the code, fetches the IG
  user id + username, resolves the profile whose link matches (by
  immutable `igUserId` first, then handle; claimed or verified), binds
  `igUserId` onto the profile on first resolution, and issues a session
  JWT (HS256 on node:crypto, `API_SESSION_SECRET`, 7-day expiry).
  Unlinked IG accounts get `404 no_linked_wallet` with the IG id/username
  so a client can continue into the link flow. `GET /auth/me` returns the
  session's address + profile. **HARD RULE: a session can read the profile
  and manage profile/socials only — it is never accepted by `/tx/*` and
  is not a signing path.** Without `IG_APP_ID` / `IG_APP_SECRET` /
  `IG_REDIRECT_URI` / `API_SESSION_SECRET` the auth endpoints return 503
  "not configured" — **no Meta app exists yet**; creating one (plus Meta
  app review) is a later owner step. The flow was tested end-to-end
  against a MOCK Instagram (code exchange, profile fetch, linked and
  unlinked resolution, session issue, `/auth/me`, 503 behavior): 25/25
  checks passed, plus MCP profile tools 5/5 (16 tools total; MCP has NO
  session auth — wallet signatures only).
- **Docs.** `api/README.md`, `api/openapi.yaml` (22 paths), and
  `mcp/README.md` cover the endpoints, the status levels, the checker
  stub, and the session security rule.
