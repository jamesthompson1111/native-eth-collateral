# Pristine Cash API

A REST API over the **deployed** Pristine Cash contracts on Sepolia
(chain `11155111`). It reads live on-chain state and builds **unsigned**
transactions for a wallet to sign. **It never custodies keys.**

- Factory: `0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b`
- Demo vault: `0x7FEE604Ce2DB629CF8bB5F2CF8E9d0f959aa8eF9`
- Default RPC: `https://sepolia.drpc.org`
- **Public production base URL: `https://api.pristine.cash`**

## Public read access

Read (`GET`) endpoints — `/protocol`, `/vaults…` (including
`offers`/`loans`/`claims`/`fees`), and `GET /profile/:address` — require a
**public read key**. The key is public by design (it is published here and
on the terms page) and is **read-only**: it can never authorize a write —
presenting it on a profile mutation returns `403`, and it is not accepted
by `/tx/*` or as an `/auth/*` session.

```
pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea
```

Send it either way:

```bash
curl https://api.pristine.cash/protocol \
  -H 'x-api-key: pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea'
# or
curl https://api.pristine.cash/protocol \
  -H 'Authorization: Bearer pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea'
```

- Missing or wrong key: `401 { "error": … }`.
- **CORS:** the lender board on the Pristine sites calls this API from the
  browser; the sites' origins (`pristine.cash`, `sol.pristine.cash`, and
  their `www` forms) are allowlisted in `src/server.js`. CORS changes
  reachability, not trust — reads still need the key and `/tx/*` still
  returns unsigned payloads only.
- **Rate limits:** 120 requests/minute per public key and 120
  requests/minute per client IP (separate fixed-window buckets). Excess
  returns `429 { "error": … }` with a `Retry-After` header.
- `GET /health` is public (no key). `/auth/*` is unchanged — its Bearer
  token is a session JWT, not the read key.
- **Rotation:** the server reads the key from `PUBLIC_READ_API_KEY`
  (defaulting to the key above), so rotation is env-led: set the new key,
  restart, and publish it — the terms page always carries the current key.

The chain logic lives in `src/chain.js` (`createClient({ rpcUrl, factoryAddress })`)
and is shared with the MCP server in `../mcp`. `src/server.js` is only the
HTTP layer. Amounts are returned as decimal strings of base units, plus a
`formatted` rendering wherever the token's decimals are known. Errors are
`{ "error": "<message>" }` with a 4xx status.

## Run

```bash
cd api
npm install
npm start            # listens on PORT (default 4020)
npm test             # public-read gate tests (test/public-read-api.test.mjs)
```

Environment (all optional — see `.env.example`):

| Var | Default | Meaning |
|---|---|---|
| `RPC_URL` | `https://sepolia.drpc.org` | Sepolia RPC endpoint |
| `FACTORY_ADDRESS` | `0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b` | PristineFactory address |
| `PORT` | `4020` | HTTP port |
| `PUBLIC_READ_API_KEY` | `pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea` | Public read key gating the read `GET` routes (public by design; see "Public read access") |
| `PUBLIC_READ_KEY_RATE_LIMIT_PER_MINUTE` | `120` | Fixed-window rate limit per public key |
| `PUBLIC_READ_IP_RATE_LIMIT_PER_MINUTE` | `120` | Fixed-window rate limit per client IP |
| `PROFILES_FILE` | `api/data/profiles.json` | Off-chain borrower profile store (social links) |
| `IG_APP_ID` | unset | Instagram (Meta) app id — enables Instagram sign-in |
| `IG_APP_SECRET` | unset | Instagram app secret |
| `IG_REDIRECT_URI` | unset | OAuth redirect URI registered in the Meta app; must point at this API's `/auth/instagram/callback` |
| `API_SESSION_SECRET` | unset | HMAC secret for session JWTs (Instagram sign-in) |
| `DEMO_EXECUTE` | unset (off) | Set to `1` (with the key file below) to enable demo execution |
| `DEMO_SIGNER_KEY_FILE` | unset | Path to a file containing a Sepolia **testnet** private key |

