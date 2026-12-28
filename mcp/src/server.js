#!/usr/bin/env node
/**
 * Pristine Cash — MCP server (AI interface to the Pristine protocol).
 *
 * Exposes the Pristine protocol (Sepolia testnet) to AI agents as MCP tools
 * over stdio. ALL chain logic is delegated to the sibling API build's chain
 * client at ../../api/src/chain.js:
 *
 *   createClient({ rpcUrl, factoryAddress }) -> {
 *     protocolInfo(), listVaults(), vaultDetail(addr), listOffers(vault),
 *     listLoans(vault), getLoan(vault, loanId), getClaim(vault, tokenId),
 *     getFees(vault),
 *     buildProposeOffer(vault, { token, principal, rateBps, lockoutYears, expiry }),
 *     buildFundOffer(vault, offerId),
 *     buildFundOfferWithPermits(vault, { offerId, funder, funderPermit? }),
 *     buildRepayDirect(vault, loanId, debtAmountDecimal),
 *     buildTransferClaim(vault, { from, to, tokenId }),
 *     buildSurrender(vault, { from, tokenId, amountDecimal?, maxEthInWei? })
 *   }
 *
 * Builders return unsigned payloads { to, data, value, chainId, method,
 * description, warnings }. Amounts in are decimal strings; base-unit strings
 * out (handled inside chain.js).
 *
 * This server NEVER holds a key unless demo mode is explicitly enabled:
 *   DEMO_EXECUTE=1 and DEMO_SIGNER_KEY_FILE=<path to a file containing a
 *   testnet-only private key>. The key is read at runtime, used to sign, and
 *   never printed, logged, or returned.
 *
 * Config (env):
 *   RPC_URL          default https://sepolia.drpc.org
 *   FACTORY_ADDRESS  default 0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b
 */

import { readFile } from "node:fs/promises";
import { pathToFileURL } from "node:url";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { JsonRpcProvider, Wallet } from "ethers";

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

const RPC_URL = process.env.RPC_URL || "https://sepolia.drpc.org";
const FACTORY_ADDRESS =
  process.env.FACTORY_ADDRESS || "0x956BB8aaE56442B960636d3C2f5cB00c93E4B68b";
const DEMO_EXECUTE = process.env.DEMO_EXECUTE === "1";
const DEMO_SIGNER_KEY_FILE = process.env.DEMO_SIGNER_KEY_FILE || "";
const DEMO_MODE = DEMO_EXECUTE && DEMO_SIGNER_KEY_FILE.length > 0;
const EXPLORER_TX = "https://sepolia.etherscan.io/tx/";

// ---------------------------------------------------------------------------
// Chain client (lazy — the server must still list tools if the sibling API
// build has not landed yet; tool calls then return a clear, fixable error).
// ---------------------------------------------------------------------------

let clientPromise = null;

function getClient() {
  if (!clientPromise) {
    clientPromise = (async () => {
      let mod;
      try {
        mod = await import("../../api/src/chain.js");
      } catch (err) {
        throw new Error(
          "The Pristine chain client at ../api/src/chain.js could not be loaded " +
            `(${firstLine(err)}). That module is provided by the sibling API build; ` +
            "this MCP server intentionally contains no chain logic of its own. " +
            "Fix: make sure ../api/src/chain.js exists and exports createClient({ rpcUrl, factoryAddress })."
        );
      }
      if (typeof mod.createClient !== "function") {
        throw new Error(
          "../api/src/chain.js loaded but does not export createClient({ rpcUrl, factoryAddress }). " +
            "Fix: reconcile the API build's exports with the documented chain-client interface."
        );
      }
      return mod.createClient({ rpcUrl: RPC_URL, factoryAddress: FACTORY_ADDRESS });
    })();
  }
  return clientPromise;
}

// ---------------------------------------------------------------------------
// Result helpers — errors are plain, actionable text; never a stack trace.
// ---------------------------------------------------------------------------

