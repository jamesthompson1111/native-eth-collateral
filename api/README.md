# Pristine Cash API

A REST API over the **deployed** Pristine Cash contracts on Sepolia
(chain `11155111`). It reads live on-chain state and builds **unsigned**
transactions for a wallet to sign. **It never custodies keys.**

- Factory: `0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F`
- Demo vault: `0xF2CC03b2DeCceF549F57615226da1AB91e2A66F0`
- Default RPC: `https://sepolia.drpc.org`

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
```

Environment (all optional — see `.env.example`):

| Var | Default | Meaning |
|---|---|---|
| `RPC_URL` | `https://sepolia.drpc.org` | Sepolia RPC endpoint |
| `FACTORY_ADDRESS` | `0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F` | PristineFactory address |
| `PORT` | `4020` | HTTP port |
| `DEMO_EXECUTE` | unset (off) | Set to `1` (with the key file below) to enable demo execution |
| `DEMO_SIGNER_KEY_FILE` | unset | Path to a file containing a Sepolia **testnet** private key |

Notes on the default RPC: the drpc free plan rejects JSON-RPC batches of
more than 3 requests and caps `eth_getLogs` ranges at 100 blocks. The client
therefore disables ethers request batching (`batchMaxCount: 1`) and scans
logs in chunks of ≤5000 blocks, splitting a range in half whenever the
provider rejects it.

## Endpoints

```bash
B=http://localhost:4020
V=0xF2CC03b2DeCceF549F57615226da1AB91e2A66F0   # demo vault
```

### GET /health

```bash
curl $B/health
# { "ok": true }
```

### GET /protocol

Factory-level info: chain, fee recipient, swap adapter, vault count.

```bash
curl $B/protocol
```

### GET /vaults

All vaults created by the factory, with each vault's borrower.

```bash
curl $B/vaults
```

### GET /vaults/:address

Vault detail: borrower/admin/fee recipient/swap adapter/staking manager,
lockout (`lockoutEnd`, `lockoutActive`), epoch, collateral
(`collateralEthWei` = liquid + staking-manager locked principal,
`liquidEthWei`, `stakedEthWei`), `loanCount`, the live `fees` and
`feeMaximums`, and the wSOL cap (`wsolLoanCap`, `wsolToken`).

```bash
curl $B/vaults/$V
```

### GET /vaults/:address/offers

All offers. There is no `offerCount` getter on-chain, so the count is
recovered by scanning `OfferProposed` events from the deploy block
(12420661) and each offer is then read via `offers(i)`.

```bash
curl $B/vaults/$V/offers
```

### GET /vaults/:address/loans

All loans with live `debtOf` / `servicingOwedOf`, claim holder, status
(`Active` / `Repaid` / `ResolvedUnrecovered`), and formatted amounts.

```bash
curl $B/vaults/$V/loans
```

### GET /vaults/:address/loans/:loanId

```bash
curl $B/vaults/$V/loans/0
```

### GET /vaults/:address/claims/:tokenId

Claim NFT view: current owner, the decoded on-chain `tokenURI` metadata
(a `data:application/json` URI), and the full loan record
(`loanId = tokenId - 1`).

```bash
curl $B/vaults/$V/claims/1
```

### GET /vaults/:address/fees

The `fees` + `feeMaximums` + `feeRecipient` subset of the vault detail.

```bash
curl $B/vaults/$V/fees
```

### POST /tx/propose-offer

Build an unsigned `proposeOffer`. `principal` is a decimal string in whole
tokens, converted with the token's on-chain decimals. The token must be
allowlisted on the vault (checked live).

```bash
curl -X POST $B/tx/propose-offer -H 'content-type: application/json' -d '{
  "vault": "'$V'",
  "token": "0xb4fE42EA23aeE427219AB7341139950E8BcDCE3E",
  "principal": "250.5",
  "rateBps": 500,
  "expiry": 1800935901
}'
```

### POST /tx/accept-offer

Build an unsigned `acceptOffer` (borrower-only on-chain; the offer must be
open — checked live).

```bash
curl -X POST $B/tx/accept-offer -H 'content-type: application/json' -d '{
  "vault": "'$V'", "offerId": 0
}'
```

### POST /tx/repay-direct

Build an unsigned `repayDirect`. `debtAmount` is a decimal string in whole
tokens, converted with the loan token's decimals.

```bash
curl -X POST $B/tx/repay-direct -H 'content-type: application/json' -d '{
  "vault": "'$V'", "loanId": 0, "debtAmount": "10.5"
}'
```

### POST /tx/transfer-claim

Build an unsigned holder-to-holder `transferFrom` for a claim NFT. The
payload's warnings state the live transfer fee: **every transfer shaves
`transferFeeBps` off the claim's outstanding balance** into a fee claim for
the protocol at the same priority rank. Transferring **to the vault
address is refused** by this endpoint — that is a surrender, see below.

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
vault's lockout is still active the payload still builds, but the warnings
state the vault will refuse receipt until `lockoutEnd`.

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
  "to": "0xF2CC03b2DeCceF549F57615226da1AB91e2A66F0",
  "data": "0x…",
  "value": "0",
  "chainId": 11155111,
  "method": "proposeOffer(address,uint256,uint256,uint256)",
  "description": "One plain sentence describing the transaction.",
  "warnings": ["…"]
}
```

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