Notes on the default RPC: the drpc free plan rejects JSON-RPC batches of
more than 3 requests and caps `eth_getLogs` ranges at 100 blocks. The client
therefore disables ethers request batching (`batchMaxCount: 1`) and scans
logs in chunks of ≤5000 blocks, splitting a range in half whenever the
provider rejects it.

## Endpoints

```bash
B=https://api.pristine.cash   # or http://localhost:4020 locally
K=pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea   # public read key
V=0x7FEE604Ce2DB629CF8bB5F2CF8E9d0f959aa8eF9   # demo vault
```

Read examples below pass `-H "x-api-key: $K"` (equivalently
`-H "Authorization: Bearer $K"`). `/health` needs no key; `/tx/*` POSTs do
not use the read key.

### GET /health

```bash
curl $B/health
# { "ok": true }
```

### GET /protocol

Factory-level info: chain, fee recipient, swap adapter, vault count.

```bash
curl $B/protocol -H "x-api-key: $K"
```

### GET /vaults

All vaults created by the factory, with each vault's borrower.

```bash
curl $B/vaults -H "x-api-key: $K"
```

### GET /vaults/:address

Vault detail: borrower/admin/fee recipient/swap adapter/staking manager,
epoch, collateral (`collateralEthWei` = the vault's `totalCollateralEth()`
— liquid + staked principal, also the servicing basis — plus
`liquidEthWei`, `stakedEthWei`), the vault-level servicing ledger
(`servicingLedgerWei`, `totalServicingOwedWei`), any pending surrender
(`pendingCall`, including its stored `maxEthTotalWei` cap), `loanCount`,
the live `fees` and `feeMaximums` (three fees only), and the wSOL cap
(`wsolLoanCap`, `wsolToken`). Enforcement lockouts are per loan — see
`unlockTime` / `lockoutActive` on each loan.

```bash
curl $B/vaults/$V -H "x-api-key: $K"
```

### GET /vaults/:address/offers

All offers. Offers are posted by the borrower on the borrower's own terms
(`token`, `principal`, `rateBps`, `lockoutYears`, `expiry`, `epoch`,
`open` — no lender field). There is no `offerCount` getter on-chain, so
the count is recovered by scanning `OfferProposed` events from the deploy
block (12425955) and each offer is then read via `offers(i)`.

```bash
curl $B/vaults/$V/offers -H "x-api-key: $K"
```

### GET /vaults/:address/loans

All loans with live `debtOf` / `servicingOwedOf`, claim holder, status
(`Active` / `Repaid` / `ResolvedUnrecovered`), and formatted amounts.

```bash
curl $B/vaults/$V/loans -H "x-api-key: $K"
```

### GET /vaults/:address/loans/:loanId

```bash
curl $B/vaults/$V/loans/0 -H "x-api-key: $K"
```

### GET /vaults/:address/claims/:tokenId

Claim NFT view: current owner, the decoded on-chain `tokenURI` metadata
(a `data:application/json` URI), and the full loan record
(`loanId = tokenId - 1`).

```bash
curl $B/vaults/$V/claims/1 -H "x-api-key: $K"
```

### GET /vaults/:address/fees

The `fees` + `feeMaximums` + `feeRecipient` subset of the vault detail.

```bash
curl $B/vaults/$V/fees -H "x-api-key: $K"
```

### POST /tx/create-vault

Build an unsigned factory `createVault` — open a new vault for a borrower.
Body: `{ "borrower": "0x…", "expectedExitDuration": 3024000 }` (the exit
duration is an estimate only and defaults to 35 days). Anyone can open a
vault naming any borrower; only that borrower can use it. Loan tokens are
allowlisted per vault by the factory owner after creation.

### POST /tx/deposit

