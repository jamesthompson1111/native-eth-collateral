// Public read API gate tests: spawn src/server.js on a test port and hit it
// with global fetch. /protocol reads live Sepolia state via the default RPC.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const PUBLIC_KEY = "pristine_read_be5fb489d8c824a74c686e1b614fe2c6179046735156d7ea";
const ADDRESS = "0x72507af23bD98759824903A3EBb4AdE7877DA0eb";
const apiDir = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");

let nextPort = 4310 + Math.floor(Math.random() * 200);

async function startServer(extraEnv = {}) {
  const port = nextPort++;
  const base = `http://127.0.0.1:${port}`;
  const child = spawn(process.execPath, ["src/server.js"], {
    cwd: apiDir,
    env: { ...process.env, PORT: String(port), ...extraEnv },
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stderr = "";
  child.stderr.on("data", (d) => { stderr += d; });
  const deadline = Date.now() + 30_000;
  for (;;) {
    if (child.exitCode !== null) throw new Error(`server exited early (${child.exitCode}): ${stderr}`);
    try {
      const res = await fetch(`${base}/health`);
      if (res.ok) break;
    } catch { /* not up yet */ }
    if (Date.now() > deadline) throw new Error(`server did not start: ${stderr}`);
    await new Promise((r) => setTimeout(r, 250));
  }
  return { child, base };
}

function stopServer(child) {
  return new Promise((resolve) => {
    if (child.exitCode !== null) return resolve();
    child.once("exit", () => resolve());
    child.kill("SIGTERM");
    setTimeout(() => { try { child.kill("SIGKILL"); } catch {} }, 3000).unref();
  });
}

let server;
before(async () => { server = await startServer(); });
after(async () => { await stopServer(server.child); });

test("x-api-key succeeds on /protocol", async () => {
  const res = await fetch(`${server.base}/protocol`, { headers: { "x-api-key": PUBLIC_KEY } });
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.chainId, 11155111);
});

test("Authorization: Bearer <key> succeeds on /protocol", async () => {
  const res = await fetch(`${server.base}/protocol`, { headers: { authorization: `Bearer ${PUBLIC_KEY}` } });
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.chainId, 11155111);
});

test("no key -> 401 on /protocol", async () => {
  const res = await fetch(`${server.base}/protocol`);
  assert.equal(res.status, 401);
  const body = await res.json();
  assert.ok(body.error);
});

test("wrong key -> 401 on /protocol", async () => {
  const res = await fetch(`${server.base}/protocol`, { headers: { "x-api-key": "pristine_read_wrong" } });
  assert.equal(res.status, 401);
  const body = await res.json();
  assert.ok(body.error);
});

test("public key cannot POST profile instagram link (403)", async () => {
  const res = await fetch(`${server.base}/profile/${ADDRESS}/instagram/link`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-api-key": PUBLIC_KEY },
    body: JSON.stringify({ handle: "someone", signature: "0x00" }),
  });
  assert.equal(res.status, 403);
  const body = await res.json();
  assert.ok(body.error);
});

test("public key cannot DELETE profile instagram (403)", async () => {
  const res = await fetch(`${server.base}/profile/${ADDRESS}/instagram`, {
    method: "DELETE",
    headers: { "content-type": "application/json", authorization: `Bearer ${PUBLIC_KEY}` },
    body: JSON.stringify({ signature: "0x00" }),
  });
  assert.equal(res.status, 403);
  const body = await res.json();
  assert.ok(body.error);
});

test("rate limiter trips on a fresh server with a low key limit", async () => {
  const fresh = await startServer({
    PUBLIC_READ_KEY_RATE_LIMIT_PER_MINUTE: "2",
    PUBLIC_READ_IP_RATE_LIMIT_PER_MINUTE: "1000",
  });
  try {
    const opts = { headers: { "x-api-key": PUBLIC_KEY } };
    const r1 = await fetch(`${fresh.base}/protocol`, opts);
    assert.equal(r1.status, 200);
    await r1.text();
    const r2 = await fetch(`${fresh.base}/protocol`, opts);
    assert.equal(r2.status, 200);
    await r2.text();
    const r3 = await fetch(`${fresh.base}/protocol`, opts);
    assert.equal(r3.status, 429);
    assert.ok(Number(r3.headers.get("retry-after")) >= 1);
    const body = await r3.json();
    assert.ok(body.error);
  } finally {
    await stopServer(fresh.child);
  }
});
