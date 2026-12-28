# Pristine v1 — what is real, what is not

**Status: built, tested (123/123 offline Foundry tests passing — the 89
pre-existing unit, claims,
agent-wallet, wSOL-cap, fuzz, invariant and SSV suites — plus 8/8 mainnet fork
tests against the canonical Uniswap contracts; see VERIFICATION.md),
deploy-ready. **DEPLOYED TO SEPOLIA on 2026-12-27, and REDEPLOYED on
2026-12-27 (Phase 3) with the panel-fixed generation** — the current
deployment record is the Phase 3 record below; the original Dec-27 record
and its lifecycle section are kept, marked superseded. On the Phase 3
deployment, factory, mock swap adapter, three test tokens and the demo
vault are live on chain 11155111, and a live smoke test exercised
borrower-posted offer → funding → claim NFT, a whole-amount claim
transfer, and a senior-first surrender waterfall on a short-lockout
(0-year per-loan term) test vault. The Phase 3 deployment was made
TWICE on Dec 27, 2026: the first Phase 3 deployment (factory
`0x2C95eE3aae91C188ac06FD286af226Ad1801b820`) carried the panel-fixed
generation but was superseded the same day by an owner design
correction to the servicing basis (see the correction note in the fee
stack section), and the deployment was re-run with the corrected code
(factory `0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b` — the CURRENT
deployment). Both records are kept below. The first deployment additionally
executed the FULL lifecycle — transfer haircut, repayment, post-lockout
surrender waterfall, partial surrender, and terminal shortfall — live on
its dedicated short-lockout test vault (see the lifecycle section below),
against that generation's code. No mainnet anything exists. No real
funds are involved anywhere.**

## Sepolia deployment record (2026-12-27) — SUPERSEDED by the Phase 3 redeploy below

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

## Phase 3 redeploy — panel-fixed generation (2026-12-27) — SUPERSEDED same day by the servicing-correction redeploy below

The Phase 2 panel fixes required a VaultDeployer re-split before the
factory creation path could be used at all (VaultDeployer was 25,975 B,
1,399 B over EIP-170): PristineVault's creation code (25,343 B) is now
held in two pure data contracts (`VaultInitCodeA` / `VaultInitCodeB`)
deployed from VaultDeployer's constructor; `deployVault` concatenates
the chunks, appends the ABI-encoded constructor arguments, and CREATEs
the vault (byte-identity with a directly deployed PristineVault was
verified in a throwaway test). Sizes after the split: VaultDeployer
**1,412 B**, VaultInitCodeA **14,982 B**, VaultInitCodeB **15,275 B**,
PristineVault **23,956 B**, PristineFactory **2,147 B** runtime /
33,549→39,455 B init — all inside their limits. Offline suite: **119/119
passing**. The SSV manager remains UNWIRED (escrow StakingManager
wiring, exactly as before).

Deployer: `0x72507af23bD98759824903A3EBb4AdE7877DA0eb`; balance before
**0.070510498191171843 ETH**, after deployment **0.070499076243414259
ETH** (deployment cost ≈0.0000114 ETH at this Sepolia's nominal gas
prices). All 15 script transactions landed in blocks
**12425844–12425845** with status 0x1, using the unchanged
`script/Deploy.s.sol` (same configuration as the first deployment:
feeRecipient = deployer, swapAdapter = mock, demo borrower = deployer,
adapter stocked with 100M tUSDC / 100K tWBTC / 10M tWSOL).

| Contract | Address | Deploy tx | Gas used |
|---|---|---|---|
| tUSDC (TestToken) | `0x28C5C52B020D144dBF4220c3dC98C116CB7728d0` | `0x02a7ac1c8f7724c090a22ab0efd6f161579857dc8650b7b7affd509a83f17654` | 3,121,998 |
| tWBTC (TestToken) | `0x5F031633DD35B9F60e54b555F638AFE1A92aa9e5` | `0x9bbb12768e13e36f4e95889e2ae0491938deee842aa892a5c19293c32d6f1e40` | 3,121,998 |
| tWSOL (TestToken) | `0xC9eBa814F4A9AcD92DE8FD91661A246f23Ed069A` | `0xc6af5a3d2760e2aaf029d08f6f68f92001b3fcee62bf80e019af5012e29a5b91` | 3,121,998 |
| MockSwapAdapter | `0x6F1B975545fF968Bd6bCBB338F9062A8948Ea709` | `0x1b458b58638fd0dfda594d3445594fedefb14d783c291e22e560cfb1c2d2c0f4` | 3,797,224 |
| PristineFactory | `0x2C95eE3aae91C188ac06FD286af226Ad1801b820` | `0x07d48960ff176df7e2c24eab51dec6be18764610b36903c4b23e3d51b922efe5` | 60,532,051 |
| DemoVault (via factory) | `0x5eCcD451127702b4E4a2C1cac09e147594607774` | `0xd64aa931a9b064a4c59bf04fff07188cfca06a00d7d43c3dcc6192194a6ef266` (createVault call) | 38,978,651 |

VaultDeployer (inside the factory): `0xC5b0E6d4eaa136cE5890BD65f3B9edFCb068783c`;
init-code holders A `0x0965D4DEB4C901FeA40ca69591b7865605161A0f`, B
`0xb998133e97FB59126805F84D492073277d11AaAb`. Read-back verified: code
at all addresses (demo vault runtime exactly 23,956 B); factory
`feeRecipient` = `swapAdapter` owner = deployer wiring as configured;
`vaultCount` = 1, `vaults(0)` = demo vault; demo `borrower` = deployer.

**Live smoke (this deployment).** Actors (fresh testnet-only wallets,
funded 0.002 ETH each from the deployer): lender A
`0x0A294c2A4ea22A25E158a919f9E388F0e8c4DCB3`, junior lender B
`0xed9813876BFa595cDAB6A538B0D1400A95A512Ff`, holder C
`0x6b7E06799B59787478769bC0adeA7d56286DaE9D`. Amounts are smaller than
the first deployment's run — the deployer's balance was 0.0705 ETH,
not 0.655 ETH (see the balance note in the corrected record below).
1. **Offer → fund → claim NFT (demo vault).** Borrower (deployer)
   posted 100 tUSDC @ 500 bps, 5-year lockout; A funded it
   (`0x65d1baa9a3471f66a02ca9746d526b945823fd23aea5ff7c9559ef13eeccae86`).
   Read-back: `loanCount` = 1, `ownerOf(1)` = A, `debtOf(0)` =
   100,000,000 units, borrower received the full principal (origination
   fee paid from the borrower's own funds; the deployer is also the fee
   recipient, so its net token delta was +100 tUSDC).
2. **Whole-amount claim transfer.** A safe-transferred claim tokenId 1
   to C (`0xe8e0b0f8f45742e271e163d2cefc6fc98ae50d5ac19ebf6c9ce86986c24ec8cb`):
   principal unchanged (100,000,000), priority unchanged (1),
   `loanCount` unchanged (1 — nothing minted), C's NFT balance 1 / A's
   0; `debtOf` moved only by interest accrual (100,000,000 →
   100,000,002 units). Nothing was shaved.
3. **Short-lockout test vault.** In the current generation the lockout
   is a per-loan term in YEARS, so the shortest test vault uses
   0-year-lockout offers (unlock = funding block; the Dec-27 900-second
   vault-wide parameter no longer exists). Test vault
   `0x06E20E117A684D4aa69621d6eFf069716DD4a7c3` (createVault
   `0xbfe02ef33329238faddc412292e5004478a3a15f379c88520f96126ac04ddecb`;
   factory `vaultCount` = 2). Borrower deposited 0.04 ETH collateral
   (`0xc39982fbfbe287b6c941f0466eac7518a64223d7523c02844ec8e5e3263a0f2a`);
   senior loan 0: A, 30 tUSDC @ 2000 bps, priority 1 (fund
   `0xda38549d8fcdf88c0c6dd7a5a7f137a4357d949d279f6a98af2fed2a9ce39896`);
   junior loan 1: B, 20 tUSDC @ 2500 bps, priority 2 (fund
   `0x2b0190b181f4243304056eafaac5c7c638d03a1d810530fd5326403249c430c6`).
   With the junior's 0-year lockout already out (block timestamp ≥ its
   unlock time), B surrendered in full
   (`0x184dca27fe3b0466d1f598567d2c07e317511d6a9569052bcc5b8e8c061a518d`):
   the receipt's `ClaimPaid` order pays the SENIOR claim first, in
   full (30,000,014 units to A), then the junior (20,000,006 units to
   B); both loans `Repaid`, principal 0; the surrendered tokenId 2 was
   burned (`ownerOf` reverts) and the senior's tokenId 1 stayed with A.
   Deployer balance after the whole run: 0.018498929834286649 ETH.

## Phase 3 redeploy — servicing-basis correction generation (2026-12-27) — SUPERSEDED same day by the SSV-wired redeploy below

Hours after the deployment above, the owner corrected the servicing
design (see the fee-stack servicing bullet): the per-loan funding-time
basis was deleted and servicing re-based on the vault's total
collateral. The code was changed, the offline suite re-run (**123/123
passing** — the 119 above plus four new tests in
`test/PristineServicingBasis.t.sol` covering accrual-starts-at-funding,
accrual-stops-at-last-close, no stacking across concurrent loans, and
basis tracking across a mid-loan deposit and a permitted partial
withdrawal; the superseded basis assertions in the older suites were
updated to the corrected semantics), the VaultInitCode chunks were
regenerated for the new creation code (25,342 B; vault runtime
**23,951 B**), byte-identity of factory-created vaults was re-verified,
and **the deployment was re-run with the corrected code**. THIS is the
current Sepolia deployment. Configuration identical (unchanged
`script/Deploy.s.sol`); SSV manager still unwired.

Deployer balance before: **0.018498929834286649 ETH**; after
deployment: **0.018476082155059309 ETH**. All 15 script transactions
landed in block **12425955** with status 0x1.

| Contract | Address | Deploy tx | Gas used |
|---|---|---|---|
| tUSDC (TestToken) | `0x6d341774316a57b20045Db70bCF21e8d93A0DB6D` | `0x21627b615cb4c78f755fa76dfe0c2dd36c2d509f9b14562b465c5ea4fb4e90ee` | 3,121,998 |
| tWBTC (TestToken) | `0x63aaD3eAb859Fb74f1081d7f016eBCE10A71ca65` | `0x9266f57b3dd0491187b16be74eda782905a65fec980b0a1a234494bbbad100e5` | 3,121,998 |
| tWSOL (TestToken) | `0x8CF4a72E63dFA830DF42Cee1AC7E641aCDfA12a8` | `0xbfacd885c43029523f839acf083fe241e53b20b05072cf2bf737311b8788fe5f` | 3,121,998 |
| MockSwapAdapter | `0x3E9754db9d5FdfD9acD4EEF993CC5f7B727953b7` | `0xd88eb668f100e2055a826f0595ed68be5ea30d879d18491de075a9d15877d651` | 3,797,224 |
| PristineFactory | `0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b` | `0x78e6b8f0851a4f44a565d0266a9da131ce1de6159a25666628bf8198fe428787` | 60,474,786 |
| DemoVault (via factory) | `0x7FEE604Ce2DB629CF8bB5F2CF8E9d0f959aa8eF9` | `0xaa90b1613059cb4599a773dc9a618728bb257a30d272a07c104d05885a513153` (createVault call) | 39,081,047 |

VaultDeployer (inside the factory): `0x17Ed00915b5a11AFfdAa3DD514f888576A0d0b2F`;
init-code holders A `0x4B60cA1CE41AaA0e36DC4489B744e229E0330fBD`, B
`0x64E699dda7ae8B67d20ebDFF675a0566C3c3669e`. Read-back verified:
demo vault runtime exactly **23,951 B** (the corrected generation);
factory `feeRecipient` = deployer, `swapAdapter` = the mock above,
`vaultCount` = 1 → 2 after the smoke's test vault; demo `borrower` =
deployer; the corrected vault-level servicing views are live on-chain
(`totalCollateralEth()`, `servicingLedger()`, `totalServicingOwed()` —
the test vault read back `totalCollateralEth` = 0.012 ETH with a
non-zero accrued `servicingLedger` of 13,698,631 wei mid-smoke).