Build an unsigned vault `deposit()` with the ETH amount as the transaction
value. Body: `{ "vault": "0x…", "amountEth": "0.25" }`. Borrower-only
on-chain.

### POST /tx/propose-offer

Build an unsigned `proposeOffer` — the borrower posts their terms
(currency, amount, rate, lockout years). `principal` is a decimal string
in whole tokens, converted with the token's on-chain decimals. The token
must be allowlisted on the vault (checked live). Borrower-only on-chain.

```bash
curl -X POST $B/tx/propose-offer -H 'content-type: application/json' -d '{
  "vault": "'$V'",
  "token": "0x6d341774316a57b20045Db70bCF21e8d93A0DB6D",
  "principal": "250.5",
  "rateBps": 500,
  "lockoutYears": 5,
  "expiry": 1800935901
}'
```

### POST /tx/fund-offer

Build an unsigned `fundOffer`: a lender funds the borrower's posted offer
exactly as posted (the offer must be open and unexpired — checked live).
The funder disburses exactly the full posted principal and receives the
claim NFT; the origination fee is netted out of that funding as it passes
through the vault, so the borrower receives principal − fee and pays
nothing separately.

```bash
curl -X POST $B/tx/fund-offer -H 'content-type: application/json' -d '{
  "vault": "'$V'", "offerId": 0
}'
```

### POST /tx/fund-offer-with-permits

Build an unsigned `fundOfferWithPermits`. Body: `vault`, `offerId`,
`funder`, and an optional `funderPermit` object
(`{ value, deadline, v, r, s }`). A permit with `value` 0 counts as not
presented and is skipped (the funder then needs a standing allowance); a
presented permit that fails verification reverts the funding. The sender
must be the funder or present a valid funder permit. There is no
borrower permit leg: the origination fee is netted out of the funding
itself, so the borrower signs nothing.

### POST /tx/repay-direct

Build an unsigned `repayDirect`. `debtAmount` is a decimal string in whole
tokens, converted with the loan token's decimals.

```bash
curl -X POST $B/tx/repay-direct -H 'content-type: application/json' -d '{
  "vault": "'$V'", "loanId": 0, "debtAmount": "10.5"
}'
```

### POST /tx/transfer-claim

Build an unsigned holder-to-holder `transferFrom` for a claim NFT.
Transfers are **free and move the claim whole**: no fee is taken, the
claim's outstanding balance and priority rank arrive unchanged, and no
new claim is minted. Transferring **to the vault address is refused** by
this endpoint — that is a surrender, see below.

```bash
curl -X POST $B/tx/transfer-claim -H 'content-type: application/json' -d '{
  "vault": "'$V'",
  "from": "0x72507af23bD98759824903A3EBb4AdE7877DA0eb",
  "to": "0x77efa13fd649f658ed7b6529ea816ddf292bb83e",
  "tokenId": 1
}'
```

### POST /tx/surrender

Build an unsigned surrender: `safeTransferFrom(from, vault, tokenId, data)`
where `data` is the abi-encoded `(uint256 amount)` or
`(uint256 amount, uint256 maxEthIn)`. Omit `amountDecimal` (or `"0"`) for
the full claim; `maxEthInWei` caps the ETH the waterfall may spend.
Surrender *is* the enforcement call — there is no call function. If the
claim's own lockout is still active the payload still builds, but the
warnings state the vault will refuse receipt until that loan's
`unlockTime`. A surrender that would recover zero after the seniors are
paid is refused on-chain by the zero-recovery gate.

```bash
curl -X POST $B/tx/surrender -H 'content-type: application/json' -d '{
  "vault": "'$V'",
  "from": "0x72507af23bD98759824903A3EBb4AdE7877DA0eb",
  "tokenId": 1
}'

# Partial surrender with an ETH spend cap:
curl -X POST $B/tx/surrender -H 'content-type: application/json' -d '{
  "vault": "'$V'",
  "from": "0x72507af23bD98759824903A3EBb4AdE7877DA0eb",
  "tokenId": 1,
  "amountDecimal": "100.25",
  "maxEthInWei": "1000000000000000000"
}'
```