function firstLine(err) {
  const msg = err && (err.shortMessage || err.message) ? String(err.shortMessage || err.message) : String(err);
  return msg.split("\n")[0].slice(0, 500);
}

function ok(payload) {
  const text = typeof payload === "string" ? payload : JSON.stringify(payload, null, 2);
  return { content: [{ type: "text", text }] };
}

function fail(message) {
  return { content: [{ type: "text", text: `Error: ${message}` }], isError: true };
}

function failFrom(err, context) {
  return fail(`${context} — ${firstLine(err)}`);
}

function requireArg(args, field, toolName) {
  const v = args ? args[field] : undefined;
  if (v === undefined || v === null || v === "") {
    throw new Error(
      `${toolName}: missing required argument "${field}". Fix: pass "${field}" as described in the tool's input schema.`
    );
  }
  return v;
}

// ---------------------------------------------------------------------------
// Profile service (lazy — the OFF-CHAIN borrower profile layer lives in the
// sibling API build at ../../api/src/profiles.js and shares its JSON store
// with the REST API). MCP gets NO Instagram session auth: profile writes
// here stay wallet-signature based, exactly like the chain tools.
// ---------------------------------------------------------------------------

let profilesPromise = null;

function getProfiles() {
  if (!profilesPromise) {
    profilesPromise = (async () => {
      let mod;
      try {
        mod = await import("../../api/src/profiles.js");
      } catch (err) {
        throw new Error(
          "The Pristine profile module at ../api/src/profiles.js could not be loaded " +
            `(${firstLine(err)}). It is provided by the sibling API build.`
        );
      }
      const client = await getClient();
      return mod.createProfileService({ repFetcher: (address) => client.getBorrowerRep(address) });
    })();
  }
  return profilesPromise;
}

// ---------------------------------------------------------------------------
// Demo-mode execution (testnet only). The demo key is read from file at
// runtime, used to construct an ethers Wallet, and never printed or returned.
// ---------------------------------------------------------------------------

let demoWalletPromise = null;

function getDemoWallet() {
  if (!demoWalletPromise) {
    demoWalletPromise = (async () => {
      const raw = await readFile(DEMO_SIGNER_KEY_FILE, "utf8");
      // Accept either a bare key file or a labeled export (e.g. a line like
      // "Private key: 0x..."). Extract the first 0x-prefixed 64-hex-char
      // token, or a bare 64-hex-char key. The value is never printed.
      const trimmed = raw.trim();
      let key = null;
      const labeled = trimmed.match(/0x[0-9a-fA-F]{64}/);
      if (/^(0x)?[0-9a-fA-F]{64}$/.test(trimmed)) {
        key = trimmed.startsWith("0x") ? trimmed : `0x${trimmed}`;
      } else if (labeled) {
        key = labeled[0];
      }
      if (!key) {
        throw new Error(
          `No private key found in DEMO_SIGNER_KEY_FILE (${DEMO_SIGNER_KEY_FILE}). ` +
            "Fix: the file must contain a testnet-only private key (64 hex characters, optionally 0x-prefixed), alone or on a labeled line."
        );
      }
      const provider = new JsonRpcProvider(RPC_URL);
      return new Wallet(key, provider);
    })();
  }
  return demoWalletPromise;
}

function demoModeOffError() {
  return fail(
    "execute:true was requested but demo mode is OFF, so this server will not sign or send anything. " +
      "To enable demo execution (Sepolia testnet only), start the server with BOTH environment variables set: " +
      "DEMO_EXECUTE=1 and DEMO_SIGNER_KEY_FILE=<path to a file containing a testnet-only private key>. " +
      `Current state: DEMO_EXECUTE=${process.env.DEMO_EXECUTE ?? "(unset)"}, ` +
      `DEMO_SIGNER_KEY_FILE=${DEMO_SIGNER_KEY_FILE ? "set" : "(unset)"}. ` +
      "Alternatively call the tool again with execute:false (the default) to get the unsigned transaction payload and sign it with the acting wallet yourself."
  );
}

