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
import crypto from "node:crypto";
import { ethers } from "ethers";
import { createClient } from "./chain.js";
import { createProfileService } from "./profiles.js";
import { createAuthService } from "./auth.js";

const PORT = Number(process.env.PORT || 4020);
const client = createClient({});

// ---- public read gate ---------------------------------------------------------
// Read GET routes (see isPublicReadRoute) require a PUBLIC read key. The key
// is public by design — it is published on the terms page and in the API
// docs — and it can ONLY read: it is explicitly rejected (403) on profile
// mutations below, and it is never accepted by /tx/* or /auth/*. Rotation is
// env-led: set PUBLIC_READ_API_KEY and publish the new key on the terms page
// (the terms page always carries the current key).
const PUBLIC_READ_API_KEY =
  process.env.PUBLIC_READ_API_KEY ||
  "pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea";

function parsePositiveInt(value, fallback) {
  const n = Number.parseInt(value, 10);
  return Number.isInteger(n) && n > 0 ? n : fallback;
}
const KEY_RATE_LIMIT = parsePositiveInt(process.env.PUBLIC_READ_KEY_RATE_LIMIT_PER_MINUTE, 120);
const IP_RATE_LIMIT = parsePositiveInt(process.env.PUBLIC_READ_IP_RATE_LIMIT_PER_MINUTE, 120);

// Timing-safe equality: hash both sides to fixed-length digests first so
// timingSafeEqual never throws on length mismatch and leaks nothing.
function safeEqual(a, b) {
  const da = crypto.createHash("sha256").update(String(a ?? "")).digest();
  const db = crypto.createHash("sha256").update(String(b ?? "")).digest();
  return crypto.timingSafeEqual(da, db);
}

function presentedReadKey(req) {
  const header = req.headers["x-api-key"];
  if (typeof header === "string" && header) return header;
  const authz = req.headers.authorization;
  if (typeof authz === "string" && /^Bearer\s+/i.test(authz)) {
    return authz.replace(/^Bearer\s+/i, "").trim();
  }
  return null;
}

function isPublicReadRoute(method, path) {
  if (method !== "GET") return false;
  if (path === "/protocol" || path === "/fees") return true;
  if (path === "/rates" || path.startsWith("/rates/")) return true;
  if (path === "/vaults" || path.startsWith("/vaults/")) return true;
  if (/^\/profile\/[^/]+$/.test(path)) return true;
  return false;
}

function isProfileMutation(method, path) {
  if (!/^\/profile\/[^/]+\/instagram(\/link|\/challenge|\/verify)?$/.test(path)) return false;
  return method === "POST" || method === "DELETE";
}

function clientIp(req) {
  const fwd = req.headers["x-forwarded-for"];
  if (typeof fwd === "string" && fwd) return fwd.split(",")[0].trim();
  return req.socket?.remoteAddress || "unknown";
}

// In-memory fixed-window (60s) rate limiting, separate buckets per bucket-id.
const rateBuckets = new Map();
function checkRateLimit(bucketId, limit) {
  const now = Date.now();
  const windowMs = 60_000;
  let bucket = rateBuckets.get(bucketId);
  if (!bucket || now - bucket.windowStart >= windowMs) {
    bucket = { windowStart: now, count: 0 };
    rateBuckets.set(bucketId, bucket);
  }
  bucket.count += 1;
  if (bucket.count > limit) {
    const retryAfter = Math.max(1, Math.ceil((bucket.windowStart + windowMs - now) / 1000));
    return { limited: true, retryAfter };
  }
  return { limited: false, retryAfter: 0 };
}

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
    method: "POST", pattern: /^\/tx\/create-vault$/,
    handler: async (m, body) => {
      requireFields(body, ["borrower"]);
      return maybeExecute(await client.buildCreateVault(body), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/deposit$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "amountEth"]);
      return maybeExecute(await client.buildDeposit(body.vault, body.amountEth), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/propose-offer$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "token", "principal", "rateBps", "lockoutYears", "expiry"]);
      return maybeExecute(await client.buildProposeOffer(body.vault, body), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/fund-offer$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "offerId"]);
      return maybeExecute(await client.buildFundOffer(body.vault, body.offerId), body);
    },
  },
  {
    method: "POST", pattern: /^\/tx\/fund-offer-with-permits$/,
    handler: async (m, body) => {
      requireFields(body, ["vault", "offerId", "funder"]);
      return maybeExecute(await client.buildFundOfferWithPermits(body.vault, body), body);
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

// ---- CORS ---------------------------------------------------------------------
// The lender board on the Pristine sites calls this API from the browser.
// Only the sites' own origins are allowed. CORS changes reachability, not
// trust: reads still need the public read key and /tx/* still returns
// unsigned payloads only — this API never custodies keys.
const CORS_ORIGINS = new Set([
  "https://pristine.cash",
  "https://www.pristine.cash",
  "https://sol.pristine.cash",
  "https://www.sol.pristine.cash",
]);

function applyCors(req, res) {
  const origin = req.headers.origin;
  if (typeof origin === "string" && CORS_ORIGINS.has(origin)) {
    res.setHeader("access-control-allow-origin", origin);
    res.setHeader("vary", "Origin");
    return true;
  }
  return false;
}

const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, "http://localhost");
    const path = url.pathname.replace(/\/+$/, "") || "/";

    if (applyCors(req, res) && req.method === "OPTIONS") {
      res.setHeader("access-control-allow-methods", "GET, POST, DELETE, OPTIONS");
      res.setHeader("access-control-allow-headers", "x-api-key, authorization, content-type");
      res.setHeader("access-control-max-age", "86400");
      res.writeHead(204);
      return res.end();
    }

    // The public read key can never authorize a write: reject it explicitly
    // (403) on profile mutations before any normal (signature/session) auth.
    if (isProfileMutation(req.method, path)) {
      const presented = presentedReadKey(req);
      if (presented && safeEqual(presented, PUBLIC_READ_API_KEY)) {
        return sendJson(res, 403, { error: "the public read key is read-only and cannot authorize writes" });
      }
    }

    // Public-read gate: read GET routes need the public read key (x-api-key
    // header or Authorization: Bearer <key>). /health stays public and
    // /auth/* keeps its own session/OAuth behavior (its Bearer is a session
    // JWT, not the read key), so neither is gated here.
    if (isPublicReadRoute(req.method, path)) {
      const presented = presentedReadKey(req);
      if (!presented || !safeEqual(presented, PUBLIC_READ_API_KEY)) {
        return sendJson(res, 401, { error: "missing or invalid public read API key: send it as the x-api-key header or as Authorization: Bearer <key>" });
      }
      // Rate limit after successful key auth, before the handler: separate
      // fixed-window buckets for the public key and for the client IP.
      const keyCheck = checkRateLimit(`key:${crypto.createHash("sha256").update(presented).digest("hex")}`, KEY_RATE_LIMIT);
      const ipCheck = checkRateLimit(`ip:${clientIp(req)}`, IP_RATE_LIMIT);
      const limited = keyCheck.limited ? keyCheck : ipCheck.limited ? ipCheck : null;
      if (limited) {
        res.setHeader("Retry-After", String(limited.retryAfter));
        return sendJson(res, 429, { error: "rate limit exceeded for public read API; retry later" });
      }
    }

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
