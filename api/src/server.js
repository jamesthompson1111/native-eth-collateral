// Pristine Cash REST API — HTTP layer.
//
// Thin JSON wrapper over ./chain.js. The API reads live Sepolia state and
// builds UNSIGNED transactions; it never custodies keys.
//
// Demo execution (OFF by default): only when DEMO_EXECUTE=1 AND
// DEMO_SIGNER_KEY_FILE points to a file containing a testnet private key may
// a POST body include "execute": true to sign + send with that key. The key
// is read once at startup and never logged or returned.

import http from "node:http";
import fs from "node:fs";
import { ethers } from "ethers";
import { createClient } from "./chain.js";
import { createProfileService } from "./profiles.js";
import { createAuthService } from "./auth.js";

const PORT = Number(process.env.PORT || 4020);
const client = createClient({});

// ---- profile layer + Instagram sign-in ---------------------------------------
// Profiles are OFF-CHAIN (see profiles.js): optional social links beside the
// on-chain reputation counters. Instagram sign-in (see auth.js) is available
// only when IG_APP_ID / IG_APP_SECRET / IG_REDIRECT_URI / API_SESSION_SECRET
// are all set; otherwise the /auth/* endpoints honestly return 503.
const profiles = createProfileService({ repFetcher: (address) => client.getBorrowerRep(address) });
const auth = createAuthService({ profiles, getProfile: (address) => profiles.getProfile(address) });

// Authorize a profile/socials write for `address`: either an Instagram
// session for THIS address, or a wallet signature over the action's
// canonical message in body.signature. Sessions can manage profile/socials
// only — they are never accepted anywhere else in this API.
function authorizeProfileWrite(address, action, body, req) {
  const session = auth.authenticate(req);
  if (session) {
    let addr;
    try { addr = ethers.getAddress(address); } catch { addr = address; }
    if (session.address !== addr) {
      const err = new Error(`this Instagram session belongs to ${session.address}, not ${address} — a session can only manage its own profile`);
      err.status = 403;
      throw err;
    }
    return { via: "session" };
  }
  if (!body || !body.signature) {
    throw new Error(
      `missing authorization: sign the canonical ${action} message with the profile wallet and pass it as "signature", or send an Instagram session token for this address`
    );
  }
  profiles.assertSigned(address, action, body.signature);
  return { via: "signature" };
}

// ---- demo execution setup ---------------------------------------------------
let demoWallet = null;
if (process.env.DEMO_EXECUTE === "1" && process.env.DEMO_SIGNER_KEY_FILE) {
  try {
    const key = fs.readFileSync(process.env.DEMO_SIGNER_KEY_FILE, "utf8").trim();
    demoWallet = new ethers.Wallet(key, client.provider);
    console.log(`demo execution ENABLED for signer ${demoWallet.address} (key loaded from file, never logged)`);
  } catch (err) {
    console.error(`demo execution requested but signer key could not be loaded: ${err.message}`);
    process.exit(1);
  }
}

async function maybeExecute(payload, body) {
  if (!body || body.execute !== true) return payload;
  if (!demoWallet) {
    const err = new Error("demo execution is disabled; this API returns unsigned transactions for a wallet to sign");
    err.status = 403;
    throw err;
  }
  const txRequest = { to: payload.to, data: payload.data, value: payload.value };
  // NOTE: this Sepolia environment's gas accounting runs several × mainnet
  // estimates (see REALITY.md — contract creation burned ~6.4× local gas),
  // so the demo send path pads the gas limit to estimate × 8.
  const estimate = await demoWallet.estimateGas(txRequest);
  const tx = await demoWallet.sendTransaction({ ...txRequest, gasLimit: estimate * 8n });
  const receipt = await tx.wait();
  return { ...payload, executed: true, txHash: tx.hash, status: receipt.status };
}

// ---- helpers ------------------------------------------------------------------

function sendJson(res, status, obj) {
  const body = JSON.stringify(obj, null, 2);
  res.writeHead(status, { "content-type": "application/json" });
  res.end(body);
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    req.on("data", (c) => chunks.push(c));
    req.on("end", () => {
      const raw = Buffer.concat(chunks).toString("utf8");
      if (!raw) return resolve({});
      try { resolve(JSON.parse(raw)); } catch { reject(new Error("request body is not valid JSON")); }
    });
    req.on("error", reject);
  });
}

function requireFields(body, fields) {
  for (const f of fields) {
    if (body[f] === undefined || body[f] === null || body[f] === "") {
      throw new Error(`missing required field: ${f}`);
    }
  }
}

// ---- routes ---------------------------------------------------------------------