async function executePayload(payload) {
  const wallet = await getDemoWallet();
  const value = payload.value === undefined || payload.value === null ? 0n : BigInt(payload.value);
  const txRequest = { to: payload.to, data: payload.data, value };
  // This Sepolia environment's gas accounting runs several times mainnet
  // estimates, so the gas limit is the estimate x 8.
  const estimate = await wallet.provider.estimateGas({ ...txRequest, from: wallet.address });
  const tx = await wallet.sendTransaction({ ...txRequest, gasLimit: estimate * 8n });
  const receipt = await tx.wait();
  return ok({
    mode: "executed-demo",
    method: payload.method,
    description: payload.description,
    txHash: tx.hash,
    status: receipt.status,
    explorer: `${EXPLORER_TX}${tx.hash}`,
  });
}

/**
 * Shared action flow: build the unsigned payload, then either return it
 * (default) or — only in demo mode — sign and send it.
 */
async function runAction(toolName, buildFn, actingWalletNote) {
  const client = await getClient();
  const payload = await buildFn(client);
  const argsExecute = currentArgs.execute === true;
  if (!argsExecute) {
    return ok({
      mode: "unsigned",
      note: `Sign this with the acting wallet (${actingWalletNote}) and broadcast it yourself — this server did not send anything.`,
      payload,
    });
  }
  if (!DEMO_MODE) return demoModeOffError();
  try {
    return await executePayload(payload);
  } catch (err) {
    return failFrom(err, `${toolName}: demo execution failed`);
  }
}

// Set per-call by the dispatcher so runAction can see `execute`.
let currentArgs = {};

// ---------------------------------------------------------------------------
// Tool definitions
// ---------------------------------------------------------------------------

const ADDR = {
  type: "string",
  pattern: "^0x[0-9a-fA-F]{40}$",
  description: "An Ethereum address (0x-prefixed, 40 hex characters).",
};

const EXECUTE = {
  type: "boolean",
  default: false,
  description:
    "Optional, default false. false: return the unsigned transaction payload for the acting wallet to sign. " +
    "true: sign and send immediately — ONLY works when the server runs in demo mode (DEMO_EXECUTE=1 and DEMO_SIGNER_KEY_FILE set, Sepolia testnet only); otherwise you get an error explaining how to enable it.",
};

const PROTOCOL_BLURB =
  "Pristine Cash protocol basics: loans are PERPETUAL — no maturity date, no liquidation, no price triggers; " +
  "a loan runs until the borrower repays or (after that loan's own enforcement lockout) a claim holder enforces by surrender. " +
  "Terms are always set by the BORROWER (currency, amount, rate, lockout years); a lender only funds them as posted. " +
  "Priority between loans is fixed by FUNDING order and never resets. Every payment goes to the claim's CURRENT holder.";