**Live smoke (current deployment).** Actors (fresh testnet-only
wallets, funded 0.0015 ETH each): lender A
`0x9DD1412Da04A85226Bdb087CA84483d2BfBc62dA`, junior lender B
`0xfd36B7b04c0aF462d0dB8a1a343c3868e1b018dA`, holder C
`0xAf493c5CC18FDd4Bbbcc5CdB596af6f3F76d6DDb`. Amounts are smaller
again — the deployer held only 0.0185 ETH going in (the rest of its
Sepolia ETH sits as collateral/adapter ETH in the earlier runs).
1. **Offer → fund → claim NFT (demo vault).** Borrower posted
   50 tUSDC @ 500 bps, 5-year lockout; A funded it
   (`0xddbd91587a475115014b4bdee58cdc9e76ed78c992902456a89bd5732f2b620e`).
   Read-back: `loanCount` = 1, `ownerOf(1)` = A, `debtOf(0)` =
   50,000,000 units.
2. **Whole-amount claim transfer.** A → C
   (`0x767ff98bca3c86500a23c8d2898dc70242ddea4ba025c08d39090a7c8b6dd354`):
   principal 50,000,000 and priority 1 unchanged, `loanCount` still 1,
   `debtOf` moved only by a 1-unit interest tick — nothing shaved,
   nothing minted.
3. **Short-lockout (0-year) test vault.** Test vault
   `0x4f5381e834C134517fBF007e7126cD9aB31e2735` (createVault
   `0xa1d0c4e1f878cfbf24fc83da7483a8f37ee6b2d47a5930e3513c468b0e64229b`).
   Collateral deposit 0.012 ETH
   (`0x3e70370d6a0f256cfd7487e35d2a9e1d89416fa6e13f28a1fdb5c6c8cd21b5b6`);
   senior loan 0: A, 10 tUSDC @ 2000 bps, priority 1 (fund
   `0x0eccd1566c08e4df2308ba1474b8a7f47cea8ec4e0dea0b684bbd9ff81319520`);
   junior loan 1: B, 7 tUSDC @ 2500 bps, priority 2 (fund
   `0x3221063153fe7f0fccd4161200223ccf622a08cf53b380559f6ec3fc88bca2f8`).
   Junior unlock time = its funding block (0-year term), waited out by
   the next block. B surrendered in full
   (`0xcd3fed328ff4ccf7c67b8f6f61f26e093cd4cb5c8769718f48899771d0008942`,
   block 12425980): `ClaimPaid` order pays the senior first in full
   (10,000,004 units to A), then the junior (7,000,002 units to B);
   both loans `Repaid` with principal 0; tokenId 2 burned; senior's
   tokenId 1 kept by A; vault liquid ETH after = 0.003474496991 ETH.
   Deployer balance after the whole run: 0.001967572416709747 ETH.

## SSV-wired redeploy (2026-12-27) — CURRENT

The owner approved the swap ("Wire it in," Dec 27, 2026): factory-made
vaults are now born bound to `SsvStakingManager` clones. The escrow
`StakingManager` is no longer wired into any factory vault.

**The wiring change (and nothing else — the enforcement structure is
untouched):**

- `PristineVault` binds the `IStakingManager` seam type (it previously
  named the concrete escrow `StakingManager`). No vault logic changed;
  the vault already treated `NoValidatorProvisioned` as
  stake-on-availability, so tranches on an unprovisioned vault stay
  liquid instead of reverting.
- `VaultDeployer` takes a top-level `SsvManagerConfig`
  (ssvNetwork, ssvViews, depositContract, withdrawalPrecompile,
  operatorIds, runwayBlocks) plus the manager implementation address,
  and initializes a fresh EIP-1167 `SsvStakingManager` clone for every
  vault (the clone's owner is the factory, matching the escrow path's
  ownership shape).
- `PristineFactory` constructor is now
  `(feeRecipient, swapAdapter, managerImplementation, ssvConfig)` —
  the implementation is passed in, not embedded, because embedding it
  pushed the factory's initcode past the EIP-3860 limit.
  `createVault(borrower, expectedExitDuration)`: the escrow-era
  `stakeRewardBps` parameter is gone (it has no SSV analogue);
  `expectedExitDuration` is the SSV manager's planning estimate and
  gates nothing.
- `VaultInitCode` was regenerated: the vault's creation code is 25,342 B
  and byte-identical to the previous generation except the CBOR
  metadata hash. Sizes: PristineVault runtime **23,951 B**,
  VaultDeployer runtime 2,716 B / initcode 33,936 B, PristineFactory
  runtime 2,135 B / initcode 37,051 B, SsvStakingManager runtime
  17,021 B — all inside EIP-170/EIP-3860.
- The escrow `StakingManager` remains in the codebase as an
  ABI-compatible implementation of the seam. Exactly two escrow-mechanics
  tests (reward accrual/reserve draw; two-vault fee routing) and the
  invariant suite construct it directly, with the reason recorded in
  the test files; every other suite runs on factory-made SSV vaults.

**Tests: 127 passed, 0 failed, 8 skipped (135 total, 12 suites)** — the
123-test baseline plus 4 new wiring tests in `test/SsvWiring.t.sol`:
a factory vault holds an SSV clone (bytecode, config, ownership all
asserted) and never the escrow manager; clones are per-vault; a
no-slot deposit stays liquid and the loan flow works; and a full
deposit → SSV stake → fund ×2 → whole-claim transfer → junior
surrender pending against the staked position → exit arrival → senior
paid in full first, end to end against the mocked SSV leg.

**Deployment method note (read before trusting Sepolia RPC receipts):**
two `forge script --broadcast` runs through `sepolia.drpc.org` failed —
that endpoint returned fabricated receipts that day (a plain transfer
reported at 12,000 gas, block cumulative gas above the block gas limit)
and every creation burned its full gas limit; nothing deployed in those
runs (≈0.0002 ETH burned). The generation was instead deployed
step-by-step with `cast send` over `ethereum-sepolia-rpc.publicnode.com`,
mirroring `script/Deploy.s.sol` exactly, every receipt status asserted,
and the result verified by reading contract state back on both
endpoints. Deployer `0x72507af23bD98759824903A3EBb4AdE7877DA0eb`:
balance before 0.00196757 ETH, after ≈0.00195019 ETH (the deployment
itself cost on the order of 0.00002 ETH at this Sepolia's nominal gas
prices; balance deltas are the only reliable figures that day).
Machine record: `~/workspace/pristine/hidden_files/ssv-wired-deployment.json`.

**Addresses (Sepolia, deployed blocks 12426707–12426776):**

- Factory: `0x99b2f60e315A1794011D4BDA4d568b3E0919f608`
- VaultDeployer: `0xE518bf341E0B0841558324D7BD9365797420D2EC`
- DemoVault: `0x2806581F86F9A82D8eda44D7DeF07032a3BcC201` (borrower =
  deployer; its staking manager is the SSV clone
  `0x3Fc224A93F1677f6fE9a98159c711E851439881C` — 45-byte EIP-1167
  runtime, `ssvNetwork()` = the mock below, `owner()` = the factory,
  operator IDs [1, 2, 3, 4], verified by direct reads)
- SsvStakingManager implementation: `0x9716b90B4f3F4Af70548E9811180DF9FAA8f2B63`
- MockSSVNetwork (network + views): `0x820fB6bBDEa026119ADb791C635Bd0a12d2576bD`
  (network fee 3,530,000,000 wei/block; operator fee 1,770,000,000
  wei/block for operators 1–4 — the Dec 27 research figures)
- MockBeaconDeposit: `0xeb5168f0e9293984313a2DEFD816fbDa5f2E2795`
- MockWithdrawalPrecompile: `0x61C05A468ece2C561F8daf885Dc5E646b90bA002`
- MockSwapAdapter: `0x4529715082dee29632796ACFeEB7F263Da2f148C`
- tUSDC: `0x4Cfd6E28a609Bc72502Aa723bE37c60a743ab074` · tWBTC:
  `0x2962daBC99369C2471e673fa59b7ca84858CD7dC` · tWSOL:
  `0x60653949a4a8Dd2678B3b0FDA9a8Ecdad84Fa1aF`