const routes = [
  { method: "GET", pattern: /^\/health$/, handler: async () => ({ ok: true }) },
  { method: "GET", pattern: /^\/protocol$/, handler: async () => client.protocolInfo() },
  { method: "GET", pattern: /^\/vaults$/, handler: async () => client.listVaults() },
  { method: "GET", pattern: /^\/vaults\/([^/]+)$/, handler: async (m) => client.vaultDetail(m[1]) },
  { method: "GET", pattern: /^\/vaults\/([^/]+)\/offers$/, handler: async (m) => client.listOffers(m[1]) },
  { method: "GET", pattern: /^\/vaults\/([^/]+)\/loans$/, handler: async (m) => client.listLoans(m[1]) },
  { method: "GET", pattern: /^\/vaults\/([^/]+)\/loans\/(\d+)$/, handler: async (m) => client.getLoan(m[1], Number(m[2])) },
  { method: "GET", pattern: /^\/vaults\/([^/]+)\/claims\/(\d+)$/, handler: async (m) => client.getClaim(m[1], Number(m[2])) },
  { method: "GET", pattern: /^\/vaults\/([^/]+)\/fees$/, handler: async (m) => client.getFees(m[1]) },
  {
    method: "POST", pattern: /^\/tx\/propose-offer$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "token", "principal", "rateBps", "expiry"]);
      return maybeExecute(await client.buildProposeOffer(body.vault, body), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/accept-offer$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "offerId"]);
      return maybeExecute(await client.buildAcceptOffer(body.vault, body.offerId), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/repay-direct$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "loanId", "debtAmount"]);
      return maybeExecute(await client.buildRepayDirect(body.vault, body.loanId, body.debtAmount), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/transfer-claim$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "from", "to", "tokenId"]);
      return maybeExecute(await client.buildTransferClaim(body.vault, body), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/surrender$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "from", "tokenId"]);
      return maybeExecute(await client.buildSurrender(body.vault, body), body);
    },
  },
  // ---- borrower profiles + socials (off-chain; see profiles.js) --------------
  { method: "GET", pattern: /^\/profile\/([^/]+)$/, handler: async (m) => profiles.getProfile(m[1]) },
  {
    method: "POST", pattern: /^\/profile\/([^/]+)\/instagram\/link$/,
    handler: async (m, body) => {
      requireFields(body, ["handle", "signature"]);
      return profiles.linkInstagram(m[1], body);
    },
  },
  {
    method: "POST", pattern: /^\/profile\/([^/]+)\/instagram\/challenge$/,
    handler: async (m, body, query, req) => {
      authorizeProfileWrite(m[1], "challenge", body, req);
      return profiles.issueChallenge(m[1]);
    },
  },
  {
    method: "POST", pattern: /^\/profile\/([^/]+)\/instagram\/verify$/,
    handler: async (m) => profiles.verifyInstagram(m[1]),
  },
  {
    method: "DELETE", pattern: /^\/profile\/([^/]+)\/instagram$/,
    handler: async (m, body, query, req) => {
      authorizeProfileWrite(m[1], "unlink", body, req);
      return profiles.unlinkInstagram(m[1]);
    },
  },
  // ---- Instagram sign-in (see auth.js) ----------------------------------------
  {
    method: "GET", pattern: /^\/auth\/instagram$/,
    handler: async () => ({ redirect: auth.beginAuth() }),
  },
  {
    method: "GET", pattern: /^\/auth\/instagram\/callback$/,
    handler: async (m, body, query) =>
      auth.handleCallback({
        code: query.get("code"),
        state: query.get("state"),
        error: query.get("error"),
        errorDescription: query.get("error_description"),
      }),
  },
  {
    method: "GET", pattern: /^\/auth\/me$/,
    handler: async (m, body, query, req) => auth.me(req),
  },
];

const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, "http://localhost");
    const path = url.pathname.replace(/\/+$/, "") || "/";
    for (const route of routes) {
      if (route.method !== req.method) continue;
      const m = path.match(route.pattern);
      if (!m) continue;
      const body = req.method === "POST" || req.method === "DELETE" ? await readBody(req) : {};
      const result = await route.handler(m, body, url.searchParams, req);
      if (result && typeof result === "object" && result.redirect) {
        res.writeHead(302, { location: result.redirect });
        return res.end();
      }
      if (result && typeof result === "object" && Number.isInteger(result.__status)) {
        const status = result.__status;
        const { __status, ...rest } = result;
        return sendJson(res, status, rest);
      }
      return sendJson(res, 200, result);
    }
    return sendJson(res, 404, { error: `no route for ${req.method} ${path}` });
  } catch (err) {
    const status = err.status || 400;
    // ethers errors carry huge nested payloads; surface the readable core.
    const msg = err.info?.error?.message || err.shortMessage || err.message || String(err);
    return sendJson(res, status, { error: msg.length > 500 ? msg.slice(0, 500) + "…" : msg });
  }
});

server.listen(PORT, () => {
  console.log(`pristine-api listening on :${PORT} (factory ${client.factoryAddress}, sepolia)`);
});