Every `POST /tx/*` response has the shape:

```json
{
  "to": "0x7FEE604Ce2DB629CF8bB5F2CF8E9d0f959aa8eF9",
  "data": "0x…",
  "value": "0",
  "chainId": 11155111,
  "method": "proposeOffer(address,uint256,uint256,uint256,uint256)",
  "description": "One plain sentence describing the transaction.",
  "warnings": ["…"]
}
```

## Borrower profiles & socials (off-chain)

A profile layer that sits **beside** the on-chain reputation counters
(`src/profiles.js`). Rep stays on-chain; this layer only stores **optional**
social links a borrower chooses to attach to their wallet. It is off-chain
only — the contracts are untouched — and a link can be removed at any time.
Records live in a small JSON store (`PROFILES_FILE`, default
`api/data/profiles.json`, created on first write, gitignored). The record
shape is generic so other networks slot in later:

```json
{ "address": "0x…",
  "socials": { "instagram": { "handle": "…", "igUserId": "12345" | null,
                              "status": "claimed" | "verified",
                              "linkedAt": "…", "updatedAt": "…" } | null },
  "updatedAt": "…" }
```

**Status levels, honestly distinguished:**

- `claimed` — the wallet signed the canonical link message (EIP-191
  `personal_sign`) binding its address to the handle. Proves the *wallet*
  claims the handle; it does **not** prove the wallet controls the
  Instagram account.
- `verified` — Instagram account control was *also* proven with a bio
  code: the API issued a short-lived code, the borrower put it in their IG
  bio, and a bio checker confirmed it. The checker is **pluggable**
  (`createProfileService({ bioChecker })` in `src/profiles.js`) because
  reading an arbitrary bio needs Instagram access this API does not have.
  The default checker reports *unavailable*: `POST …/verify` then returns
  `verification: "unavailable"` with an explanatory note and the link stays
  `claimed`. **Nothing ever fakes `verified`.** To enable the tier, wire a
  checker function backed by an integration that can read bios.

The Instagram **user id** (immutable) is stored next to the handle
(changeable) whenever it becomes known — returned by a bio checker at
verify time, or bound automatically at Instagram sign-in (below).

**Privacy note:** while a link is shown it is public — anyone can read
`GET /profile/:address`, and linking a public identity to a wallet is
visible for as long as the link stands. Unlinking removes it from this API
entirely.

### GET /profile/:address

On-chain reputation (aggregated across the borrower's vaults) + the
socials block. The deployed Sepolia vaults expose the reputation
counters, so `reputation` reads live.

```bash
curl $B/profile/0x72507af23bD98759824903A3EBb4AdE7877DA0eb -H "x-api-key: $K"
```

### POST /profile/:address/instagram/link

Body: `{ "handle": "…", "signature": "0x…" }` — the signature is the
wallet's `personal_sign` over the canonical message (returned verbatim by
the MCP tool `pristine_link_instagram` when called without a signature):

```
Pristine Cash — link Instagram
Address: 0x…
Instagram: @handle
Network: sepolia (chain 11155111)
```

Bad signatures, malformed handles, and signatures by a different wallet
are rejected. Stores the link at status `claimed`.

### POST /profile/:address/instagram/challenge

Issues a bio code (`pristine-XXXXXX`, 30-minute expiry) for the `verified`
tier. Authorized by a wallet signature over the canonical challenge
message, or by an Instagram session token for this address.

### POST /profile/:address/instagram/verify

Runs the configured bio checker against the outstanding challenge. See
the status note above: with no checker configured this honestly returns
`verification: "unavailable"` and the link stays `claimed`.

### DELETE /profile/:address/instagram