**What the Sepolia SSV leg actually talks to — plainly:** there is NO
official SSV Network deployment on Sepolia (SSV's testnet is Hoodi), so
this generation's SSV leg talks to the repo's own labeled mocks
deployed on Sepolia in the same run (MockSSVNetwork as both network and
views, MockBeaconDeposit, MockWithdrawalPrecompile) — exactly the
pattern the swap adapter already used. The manager's
contract-to-contract calls are real on-chain calls with the production
selectors and snapshot discipline; the SSV/beacon semantics behind them
are the mocks'. No DKG slots are provisioned on the live generation, so
deposits currently stay liquid (stake-on-availability) until an
operator provisions slots. Pointing the same wiring at real SSV
contracts is a configuration change (Hoodi today; mainnet at launch),
not a code change.

**On-chain smokes (all passed; machine record
`~/workspace/pristine/hidden_files/ssv-wired-smokes.json`):**

1. **Fund → claim NFT** on the DemoVault: lender A funded the deployer's
   10,000 tUSDC offer (fund tx
   `0xf0c2d37825baa52ce749d31ab6a6612588d3ea4638f54084f6bde3592f95e0d5`);
   claim NFT 1 issued to A, principal 10,000e6, priority 1.
2. **Whole-claim transfer** A → holder C (tx
   `0xa225e4296ad66daffd57534d0968211f4f793f255a82baa2e82d69f393cf7c1c`):
   holder of record = C, principal and priority unchanged.
3. **Senior-first surrender** on a second factory vault
   `0x965b1d082027d71c2aa2d511b9237f09d028b097` (borrower = lender A;
   SSV clone `0xeDa2f16b817aCA9184AfBFdEE306f88dA7Df435b`), collateral
   sized to cover the senior fully and the junior partly: the junior
   (deployer) surrendered (tx
   `0xbd7ede047904dc7c39dcce59a821a0091141c89701fcab30c6f14ef013bf2e66`)
   and the senior (lender B) was paid **20,000,000 tUSDC-wei in full
   first** (loan Repaid); the junior recovered 5,124,626 of 10,000,000
   with a 4,875,374 shortfall recorded (ResolvedUnrecovered) — the
   amounts tie exactly between balance deltas and the vault's own
   shortfall field.

**API / site:** the hosted Cash API's `FACTORY_ADDRESS` now points at
the new factory (env + `api/src/chain.js` default + `DEPLOY_BLOCK`
12426773) and the service was restarted (401 without the read key
verified live; the 200-with-key readback is the one check still owed).
`api/.env.example`, `web/index.html` (testnet table) and
`web/docs.html` (example) carry the new addresses in the repo; the
live-site redeploy is still pending (the raw file-upload deploy path
would not rebuild the site's edge middleware, so it goes through the
normal deploy route with the push bundle).

The previous generation (factory
`0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b`) remains on-chain,
untouched, and is historical.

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
  redemption/extinguishment, NOT a holder-to-holder transfer. The
  surrendered token is burned when its claim
  is extinguished, returned to the surrendering holder when a balance remains,
  and held in escrow by the vault while a surrender pends against staking
  exits (cancelling the pending call returns it). A senior claim settled by
  someone else's surrender keeps its token; its claim settles to zero on the
  record.
- **Zero-recovery gate (owner-directed, Dec 27, 2026).** A surrender — full
  or partial — executes only if the surrendering holder would recover
  **more than zero** from the waterfall. If the collateral covers only the
  seniors (or less), so the caller would get nothing, the vault REFUSES
  receipt with the custom error `SurrenderRecoversNothing`: the claim NFT
  stays with the holder, no collateral is sold, no senior is force-paid, no
  other position is touched, and no shortfall is recorded. Any recovery
  above zero, however partial, remains callable and settles exactly as
  before (shortfall recording included). There is deliberately **no
  full-payment gate** — the owner considered and declined one ("as long as
  they can recover something they should be able to call"). The projection
  (`_callerRecoveryTokens`) is a single budget of min(available collateral,
  the caller's maxEthTotal) decremented by each senior step's exact-output
  quote, converted to the caller's token units through the exact-input
  quote. On the
  pending-staking path the gate runs **before escrow**, against liquid ETH
  plus all staking principal (Active + Exiting positions return their
  principal in full; rewards only add) — if even that bound cannot get past
  the seniors, the surrender is refused outright and the token is never
  escrowed. If it pends and recovery has fallen to zero by completion time,
  `executePendingCall` re-applies the gate and CLEARS the call, returning
  the escrowed token to the holder (panel fix #9a — it no longer stays
  active hostage to a holder cancellation). And since the Phase 2 panel
  fixes, the projection is only a pre-check: the binding gate is a
  postcondition on the caller's ACTUAL token receipt, measured across
  settlement — a surrender whose caller receives zero reverts in full
  (panel fix #6; see the panel-response record below).
  Implemented in the repo Dec 27, 2026 (67/67 offline Foundry tests + 8/8
  mainnet fork tests passing, incl. four new gate tests), and REDEPLOYED
  to Sepolia in the Phase 3 redeploy (see the deployment records above)
  — the current live testnet vaults run the gate, the Phase 2 panel
  fixes, and the Dec 27 servicing-basis correction. The Halmos
  property P3 was updated to the new rule (a zero-collateral junior call is
  now refused, not written down); the layer-2 proof re-run remains pending,
  as it was after the Dec 27 fee build.
- **ERC-721 claims** — every funded loan mints a claim NFT (the vault itself
  is the registry; tokenId = loanId + 1) to the lender, carrying the claim's
  terms (vault, currency, principal, rate, priority rank, funding time) in
  contract storage, exposed through on-chain metadata. **All payments —
  repayments and waterfall recoveries — pay the claim's CURRENT HOLDER**, and
  only the current holder may surrender a claim for enforcement. Priority is
  bound to the claim,
  never to a wallet. **Transferring a claim moves it whole** (owner-directed,
  Dec 27, 2026): no fee is taken inside a transfer, the claim's outstanding
  balance and priority rank arrive unchanged, and no new claim is minted —
  every transfer path passes through the token contract's single transfer
  hook, which now only guards the surrender gate. Total claims against the
  vault are unchanged by a transfer; the borrower's obligation does not
  drop. (Superseded mechanism: an earlier design haircut every transfer by
  0.5% into a fee claim for the protocol at the same rank; the owner cut it
  on Dec 27, 2026 — see the fee-stack bullet and judgment call 12.)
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
  funding, claims minted/transferred, per-claim waterfall
  payments, repayments, servicing collection, staking moves) lets an agent
  reconstruct full protocol state from logs alone. Verified by tests: a mock
  contract wallet acts as lender (funds, holds, transfers a claim) and as
  borrower (opens a vault, deposits, posts terms, repays) end-to-end, plus an
  ERC-1271 validation mock and the permit funding path. The borrower's
  vault position itself is NOT tokenized in v1 — vaults stay account-based;
  a vault-position NFT is a documented next step, not a silent omission.
- **Contract sizing** — the vault is feature-dense; creation is split so every
  contract fits EIP-170 with margin: the factory (2,147 B runtime) deploys a
  VaultDeployer (1,412 B runtime after the Phase 3 re-split — see the
  Phase 3 record) which creates vaults (23,951 B) and per-vault staking
  managers as EIP-1167 clones of one shared implementation (identical
  code, per-vault storage). (The Dec 26 changes —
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
  vaults of the SUPERSEDED first deployment predate all of this
  (vault-wide 5-year demo lockout / 900-second test vault,
  lender-proposed offers) and keep their creation-time code; the
  current Phase 3 deployment carries borrower-set terms throughout.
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
- **Fee stack — THE CLEAN STACK (owner-directed, Dec 26, 2026; transfer
  haircut CUT Dec 27, 2026)** — exactly
  THREE protocol fees, all routed to a single `feeRecipient` address. The
  owner's one-sentence model, verbatim: **"Half a percent to open, a tenth
  a year, ten percent of the staking yield. Nothing else."** Every fee executes automatically inside
  its triggering transaction — no admin collection calls, no manual
  claiming, no off-chain steps. **The three values are BOTH the initial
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
  bounds); the first Dec 26–27 live Sepolia runs used that pre-cut code.
  The Phase 3 redeploy (below) carries the clean stack. Values:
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
    below. Mechanics (OWNER CORRECTION, Dec 27, 2026 — this supersedes
    the original mechanics and panel fix #9h): **the servicing basis is
    the borrower's ENTIRE collateral balance in the vault — liquid ETH
    plus staked principal, in native ETH — because "the loans have the
    entire collateral available."** The per-loan funding-time basis (the
    principal's ETH value at funding, priced off the adapter's spot or
    TWAP quote) is DELETED: no adapter quote is read anywhere in
    servicing. Servicing accrues at 10 bps/yr (actual/365, rounded up)
    on that total collateral balance, ONLY while the borrower has at
    least one active loan, as ONE vault-level accrual into a single ETH
    ledger (`servicingLedger`) — it never stacks across concurrent
    loans, and a pure depositor with no active loan accrues zero.
    Accrual is checkpointed at every collateral-changing touch point
    (deposit, withdrawal, funding, repayment, surrender, stake-exit
    completion, fee change) on the pre-change balance, so the basis
    tracks deposits and withdrawals while a loan is active. The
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
  - *Transfer haircut — CUT (Dec 27, 2026).* An earlier build took 0.5% of
    a claim's outstanding principal + interest on every holder-to-holder
    transfer, minted to the fee recipient as a fee claim at the same rank.
    The owner cut it entirely — removed from the code, not zeroed: no
    storage, no setter, no event, no fee-claim minting. Claims now transfer
    whole. Rationale (owner-directed): the haircut taxed the secondary
    market the lockout depends on, made the protocol a creditor in its own
    waterfall, and was trivially avoidable via a wrapper contract (five-
    model panel finding, Dec 27, 2026). (This supersedes judgment call 8
    below; see judgment call 12.)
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
  yield. The restated invariant is formally stated in VERIFICATION.md (P10,
  restated — the earlier "fees never touch collateral" form was proven
  against the pre-servicing-draw code and no longer describes the
  protocol).
- **wSOL settlement-size cap (owner-approved interim policy, Dec 26, 2026:
  cap, don't drop)** — Ethereum-mainnet wrapped SOL is the protocol's weak
  leg: its largest Uniswap V3 pool holds ≈ $235K TVL, two orders of magnitude
  thinner than the USDC/WBTC pools, so a large wSOL claim could not be
  settled by the waterfall at any sane price. Rather than dropping wSOL as a
  loan currency, origination of wSOL-denominated loans is capped: a vault
  rejects funding that would take the AGGREGATE outstanding wSOL principal
  across its active loans past `wsolLoanCap` (panel fix #9l, Dec 27, 2026 —
  the cap originally bound each offer individually)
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

## Panel-response record — Phase 2 fixes (Dec 27, 2026)

A five-model review panel audited this code; Phase 1 verified each claim
against the tree with executable PoCs (`reviews/panel-2026-12-27/
VERIFICATION-CASH.md`: 11 CONFIRMED, 5 PARTIAL, 2 MISREAD of 18 Cash
findings, plus two later verified additions WF-A/WF-C from the sixth
review in `VERIFICATION-PASS.md`). Phase 2 implemented the narrowest
in-structure correction for every CONFIRMED/PARTIAL finding — math,
binding and validation only. The enforcement structure is unchanged:
surrender-by-transfer, seniority waterfall, zero-recovery gate, juniors
untouched, one pending call at a time. Every PoC scenario is now a
regression test asserting the fixed behavior (`test/verify/
VerifyVault.t.sol`, 20 tests; `test/verify/VerifySsv.t.sol`, 10 tests);
the offline suite is **119/119 passing** (the 89 pre-existing tests all
still green, plus the 30 regression tests). **These fixes were
deployed to Sepolia in the Phase 3 redeploy** (see the deployment
records above; the current deployment additionally carries the
Dec 27, 2026 owner servicing-basis correction, which superseded fix
#9h — the suite now stands at 123/123 with the four correction tests
in `test/PristineServicingBasis.t.sol`). What changed, by finding:

- **#1 Pending-call cap.** `PendingCall` now stores the surrendering
  holder's `maxEthTotal` at filing; `executePendingCall` spends against
  the stored cap and ignores any executor-supplied one (the legacy
  parameter is retained for ABI compatibility and unused). Budget
  exhaustion reverts and leaves the call pending — it is never treated
  as collateral exhaustion and never triggers a write-off.
- **#2 Permit funding binding.** `fundOfferWithPermits` requires
  `msg.sender == funder` or a funder permit that actually verifies; any
  presented permit (either leg) that fails now reverts the funding
  instead of being swallowed. A stranger can no longer settle funding
  out of a victim's standing allowance by naming them.
- **#3 SSV reconciliation binding.** `reconcileArrival` credits arrivals
  only against recorded expectations: harvests up to the in-flight
  amount; exit sweeps accumulate against the position's recorded
  expected sweep (`expectedExitProceeds` = principal less harvests
  taken, set at exit request) and complete the exit only at 90% of
  expectation (the band that lets a moderately slashed sweep — e.g.
  30 of 32 ETH — complete). A dust arrival completes nothing and
  strands nothing: the real sweep reconciles on top of it. A deeper
  short sweep is finalized only by the vault's attestation
  (`acceptShortExit`). ETH arriving with no matching expectation stays
  visible in `unattributedBalance()` and is recoverable to the vault
  via `recoverStranded` (vault/owner, blocked while any sweep is
  expected) — never silently absorbed.
- **#4 SSV deposit binding.** `ValidatorSlot` records the signed deposit
  amount and the expected withdrawal credentials at provisioning;
  `stake` deposits exactly the recorded amount under the recorded
  credentials and reverts `SlotAmountMismatch` otherwise. **Not
  determined on-chain:** whether the beacon chain ignores a mismatched
  BLS signature, or a first deposit fixes a pubkey's credentials, is
  beacon-chain semantics the in-repo mocks cannot establish (they
  verify deposit data roots only) — the binding enforced here is the
  one this contract controls: it never makes a deposit its slot did
  not sign for.
- **#5 Partial-surrender shortfall scope.** `_settleShortfall` writes
  down only the surrendered slice of the surrendering claim
  (`_writeOffSlice`: requested amount less what it recovered,
  interest-first, servicing basis scaled pro-rata). The unsurrendered
  remainder keeps its debt and rank and the instrument is returned —
  matching the liquid path (and the Sol implementation). Senior steps
  attempted in full keep the full write-off.
- **#6 Zero-recovery gate math.** The gate's projection is now in token
  units (`quoteTokensForExactEth` on the post-senior budget), and —
  the binding change — the gate is a **final postcondition on the
  caller's actual token receipt**: settlement is measured, and if the
  caller received zero the whole surrender reverts (no senior paid, no
  write-off, claim untouched). The gate itself is unchanged.
- **#7 SSV harvest math.** Harvestable is now the balance above the
  32 ETH activation floor minus everything already harvested
  (`principal − VALIDATOR_UNIT − totalHarvested`, tracked cumulatively):
  past harvests lower the limit instead of raising it, a position with
  surplus above the floor can harvest exactly that surplus, and no
  sequence of harvests takes a position below its floor. Applied in
  both `requestHarvest` and the in-flow `_tryOpportunisticHarvest`.
- **#8 Funding/collateral binding (collateral half only).** `withdraw`
  now reverts while any offer is open (`OpenOffersExist`), so the
  collateral a live offer was posted against cannot be drained before
  funding. **OWNER-DECISION (not implemented): the rank half** —
  binding an expected priority at funding would change the
  acceptance-order priority rule itself; priority remains funding
  order until the owner rules.
- **#9a Pending-slot hostage.** A pending call whose recovery has
  fallen to zero is now CLEARED by `executePendingCall` — pending slot
  freed, escrowed NFT returned to the surrendering holder, nothing
  settled, no shortfall recorded — instead of reverting with the slot
  occupied. Who may call and when a call may be made are unchanged.
- **#9c Pending-claim repayment.** `repayDirect`/`repayCollateral`
  cache the payee before `_settle`, so fully repaying a claim whose
  call is pending (which clears the call and burns the escrowed NFT
  inside `_settle`) no longer reverts on `ownerOf` of a burned token.
- **#9d Blacklisted payee — OWNER-DECISION (mitigation only).**
  Waterfall payments now go through `_payClaim`, which catches a
  failing token transfer and aborts the surrender with the named
  error `ClaimPaymentFailed(loanId)`: the blocked claim is left
  un-settled and Active and no step's effects persist. This does NOT
  unfreeze a junior surrender behind a blacklisted senior — deferring
  a senior's payment would change the seniority rule, and no
  in-structure correction exists. **The full fix is the owner's call.**
- **#9e Waterfall scaling — documented limitation, no structural
  fix.** Post-haircut-cut there is no permissionless fragmentation
  vector (transfers create no claims); the remaining cost is the
  O(priority × loans) planning loop, measured at ~465k gas for 4 loans
  and ~1.78M for 16 (kept as a guard test in the regression suite).
  A per-priority index is future work, deliberately not bundled into
  a correctness phase.
- **#9f Fee-change checkpointing.** `setFeeParams` accrues every loan
  under the old rates before applying new ones — a servicing cut no
  longer reprices the uncheckpointed interval retroactively.
- **#9g Reentrancy guards.** `deposit`, `renewProtectionPeriod` and
  `completeStakeExit` now carry `nonReentrant` (defence in depth; the
  verification pass found no live loss path through the old surface).
- **#9h Servicing basis quote — SUPERSEDED by the owner correction
  (Dec 27, 2026): the funding-time basis itself was deleted; servicing
  is now priced on the vault's total collateral with no adapter quote
  read anywhere (see the fee-stack servicing bullet). The TWAP-quote
  mechanism below is retained in the record as the Phase 2 history.**
  Where the adapter offers a TWAP
  quote (the production Uniswap adapter does, via `observe()`), the
  funding-time servicing basis is priced off the TWAP
  (`ITwapQuoter.twapEthForExactTokens`) instead of the one-shot spot
  quote; adapters without one fall back to the spot quote, whose
  execution on the production adapter is TWAP-band-checked regardless.
  The basis remains a funding-time constant thereafter, like the
  loan's rate — making it float would be a terms change, not a fix.
- **#9i Dust servicing.** A servicing shortfall of ≤ 0.01 ETH against
  staked collateral no longer forces the exit of a whole 32 ETH
  position: the amount stays in the ledger (it persists by design) and
  is drawn at the next liquid settlement touch. Larger deficits keep
  the exit-request path.
- **#9k SSV harvest-in-flight lockup.** In `reconcileArrival`'s exit
  branch, a combined sweep satisfies the outstanding in-flight harvest
  first and attributes the remainder to the exit, so a landed exit is
  completable even while a harvest was in flight. (Part (i) of the
  finding — no *permissionless* EIP-7002 retry — was verified as
  stated and left: the vault/owner retry exists and is the in-structure
  path.)
- **#9l wSOL cap.** The cap now binds the aggregate outstanding wSOL
  principal across all active loans of the vault, not each offer.
- **#9m SSV deposit availability.** The vault's `_autoStake` treats the
  SSV manager's `NoValidatorProvisioned` as stake-on-availability: a
  tranche forming before any DKG slot exists stays liquid instead of
  reverting the borrower's deposit, and auto-staking resumes once a
  slot is provisioned. Any other staking failure still reverts. (When
  written, the factory wiring was still the escrow manager; the SSV
  manager was wired into the factory later the same day — see the
  SSV-wired redeploy record at the top of this file.)
- **#9n EL yield spread.** The SSV cluster's fee recipient is now the
  staking manager, not the vault. EL rewards arriving there are
  forwarded by `forwardElRewards`: net to the vault, with the staking
  spread skimmed to the vault's fee recipient using the same math as
  `_forwardSpread` (bps of rewards, rounded up, rate and recipient read
  live from the vault). Forwarding is blocked while any beacon sweep
  is expected, when an arrival cannot be told apart from beacon money.
- **WF-A Operator force-surrender.** `onERC721Received` now reads the
  transfer's operator and refuses receipt unless `operator == from`:
  surrender is strictly holder-initiated, so an `approvalForAll`
  operator (a marketplace) cannot force a surrender/write-off of
  someone else's claim. A contract holder surrendering its own claim
  (operator == from) is unaffected.
- **WF-C Adapter accounting trust.** `_waterfallStep` (and
  `repayCollateral`'s reported spend) derive `ethSpent` from the
  vault's own ETH balance delta across the adapter call, never from
  the adapter's returned value — an adapter that understates its spend
  or keeps the change can no longer inflate the remaining waterfall
  budget. No interface change; an honest adapter's behavior is
  unchanged.

Two findings needed no fix: **#9b** and **#9j** were MISREADs — both
depended on the transfer haircut, which was cut Dec 27 (the regression
suite keeps the #9b counter-test as a guard).

**Contract sizes after Phase 2** (`forge build --sizes`, optimizer runs
200, via-IR): PristineVault **23,956 B** runtime (inside EIP-170, margin
620 B); SsvStakingManager **17,021 B**; VaultDeployer **25,975 B —
1,399 B OVER the 24,576 B EIP-170 limit**, because it embeds the
vault's creation code (25,343 B init). The deployer must be re-split
before the Phase 3 redeploy can use the factory creation path; that is
a deployment-mechanics item for Phase 3, flagged here rather than
absorbed into protocol logic. (The pre-Phase-2 tree's deployer size is
not recorded in this repo — the sizing figures earlier in this file
predate the Dec 27 gate generation — so the overage cannot be
attributed between generations from the record alone.)
**RESOLVED in Phase 3 (Dec 27, 2026):** the deployer was re-split —
PristineVault's creation code (25,342 B in the corrected generation)
is held in two pure data contracts (`VaultInitCodeA` 14,961 B /
`VaultInitCodeB` 15,259 B runtime) deployed from VaultDeployer's
constructor; `deployVault` concatenates the chunks, appends the
constructor arguments, and CREATEs the vault. Final sizes: PristineVault
**23,951 B** runtime (margin 625 B), VaultDeployer **1,412 B**,
PristineFactory **2,147 B** (init code 39,418 B, inside the 49,152 B
EIP-3860 limit) — every deployable contract is inside EIP-170, and a
byte-identity check proves factory-created vault code is identical to
a directly deployed PristineVault.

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
  accounting) is a separate component, reviewed in-house, per PROTOCOL.md §8. **Mainnet staking route DECIDED (owner, Dec 27, 2026): an SSV/DVT-style operator network** — validator signing keys split into shares across independent operators so no operator holds a whole key, withdrawal credentials held by the vault contract, no validator server of our own, and no liquid-staking token between the collateral and the beacon chain. What remains for the real integration is the credential wiring and beacon-state proofs, not the architecture choice. The manager also
  carries a clearly-labeled `applyPenalty` lab function for simulating consensus
  penalties; it must be removed for production.
  **SSV integration BUILT, WIRED INTO THE FACTORY, AND DEPLOYED (Dec 27, 2026)** — see the SSV-wired redeploy record at the top of this file. On Sepolia the manager's SSV leg talks to this repo's labeled SSV mocks deployed on Sepolia (no official SSV deployment exists on Sepolia — SSV's testnet is Hoodi); the contract-to-contract calls are real, the SSV/beacon semantics behind them are the mocks'.
  `SsvStakingManager` (17,021 B runtime after the Phase 2 panel fixes, under the EIP-170 limit) implements
  the vault's existing staking seam (`IStakingManager`) exactly, with real
  mechanics behind it: beacon deposits for 0x02 compounding validators (the
  deposit-data root is computed on-chain and verified by the deposit
  contract's own algorithm), SSV `registerValidator` with key shares taken
  as inputs from an off-chain DKG ceremony (the contract never sees a whole
  validator key and contains no key-splitting logic), clusters of 4–7
  operators with per-vault configurable operator IDs, EIP-7002 partial
  withdrawals as the harvest path (0x02 rewards compound in the validator;
  there is no sweep to skim), and EIP-7002 full-exit as the PRIMARY exit
  path inside the pending-call flow — SSV `exitValidator` is sent as the
  co-sign fallback, and `removeValidator` is sequenced after the exit
  completes because SSV fees accrue until removal. Runway is self-funding
  per the owner's approved design: a one-time owner/operator seed
  (`seedRunway`, remainder refundable to the seeder on cluster teardown),
  after which the runway maintains itself IN-FLOW, per the no-management
  law (judgment call 11): reward reconciliation and exit completion run
  the top-up out of harvested rewards held by the manager — never out of
  collateral principal and never out of new external money — the stored
  cluster snapshot is re-synced from SSV's views in the same block as
  every SSV interaction, and harvests chain from reconciliation itself.
  The external `topUpRunway` / `requestHarvest` entries survive only as
  optional accelerators the protocol is indifferent to, and
  `updateClusterSnapshot` only as an owner recovery lever for external
  desyncs. Reward accounting is realized-only:
  only yield that has actually arrived back at the manager is ever reported
  or paid. There is NO `applyPenalty` in this manager (a test asserts a
  call carrying its selector fails). **One deviation from the route note
  above, RATIFIED by the owner Dec 27, 2026:** the withdrawal credentials point
  at the staking manager, not the vault. Two mechanical reasons: EIP-7002
  honors requests only when the caller IS the credential address (the vault
  has no precompile call path), and the seam requires `completeExit` to PAY
  the vault, which only works if beacon proceeds land in the manager first.
  Custody is unchanged in substance — the manager is an immutable per-vault
  contract whose only ETH-out paths are its vault, its own SSV cluster
  balance, and the seed-refund leg — and the SSV execution-layer fee
  recipient is set to the MANAGER (panel fix #9n, Dec 27, 2026), which
  forwards EL rewards to the vault net of the staking spread via
  `forwardElRewards`. **Exit timing:** readiness is
  arrival-based (the contract believes the landed sweep, never the clock);
  `expectedExitDuration` is a configurable display estimate only (observed
  real-world full exit ≈27–32 days end-to-end, Dec 2026) — the escrow
  model's 7-day figure is not carried over as a promise anywhere. Tests run
  against labeled mocks (`MockSSVNetwork` — exact snapshot validation,
  fee accrual settled at each interaction, liquidation-floor enforcement on
  withdrawals; `MockBeaconDeposit` — verifies deposit roots with the
  canonical algorithm; `MockWithdrawalPrecompile` — speaks the precompile's
  raw calldata format and records requests; none of them moves beacon
  state, and tests deliver sweeps as plain ETH exactly as the real sweep
  arrives): 22 tests in `test/SsvStakingManager.t.sol`, including a full
  pending-call flow through a real `PristineVault` wired to this manager
  through the `IStakingManager` seam, and the in-flow
  maintenance suite (runway refill and harvest chaining as side effects of
  reconciliation/exit completion, a ~20M-block silence healed by a single
  ordinary touch, and maintenance failure — empty pool, desynced snapshot,
  uncoverable fee — never reverting its host flow). Still owed before this is
  live staking: the wiring swap (the vault binds the concrete escrow
  `StakingManager` type, so adopting this manager means retyping the vault
  to the seam interface plus the deployer/factory clone change —
  deliberately NOT done in this build and flagged for the owner), a Hoodi
  testnet live run against the real SSV network and deposit contract,
  mainnet operator selection + DKG ceremony + cluster registration and
  seed, and beacon-state proofs for balances/rewards (PROTOCOL.md §9).
  NOT owed: any keeper or snapshot-sync process — the manager maintains
  itself in-flow as described above. The one SSV operation that remains
  manual is operator replacement (remove → reshare → re-register if a
  cluster operator fails), imposed by the network's own design rather than
  chosen here; see judgment call 11.
  **Exit-delay realism (Dec 28, 2026):** the escrow sim's documented
  default exit delay was raised from 7 days to **28 days** to match the
  real Ethereum validator exit queue (observed ~27–32 days for a full
  queue, Dec 2026). The new default is marked PRE-GLAMSTERDAM in
  `StakingManager.sol`: EIP-8061 (targeted Jan 26, 2027) cuts a full exit
  queue to ~4–5 days, and the default should be lowered to match when the
  upgrade lands. The change is to the documented default only — the delay
  remains a constructor/initialize parameter (owner-adjustable via
  `setExitDelay`), no live testnet vault uses the escrow manager (current
  generations use SSV clones, whose readiness is arrival-based), so
  nothing was redeployed for it.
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
   contracts keep their original settings. (The transfer haircut in this
   list was itself CUT the next day — see judgment call 12; the current
   stack is three fees.)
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
   SUPERSEDED (Dec 27, 2026): the haircut was cut (judgment call 12), so no
   fee slices exist and no two claims can share a rank; seniority is plain
   (priority, creation order) over accepted loans only.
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
11. **No-management law (owner, Dec 27, 2026): "We don't want to have to
    manage stuff — we shouldn't have to do anything."** Nothing in the
    protocol may depend on a keeper, a schedule, a checklist, or any
    recurring human or bot action to keep working. Every maintenance
    obligation must execute inside flows that already happen: interest
    accrues on touch, fees settle inside the transactions that trigger
    them, a pending call completes on the surrendering holder's own
    incentive to be paid, and the SSV manager's runway top-up and harvest
    fire as side effects of reward reconciliation and exit completion —
    never as a process someone runs. An external entry point may exist as
    an optional accelerator, but the protocol must be indifferent to
    whether anyone ever calls it. A component that needs to be run is
    defective by design, however correct its math. The single known
    exception is imposed by the SSV network itself, not chosen here:
    replacing a failed cluster operator is a manual reshare procedure —
    rare, and a 7-operator cluster tolerates two silent failures before it
    can matter.
12. **Transfer haircut — added, then REMOVED, both owner-directed**: the
    clean-stack build (Dec 26, 2026) charged 0.5% of a claim's outstanding
    balance on every holder-to-holder transfer, minted to the fee
    recipient as a fee claim at the source claim's rank (judgment call 8
    governed the slices' rank ties). On Dec 27, 2026 the owner cut the
    haircut entirely: it taxed the secondary market the lockout depends
    on (a locked-out lender's only exit is selling the claim), it made
    the protocol a creditor inside its own waterfall (fee-claim NFTs with
    surrender rights), and the five-model review panel showed it was
    trivially avoidable — wrap the claim in a contract, sell the wrapper,
    the claim never transfers. The fee stack is now THREE fees
    (origination 0.5%, servicing 0.1%/yr, staking spread 10%); claims
    transfer whole, and the transfer hook keeps only its surrender gate.
    The removal is from the code, not a zeroing: no `transferFeeBps`, no
    `MAX_TRANSFER_FEE_BPS`, no `TransferHaircut` event, no fee-claim
    minting. The SUPERSEDED first Sepolia deployment predates the cut
    and still runs the four-fee generation, as disclosed on the site;
    the current Phase 3 deployment carries the cut (claims transfer
    whole — exercised live in both Phase 3 smoke tests). This call is
    recorded so the history isn't silently folded away.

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
4. Real staking: operator architecture DECIDED Dec 27, 2026 (SSV/DVT operator
   network — see the Staking bullet above) and the SSV staking manager BUILT
   the same day behind the existing seam, tested against labeled mocks.
   Remaining: the vault/deployer wiring swap (the withdrawal-credential
   deviation flagged in the Staking bullet was ratified by the owner
   Dec 27, 2026), a Hoodi testnet live run, mainnet registration (operator
   selection, DKG ceremony, seed), and beacon-state proofs for
   balances/rewards/penalties (PROTOCOL.md §8–9).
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
- **The Sepolia deployment the API still points at predates the locked
  fee policy.** (The API has not yet been rewired to the Phase 3
  deployment — that is a separate step; the current on-chain deployment
  carries the locked policy.) The contracts deployed above carry the
  earlier fee generation (live reads: origination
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
**https://api.pristine.cash** (since Dec 27, 2026) — hosted on the
Proof of Wubs droplet (147.182.162.151) via systemd + Caddy HTTPS.
Domain scheme: pristine.cash + www.pristine.cash serve this site
(Vercel), api.pristine.cash serves this API (droplet). The original
hostname https://pristine-cash.147-182-162-151.sslip.io remains live
as a fallback. Tests:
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
  fragment. **The Sepolia vaults the API still points at (the superseded
  first deployment) predate the counters**, so for
  existing borrowers the profile honestly returns `reputation: null`,
  `reputationAvailable: false`, and a `reputationNote` saying so
  (verified live against the deployer-borrower profile). The counters
  exist in the current source and read live on the Phase 3 deployment
  once the API is rewired to it.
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

## Lender board (2026-12-27) — CURRENT

- **Page:** `web/loans.html`, live at https://pristine.cash/loans.html
  (production deployment `dpl_CrfxpvUgtzEsZciRTnEX1We9rRjy`; file tree
  verified to include the `out/middleware` OFAC lambda). Linked from the
  landing page nav and footer. One page for both sides:
  - **Lend:** every open offer across all factory vaults (amount, rate,
    lockout, borrower, borrower rep from `GET /profile/:address`) with a
    Fund button, plus every loan with its status.
  - **Borrow:** with a connected wallet (window.ethereum, Sepolia) the
    visitor sees their own vault — open a vault, deposit ETH, post an
    offer (currency, amount, rate, lockout years), repay an active loan.
  - All transactions are built by the API's `/tx/*` builders and signed
    by the visitor's wallet; the page never holds a key. Fund/repay first
    check the ERC-20 allowance and send an `approve` from the same wallet
    when short. No wallet in the browser → the board is read-only and
    says so.
- **API additions (live on the droplet, `pristine-cash-api`):**
  `POST /tx/create-vault` and `POST /tx/deposit` builders
  (`buildCreateVault` / `buildDeposit` in `api/src/chain.js`;
  `createVault` added to `FACTORY_ABI`, `deposit` to `VAULT_ABI`).
  Create-vault carries the honest warning that loan tokens are
  allowlisted per vault by the factory owner after creation.
- **CORS (both APIs):** the site origins (pristine.cash / sol.pristine.cash
  + www) are allowlisted in `api/src/server.js`; preflight returns 204
  with the read-key headers allowed. Reachability only — reads still need
  the public read key, `/tx/*` still returns unsigned payloads.
- **Real open offer on this generation:** DemoVault
  `0x2806581f86f9a82d8Eda44d7deF07032a3BCc201`, offer 1 — 25 tUSDC at
  500 bps, 1-year lockout, expires 2027-03-27. proposeOffer tx
  `0x70f861d96f01b6b3d1aa2cfc0ebaa97e4c88f762701691254aa219acec71e7be`.
  The borrower (deployer) already carries a max tUSDC allowance to the
  vault, so browser funding does not stall on the borrower fee leg.
- **Accent color:** site accent changed gold `#c9a45c` → light purple
  `#C4B5FD` (`--accent` in `web/style.css`, favicon) across all pages,
  Jim's direction 2026-12-27.

## Hosted MCP + simplified developers pages (2026-12-27)

- **The agent interface is LIVE.** The MCP server now runs hosted on the
  PoW droplet as a streamable-HTTP endpoint — an agent connects with the
  public read key; there is nothing to install or self-host:
  - Cash: `https://api.pristine.cash/mcp` — systemd `pristine-cash-mcp`,
    code at `/opt/pristine-cash-host/mcp` (new entry `mcp/src/http.js`),
    port 4022; Caddy routes `api.pristine.cash/mcp*` to it (existing API
    routes preserved; backup `Caddyfile.bak-20261227-mcp`).
  - The tools are unchanged: `mcp/src/server.js` now exports
    `createServer()` (the stdio bootstrap remains, guarded to direct
    runs) and `src/http.js` adds the HTTP transport, per-session servers,
    and the REST API's auth model — public read key via `x-api-key` or
    Bearer, timing-safe compare, 401 without it, 120 req/min per IP.
    Demo execution is NOT enabled: the hosted server holds no keys and
    only returns unsigned transactions.
  - The hosted MCP imports the DEPLOYED API's `chain.js` through the
    `/opt/pristine-cash-host/api -> /opt/pristine-cash-api` symlink, so
    hosted tools and the REST API run identical chain logic and share the
    API's profile store (`/opt/pristine-cash-api/data/profiles.json`).
  - Verified from outside (2026-12-27): initialize → 200 + session id;
    tools/list → 17 tools; `pristine_protocol_info` → live Sepolia data
    (factory `0x99b2…f608`, vaultCount 2); no key → 401; REST `/protocol`
    on the same host regression-checked (200 with key, 401 without).
  - Ops note: the first MCP env files were written with a redacted
    placeholder where the read key belonged (the value was substituted
    before it reached the droplet) and the endpoint 401'd every key;
    fixed by copying `PUBLIC_READ_API_KEY` server-side from the API env
    files. Do not write key values through the exec path.
- **Developers page simplified** (`web/docs.html`): the endpoint and tool
  tables and all setup walkthroughs are gone. What remains: **API** (base
  URL + public read key + one line on what reads return), **Agents**
  (hosted MCP URL + connect snippet; the repo is linked for source — no
  self-hosting instructions), **Transactions** (the API builds unsigned
  transactions; your wallet signs; the API never holds keys), **Links**
  (OpenAPI spec in the repo, code, terms). Deployed as
  `dpl_2m2cuCwiwksqChtDeNjvhqyqQAme` (middleware in the build output).
- **Main page closing block** (`web/index.html`, new `#connect` section
  at the bottom, Jim's direction 2026-12-27): the public read API key
  displayed as text, with an "Agents connect" button directly under it
  linking to `docs.html#agents`. Same deployment as above.

## Full i18n — every language (2026-12-27)

- **Both sites are fully internationalized**: pristine.cash and
  sol.pristine.cash, all pages (index, docs, loans, terms). Production
  deployments: Cash `dpl_VmhFend7LqzR7nTAZNC7TXDR29u2`, Sol
  `dpl_AmPFp7nhBJJdHnB1GSR2MsuBaj1A` — both READY, `out/middleware`
  lambda verified in each build's file tree, all pages + `i18n.js`
  return 200 from an allowed region.
- **Languages (24):** English, Spanish, Portuguese (BR), French, German,
  Italian, Dutch, Polish, Russian, Ukrainian, Turkish, Arabic, Persian,
  Hindi, Bengali, Urdu, Chinese Simplified, Chinese Traditional,
  Japanese, Korean, Vietnamese, Thai, Indonesian, Filipino.
- **Mechanism:** all user-visible strings live in per-language
  dictionaries in `web/i18n.js` (207 keys per language, generated — see
  below). Pages carry `data-i18n` / `data-i18n-html` /
  `data-i18n-content` / `data-i18n-aria` attributes; the loans board's
  JS renders through `t(key, vars)` (statuses mapped via
  `status.<lowercased>`, unknown API statuses fall back to the raw
  word). A `<select id="langSwitch">` sits in the header of every page;
  first visit auto-detects from `navigator.languages` (zh-HK/TW/MO →
  Traditional, other zh → Simplified, pt-* → pt-BR dictionary); the
  choice persists in `localStorage` (`pristine-lang`) across pages and
  visits. English is the default and the per-key fallback. Adding a
  language = adding one dictionary and one `I18N_LANGS` entry — no
  page or code changes.
- **RTL:** Arabic, Persian and Urdu set `dir="rtl"`; `style.css` carries
  the mirror rules (table alignment/padding flip, `pre` stays LTR,
  addresses `unicode-bidi: embed`). Verified in a DOM harness: ar
  detection flips `document.dir` and renders Arabic strings.
- **Terms governing-language clause:** both terms pages gained a
  "Language" section, translated into every language: the page is
  provided in other languages for convenience only and the English
  version governs any difference. Translations are machine translations
  of the approved English text; fee figures stay as numerals.
- **OFAC blocked page localized too:** `web/middleware.ts` blocking sets
  and 451 behavior are unchanged; the blocked page body is now served
  in the visitor's `Accept-Language` language (same 24, English
  fallback), with `dir=rtl` for ar/fa/ur.
- **Board verification (pre-deploy, files identical to production):**
  the real loans.html scripts were run in Node against the live APIs
  with the dictionaries applied — German and Japanese, both sites:
  live offers/loans tables rendered with translated headers, Fund
  buttons (de "Finanzieren", ja "資金提供"), rep text, lockout units
  ("1 Jahr" / "1 年") and translated "Active" status. Wallet flows
  untouched (all strings only).
- **Final production state at this deployment:** corrected Fees
  sentence live on both index pages ("Origination comes out of the
  funding — half a percent, taken as the loan funds. Only servicing
  comes out of the collateral: a tenth a year, in ETH." / "…in SOL."),
  Cash step 2 lists "(USDC, EURC, WBTC or wrapped SOL)", the #connect
  block (public read key + Agents connect button) is present on both
  main pages, and the loans board is linked from nav and footer.
  Known risk: if the origination job redeploys either site from
  pre-i18n sources it would wipe the i18n layer; regenerate from the
  build sources below and redeploy.
- **Build sources (not in this repo):** `~/workspace/pristine/i18n-build/`
  — `strings_en.json` (English master, 207 keys, site tokens
  {BRAND}/{ASSET}/{DEX}/{MCPURL}), `lang_<code>.json` × 23,
  `gen_i18n.py` (validates key sets, placeholder tokens and HTML tag
  parity per key, emits both sites' `web/i18n.js` + `web/middleware.ts`),
  `annotate_*.py` (page rewiring), `deploy_site.py` (Vercel file-upload
  deploy used above).
- **Bundle files:** `web/index.html`, `web/docs.html`, `web/loans.html`,
  `web/terms.html`, `web/style.css`, `web/middleware.ts`, `web/i18n.js` (new).

## Origination-netting generation — Dec 27–28, 2026 (owner ruling)

Jim, from his Fees-section screenshot (Dec 27, 21:45–21:48 ET): the
origination fee was implemented as a separate pull from the borrower's
wallet at funding (plus a borrower permit leg in fundOfferWithPermits).
"That should never be how this works" — he tapped **"Take origination
out of the funding."**

- **New funding semantics (this generation):** the lender disburses
  exactly the posted principal P through the vault; the origination fee
  (0.5% of P, same bps-ceil computation, same hard cap, dials down
  only) is routed to `feeRecipient` OUT OF THE FUNDING as it passes
  through; the borrower receives P − fee in the same transaction. The
  borrower's separate fee payment, its allowance, and the borrower
  fee-permit leg are REMOVED — funding requires nothing from the
  borrower beyond their posted offer. Loan accounting stays on the
  full posted principal P (repayment obligation = P + interest; the
  fee is a funding haircut, not a principal reduction). Servicing is
  unchanged: still the only fee taken from collateral.
- **Contracts:** `PristineVault._fundOffer` rewritten (single pull
  funder → vault, then fee → feeRecipient, P − fee → borrower);
  `fundOfferWithPermits` is now 3-arg (offerId, funder, funderPermit).
  `src/VaultInitCode.sol` regenerated (creation code 25,157 B, runtime
  23,773 B). Full suite green: **127 passed / 0 failed / 8 skipped**
  (12 suites, incl. the verify PoCs) — same counts as the prior
  generation's baseline.
- **feeRecipient is now the Pristine wallet**
  `0x77efa13fd649f658ed7b6529ea816ddf292bb83e` (owner steer: all three
  fees route there; testnet wiring matches the intended mainnet
  shape). The prior generation pointed it at the deploy/test wallet.
  Verified on-chain and via the API `/protocol` response after
  redeploy.
- **EURC added as a loan currency (owner steer):** tEURC test token
  deployed (below), allowlisted on the demo vault via the factory,
  registered in the Cash API's token registry (env `TOKEN_REGISTRY`:
  symbol EURC, 6 decimals) so offers/loans denominate as EURC. A demo
  offer of **25 tEURC at 500 bps, 1-year lockout** was posted from the
  demo vault and left open; it reads back open through the API
  (tokenSymbol "EURC", principalFormatted "25.0") and is visible on
  the lender board. The real mainnet EURC (Circle, Ethereum mainnet
  `0x1aBaEA1f7C830bD89Acc67eC4af516284b1bC33c`) is the mainnet
  allowlist target.
- **New Sepolia generation** (deployed Dec 28, step-by-step `cast send`
  over publicnode, every receipt asserted; records in
  `~/workspace/pristine/hidden_files/netting-deployment.json`):
  - Factory: `0xfd2C29eB1B9306Ebabb40dfF206b639C3802c6AE` (block 12427427)
  - VaultDeployer: (internal to the factory)
  - DemoVault: `0x691181c7b7f3409f739fa705c2764ee2e5156077` (SSV clone
    `0x0e7c93B0CA61B77528dBFb5DeDD568aA1f924B9a`)
  - SSV impl: `0x2C0916936d36068D8CAC43Ea38EDc6F6dda3b744`
  - MockSSVNetwork: `0xB9499fC32Da532dB321972160ce5d7b4c98A425a`
  - MockBeaconDeposit: `0x4eEcEe85a6c17b6229E323814b87Ed9C13f092D2`
  - MockWithdrawalPrecompile: `0x85E2d7294423a47C0A261976256c6cCaFe57a9C1`
  - MockSwapAdapter: `0x9f3888A85f722e375b067D71aBeeE6f7d702C4Ac`
  - **tEURC: `0x1B71EaAA73851612491b61855B5AcC485a006e5a`** (new);
    tUSDC `0x4Cfd6E28a609Bc72502Aa723bE37c60a743ab074`, tWBTC
    `0x2962daBC99369C2471e673fa59b7ca84858CD7dC`, tWSOL
    `0x60653949a4a8Dd2678B3b0FDA9a8Ecdad84Fa1aF` reused (they are
    generation-independent).
  The previous (SSV-wired) generation stays on-chain untouched under
  its own rules (factory `0x99b2f60e…`).
- **Deploy surprise (recorded so it is not re-litigated):** live
  Sepolia creation of the factory reverted twice at ~16.3M gas and
  publicnode's `eth_estimateGas` rejected it outright, while the
  identical transaction succeeded in fork simulation priced at
  ~10.2M gas. With an explicit 60M gas limit the same creation
  succeeded, consuming **55,216,192 gas** — the live chain's current
  gas schedule prices these large nested creations ~5x above what
  local fork tooling reports. Rule for future generations: pass
  explicit, generous gas limits on factory/vault creations; do not
  trust fork gas estimates on Sepolia right now. (ETH cost is still
  negligible — effective price ~0.0008 gwei.)
- **Smokes** (records in `hidden_files/netting-smokes.json`):
  1. Fund → claim NFT with netting asserted on-chain: lender paid
     exactly 10,000e6 tUSDC (tx `0xc9795605…1ec563e`), Pristine wallet
     received the 50e6 fee, borrower received 9,950e6, vault held 0,
     borrower allowance untouched (zero). Loan 0, claim NFT 1.
  2. Whole-claim transfer A → C (tx `0x9adfc32f…2def4a`): principal
     and priority unchanged.
  3. Senior-first surrender on a fresh vault
     (`0x152785c64569eac19eb396bb23d50066e0bf88db`): both fundings
     netted (senior 20e6 → fee 0.1e6 / borrower 19.9e6, tx
     `0xd5525c64…3980`; junior 10e6 → fee 0.05e6 / borrower 9.95e6, tx
     `0xed7f034a…5ccd`); junior surrender (tx `0x1d4aa194…6ae8e`) paid
     the senior 20,000,000 in full, junior recovered 5,124,626 —
     identical waterfall numbers to the prior generation.
  4. EURC demo offer (above): offer 1 on the demo vault, tx
     `0xa47d7c0e…63c3f`, left open.
- **API/MCP:** `buildFundOfferWithPermits` drops the borrower permit
  leg; `api/src/abi.js` regenerated from the artifact (3-input
  `fundOfferWithPermits`); `chain.js` defaults updated (factory +
  DEPLOY_BLOCK 12427427) and gained the `TOKEN_REGISTRY` override;
  fee copy updated across API/MCP descriptions. Hosted API + MCP
  redeployed on the PoW droplet (systemd `pristine-cash-api` /
  `pristine-cash-mcp` restarted); `/protocol` verified live:
  factory `0xfd2C29eB…`, **feeRecipient `0x77EfA13F…bB83E`**. (The
  droplet env still points `RPC_URL` at sepolia.drpc.org — reads have
  verified correct all along; the fabrication hazard was in
  deployment receipts, which the API never uses. Left as is, noted
  here.)
- **Site:** Fees note now reads "Origination comes out of the funding
  — half a percent, taken as the loan funds. Only servicing comes out
  of the collateral: a tenth a year, in ETH."; step 2 lists
  "(USDC, EURC, WBTC or wrapped SOL)"; the testnet contracts table
  points at the new factory/demo vault/adapter and adds the tEURC
  row. Deployed `dpl_489V9GNVKXPsXkakzhQb7eCh6X5R` (middleware lambda
  verified in the build tree) on top of the board + i18n layers —
  nothing of theirs was reverted (loans board, #connect block,
  #C4B5FD accent, 24-language i18n all live). Sentence verified live.

## Burn-on-repayment generation — Dec 28, 2026 (owner ruling)

Jim (Dec 28, ~03:21 ET), on learning a senior lender paid in full
through someone else's surrender kept a live claim NFT: **"I don't
like that the senior lenders nft is still out there even though his
claim was paid in full."**

- **New rule (this generation):** a loan's claim NFT (tokenId =
  loanId + 1) is **burned in the same transaction that pays the loan
  in full, on every payment path, whoever holds it** — (a) a waterfall
  step during a surrender settlement, including seniors who did not
  surrender; (b) direct borrower repayment in full (`repayDirect`);
  (c) collateral-funded repayment in full (`repayCollateral`); (d) any
  shortfall settlement step that pays a non-caller in full. The vault
  is the ERC-721 contract, so it burns unilaterally; the holder never
  presents anything. **Partial payments never burn** — a loan with any
  outstanding keeps its NFT. The caller's own surrender behavior is
  unchanged (full → burned, partial → returned). The pre-existing
  "present a settled instrument to extinguish it" path stays as a
  backstop.
- **Boundary call (flagged to the owner):** a loan that ends
  **ResolvedUnrecovered** (written off, NOT paid) does **not** burn a
  non-caller's NFT — it was never paid in full, and the live NFT is
  the recorded-loss instrument. The surrendering caller's own token
  still burns via the existing surrender behavior. **SUPERSEDED the
  same day (~05:21 ET) by the owner's burn-on-settlement ruling —
  see the next section.**
- **Contracts:** `PristineVault._settle` (the single choke point for
  direct repayment, collateral-funded repayment, waterfall steps, and
  full shortfall steps) now calls an idempotent `_burnClaim(loanId)`
  helper on the Repaid transition; the `_writeOff` remaining==0 →
  Repaid branch burns too. Payees are cached BEFORE settlement in the
  waterfall/shortfall paths (a full settle burns inside `_settle`,
  after which `holderOf` would revert — the panel fix #9c pattern,
  extended). Burns are idempotent: an already-burned or
  vault-held token can never revert a settlement. `src/VaultInitCode.sol`
  regenerated (creation code 25,215 B; regenerator at
  `~/workspace/pristine/hidden_files/regen_initcode.py` — source
  changes are NOT exercised by tests until the init code is
  regenerated, because test vaults deploy through the factory).
- **Tests:** full suite **131 passed / 0 failed / 8 skipped** (netting
  baseline 127 + 4 net-new): waterfall burns the senior's claim when
  paid in full by a junior's surrender; direct full repayment burns;
  collateral-funded full repayment burns; partial waterfall and
  partial direct repayment keep the claim alive; a shortfall partial
  surrender keeps the unsurrendered remainder's claim. One older test
  (`testTransferOfSettledClaimStaysClean`) was rewritten as
  `testDirectFullRepaymentBurnsClaim` — its premise is what the
  ruling abolished.
- **New Sepolia generation** (deployed Dec 28, step-by-step `cast
  send` over publicnode with explicit generous gas limits, every
  receipt asserted; records in
  `~/workspace/pristine/hidden_files/burn-deployment.json`; deploy
  script `deploy_burn.py`):
  - Factory: `0x0C9973e81b1eA6B6A654689D09d9Fa69Bd303566` (block 12428871)
  - DemoVault: `0x6c0E2589D60F00D495171960D733C85dac291478` (SSV clone
    `0x275eAeC93cfefc5f2F787FC50cAed40039aFc24C`)
  - Reused unchanged from the netting generation: SSV impl
    `0x2C0916936d36068D8CAC43Ea38EDc6F6dda3b744`, MockSSVNetwork
    `0xB9499fC32Da532dB321972160ce5d7b4c98A425a`, MockBeaconDeposit
    `0x4eEcEe85a6c17b6229E323814b87Ed9C13f092D2`,
    MockWithdrawalPrecompile `0x85E2d7294423a47C0A261976256c6cCaFe57a9C1`,
    MockSwapAdapter `0x9f3888A85f722e375b067D71aBeeE6f7d702C4Ac`,
    tUSDC/tWBTC/tWSOL/tEURC (addresses in the netting section).
  - feeRecipient verified on-chain and via `/protocol`:
    Pristine wallet `0x77efa13fd649f658ed7b6529ea816ddf292bb83e`.
  - The createVault receipt poll hit a transient publicnode failure
    mid-deploy; the step was recovered and verified on-chain
    (vaultCount == 1, vaults(0) matches) rather than re-sent.
  - The netting generation (factory `0xfd2C29eB…`) stays on-chain
    untouched under its own rules.
- **Smokes** (records in `hidden_files/burn-smokes.json`; script
  `smokes_burn.py`):
  - **A (waterfall burn):** fresh vault, senior B 20 tUSDC / junior D
    10 tUSDC; junior surrender (tx `0xb3b213a4…c46d`) paid the senior
    **20,000,000 in full**, junior recovered 5,124,626 (identical
    waterfall numbers to both prior generations); senior loan Repaid,
    junior ResolvedUnrecovered; **the senior's claim NFT 1 is burned —
    `ownerOf(1)` reverts — even though the senior never surrendered
    it.** The junior's own token burned via its surrender.
  - **B (direct repayment burn):** DemoVault loan 0 (A funded 10,000
    tUSDC): a partial `repayDirect` of 4,000 tUSDC left the claim NFT
    alive with A; the completing 6,000 tUSDC `repayDirect` (tx
    `0x6ec63407…e46`) paid the loan in full and **burned claim NFT 1
    in the same transaction** (`ownerOf(1)` reverts).
  - **C:** the EURC demo offer re-posted on the new DemoVault (offer
    1, 25 tEURC, 500 bps, 1y lockout, tx `0xbf33646b…e216`), left open.
- **API/MCP:** hosted API + MCP repointed on the PoW droplet
  (FACTORY_ADDRESS env on both services + `api/src/chain.js` default +
  DEPLOY_BLOCK 12428871) and restarted. Verified live: `/protocol`
  returns the new factory and the Pristine-wallet feeRecipient,
  vaultCount 2; **the repaid smoke-B loan reads back with status
  "Repaid" and `holder: null`** — claim reads already tolerate burned
  tokens (`holderOf`/`ownerOf` are try/caught in `chain.js`), repaid
  loans display from loan state, not NFT existence. No API code change
  was needed for the burn rule beyond the repoint. MCP initialize
  handshake verified live.
- **Files changed in this generation (add to the Dec 28 push
  bundle):** `src/PristineVault.sol`, `src/VaultInitCode.sol`,
  `test/PristineClaims.t.sol`, `api/src/chain.js`, `api/.env.example`,
  `REALITY.md`.

## Burn-on-settlement generation — Dec 28, 2026 (owner ruling, extends burn-on-repayment)

Jim (Dec 28, ~05:21 ET), after confirming the write-off itself ("It's
the lenders choice to call — that settles the loan"): **"So there
should not be an nft left."**

- **New rule (this generation):** a claim NFT exists **exactly while
  its loan has outstanding balance**. Burns fire on **every** terminal
  transition — **Repaid** (previous generation) **and
  ResolvedUnrecovered** (write-off via the surrender settlement path,
  including non-caller loans resolved by a full shortfall step) — in
  the same transaction, whoever holds the claim. This supersedes the
  boundary call in the previous section (written-off non-caller
  claims kept their NFT as a loss record; the owner rejected that).
  The loss record lives in loan state + the `ShortfallRecorded`
  event, not in a lingering token. Partial payments and partial
  surrenders never burn (loan still outstanding — unchanged).
- **Contracts:** `_writeOff`'s ResolvedUnrecovered branch and
  `_writeOffSlice`'s terminal branch now call the same idempotent
  `_burnClaim(loanId)` used for Repaid. A full audit found exactly
  four `status = LoanStatus` transition sites (`_settle` → Repaid,
  `_writeOff` remaining==0 → Repaid, `_writeOffSlice` →
  ResolvedUnrecovered, `_writeOff` → ResolvedUnrecovered) and all
  four burn; the staking-pending completion paths route through
  `_settleShortfall` into the same helpers, so no terminal path
  bypasses the burn. `_burnClaim` never reverts (skips
  already-burned/never-minted tokens), so no settlement can be
  blocked by a burn. `src/VaultInitCode.sol` regenerated (creation
  code 25,233 B).
- **Reachability note (stated plainly):** with a **fixed-rate**
  adapter, a NON-caller write-off cannot persist — the zero-recovery
  projection prices every senior in full before execution, and the
  binding postcondition binds the caller — so the burn job's
  boundary case is unreachable in the mock environment (unit tests
  and Sepolia alike). It **is** reachable with a real AMM: each
  exact-output buy moves the pool, so a later senior step re-quotes
  past the remaining budget mid-waterfall and is written off while
  the caller still recovers (when the caller also holds that senior
  claim, the postcondition passes on its partial payment). The new
  test proves the burn on exactly that path, using a test-only
  `DriftingAdapter` whose price triples after every exact-output
  swap. **No terminal transition was found that cannot burn
  atomically** — every ResolvedUnrecovered assignment sits in the
  same call tree as its `_burnClaim`.
- **Tests:** full suite **132 passed / 0 failed / 8 skipped** (burn
  baseline 131 + 1 net-new): `testWriteOffBurnsNonCallerClaim` — a
  middle senior claim, never surrendered, is partially bought at the
  drifted price and written off by the full-shortfall step; its NFT
  is burned (`ownerOf` reverts), the shortfall (12,666,666,667 of
  20,000,000) is recorded in loan state, and the senior ahead of it
  was paid in full and burned as before.
- **New Sepolia generation** (deployed Dec 28, step-by-step `cast
  send` over publicnode, explicit generous gas limits, every receipt
  asserted; records in
  `~/workspace/pristine/hidden_files/burn2-deployment.json`; deploy
  script `deploy_burn2.py`):
  - Factory: `0x4E1CAc95cb0CfcC1fb3A2Ff7d3f473b50b9D45a3` (block 12429393)
  - DemoVault: `0xf793f943F60808f3209Af86e18299A8e87949436` (SSV clone
    `0xC5cBa296f67c5B9661fC421c5f77e97911444eaB`)
  - Reused unchanged from the burn generation: SSV impl, the SSV mock
    stack, the MockSwapAdapter, and tUSDC/tWBTC/tWSOL/tEURC
    (addresses in the burn section).
  - feeRecipient verified on-chain and via `/protocol`:
    Pristine wallet `0x77efa13fd649f658ed7b6529ea816ddf292bb83e`.
  - Transient publicnode receipt failures (IncompleteRead) hit the
    createVault steps of both the deploy and the smoke run; each was
    recovered and verified on-chain (vaultCount / vaults(n) /
    borrower) rather than re-sent — same failure mode as the burn
    generation's deploy.
  - The burn generation (factory `0x0C9973e8…`) stays on-chain
    untouched under its own rules.
- **Smokes** (records in `hidden_files/burn2-smokes.json`; scripts
  `smokes_burn2.py` + the B/C recovery runner `smokes_burn2_bc.py`):
  - **A (waterfall full-pay burn + write-off burn):** fresh vault
    `0xDe493b1396e23d38236Cc9C343F395AF33c453Ef`, senior B 20 tUSDC /
    junior D 10 tUSDC; the junior's surrender (tx
    `0x21a412a080142346d36ddd27daa8f1d6e9f15c8fbab07006fb44a208c15be61b`,
    block 12429417) paid the senior **20,000,000 in full** (Repaid;
    claim NFT 1 burned, `ownerOf(1)` reverts) and recovered
    **5,124,626** for the junior — identical waterfall numbers to
    prior generations — whose loan settled **ResolvedUnrecovered
    with shortfall 4,875,374 recorded in loan state, and its claim
    NFT 2 is burned (`ownerOf(2)` reverts)**: a write-off settlement
    leaves no NFT. (The surrender tx landed during a run that died
    on the transient receipt failure; the end state was verified by
    direct on-chain reads, recorded in `burn2-smokes.json`.)
  - **B (direct repayment burn, re-run):** DemoVault loan 0 (A
    funded 10,000 tUSDC): partial `repayDirect` kept the claim alive
    with A; the completing `repayDirect` (tx
    `0xfc9280f012f518f976aec907bc17788d82ae34db0577e864de7dca8e2cce636a`)
    burned claim NFT 1 in the same transaction.
  - **C:** the EURC demo offer re-posted on the new DemoVault (offer
    1, 25 tEURC, 500 bps, 1y lockout, tx
    `0x9c61288ad32c26a8b9da8b58d341656b7bfc68b3f92c4c55243cbebbefe5dddf`),
    left open.
- **API/MCP:** repointed on the PoW droplet (FACTORY_ADDRESS env on
  both services + `api/src/chain.js` default + DEPLOY_BLOCK 12429393,
  in the repo and both droplet copies) and restarted. Verified live:
  `/protocol` returns the new factory, the Pristine-wallet
  feeRecipient, vaultCount 2; the smoke-A loans read back from loan
  state with `holder: null` — the written-off loan shows status
  "ResolvedUnrecovered" with its shortfall, the repaid senior
  "Repaid" — claim reads tolerate burned tokens exactly as under
  burn-on-repayment.
- **Files changed in this generation (add to the Dec 28 push
  bundle):** `src/PristineVault.sol`, `src/VaultInitCode.sol`,
  `test/Pristine.t.sol`, `api/src/chain.js`, `REALITY.md`.

## Hero line swap (Dec 28, 2026)

- **Hero canon changed (Jim's pick, Dec 28 06:16):** the index-page
  hero is now "Your ETH, your terms, your timeline. Collateral is
  never sold because a price moved — enforcement waits for the date
  you set." It replaces "No price-triggered liquidations. The only
  sale is the one you agreed to, on the date you set." — that older
  sentence remains in force as a rule statement where it appears in
  docs/terms copy; only the hero occurrence changed.
- `web/index.html` hero paragraph replaced; `web/i18n.js`
  `hero.line.cash` and `hero.line.sol` entries replaced in all 24
  languages with faithful translations of the new line (keys are
  named keys, unchanged). Verified per-entry against the prior
  values before replacement; 48 of 48 entries swapped in the file.
- **Deployed:** Vercel `pristine-cash` production deployment
  `dpl_HZqiNMuKcwDQnvYFkJtAeo9KufT9` (READY; bare file names only).
  Live-verified on https://pristine.cash: EN hero serves the new
  line; the live `i18n.js` apply() renders the new line in ES and
  in AR (with `dir=rtl`).
- **Files changed (add to the Dec 28 push bundle):**
  `web/index.html`, `web/i18n.js`, `REALITY.md`. No GitHub push made.

## Wonder Full fix generation — Dec 28, 2026 (code-review fixes, Sepolia)

The Wonder Full code review of Dec 28, 2026 (full text:
`~/workspace/pristine/reviews/wonder-full-code-review-2026-12-28.md`;
verification pass:
`~/workspace/pristine/reviews/wonder-full-code-review-verify-2026-12-28.md`)
left a set of CONFIRMED findings. This generation fixes them —
math/binding/validation only, under the structure freeze (no
mechanism redesign; mitigated and false findings untouched). New
Sepolia generation deployed the same day; the burn2 generation's
factory (`0x4E1C…D45a3`) is superseded.

### The fixes (file:line in the current sources)

- **C-2 (Critical) — `reconcileArrival` could fabricate receipt.**
  Two of the three sub-flaws are fixed in
  `src/SsvStakingManager.sol`: (1) reconciliation is now
  `onlyVaultOrOwner` (:765, modifier :239) — attribution decides what
  counts as "actually received", so it is bound to the vault / the
  manager's owner, the same binding `triggerExitEip7002` and
  `recoverStranded` already used. (Strict `onlyVault` was NOT used:
  `PristineVault` exposes no reconcile passthrough, so a vault-only
  gate would make the function uncallable on factory-made vaults —
  the vault-or-owner binding is the file's own established pattern
  for operator actions.) (2) `unattributedBalance` (:978) now deducts
  EVERY position's attributed `exitProceeds`, not only positions
  whose `exitProceedsReceived` flag had flipped — the same wei can
  never be attributed twice, across positions or calls.
  **The third sub-item — a hard cap of cumulative attribution at
  `expectedExitProceeds` — was NOT applied, deliberately:** a real
  sweep is the expectation PLUS realized yield, and the
  excess-over-principal is exactly what `completeExit` pays as
  rewards (the vault's staking-spread flow, and the combined-sweep
  path of panel fix #9k where an in-flight harvest returns inside
  the exit sweep, both depend on above-expectation attribution —
  see `testAutoStakedYieldSpreadFromYieldOnly`). A hard cap would
  strand that yield in the manager, and on factory-made clones
  neither the vault nor the factory has a `recoverStranded`
  passthrough to free it. The expectation still governs completion
  (90% floor, `acceptShortExit`). This is a judgment call against
  the review's literal suggestion, recorded here for the owner.
- **H-1 — permit funding not bound to the offer.**
  `PristineVault.fundOfferWithPermits` (:594) now binds a presented
  permit three ways: (a) `value >= principal` of THIS offer; (b) the
  permit must have taken effect — the post-permit allowance must
  equal the permit value exactly (EIP-2612 semantics), which defeats
  tokens whose `permit` silently no-ops on a bad signature; (c)
  after the funding pull, the allowance must have dropped by at
  least the principal, proving the disbursement rode on THIS permit
  rather than an unrelated standing allowance (unlimited permits
  exempt from (c) — infinite allowances are not decremented by
  design, and the signed unbounded value is itself the binding).
- **H-3 — zero-recovery gate measured the holder's wallet delta.**
  `_executeWaterfall` (:1433) and `_settleShortfall` (:1459) now
  return the CALLER LEG's own settled amount (`_waterfallStep`
  :1404 also returns its `applied`), and all four gate sites check
  it via `_requireCallerReceived` (:1189) instead of comparing the
  surrendering holder's whole token balance. A holder who also
  holds a senior same-token claim is no longer passed by their
  senior leg's payment when their own leg recovered zero.
  **Recorded consequence:** in Cash's single-pass waterfall, a
  non-caller senior can only be written off short in a settlement
  whose caller recovers zero (the waterfall reaches a senior
  shortfall only after the caller's recovery is already exhausted)
  — so the corrected gate forecloses the non-caller write-off shape
  that the burn-on-settlement generation's
  `testWriteOffBurnsNonCallerClaim` exercised through the masking.
  That test now asserts the refusal; the `_writeOff` + `_burnClaim`
  machinery is unchanged and still fires wherever a settlement
  satisfies the gate (and on every full settlement, as before).
  (Pristine Sol's paged settlement does not have this interaction:
  its caller recovery accumulates across pages.)
- **H-9 — per-position reward claims were spendable by maintenance.**
  `SsvStakingManager` now tracks `reservedRewards` (:164) — the sum
  of all non-completed positions' credited `harvestedRewards` — and
  every pool spend (runway top-ups, stake registration attach,
  EIP-7002 fees in `requestHarvest` / `_tryTriggerFullExit` /
  `_tryOpportunisticHarvest`) is capped at the unreserved surplus
  `_freeRewards()` (:168). `completeExit` (:1086) pays the position's
  credited harvests IN FULL (the old `min(harvestedRewards,
  rewardsPool)` silently shorted positions whose credits had been
  spent). Consequence, by design: in-flow runway maintenance is now
  funded by the seed and by unreserved surplus only (e.g.
  `requestHarvest` excess value), never by an outstanding claim.
- **H-10 — exit settlement stall paths.** (a) The in-flow runway
  top-up inside `reconcileArrival` / `completeExit` now runs through
  `_safeTopUpRunwayFromPool` (:495), which swallows failures from the
  top-up's SSV views reads (they sit outside the deposit's own
  try/catch); `_syncSnapshotBalance` (:431) likewise swallows a
  views revert on its read-back. A reverting SSV views contract can
  no longer brick reconciliation or exit completion. (b)
  `acceptShortExit` (:835) no longer requires `exitProceeds > 0`:
  a genuinely zero-proceeds exit (total slash) is attestable and
  completable, and the attestation also writes off a residual
  `harvestInFlightWei` marker (whose short/zero delivery otherwise
  blocked `completeExit` permanently).
- **Cash 5 H1 — `VaultDeployer.deployVault` was unauthenticated.**
  `src/VaultDeployer.sol`: the deployer records its creator as
  `factory` (:59) and `deployVault` is `onlyFactory` (:63, :112) —
  vaults can only be created through `PristineFactory`, so no one
  can mint a vault with an arbitrary `admin` outside the factory's
  borrower bookkeeping.

### Tests

Full suite: **140 passed / 0 failed / 8 skipped** (baseline was
132 / 0 / 8). New regression file `test/WonderFullFixes.t.sol`
(8 tests: same-wei double attribution, stranger reconcile,
zero-proceeds exit, views-revert completion, deployer factory-only,
smaller-value permit, no-op permit, caller-leg gate). Existing
tests updated where the fixes changed the behavior they asserted:
`test/SsvStakingManager.t.sol` (reconciles now driven as the vault;
the runway top-up test rewritten as
`testRunwayTopUpCannotSpendCreditedRewards`; in-flow maintenance
tests re-based on unreserved surplus), `test/verify/VerifySsv.t.sol`
(F3 stranger attribution now reverts; attributions driven as the
vault), `test/SsvFactoryFixture.sol` (`deliverArrival` drives the
vault), `test/Pristine.t.sol` (`testWriteOffBurnsNonCallerClaim`
now asserts the H-3 refusal — see above). `src/VaultInitCode.sol`
regenerated for the new vault (creation code 25,067 bytes);
`hidden_files/regen_initcode.py` header updated to name this
generation.

### Deployment (Sepolia, Dec 28, 2026)

Step-by-step `cast send` via publicnode, every receipt asserted;
record: `hidden_files/wf-deployment.json`, script
`hidden_files/deploy_wf.py`. Reused from the netting generation:
the four test tokens, the MockSwapAdapter, the SSV mock stack.
NEW this generation: the SsvStakingManager implementation (its
code changed) and the factory.

- **SsvStakingManager impl:** `0x98a978B70E81c058D560ec3c67d69B184baD8941`
  (tx `0x0f1fd224d59dad1b46cbaf81359c8bc8566b6da0c35be8f744a19ff691defccb`)
- **Factory:** `0xf253b95F6Cbf80EA8508d485234a0Ec50Cf4e620`
  (tx `0x93231e84ee5fcc1ec4eb95e5867af4085fea02cd9ad8e77789148380ba186d49`;
  `feeRecipient` verified on-chain = Pristine wallet
  `0x77efa13fd649f658ed7b6529ea816ddf292bb83e`)
- **DemoVault:** `0xb1901ca3b3018077c38aef80e41835d027e580b7`,
  manager clone `0xC944E76242B082f888F465695a779C7BeCba3eb9`;
  tUSDC / tEURC / tWBTC / tWSOL all allowlisted.
- **Smokes** (`hidden_files/smokes_wf.py`, record
  `hidden_files/wf-smokes.json`) — the burn paths re-verified on
  this generation: **A** (fresh vault `0x7002d642D71F40Ed3dB8dED3152D9038e5375895`):
  junior surrender paid the senior 20,000,000 in full and BURNED the
  senior's claim NFT; the junior settled by write-off (shortfall
  4,875,374 recorded in loan state) and its NFT burned too.
  **B** (DemoVault): partial `repayDirect` left the claim NFT alive;
  the completing repayment burned it, lender made whole.
  **C**: the 25 tEURC / 500 bps / 1-year demo offer is open on the
  DemoVault for the board. (Smoke A's createVault receipt poll hit
  the known transient publicnode IncompleteRead; the vault was
  recovered and verified on-chain, borrower == A. Wallet A was
  topped up 0.03 ETH from the deployer for its collateral deposit.)
- **API repointed:** droplet env `FACTORY_ADDRESS` for
  `pristine-cash-api` + `pristine-cash-mcp` →
  `0xf253b95F6Cbf80EA8508d485234a0Ec50Cf4e620`, both services
  restarted and active; `GET /protocol` on api.pristine.cash
  returns the new factory, the Pristine-wallet fee recipient and
  `vaultCount: 2`, and the DemoVault's loans read cleanly (smoke
  B's loan shows repaid/burned). `api/src/chain.js`'s
  `DEFAULT_FACTORY_ADDRESS` was updated to the new factory in the
  repo as well (the droplet env override and the source default now
  agree).

- **Files changed (add to the Dec 28 push bundle):**
  `src/SsvStakingManager.sol`, `src/PristineVault.sol`,
  `src/VaultDeployer.sol`, `src/VaultInitCode.sol`,
  `api/src/chain.js`,
  `test/WonderFullFixes.t.sol`, `test/SsvStakingManager.t.sol`,
  `test/verify/VerifySsv.t.sol`, `test/SsvFactoryFixture.sol`,
  `test/Pristine.t.sol`, `REALITY.md`. Deployment records stay
  local in `hidden_files/` (`deploy_wf.py`, `smokes_wf.py`,
  `wf-deployment.json`, `wf-smokes.json`), as with every prior
  generation. No GitHub push made.
