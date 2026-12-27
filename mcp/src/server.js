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
 *     buildProposeOffer(vault, { token, principal, rateBps, expiry }),
 *     buildAcceptOffer(vault, offerId),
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
 *   FACTORY_ADDRESS  default 0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F
 */

import { readFile } from "node:fs/promises";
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
  process.env.FACTORY_ADDRESS || "0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F";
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
  "a loan runs until the borrower repays or (after the enforcement lockout) a claim holder enforces by surrender. " +
  "Priority between loans is fixed by ACCEPTANCE order and never resets. Every payment goes to the claim's CURRENT holder.";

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
      "List every Pristine vault created by the factory, with each vault's borrower and basic state. A vault belongs to ONE borrower; lenders lend into a specific vault by accepting that borrower's offers (see pristine_list_offers / pristine_accept_offer).",
    inputSchema: { type: "object", properties: {}, additionalProperties: false },
    handler: async () => ok(await (await getClient()).listVaults()),
  },
  {
    name: "pristine_get_vault",
    description:
      "Full detail for one vault: borrower, native-ETH collateral balance, lockout end (before that time NO enforcement/surrender is possible), loan and offer counts, staking state, and which loan tokens are allowed.",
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
      "List a vault's loan offers. Anyone may PROPOSE an offer (it only records terms — no funds move). An offer becomes a real loan only when the vault's BORROWER accepts it; at acceptance the lender's funds are pulled, the borrower receives the principal, and a claim NFT is minted to the lender. Expired or cancelled offers cannot be accepted.",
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
      `List a vault's loans (accepted offers). ${PROTOCOL_BLURB} Each loan shows its debt, interest rate, priority rank, and the claim NFT that represents it (tokenId = loanId + 1).`,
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
      "Detail for one claim NFT: its current holder, the loan it represents, its outstanding balance, currency, rate and priority rank. NOTE: transferring a claim is NOT free — each transfer shaves the protocol transfer fee off the claim's balance (the shaved slice becomes the fee recipient's own claim at the same rank), so a claim's balance drops a little on every transfer. All payments for the loan go to whoever holds the claim at payment time.",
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
      "The vault's current protocol fee parameters (all in basis points unless noted) and the single feeRecipient address every fee is paid to: origination (paid by the borrower at acceptance), servicing (per year, owed by the borrower), repayment (paid by the borrower on top of a repayment), enforcement (paid by a surrendering holder on top of recoveries), staking spread (share of staking rewards), and the claim transfer haircut. Fees NEVER come out of the vault's ETH collateral.",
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
      "Propose a loan offer to a vault as a lender. This ONLY records the offer on-chain — no funds move when you propose. Funds move later, if and when the vault's borrower accepts the offer: then your wallet must hold at least `principal` of `token` and have approved the vault to spend it. Loans are perpetual (no maturity); interest accrues at rateBps per year until repaid. Priority among loans is set by acceptance order, not proposal order.",
    inputSchema: {
      type: "object",
      properties: {
        vault: { ...ADDR, description: "The vault contract address you want to lend into." },
        token: { ...ADDR, description: "The loan currency token address (must be on the vault's allowlist — check pristine_get_vault)." },
        principal: { type: "string", description: "Loan principal as a decimal string in whole-token units, e.g. \"1000\" or \"10.5\". Converted to base units using the token's decimals." },
        rateBps: { type: "integer", minimum: 0, maximum: 10000, description: "Annual interest rate in basis points: 500 = 5% per year, 100 = 1%." },
        expiry: { type: "integer", minimum: 0, description: "Offer expiry as a unix timestamp in SECONDS. After this time the borrower can no longer accept the offer." },
        execute: EXECUTE,
      },
      required: ["vault", "token", "principal", "rateBps", "expiry"],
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
            expiry: requireArg(a, "expiry", "pristine_propose_offer"),
          }),
        "the lender wallet that will fund the offer if the borrower accepts it"
      ),
  },
  {
    name: "pristine_accept_offer",
    description:
      "Accept an open offer, turning it into a loan. BORROWER-ONLY on-chain: only the vault's borrower wallet can call this — any other signer reverts. At acceptance: the lender's principal is pulled and paid to the borrower, the borrower pays the origination fee from their own funds, and a claim NFT (tokenId = loanId + 1) is minted to the LENDER. The loan's priority rank is fixed by this acceptance order. The loan is perpetual — no maturity, no liquidation.",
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
        "pristine_accept_offer",
        (c) =>
          c.buildAcceptOffer(
            requireArg(a, "vault", "pristine_accept_offer"),
            requireArg(a, "offerId", "pristine_accept_offer")
          ),
        "the vault's borrower wallet — acceptOffer reverts for anyone else"
      ),
  },
  {
    name: "pristine_repay_direct",
    description:
      "Repay part or all of a loan directly, in the loan's currency. BORROWER-ONLY on-chain: only the vault's borrower wallet can call this. The payment goes to the claim's CURRENT HOLDER (not necessarily the original lender — check pristine_get_loan / pristine_get_claim). The borrower also pays the repayment fee ON TOP of the repaid amount, plus any accrued servicing owed, from their own token balance — so the borrower wallet needs debtAmount + fee + servicing approved and available. Payment applies interest first, then principal.",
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
      "Transfer a claim NFT to a new holder. WARNING — a transfer is NOT free: the transfer fee (see pristine_get_fees, default 0.5%) is shaved off the claim's outstanding balance inside the transfer, and the shaved slice is minted to the fee recipient as their own claim at the SAME priority rank. Total claims against the vault are unchanged and the borrower's obligation does not drop; repeated transfers compound the haircut. After transfer, ALL future payments for this loan go to the NEW holder. Only the current holder (the `from` wallet) can sign this transfer.",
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
      "Enforce a claim by SURRENDER: this safe-transfers the claim NFT TO the vault contract itself, and the transfer triggers the enforcement waterfall in the same transaction. There is no separate 'call/enforce' function — presenting the instrument IS the enforcement. HARD RULE: surrender only works AFTER the vault's enforcement lockout ends (check lockoutEnd via pristine_get_vault); before that, the vault REFUSES receipt of claim NFTs and the transaction reverts. Waterfall order: claims senior to yours are paid in full first (in priority order), then your own claim up to `amount`; claims junior to yours are untouched. You pay the enforcement fee ON TOP of recoveries, from your own funds, in the currencies of the claims senior to you (hold and approve those tokens). Surrender is redemption, NOT a holder-to-holder transfer, so the transfer haircut does NOT apply. Only the claim's current holder can surrender it.",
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
        "the claim's current holder (the `from` wallet) — and only after the vault's lockout has ended"
      ),
  },
  {
    name: "pristine_get_profile",
    description:
      "Borrower profile for a wallet address: the ON-CHAIN reputation counters (loansTaken, loansFullyRepaid, loansShorted, totalRepaid, totalShortfall) aggregated across the borrower's vaults, plus the OFF-CHAIN socials block — optional social links the borrower attached (e.g. Instagram, with status \"claimed\" or \"verified\" and its IG user id once known). Reputation is public and on-chain; socials are opt-in and removable at any time. Note: the deployed Sepolia vaults predate the reputation counters, so for existing borrowers reputationAvailable reads false until the next deployment.",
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

const transport = new StdioServerTransport();
await server.connect(transport);
console.error(
  `pristine-mcp ready (rpc=${RPC_URL}, factory=${FACTORY_ADDRESS}, demoMode=${DEMO_MODE ? "ON" : "off"})`
);