const TOOLS = [
  {
    name: "pristine_protocol_info",
    description:
      `Protocol-level overview of Pristine Cash on this network: factory address, chain, fee recipient, swap adapter, and how many vaults exist. ${PROTOCOL_BLURB} Start here if you have never used this protocol.`,
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    handler: async () => ok(await (await getClient()).protocolInfo()),
  },
  {
    name: "pristine_list_vaults",
    description:
      "List every Pristine vault created by the factory, with each vault's borrower and basic state. A vault belongs to ONE borrower; lenders lend into a specific vault by funding that borrower's posted offers (see pristine_list_offers / pristine_fund_offer).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    handler: async () => ok(await (await getClient()).listVaults()),
  },
  {
    name: "pristine_get_vault",
    description:
      "Full detail for one vault: borrower, native-ETH collateral balance (liquid + staked), the vault-level servicing ledger (ETH accrued at 0.1%/yr on total collateral, only while a loan is active), any pending surrender call, loan count, fee parameters, and staking state. Enforcement lockouts are PER LOAN in this protocol — check each loan's unlockTime via pristine_list_loans / pristine_get_loan.",
    inputSchema: {
      type: "object",
      properties: { vault: { ...ADDR, description: "The vault contract address." } },
      required: ["vault"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(await (await getClient()).vaultDetail(requireArg(a, "vault", "pristine_get_vault"))),
  },
  {
    name: "pristine_list_offers",
    description:
      "List a vault's loan offers. Offers are posted by the vault's BORROWER on the borrower's own terms — exactly four fields: currency, amount, rate, lockout years (plus an expiry). Posting moves no funds. An offer becomes a real loan only when a LENDER funds it exactly as posted; at funding the funder disburses the full posted principal, the origination fee is netted out of that funding as it passes through the vault (the borrower receives principal − fee and owes the full principal), and a claim NFT is minted to the funder. Expired or cancelled offers cannot be funded.",
    inputSchema: {
      type: "object",
      properties: { vault: { ...ADDR, description: "The vault contract address." } },
      required: ["vault"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(await (await getClient()).listOffers(requireArg(a, "vault", "pristine_list_offers"))),
  },
  {
    name: "pristine_list_loans",
    description:
      `List a vault's loans (funded offers). ${PROTOCOL_BLURB} Each loan shows its debt, interest rate, priority rank, its own enforcement unlock time, and the claim NFT that represents it (tokenId = loanId + 1).`,
    inputSchema: {
      type: "object",
      properties: { vault: { ...ADDR, description: "The vault contract address." } },
      required: ["vault"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(await (await getClient()).listLoans(requireArg(a, "vault", "pristine_list_loans"))),
  },
  {
    name: "pristine_get_loan",
    description:
      "Detail for one loan in a vault: current debt (principal + accrued interest), rate, priority rank, funding time, and who currently holds its claim (the holder is who gets paid).",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address." },
        loanId: { type: "integer", minimum: 0, description: "The loan's numeric id inside the vault (0-based, in acceptance order)." },
      },
      required: ["vault", "loanId"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(
        await (await getClient()).getLoan(
          requireArg(a, "vault", "pristine_get_loan"),
          requireArg(a, "loanId", "pristine_get_loan")
        )
      ),
  },
  {
    name: "pristine_get_claim",
    description:
      "Detail for one claim NFT: its current holder, the loan it represents, its outstanding balance, currency, rate and priority rank. NOTE: transferring a claim is free and moves it whole — no fee is taken and the claim's balance and rank arrive unchanged. All payments for the loan go to whoever holds the claim at payment time.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address (the vault is also the claim NFT contract)." },
        tokenId: { type: "integer", minimum: 1, description: "The claim NFT token id. For a loan, tokenId = loanId + 1." },
      },
      required: ["vault", "tokenId"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(
        await (await getClient()).getClaim(
          requireArg(a, "vault", "pristine_get_claim"),
          requireArg(a, "tokenId", "pristine_get_claim")
        )
      ),
  },
  {
    name: "pristine_get_fees",
    description:
      "The vault's current protocol fee parameters (all in basis points) and the single feeRecipient address every fee is paid to. The fee stack is exactly THREE fees: origination 0.5% (netted out of the funding at funding — the lender disburses the full posted principal, the fee is routed to the recipient as the funding passes through the vault, and the borrower receives principal − fee while owing the full principal; it never comes out of collateral and the borrower pays nothing separately), servicing 0.1%/yr (denominated in ETH and drawn out of the borrower's collateral — the one named exception to the collateral invariant), and staking spread 10% (taken only out of staking reward yield). Nothing else: NO repayment fee, NO enforcement fee, NO transfer fee — claims move whole. Each fee's on-chain maximum equals its starting value and the ratchet only turns down.",
    inputSchema: {
      type: "object",
      properties: { vault: { ...ADDR, description: "The vault contract address." } },
      required: ["vault"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(await (await getClient()).getFees(requireArg(a, "vault", "pristine_get_fees"))),
  },
  {
    name: "pristine_propose_offer",
    description:
      "Post loan terms to a vault as its BORROWER. Terms are always borrower-set — exactly four fields: currency (token), amount (principal), rate (rateBps), lockout years. This ONLY records the offer on-chain — no funds move when you post. Funds move later, if and when a lender funds the offer exactly as posted: the funder must hold at least `principal` of `token` and have approved the vault to spend it; the borrower needs no approval or balance at funding (the origination fee is netted out of the funding itself). Loans are perpetual (no maturity); interest accrues at rateBps per year until repaid. Priority among loans is set by funding order. The funded claim's enforcement unlock time = funding time + lockoutYears.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address whose borrower is posting terms." },
        token: { ...ADDR, description: "The loan currency token address (must be on the vault's allowlist — check pristine_get_vault)." },
        principal: { type: "string", description: "Loan principal as a decimal string in whole-token units, e.g. \"1000\" or \"10.5\". Converted to base units using the token's decimals." },
        rateBps: { type: "integer", minimum: 0, maximum: 10000, description: "Annual interest rate in basis points: 500 = 5% per year, 100 = 1%." },
        lockoutYears: { type: "integer", minimum: 0, maximum: 100, description: "Enforcement lockout for the funded claim, in whole years (0 is legitimate). The claim cannot be surrendered before funding time + lockoutYears." },
        expiry: { type: "integer", minimum: 0, description: "Offer expiry as a unix timestamp in SECONDS. After this time the offer can no longer be funded." },
        execute: EXECUTE,
      },
      required: ["vault", "token", "principal", "rateBps", "lockoutYears", "expiry"],
      additionalProperties: false,
    },
    handler: async (a) =>
      runAction(
        "pristine_propose_offer",
        (c) =>
          c.buildProposeOffer(requireArg(a, "vault", "pristine_propose_offer"), {
            token: requireArg(a, "token", "pristine_propose_offer"),
            principal: requireArg(a, "principal", "pristine_propose_offer"),
            rateBps: requireArg(a, "rateBps", "pristine_propose_offer"),
            lockoutYears: requireArg(a, "lockoutYears", "pristine_propose_offer"),
            expiry: requireArg(a, "expiry", "pristine_propose_offer"),
          }),
        "the vault's borrower wallet — proposeOffer reverts for anyone else"
      ),
  },
  {
    name: "pristine_fund_offer",
    description:
      "Fund an open offer, turning it into a loan. ANY wallet may fund — funding takes the borrower's posted terms exactly as they are and cannot change amount, rate or lockout. At funding: the funder's principal is pulled in FULL; the origination fee (0.5%) is netted out of it as it passes through the vault — the fee recipient receives the fee, the borrower receives principal − fee and owes the full principal — and a claim NFT (tokenId = loanId + 1) is minted to the FUNDER. The borrower pays nothing separately and needs no allowance. The loan's priority rank is fixed by this funding order. The claim's enforcement unlock time = funding time + the offer's lockout years. The loan is perpetual — no maturity, no liquidation.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address." },
        offerId: { type: "integer", minimum: 0, description: "The offer's numeric id inside the vault (see pristine_list_offers)." },
        execute: EXECUTE,
      },
      required: ["vault", "offerId"],
      additionalProperties: false,
    },
    handler: async (a) =>
      runAction(
        "pristine_fund_offer",
        (c) =>
          c.buildFundOffer(
            requireArg(a, "vault", "pristine_fund_offer"),
            requireArg(a, "offerId", "pristine_fund_offer")
          ),
        "the funding wallet — it disburses the principal and receives the claim NFT"
      ),
  },
  {
    name: "pristine_fund_offer_with_permits",
    description:
      "Fund an open offer using EIP-2612 permits for either or both funding legs, so funding stays a single transaction where the loan currency supports permits. The sender must be the funder OR present a valid funderPermit; a permit with value 0 counts as NOT presented and is skipped (that leg then needs a standing allowance), while any presented permit that fails verification reverts the whole funding. Terms, disbursement and claim minting are identical to pristine_fund_offer.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address." },
        offerId: { type: "integer", minimum: 0, description: "The offer's numeric id inside the vault (see pristine_list_offers)." },
        funder: { ...ADDR, description: "The funding wallet: disburses the principal and receives the claim NFT." },
        funderPermit: {
          type: "object",
          description: "Optional EIP-2612 permit signed by the funder for the principal amount. Omit to use the funder's standing allowance instead.",
          properties: {
            value: { type: "string", description: "Permit value in base units (integer string)." },
            deadline: { type: "integer", minimum: 0, description: "Permit deadline as a unix timestamp in SECONDS." },
            v: { type: "integer", minimum: 0, description: "Signature v." },
            r: { type: "string", description: "Signature r (0x-prefixed 32-byte hex)." },
            s: { type: "string", description: "Signature s (0x-prefixed 32-byte hex)." },
          },
          required: ["value", "deadline", "v", "r", "s"],
          additionalProperties: false,
        },
        execute: EXECUTE,
      },
      required: ["vault", "offerId", "funder"],
      additionalProperties: false,
    },
    handler: async (a) =>
      runAction(
        "pristine_fund_offer_with_permits",
        (c) =>
          c.buildFundOfferWithPermits(requireArg(a, "vault", "pristine_fund_offer_with_permits"), {
            offerId: requireArg(a, "offerId", "pristine_fund_offer_with_permits"),
            funder: requireArg(a, "funder", "pristine_fund_offer_with_permits"),
            ...(a.funderPermit !== undefined ? { funderPermit: a.funderPermit } : {}),
          }),
        "the funder wallet, or a relayer carrying a valid funder permit"
      ),
  },
  {
    name: "pristine_repay_direct",
    description:
      "Repay part or all of a loan directly, in the loan's currency. BORROWER-ONLY on-chain: only the vault's borrower wallet can call this. The payment goes to the claim's CURRENT HOLDER (not necessarily the original funder — check pristine_get_loan / pristine_get_claim). There is NO repayment fee: the payment arrives whole, so the borrower wallet needs exactly debtAmount of the loan currency approved and available. Accrued servicing is NOT part of this payment — it is ETH drawn from the vault's collateral to the fee recipient at settlement touches. Payment applies interest first, then principal.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address." },
        loanId: { type: "integer", minimum: 0, description: "The loan's numeric id inside the vault." },
        debtAmount: { type: "string", description: "Amount of debt to repay as a decimal string in whole-token units of the loan currency, e.g. \"250\" or \"1000\". Use pristine_get_loan first to see the current total debt." },
        execute: EXECUTE,
      },
      required: ["vault", "loanId", "debtAmount"],
      additionalProperties: false,
    },
    handler: async (a) =>
      runAction(
        "pristine_repay_direct",
        (c) =>
          c.buildRepayDirect(
            requireArg(a, "vault", "pristine_repay_direct"),
            requireArg(a, "loanId", "pristine_repay_direct"),
            requireArg(a, "debtAmount", "pristine_repay_direct")
          ),
        "the vault's borrower wallet — repayDirect reverts for anyone else"
      ),
  },
  {
    name: "pristine_transfer_claim",
    description:
      "Transfer a claim NFT to a new holder. Transfers are FREE and move the claim whole: no fee is taken inside the transfer, the claim's outstanding balance and priority rank arrive unchanged, and no new claim is minted. Total claims against the vault are unchanged and the borrower's obligation does not drop. After transfer, ALL future payments for this loan go to the NEW holder. Only the current holder (the `from` wallet) can sign this transfer.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address (the vault is also the claim NFT contract)." },
        from: { ...ADDR, description: "The current claim holder's address — this wallet must sign the transfer." },
        to: { ...ADDR, description: "The new holder's address. Future payments for this loan go to this address." },
        tokenId: { type: "integer", minimum: 1, description: "The claim NFT token id (tokenId = loanId + 1)." },
        execute: EXECUTE,
      },
      required: ["vault", "from", "to", "tokenId"],
      additionalProperties: false,
    },
    handler: async (a) =>
      runAction(
        "pristine_transfer_claim",
        (c) =>
          c.buildTransferClaim(requireArg(a, "vault", "pristine_transfer_claim"), {
            from: requireArg(a, "from", "pristine_transfer_claim"),
            to: requireArg(a, "to", "pristine_transfer_claim"),
            tokenId: requireArg(a, "tokenId", "pristine_transfer_claim"),
          }),
        "the claim's current holder (the `from` wallet)"
      ),
  },
  {
    name: "pristine_surrender",
    description:
      "Enforce a claim by SURRENDER: this safe-transfers the claim NFT TO the vault contract itself, and the transfer triggers the enforcement waterfall in the same transaction. There is no separate 'call/enforce' function — presenting the instrument IS the enforcement. HARD RULE: surrender only works AFTER THIS CLAIM's own lockout ends (check the loan's unlockTime via pristine_get_loan — lockouts are per loan, set by the lockout years on the borrower's posted terms); before that, the vault REFUSES receipt of the claim NFT and the transaction reverts. Waterfall order: claims senior to yours are paid in full first (in priority order), then your own claim up to `amount`; claims junior to yours are untouched. There is NO enforcement fee and nothing is paid on top. ZERO-RECOVERY GATE: if the collateral would cover only the seniors (or less), so you would recover zero, the vault refuses the surrender outright (SurrenderRecoversNothing) — your claim stays with you and nothing settles. Only the claim's current holder can surrender it.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address. The claim NFT is transferred TO this address." },
        from: { ...ADDR, description: "The current claim holder's address — this wallet must sign the transfer." },
        tokenId: { type: "integer", minimum: 1, description: "The claim NFT token id to surrender (tokenId = loanId + 1)." },
        amount: { type: "string", description: "Optional. How much of your claim to call, as a decimal string in whole-token units of the loan currency. Omit (or \"0\") to call the FULL claim." },
        maxEthInWei: { type: "string", description: "Optional. Cap, in wei (base-unit string, e.g. \"1000000000000000000\" = 1 ETH), on how much of the vault's ETH collateral the waterfall may spend settling claims. Omit for no explicit cap beyond the vault's collateral." },
        execute: EXECUTE,
      },
      required: ["vault", "from", "tokenId"],
      additionalProperties: false,
    },
    handler: async (a) =>
      runAction(
        "pristine_surrender",
        (c) =>
          c.buildSurrender(requireArg(a, "vault", "pristine_surrender"), {
            from: requireArg(a, "from", "pristine_surrender"),
            tokenId: requireArg(a, "tokenId", "pristine_surrender"),
            ...(a.amount !== undefined ? { amountDecimal: a.amount } : {}),
            ...(a.maxEthInWei !== undefined ? { maxEthInWei: a.maxEthInWei } : {}),
          }),
        "the claim's current holder (the `from` wallet) — and only after this claim's own lockout has ended"
      ),
  },
  {
    name: "pristine_get_profile",
    description:
      "Borrower profile for a wallet address: the ON-CHAIN reputation counters (loansTaken, loansFullyRepaid, loansShorted, totalRepaid, totalShortfall) aggregated across the borrower's vaults, plus the OFF-CHAIN socials block — optional social links the borrower attached (e.g. Instagram, with status \"claimed\" or \"verified\" and its IG user id once known). Reputation is public and on-chain; socials are opt-in and removable at any time.",
    inputSchema: {
      type: "object",
      properties: { address: { ...ADDR, description: "The wallet address whose profile to read." } },
      required: ["address"],
      additionalProperties: false,
    },
    handler: async (a) =>
      ok(await (await getProfiles()).getProfile(requireArg(a, "address", "pristine_get_profile"))),
  },
  {
    name: "pristine_link_instagram",
    description:
      "Link an Instagram handle to a wallet's borrower profile (OFF-CHAIN, optional, removable — the contracts are untouched). Without `signature`, this returns the exact canonical message the wallet must sign with personal_sign; nothing is stored. With `signature` over that message, the link is stored at status \"claimed\": the signature proves the WALLET claims the handle, not that it controls the Instagram account (account control is the separate bio-code \"verified\" flow in the REST API). This tool never signs anything and never holds a key.",
    inputSchema: {
      type: "object",
      properties: {
        address: { ...ADDR, description: "The wallet address that owns the profile — this wallet must sign." },
        handle: { type: "string", description: "The Instagram handle, with or without a leading @." },
        signature: { type: "string", description: "Optional. The wallet's EIP-191 personal_sign signature (0x-prefixed, 65 bytes) over the canonical link message returned by this tool when called without a signature. When provided, the link is stored." },
      },
      required: ["address", "handle"],
      additionalProperties: false,
    },
    handler: async (a) => {
      const svc = await getProfiles();
      const address = requireArg(a, "address", "pristine_link_instagram");
      const handle = requireArg(a, "handle", "pristine_link_instagram");
      if (!a.signature) {
        return ok({
          mode: "unsigned",
          note: "Sign this exact message with the profile wallet (personal_sign), then call pristine_link_instagram again with the signature — or POST it to the REST API at /profile/<address>/instagram/link. Nothing was stored.",
          payload: { address, handle, message: svc.linkMessage(address, handle) },
        });
      }
      return ok(await svc.linkInstagram(address, { handle, signature: a.signature }));
    },
  },
  {
    name: "pristine_unlink_instagram",
    description:
      "Remove the Instagram link from a wallet's borrower profile (OFF-CHAIN). Without `signature`, returns the exact canonical unlink message the wallet must sign with personal_sign; nothing changes. With `signature` over that message, the link is removed. This tool never signs anything and never holds a key.",
    inputSchema: {
      type: "object",
      properties: {
        address: { ...ADDR, description: "The wallet address that owns the profile — this wallet must sign." },
        signature: { type: "string", description: "Optional. The wallet's EIP-191 personal_sign signature (0x-prefixed, 65 bytes) over the canonical unlink message returned by this tool when called without a signature. When provided, the link is removed." },
      },
      required: ["address"],
      additionalProperties: false,
    },
    handler: async (a) => {
      const svc = await getProfiles();
      const address = requireArg(a, "address", "pristine_unlink_instagram");
      if (!a.signature) {
        return ok({
          mode: "unsigned",
          note: "Sign this exact message with the profile wallet (personal_sign), then call pristine_unlink_instagram again with the signature — or DELETE it via the REST API at /profile/<address>/instagram. Nothing was changed.",
          payload: { address, message: svc.unlinkMessage(address) },
        });
      }
      svc.assertSigned(address, "unlink", a.signature);
      return ok(svc.unlinkInstagram(address));
    },
  },
];

