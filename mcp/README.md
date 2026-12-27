# Pristine Cash — MCP server

An [MCP](https://modelcontextprotocol.io) server that exposes the **Pristine
Cash** protocol (perpetual ETH-collateral loans with ERC-721 claims, deployed
on **Sepolia testnet**) to AI agents as tools, over stdio.

The server contains **no chain logic of its own**. Every read and every
transaction build is delegated to the sibling API build's chain client at
`../api/src/chain.js` (`createClient({ rpcUrl, factoryAddress })`). If that
file is missing, the server still starts and lists its tools; tool calls
return a clear error saying the chain client is not available yet.

## Protocol rules an agent needs (also baked into the tool descriptions)

- Loans are **perpetual**: no maturity, no liquidation, no price triggers.
- Priority between loans is fixed by **acceptance order** and never resets.
- All payments go to the claim's **current holder** (claims are ERC-721 NFTs;
  tokenId = loanId + 1).
- Transferring a claim is **not free**: the transfer fee is shaved off the
  claim's balance on every transfer (the slice becomes the fee recipient's
  own claim at the same rank). Total claims and the borrower's obligation
  are unchanged.
- **Surrender = enforcement**: safe-transferring a claim NFT **to the vault**
  runs the enforcement waterfall. It only works **after the vault's lockout
  ends** — the vault refuses receipt before that and the transaction reverts.
  Seniors are paid in full first, then the surrendering holder's ask; juniors
  are untouched. No transfer haircut applies to a surrender.
- `acceptOffer` and `repayDirect` are **borrower-only** on-chain; any other
  signer reverts.
- Fees never come out of the vault's ETH collateral.

## Run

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
| `FACTORY_ADDRESS` | `0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F` | PristineFactory (Sepolia deployment) |
| `DEMO_EXECUTE` | unset | Set to `1` to enable demo mode (see warning below) |
| `DEMO_SIGNER_KEY_FILE` | unset | Path to a file containing a testnet-only private key |

See `.env.example`.

## Tools (16)

### Reads

| Tool | Arguments | Returns |
|---|---|---|
| `pristine_protocol_info` | — | Factory, chain, fee recipient, adapter, vault count |
| `pristine_list_vaults` | — | All vaults with borrower and basic state |
| `pristine_get_vault` | `vault` | Collateral, lockout end, counts, allowed tokens, staking |
| `pristine_list_offers` | `vault` | Open/historical offers (funds move only on acceptance) |
| `pristine_list_loans` | `vault` | Loans with debt, rate, priority, claim holder |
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
| `pristine_propose_offer` | `vault`, `token`, `principal` (decimal string), `rateBps`, `expiry` (unix seconds) | Records an offer only; no funds move until the borrower accepts |
| `pristine_accept_offer` | `vault`, `offerId` | **Borrower-only.** Disburses principal, collects origination fee from the borrower, mints the claim NFT to the lender |
| `pristine_repay_direct` | `vault`, `loanId`, `debtAmount` (decimal string) | **Borrower-only.** Pays the claim's current holder; repayment fee + servicing are charged to the borrower on top |
| `pristine_transfer_claim` | `vault`, `from`, `to`, `tokenId` | Transfer fee is shaved off the claim balance — a transfer is not free |
| `pristine_surrender` | `vault`, `from`, `tokenId`, optional `amount` (decimal string), optional `maxEthInWei` | Enforcement by transferring the claim NFT to the vault; reverts before the lockout ends |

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
