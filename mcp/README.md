# Pristine Cash — MCP server

An [MCP](https://modelcontextprotocol.io) server that exposes the **Pristine
Cash** protocol (perpetual ETH-collateral loans with ERC-721 claims, deployed
on **Sepolia testnet**) to AI agents as tools, over stdio.

The server contains **no chain logic of its own**. Every read and every
transaction build is delegated to the sibling API build's chain client at
`../api/src/chain.js` (`createClient({ rpcUrl, factoryAddress })`). If that
file is missing, the server still starts and lists its tools; tool calls
return a clear error saying the chain client is not available yet.

## Hosted — connect, don't install

This server is **live** as a hosted endpoint. An agent needs no local
install and runs nothing:

- Endpoint: `https://api.pristine.cash/mcp` (MCP streamable HTTP transport)
- Auth: the protocol's **public read key** (printed on the
  [terms page](https://pristine.cash/terms.html) and in `../api/README.md`),
  sent as an `x-api-key` header or `Authorization: Bearer <key>`.

```json
{
  "mcpServers": {
    "pristine-cash": {
      "url": "https://api.pristine.cash/mcp",
      "headers": {
        "x-api-key": "pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea"
      }
    }
  }
}
```

The hosted deployment holds **no keys** and never signs (demo mode is
off): action tools return unsigned payloads for the caller's wallet,
exactly as the local server does with `execute:false`. It runs as the
`pristine-cash-mcp` systemd unit on the API droplet (entry
`src/http.js`, port 4022 behind Caddy) and imports the deployed API's
`src/chain.js`, so hosted tools and the REST API never drift.

## Protocol rules an agent needs (also baked into the tool descriptions)

- Loans are **perpetual**: no maturity, no liquidation, no price triggers.
- Terms are always **borrower-set** (currency, amount, rate, lockout years);
  a lender only funds them as posted.
- Priority between loans is fixed by **funding order** and never resets.
- All payments go to the claim's **current holder** (claims are ERC-721 NFTs;
  tokenId = loanId + 1).
- Transferring a claim is **free** and moves it whole: no fee is taken,
  the claim's balance and priority rank arrive unchanged, and no new claim
  is minted. Total claims and the borrower's obligation are unchanged.
- **Surrender = enforcement**: safe-transferring a claim NFT **to the vault**
  runs the enforcement waterfall. It only works **after that claim's own
  lockout ends** (per-loan `unlockTime` = funding + the offer's lockout
  years) — the vault refuses receipt before that and the transaction
  reverts. Seniors are paid in full first, then the surrendering holder's
  ask; juniors are untouched. A surrender that would recover zero is
  refused outright (zero-recovery gate).
- `proposeOffer` and `repayDirect` are **borrower-only** on-chain; any
  other signer reverts. `fundOffer` is open to any funder.
- The fee stack is exactly three fees (origination 0.5%, servicing
  0.1%/yr, staking spread 10%). Servicing is the one fee drawn out of
  collateral (in ETH); no other fee touches collateral.

## Run locally (stdio)

Requires Node 20+ (built/tested on Node 24, ESM).

```bash
cd mcp
npm install
npm start            # node src/server.js, stdio transport
```

Point any MCP client at it, e.g.:

```json
{
  "mcpServers": {
    "pristine": {
      "command": "node",
      "args": ["/absolute/path/to/contracts-project/mcp/src/server.js"],
      "env": { "RPC_URL": "https://sepolia.drpc.org" }
    }
  }
}
```

### Configuration (environment)

| Variable | Default | Meaning |
|---|---|---|
| `RPC_URL` | `https://sepolia.drpc.org` | Sepolia JSON-RPC endpoint |
| `FACTORY_ADDRESS` | `0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b` | PristineFactory (Sepolia deployment) |
| `DEMO_EXECUTE` | unset | Set to `1` to enable demo mode (see warning below) |
| `DEMO_SIGNER_KEY_FILE` | unset | Path to a file containing a testnet-only private key |

See `.env.example`.

## Tools (17)

### Reads

| Tool | Arguments | Returns |
|---|---|---|
| `pristine_protocol_info` | — | Factory, chain, fee recipient, adapter, vault count |
| `pristine_list_vaults` | — | All vaults with borrower and basic state |
| `pristine_get_vault` | `vault` | Collateral, servicing ledger, pending call, counts, allowed tokens, staking |
| `pristine_list_offers` | `vault` | Open/historical offers (borrower-posted terms; funds move only on funding) |
| `pristine_list_loans` | `vault` | Loans with debt, rate, priority, per-loan unlock time, claim holder |
| `pristine_get_loan` | `vault`, `loanId` | One loan's detail |
| `pristine_get_claim` | `vault`, `tokenId` | One claim NFT's holder, balance, terms |
| `pristine_get_fees` | `vault` | All fee parameters + the single feeRecipient |
| `pristine_get_profile` | `address` | Borrower profile: on-chain reputation counters + off-chain socials (see Profiles below) |

### Profiles (off-chain socials)

Optional social links beside the on-chain reputation record, stored by the
sibling API's profile layer (`../api/src/profiles.js`, shared JSON store).
**MCP has no Instagram session auth** — profile writes here stay
wallet-signature based, and these tools never sign anything.

| Tool | Arguments | Notes |
|---|---|---|
| `pristine_link_instagram` | `address`, `handle`, optional `signature` | Without a signature, returns the exact canonical message for the wallet to `personal_sign`. With the signature, stores the link at status `claimed` (the wallet claims the handle; IG account control is the separate bio-code `verified` flow in the REST API) |
| `pristine_unlink_instagram` | `address`, optional `signature` | Without a signature, returns the canonical unlink message. With the signature, removes the link |

### Actions

Every action tool takes an optional `execute` boolean (default `false`).

- `execute:false` → returns the **unsigned** payload from the chain client's
  builder as structured JSON (`{ to, data, value, chainId, method,
  description, warnings }`) with a one-line note: sign it with the acting
  wallet. Nothing is sent.
- `execute:true` → signs and sends **only in demo mode** (below); otherwise
  returns a structured error explaining exactly which env vars enable it.

| Tool | Arguments | Notes |
|---|---|---|
| `pristine_propose_offer` | `vault`, `token`, `principal` (decimal string), `rateBps`, `lockoutYears`, `expiry` (unix seconds) | **Borrower-only.** Records the borrower's terms only; no funds move until a lender funds them |
| `pristine_fund_offer` | `vault`, `offerId` | Any funder. Disburses exactly the full posted principal; the origination fee is netted out of the funding as it passes through (borrower receives principal − fee), mints the claim NFT to the funder |
| `pristine_fund_offer_with_permits` | `vault`, `offerId`, `funder`, optional `funderPermit` | As `pristine_fund_offer`, with an EIP-2612 permit for the funder's disbursement leg (value 0 = not presented; a presented-but-invalid permit reverts). No borrower permit leg exists — the fee is netted from the funding |
| `pristine_repay_direct` | `vault`, `loanId`, `debtAmount` (decimal string) | **Borrower-only.** Pays the claim's current holder whole — no repayment fee; servicing is ETH from collateral, never netted from the payment |
| `pristine_transfer_claim` | `vault`, `from`, `to`, `tokenId` | Free — the claim moves whole, balance and rank unchanged |
| `pristine_surrender` | `vault`, `from`, `tokenId`, optional `amount` (decimal string), optional `maxEthInWei` | Enforcement by transferring the claim NFT to the vault; reverts before the claim's own lockout ends, and is refused if it would recover zero |

Amounts are decimal strings in whole-token units in; the chain client
converts to base units.

## ⚠️ Demo mode warning

Demo mode exists **only** to smoke-test this server against Sepolia with a
throwaway key:

- Enable with **both** `DEMO_EXECUTE=1` **and**
  `DEMO_SIGNER_KEY_FILE=<file containing a private key>`.
- The key file must contain a **testnet-only** key with no real funds and no
  use anywhere else. The key is read at runtime and is never printed, logged,
  or returned by any tool — but anyone who can read the file or the server's
  environment owns that wallet.
- **Never** enable demo mode against mainnet or with a key that holds real
  assets. Normal (non-demo) operation never signs anything: action tools
  return unsigned payloads for the acting wallet (borrower, lender, or claim
  holder) to sign in its own wallet infrastructure.
- Demo sends set `gasLimit = estimate × 8` because this Sepolia
  environment's gas accounting runs several times mainnet estimates.
- A successful demo execution returns `{ txHash, status, explorer }` with an
  `https://sepolia.etherscan.io/tx/<hash>` link.

## Errors

All failures are returned as MCP `isError` results whose text says what went
wrong and what to fix — never a stack trace.