// ---------------------------------------------------------------------------
// Server wiring
// ---------------------------------------------------------------------------

export function createServer() {
  const server = new Server(
    { name: "pristine-mcp", version: "0.1.0" },
    { capabilities: { tools: {} } }
  );

  server.setRequestHandler(ListToolsRequestSchema, async () => ({
    tools: TOOLS.map(({ name, description, inputSchema }) => ({ name, description, inputSchema })),
  }));

  server.setRequestHandler(CallToolRequestSchema, async (request) => {
    const { name, arguments: args = {} } = request.params;
    const tool = TOOLS.find((t) => t.name === name);
    if (!tool) {
      return fail(`Unknown tool "${name}". Fix: call tools/list to see the available Pristine tools.`);
    }
    currentArgs = args || {};
    try {
      return await tool.handler(currentArgs);
    } catch (err) {
      return failFrom(err, `${name} failed`);
    } finally {
      currentArgs = {};
    }
  });

  return server;
}

// Stdio bootstrap — only when this file is run directly. The hosted
// streamable-HTTP entry (src/http.js) imports createServer() instead.
const isMain = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;
if (isMain) {
  const transport = new StdioServerTransport();
  await createServer().connect(transport);
  console.error(
    `pristine-mcp ready (rpc=${RPC_URL}, factory=${FACTORY_ADDRESS}, demoMode=${DEMO_MODE ? "ON" : "off"})`
  );
}