Removes the link. Authorized by a wallet signature over the canonical
unlink message (body `{ "signature": "0x…" }`), or by an Instagram session
token for this address.

## Instagram sign-in

A borrower who has linked Instagram can also **sign in** with it
(`src/auth.js`). Sessions are signed JWTs (HS256, `API_SESSION_SECRET`,
7-day expiry).

- `GET /auth/instagram` — 302 redirect to Instagram's OAuth authorize URL.
- `GET /auth/instagram/callback` — exchanges the code for an IG access
  token, fetches the IG user id + username, and resolves the profile whose
  `socials.instagram` matches that IG account (by immutable user id first,
  then by handle; only `claimed`/`verified` links count). On success it
  issues the session token and binds the IG user id onto the profile if it
  wasn't stored yet. If the IG account is linked to **no** wallet, the
  callback returns `404 { "error": "no_linked_wallet", "igUserId", "username" }`
  so the client can continue into the wallet-signed link flow — no session
  is issued.
- `GET /auth/me` — with `Authorization: Bearer <token>`, returns the
  session's wallet address + full profile.

**Hard security rule:** an Instagram session can read the profile and
manage the profile/socials only (the challenge/unlink calls above accept
a session for its *own* address). A session can **never** authorize a
value-moving action. This API never custodies keys and every `/tx/*`
endpoint returns an unsigned payload for a wallet to sign — session auth
does not change that and is not a signing path. The MCP server has no
session auth at all; it stays wallet-signature based.

**Availability:** all four of `IG_APP_ID`, `IG_APP_SECRET`,
`IG_REDIRECT_URI`, `API_SESSION_SECRET` must be set, or the `/auth/*`
endpoints return `503` with a "not configured" error — never a fake
success. A real Meta app (and Meta app review before public use) is a
separate later step; the OAuth endpoints it must register are the ones
above. The IG endpoints are env-overridable (`IG_OAUTH_BASE_URL`,
`IG_TOKEN_BASE_URL`, `IG_GRAPH_BASE_URL`) for testing against a mock
Instagram.

## Demo execution (off by default)

With `DEMO_EXECUTE=1` **and** `DEMO_SIGNER_KEY_FILE` pointing at a file
containing a testnet private key, any `POST /tx/*` body may include
`"execute": true`; the API then signs and sends the built payload with that
key and returns `{ ...payload, "executed": true, "txHash", "status" }`.
The key is loaded once at startup and is never logged or returned.

If `"execute": true` arrives while demo mode is off:

```
HTTP 403
{ "error": "demo execution is disabled; this API returns unsigned transactions for a wallet to sign" }
```

Demo sends set `gasLimit = estimate × 8`: this Sepolia environment's gas
accounting runs several × mainnet estimates (see `../REALITY.md`), and gas
prices are nominal, so the padded limit is cheap insurance against
out-of-gas failures.

## Hosted MCP (agent interface)

The MCP server (`../mcp`) is **hosted** — an agent connects to a URL with
the public read key; there is nothing to install or run:

- Endpoint: `https://api.pristine.cash/mcp` (MCP streamable HTTP transport)
- Auth: the same public read key as above, sent as `x-api-key` or
  `Authorization: Bearer <key>`. Missing/wrong key: `401`. Rate limit:
  120 requests/minute per client IP.
- The hosted server holds **no keys** and never signs: read tools return
  live protocol state, and action tools return the same unsigned
  transaction payloads as `/tx/*` for the caller's wallet to sign. Demo
  execution is disabled in the hosted deployment.
- Deployment: systemd unit `pristine-cash-mcp` on the API droplet
  (`/opt/pristine-cash-host/mcp`, port 4022; Caddy routes
  `api.pristine.cash/mcp*` to it). It imports this API's deployed
  `src/chain.js` through the `/opt/pristine-cash-host/api` symlink, so the
  hosted tools always run the same chain logic as this REST API.
- Running the MCP server locally over stdio is still supported — see
  `../mcp/README.md`.
