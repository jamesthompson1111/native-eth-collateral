// Pristine Cash — chain layer.
//
// Reads LIVE Sepolia state from the deployed Pristine contracts and builds
// UNSIGNED transactions. This module never sees a private key and never
// signs or sends anything; callers hand the returned payloads to a wallet.
//
// Interface (also imported by the MCP server in ../mcp):
//   createClient({ rpcUrl, factoryAddress }) -> {
//     protocolInfo, listVaults, vaultDetail, listOffers, listLoans,
//     getLoan, getClaim, getFees, getBorrowerRep,
//     buildCreateVault, buildDeposit,
//     buildProposeOffer, buildFundOffer, buildFundOfferWithPermits,
//     buildRepayDirect, buildTransferClaim, buildSurrender
//   }
//
// All on-chain amounts are returned as decimal strings of base units, plus a
// `formatted` decimal rendering wherever the token (and its decimals) is known.

import { ethers } from "ethers";
import { FACTORY_ABI, VAULT_ABI, VAULT_EVENTS_ABI, ERC20_ABI } from "./abi.js";

export const CHAIN_ID = 11155111;
export const NETWORK = "sepolia";
export const DEFAULT_RPC_URL = "https://sepolia.drpc.org";
export const DEFAULT_FACTORY_ADDRESS = "0xf253b95F6Cbf80EA8508d485234a0Ec50Cf4e620";
// Block the current factory + demo vault were deployed in (the
// burn-on-repayment redeploy, see REALITY.md). Offer enumeration scans
// OfferProposed logs starting here.
export const DEPLOY_BLOCK = 12429393;

const LOAN_STATUSES = ["Active", "Repaid", "ResolvedUnrecovered"];
const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";

// Optional token registry (env TOKEN_REGISTRY, a JSON object mapping a
// token address to { symbol, decimals }): entries override the on-chain
// ERC-20 metadata for display and denomination. The Sepolia tEURC
// stand-in is registered as { "symbol": "EURC", "decimals": 6 } so its
// offers and loans denominate as EURC. Unregistered tokens fall back to
// their on-chain decimals()/symbol()/name().
const TOKEN_REGISTRY = (() => {
  try {
    const raw = process.env.TOKEN_REGISTRY;
    if (!raw) return new Map();
    const obj = JSON.parse(raw);
    return new Map(
      Object.entries(obj).map(([addr, v]) => [ethers.getAddress(addr), v])
    );
  } catch {
    return new Map();
  }
})();

function requireAddress(value, field) {
  if (typeof value !== "string" || !ethers.isAddress(value)) {
    throw new Error(`${field} must be a valid Ethereum address, got: ${value}`);
  }
  return ethers.getAddress(value);
}

function requireNonNegativeInt(value, field) {
  const n = typeof value === "string" && /^\d+$/.test(value) ? Number(value) : value;
  if (!Number.isInteger(n) || n < 0) {
    throw new Error(`${field} must be a non-negative integer, got: ${value}`);
  }
  return n;
}

// Parse a human decimal string ("250.5") into base units for a token with
// `decimals` decimals. Throws a fix-it error on malformed input.
function parseDecimalAmount(value, decimals, field) {
  if (typeof value !== "string" || !/^\d+(\.\d+)?$/.test(value.trim())) {
    throw new Error(`${field} must be a decimal string like "250.5", got: ${value}`);
  }
  try {
    return ethers.parseUnits(value.trim(), decimals);
  } catch {
    throw new Error(`${field} "${value}" has more decimal places than the token supports (${decimals})`);
  }
}

export function createClient({ rpcUrl, factoryAddress } = {}) {
  const rpc = rpcUrl || process.env.RPC_URL || DEFAULT_RPC_URL;
  const factoryAddr = ethers.getAddress(
    factoryAddress || process.env.FACTORY_ADDRESS || DEFAULT_FACTORY_ADDRESS
  );
  // batchMaxCount: 1 — the default public RPC (sepolia.drpc.org free plan)
  // rejects JSON-RPC batches of more than 3 requests, and ethers batches
  // concurrent calls by default. One request per HTTP call works everywhere.
  const provider = new ethers.JsonRpcProvider(rpc, CHAIN_ID, { batchMaxCount: 1 });
  const factory = new ethers.Contract(factoryAddr, FACTORY_ABI, provider);
  const vaultIface = new ethers.Interface([...VAULT_ABI, ...VAULT_EVENTS_ABI]);

  const vaultContract = (address) =>
    new ethers.Contract(requireAddress(address, "vault address"), VAULT_ABI, provider);

  // eth_getLogs in chunks of at most 5000 blocks. Some public RPCs cap the
  // range much lower (sepolia.drpc.org free plan: 100 blocks), so a failed
  // range is split in half and retried until the provider accepts it.
  async function scanLogs(address, topic, fromBlock, toBlock) {
    const logs = [];
    async function walk(from, to) {
      try {
        logs.push(...(await provider.getLogs({ address, topics: [topic], fromBlock: from, toBlock: to })));
      } catch (err) {
        if (from >= to) throw err;
        const mid = Math.floor((from + to) / 2);
        await walk(from, mid);
        await walk(mid + 1, to);
      }
    }
    for (let from = fromBlock; from <= toBlock; from += 5000) {
      await walk(from, Math.min(from + 4999, toBlock));
    }
    return logs;
  }

  // ---- token metadata (cached per client) --------------------------------
  const tokenCache = new Map();
  async function tokenInfo(token) {
    const addr = ethers.getAddress(token);
    if (tokenCache.has(addr)) return tokenCache.get(addr);
    const registered = TOKEN_REGISTRY.get(addr);
    if (registered) {
      const info = {
        address: addr,
        decimals: Number(registered.decimals ?? 18),
        symbol: registered.symbol ?? null,
        name: registered.name ?? null,
      };
      tokenCache.set(addr, info);
      return info;
    }
    const c = new ethers.Contract(addr, ERC20_ABI, provider);
    let info;
    try {
      const [decimals, symbol, name] = await Promise.all([c.decimals(), c.symbol(), c.name()]);
      info = { address: addr, decimals: Number(decimals), symbol, name };
    } catch {
      // Non-standard token: fall back to 18 decimals and no symbol rather
      // than failing the whole read.
      info = { address: addr, decimals: 18, symbol: null, name: null };
    }
    tokenCache.set(addr, info);
    return info;
  }

  const fmt = (baseUnits, decimals) => ethers.formatUnits(baseUnits, decimals);

  async function amountFields(token, baseUnits) {
    const info = await tokenInfo(token);
    return {
      token: info.address,
      tokenSymbol: info.symbol,
      tokenDecimals: info.decimals,
      formatted: fmt(baseUnits, info.decimals),
    };
  }

  // ---- reads ---------------------------------------------------------------

  async function protocolInfo() {
    const [feeRecipient, swapAdapter, vaultCount, network] = await Promise.all([
      factory.feeRecipient(),
      factory.swapAdapter(),
      factory.vaultCount(),
      provider.getNetwork(),
    ]);
    return {
      chainId: Number(network.chainId),
      network: NETWORK,
      factory: factoryAddr,
      feeRecipient,
      swapAdapter,
      vaultCount: Number(vaultCount),
    };
  }

  async function listVaults() {
    const count = Number(await factory.vaultCount());
    const out = [];
    for (let i = 0; i < count; i++) {
      const address = await factory.vaults(i);
      const v = vaultContract(address);
      out.push({ address, borrower: await v.borrower() });
    }
    return out;
  }

  async function readFees(v) {
    // The clean stack: exactly three fees (origination, servicing, staking
    // spread). There is no repayment fee, no enforcement fee and no
    // transfer fee in this generation. Each fee's maximum is its starting
    // value; the on-chain ratchet only turns down.
    const [
      originationBps, servicingBps, stakingSpreadBps,
      maxOriginationBps, maxServicingBps, maxStakingSpreadBps,
    ] = await Promise.all([
      v.originationFeeBps(), v.servicingFeeBps(), v.stakingSpreadBps(),
      v.MAX_ORIGINATION_BPS(), v.MAX_SERVICING_BPS(), v.MAX_STAKING_SPREAD_BPS(),
    ]);
    return {
      fees: {
        originationBps: Number(originationBps),
        servicingBps: Number(servicingBps),
        stakingSpreadBps: Number(stakingSpreadBps),
      },
      feeMaximums: {
        originationBps: Number(maxOriginationBps),
        servicingBps: Number(maxServicingBps),
        stakingSpreadBps: Number(maxStakingSpreadBps),
      },
    };
  }

  async function vaultDetail(address) {
    const v = vaultContract(address);
    const addr = v.target;
    const [
      borrower, admin, feeRecipient, swapAdapter, stakingManager,
      epoch, liquidEthWei, loanCount, wsolLoanCap, wsolToken,
      totalCollateralWei, servicingLedgerWei, totalServicingOwedWei, pending,
      feeData,
    ] = await Promise.all([
      v.borrower(), v.admin(), v.feeRecipient(), v.swapAdapter(), v.stakingManager(),
      v.epoch(), v.liquidEth(), v.loanCount(), v.wsolLoanCap(), v.wsolToken(),
      v.totalCollateralEth(), v.servicingLedger(), v.totalServicingOwed(), v.pendingCall(),
      readFees(v),
    ]);
    // totalCollateralEth() is the vault's own accounting: liquid ETH plus
    // staked principal — also the servicing basis. Staked = total − liquid.
    const stakedWei = totalCollateralWei >= liquidEthWei ? totalCollateralWei - liquidEthWei : 0n;
    return {
      address: addr,
      borrower,
      admin,
      feeRecipient,
      swapAdapter,
      stakingManager,
      epoch: Number(epoch),
      collateralEthWei: totalCollateralWei.toString(),
      liquidEthWei: liquidEthWei.toString(),
      stakedEthWei: stakedWei.toString(),
      // Servicing is vault-level in this generation: one ETH ledger accrued
      // at servicingFeeBps/yr on the TOTAL collateral, only while at least
      // one loan is active. servicingLedgerWei is the accrued-but-not-yet-
      // collected balance; totalServicingOwedWei is the vault's own total.
      servicingLedgerWei: servicingLedgerWei.toString(),
      totalServicingOwedWei: totalServicingOwedWei.toString(),
      pendingCall: {
        active: pending.active,
        loanId: pending.active ? Number(pending.loanId) : null,
        amount: pending.amount.toString(),
        full: pending.full,
        surrenderedBy: pending.surrenderedBy,
        maxEthTotalWei: pending.maxEthTotal.toString(),
      },
      loanCount: Number(loanCount),
      fees: feeData.fees,
      feeMaximums: feeData.feeMaximums,
      wsolLoanCap: wsolLoanCap.toString(),
      wsolToken,
    };
  }

  async function getFees(address) {
    const v = vaultContract(address);
    const [feeRecipient, feeData] = await Promise.all([v.feeRecipient(), readFees(v)]);
    return { address: v.target, feeRecipient, fees: feeData.fees, feeMaximums: feeData.feeMaximums };
  }

  async function listOffers(address) {
    const v = vaultContract(address);
    const addr = v.target;
    // There is no offerCount getter. Recover the highest offerId from
    // OfferProposed logs (chunked at 5000 blocks per eth_getLogs call),
    // then read every offer slot directly.
    const topic = vaultIface.getEvent("OfferProposed").topicHash;
    const latest = await provider.getBlockNumber();
    let maxOfferId = -1;
    for (const log of await scanLogs(addr, topic, DEPLOY_BLOCK, latest)) {
      const parsed = vaultIface.parseLog(log);
      const id = Number(parsed.args.offerId);
      if (id > maxOfferId) maxOfferId = id;
    }
    const out = [];
    for (let i = 0; i <= maxOfferId; i++) {
      const o = await v.offers(i);
      const info = await amountFields(o.token, o.principal);
      out.push({
        offerId: i,
        // Offers are posted by the BORROWER on the borrower's own terms
        // (currency, amount, rate, lockout years); a lender funds them as
        // posted. There is no lender field on an offer.
        token: info.token,
        tokenSymbol: info.tokenSymbol,
        principal: o.principal.toString(),
        principalFormatted: info.formatted,
        rateBps: Number(o.rateBps),
        lockoutYears: Number(o.lockoutYears),
        expiry: Number(o.expiry),
        epoch: Number(o.epoch),
        open: o.open,
      });
    }
    return out;
  }

  async function readLoan(v, loanId) {
    const count = Number(await v.loanCount());
    if (!Number.isInteger(loanId) || loanId < 0 || loanId >= count) {
      throw new Error(`loan ${loanId} does not exist on vault ${v.target} (loanCount is ${count})`);
    }
    const [l, debt, servicingOwed, claimTokenId, latestBlock] = await Promise.all([
      v.loans(loanId), v.debtOf(loanId), v.servicingOwedOf(loanId), v.claimTokenId(loanId),
      provider.getBlock("latest"),
    ]);
    let holder = null;
    try { holder = await v.holderOf(loanId); } catch { /* claim burned / not minted */ }
    const info = await tokenInfo(l.token);
    const f = (x) => fmt(x, info.decimals);
    const unlockTime = Number(l.unlockTime);
    const now = latestBlock ? latestBlock.timestamp : Math.floor(Date.now() / 1000);
    return {
      loanId,
      claimTokenId: Number(claimTokenId),
      holder,
      lender: l.lender,
      token: info.address,
      tokenSymbol: info.symbol,
      tokenDecimals: info.decimals,
      principal: l.principal.toString(),
      principalFormatted: f(l.principal),
      accruedInterest: l.accruedInterest.toString(),
      accruedInterestFormatted: f(l.accruedInterest),
      debt: debt.toString(),
      debtFormatted: f(debt),
      servicingOwed: servicingOwed.toString(),
      servicingOwedFormatted: f(servicingOwed),
      rateBps: Number(l.rateBps),
      priority: Number(l.priority),
      status: LOAN_STATUSES[Number(l.status)] ?? `Unknown(${l.status})`,
      shortfall: l.shortfall.toString(),
      shortfallFormatted: f(l.shortfall),
      fundedAt: Number(l.fundedAt),
      // The lockout is a per-loan term: this claim cannot be surrendered
      // for enforcement before its own unlockTime (funding time + the
      // lockout years on the borrower's posted terms).
      unlockTime,
      lockoutActive: unlockTime > now,
    };
  }

  async function listLoans(address) {
    const v = vaultContract(address);
    const count = Number(await v.loanCount());
    const out = [];
    for (let i = 0; i < count; i++) out.push(await readLoan(v, i));
    return out;
  }

  async function getLoan(address, loanId) {
    const v = vaultContract(address);
    return readLoan(v, requireNonNegativeInt(loanId, "loanId"));
  }

  async function getClaim(address, tokenId) {
    const v = vaultContract(address);
    const tid = requireNonNegativeInt(tokenId, "tokenId");
    if (tid < 1) throw new Error(`claim tokenId must be >= 1 (tokenId = loanId + 1), got: ${tokenId}`);
    let owner;
    try {
      owner = await v.ownerOf(tid);
    } catch {
      throw new Error(`claim token ${tid} does not exist on vault ${v.target} (never minted or already burned)`);
    }
    let metadata = null;
    try {
      const uri = await v.tokenURI(tid);
      const jsonStart = uri.indexOf("{");
      if (jsonStart >= 0) metadata = JSON.parse(uri.slice(jsonStart));
    } catch { /* metadata stays null if the URI cannot be decoded */ }
    const loan = await readLoan(v, tid - 1);
    return { tokenId: tid, loanId: tid - 1, owner, metadata, loan };
  }

  // ---- borrower reputation (profile layer reads) ---------------------------
  // PristineVault exposes public reputation counters — the protocol's
  // underwriting layer. They are part of VAULT_ABI in the current
  // deployment; if a vault's calls ever revert, that vault's reputation is
  // reported as unavailable rather than faked.

  async function getBorrowerRep(address) {
    const addr = requireAddress(address, "address");
    const mine = (await listVaults()).filter((v) => ethers.getAddress(v.borrower) === addr);
    const perVault = [];
    let totals = null;
    for (const v of mine) {
      const c = vaultContract(v.address);
      try {
        const [taken, fullyRepaid, shorted, repaid, shortfall] = await Promise.all([
          c.loansTaken(), c.loansFullyRepaid(), c.loansShorted(), c.totalRepaid(), c.totalShortfall(),
        ]);
        const rep = {
          loansTaken: Number(taken),
          loansFullyRepaid: Number(fullyRepaid),
          loansShorted: Number(shorted),
          totalRepaid: repaid.toString(),
          totalShortfall: shortfall.toString(),
        };
        perVault.push({ address: v.address, reputation: rep });
        if (!totals) {
          totals = { loansTaken: 0, loansFullyRepaid: 0, loansShorted: 0, totalRepaid: 0n, totalShortfall: 0n };
        }
        totals.loansTaken += rep.loansTaken;
        totals.loansFullyRepaid += rep.loansFullyRepaid;
        totals.loansShorted += rep.loansShorted;
        totals.totalRepaid += BigInt(rep.totalRepaid);
        totals.totalShortfall += BigInt(rep.totalShortfall);
      } catch {
        perVault.push({ address: v.address, reputation: null });
      }
    }
    const out = {
      reputation: totals
        ? {
            loansTaken: totals.loansTaken,
            loansFullyRepaid: totals.loansFullyRepaid,
            loansShorted: totals.loansShorted,
            totalRepaid: totals.totalRepaid.toString(),
            totalShortfall: totals.totalShortfall.toString(),
          }
        : null,
      reputationAvailable: totals !== null,
      vaults: perVault,
    };
    if (mine.length > 0 && totals === null) {
      out.reputationNote =
        "This borrower's vault(s) did not answer the reputation-counter reads, so no reputation is shown rather than a fabricated one.";
    }
    if (mine.length === 0) {
      out.reputationNote = "This address is not the borrower of any vault on this factory yet, so there is no on-chain reputation to show.";
    }
    return out;
  }

  // ---- transaction builders --------------------------------------------------
  // Payload shape: { to, data, value: "0", chainId, method, description, warnings }

  function payload(vaultAddr, method, data, description, warnings = []) {
    return { to: vaultAddr, data, value: "0", chainId: CHAIN_ID, method, description, warnings };
  }

  async function buildCreateVault({ borrower, expectedExitDuration } = {}) {
    const borrowerAddr = requireAddress(borrower, "borrower");
    // Estimate only (gates nothing on-chain): the SSV research default of
    // 35 days, in seconds, unless the caller passes their own estimate.
    const exit = expectedExitDuration === undefined
      ? 35 * 24 * 60 * 60
      : requireNonNegativeInt(expectedExitDuration, "expectedExitDuration");
    const data = factory.interface.encodeFunctionData("createVault", [borrowerAddr, exit]);
    return {
      to: factoryAddr,
      data,
      value: "0",
      chainId: CHAIN_ID,
      method: "createVault(address,uint256)",
      description: `Open a new Pristine vault for borrower ${borrowerAddr} on factory ${factoryAddr}. The new vault's address is returned by the transaction receipt (VaultCreated event).`,
      warnings: [
        "Anyone can open a vault naming any borrower; only that borrower can deposit collateral, post offers and repay on it.",
        "Loan tokens are allowlisted per vault by the factory owner after creation — a brand-new vault cannot take offers in a token until the factory owner allowlists it.",
      ],
    };
  }

  async function buildDeposit(address, amountEth) {
    const v = vaultContract(address);
    const wei = parseDecimalAmount(amountEth, 18, "amountEth");
    if (wei <= 0n) throw new Error(`amountEth must be greater than zero, got: ${amountEth}`);
    const data = vaultIface.encodeFunctionData("deposit", []);
    const p = payload(
      v.target, "deposit()", data,
      `Deposit ${amountEth} ETH of collateral into vault ${v.target}. Whole 32 ETH tranches auto-stake; the remainder stays liquid.`,
      ["Only the vault's borrower can deposit. The ETH is sent as the transaction value."]
    );
    p.value = wei.toString();
    return p;
  }

  async function buildProposeOffer(address, { token, principal, rateBps, lockoutYears, expiry } = {}) {
    const v = vaultContract(address);
    const tokenAddr = requireAddress(token, "token");
    const allowed = await v.allowedToken(tokenAddr);
    if (!allowed) {
      throw new Error(`token ${tokenAddr} is not allowlisted on vault ${v.target} — the vault would revert (TokenNotAllowed)`);
    }
    const info = await tokenInfo(tokenAddr);
    const principalWei = parseDecimalAmount(principal, info.decimals, "principal");
    if (principalWei <= 0n) throw new Error(`principal must be greater than zero, got: ${principal}`);
    const rate = requireNonNegativeInt(rateBps, "rateBps");
    if (rate > 10000) throw new Error(`rateBps must be <= 10000 (100%), got: ${rateBps}`);
    const lockout = requireNonNegativeInt(lockoutYears, "lockoutYears");
    if (lockout > 100) throw new Error(`lockoutYears must be <= 100 (the on-chain sanity cap), got: ${lockoutYears}`);
    const exp = requireNonNegativeInt(expiry, "expiry");
    const now = Math.floor(Date.now() / 1000);
    if (exp <= now) throw new Error(`expiry ${exp} is in the past (now ${now}) — pass a future unix timestamp in seconds`);
    const data = vaultIface.encodeFunctionData("proposeOffer", [tokenAddr, principalWei, rate, lockout, exp]);
    return payload(
      v.target, "proposeOffer(address,uint256,uint256,uint256,uint256)", data,
      `Post terms to borrow ${principal} ${info.symbol ?? tokenAddr} at ${rate} bps with a ${lockout}-year lockout on vault ${v.target}.`,
      [
        "Terms are always borrower-set: only the vault's borrower can post an offer, and a lender can only fund these exact terms (currency, amount, rate, lockout years) or pass — funding cannot change them.",
        "Posting an offer moves no funds. The claim's enforcement lockout runs per loan: unlock time = funding time + lockout years.",
      ]
    );
  }

  async function readOpenOffer(v, offerId) {
    const id = requireNonNegativeInt(offerId, "offerId");
    let o;
    try { o = await v.offers(id); } catch { o = null; }
    if (!o || o.token === ZERO_ADDRESS) throw new Error(`offer ${id} does not exist on vault ${v.target}`);
    if (!o.open) throw new Error(`offer ${id} is not open on vault ${v.target} (already funded or cancelled)`);
    const now = Math.floor(Date.now() / 1000);
    if (Number(o.expiry) <= now) throw new Error(`offer ${id} on vault ${v.target} expired at ${Number(o.expiry)}`);
    return { id, o };
  }

  function fundWarnings(info, o) {
    return [
      "Funding takes the borrower's posted terms exactly as they are — amount, rate and lockout years cannot be changed at funding.",
      "The funder disburses exactly the FULL posted principal and receives the claim NFT. The origination fee (live originationFeeBps) is netted out of that funding as it passes through the vault: the fee recipient receives the fee and the borrower receives principal − fee, while the loan's principal (the repayment obligation) stays the full posted amount. The fee never comes out of collateral.",
      "The funder must have approved the vault to pull the principal, or the call reverts. The borrower needs no approval, token balance, or signature at funding.",
      `This claim's enforcement lockout is per loan: unlock time = funding time + ${Number(o.lockoutYears)} year(s). Before that time the vault refuses surrender of this claim.`,
    ];
  }

  async function buildFundOffer(address, offerId) {
    const v = vaultContract(address);
    const { id, o } = await readOpenOffer(v, offerId);
    const info = await tokenInfo(o.token);
    const data = vaultIface.encodeFunctionData("fundOffer", [id]);
    return payload(
      v.target, "fundOffer(uint256)", data,
      `Fund offer ${id}: lend ${fmt(o.principal, info.decimals)} ${info.symbol ?? o.token} at ${Number(o.rateBps)} bps with a ${Number(o.lockoutYears)}-year lockout to the borrower of vault ${v.target}; a claim NFT is minted to the funder.`,
      fundWarnings(info, o)
    );
  }

  const ZERO_BYTES32 = "0x" + "00".repeat(32);
  function permitArg(p, field) {
    if (p === undefined || p === null) {
      // An unpresented permit: value 0 tells the contract to skip it.
      return { value: 0n, deadline: 0n, v: 0, r: ZERO_BYTES32, s: ZERO_BYTES32 };
    }
    const value = (() => { try { return BigInt(p.value); } catch { throw new Error(`${field}.value must be an integer string of base units, got: ${p.value}`); } })();
    if (value < 0n) throw new Error(`${field}.value must not be negative, got: ${p.value}`);
    const deadline = requireNonNegativeInt(p.deadline, `${field}.deadline`);
    const vNum = requireNonNegativeInt(p.v, `${field}.v`);
    for (const k of ["r", "s"]) {
      if (typeof p[k] !== "string" || !/^0x[0-9a-fA-F]{64}$/.test(p[k])) {
        throw new Error(`${field}.${k} must be a 0x-prefixed 32-byte hex string`);
      }
    }
    return { value, deadline: BigInt(deadline), v: vNum, r: p.r, s: p.s };
  }

  async function buildFundOfferWithPermits(address, { offerId, funder, funderPermit } = {}) {
    const v = vaultContract(address);
    const { id, o } = await readOpenOffer(v, offerId);
    const funderAddr = requireAddress(funder, "funder");
    const fp = permitArg(funderPermit, "funderPermit");
    const info = await tokenInfo(o.token);
    const data = vaultIface.encodeFunctionData("fundOfferWithPermits", [id, funderAddr, fp]);
    return payload(
      v.target, "fundOfferWithPermits(uint256,address,(uint256,uint256,uint8,bytes32,bytes32))", data,
      `Fund offer ${id} for funder ${funderAddr}: lend ${fmt(o.principal, info.decimals)} ${info.symbol ?? o.token} at ${Number(o.rateBps)} bps with a ${Number(o.lockoutYears)}-year lockout; a claim NFT is minted to the funder.`,
      [
        ...fundWarnings(info, o),
        "Permit semantics: a permit with value 0 is treated as NOT presented and skipped. A presented permit (value > 0) that fails verification reverts the whole funding — there is no silent fallback to a standing allowance for a presented permit.",
        "Authorization: the transaction sender must be the funder, OR the funder permit must verify. A third party can relay funding only with a valid funder permit; it cannot settle funding out of a stranger's allowance by naming them.",
        "Where the funder permit is omitted, the funder needs a standing ERC-20 allowance to the vault instead. There is no borrower permit leg: the origination fee is netted out of the funding itself, so the borrower signs nothing.",
      ]
    );
  }

  async function buildRepayDirect(address, loanId, debtAmountDecimal) {
    const v = vaultContract(address);
    const id = requireNonNegativeInt(loanId, "loanId");
    const loan = await readLoan(v, id); // throws if the loan does not exist
    if (loan.status !== "Active") throw new Error(`loan ${id} is ${loan.status}, not Active — nothing to repay`);
    const amountWei = parseDecimalAmount(debtAmountDecimal, loan.tokenDecimals, "debtAmount");
    if (amountWei <= 0n) throw new Error(`debtAmount must be greater than zero, got: ${debtAmountDecimal}`);
    const data = vaultIface.encodeFunctionData("repayDirect", [id, amountWei]);
    return payload(
      v.target, "repayDirect(uint256,uint256)", data,
      `Repay ${debtAmountDecimal} ${loan.tokenSymbol ?? loan.token} of debt on loan ${id} directly to the current claim holder.`,
      [
        "Only the vault borrower can send this transaction.",
        "There is NO repayment fee: the payment goes to the current claim holder whole. Approve the vault for exactly this amount.",
        "Accrued servicing (0.1%/yr on the vault's total collateral, in ETH) is drawn from the vault's liquid collateral to the fee recipient at this settlement touch — it is never netted out of this loan-token payment.",
      ]
    );
  }

  async function buildTransferClaim(address, { from, to, tokenId } = {}) {
    const v = vaultContract(address);
    const fromAddr = requireAddress(from, "from");
    const toAddr = requireAddress(to, "to");
    const tid = requireNonNegativeInt(tokenId, "tokenId");
    if (tid < 1) throw new Error(`tokenId must be >= 1 (tokenId = loanId + 1), got: ${tokenId}`);
    if (toAddr === ZERO_ADDRESS) throw new Error("to must not be the zero address — that would burn the claim");
    if (ethers.getAddress(v.target) === toAddr) {
      throw new Error(
        `transferring a claim TO the vault address (${toAddr}) is a surrender, not a transfer — a plain transfer to the vault is refused on-chain. Use buildSurrender (POST /tx/surrender) instead.`
      );
    }
    let owner;
    try { owner = await v.ownerOf(tid); } catch {
      throw new Error(`claim token ${tid} does not exist on vault ${v.target} (never minted or already burned)`);
    }
    if (ethers.getAddress(owner) !== fromAddr) {
      throw new Error(`from ${fromAddr} does not hold claim token ${tid} on vault ${v.target} — current holder is ${owner}`);
    }
    const data = vaultIface.encodeFunctionData("transferFrom", [fromAddr, toAddr, tid]);
    return payload(
      v.target, "transferFrom(address,address,uint256)", data,
      `Transfer claim token ${tid} (loan ${tid - 1}) from ${fromAddr} to ${toAddr}.`,
      [
        "Transfers are free and move the claim whole: no fee is taken, the claim's outstanding balance and priority rank arrive unchanged, and no new claim is minted. After the transfer, ALL future payments for this loan go to the NEW holder.",
        "Transferring TO the vault address is a surrender, not a transfer — use POST /tx/surrender for that.",
      ]
    );
  }

  async function buildSurrender(address, { from, tokenId, amountDecimal, maxEthInWei } = {}) {
    const v = vaultContract(address);
    const fromAddr = requireAddress(from, "from");
    const tid = requireNonNegativeInt(tokenId, "tokenId");
    if (tid < 1) throw new Error(`tokenId must be >= 1 (tokenId = loanId + 1), got: ${tokenId}`);
    let owner;
    try { owner = await v.ownerOf(tid); } catch {
      throw new Error(`claim token ${tid} does not exist on vault ${v.target} (never minted or already burned)`);
    }
    if (ethers.getAddress(owner) !== fromAddr) {
      throw new Error(`from ${fromAddr} does not hold claim token ${tid} on vault ${v.target} — current holder is ${owner}`);
    }
    const loan = await readLoan(v, tid - 1);
    // Surrender data: abi.encode(uint256 amount) or (uint256 amount, uint256 maxEthIn).
    // amount = 0 (or omitted) means the full claim.
    let amountWei = 0n;
    if (amountDecimal !== undefined && amountDecimal !== null && amountDecimal !== "") {
      amountWei = parseDecimalAmount(amountDecimal, loan.tokenDecimals, "amount");
    }
    let data;
    let encoded;
    if (maxEthInWei !== undefined && maxEthInWei !== null && maxEthInWei !== "") {
      let maxEth;
      try { maxEth = BigInt(maxEthInWei); } catch {
        throw new Error(`maxEthInWei must be an integer string of wei, got: ${maxEthInWei}`);
      }
      if (maxEth < 0n) throw new Error(`maxEthInWei must not be negative, got: ${maxEthInWei}`);
      encoded = ethers.AbiCoder.defaultAbiCoder().encode(["uint256", "uint256"], [amountWei, maxEth]);
    } else {
      encoded = ethers.AbiCoder.defaultAbiCoder().encode(["uint256"], [amountWei]);
    }
    data = vaultIface.encodeFunctionData("safeTransferFrom(address,address,uint256,bytes)", [fromAddr, v.target, tid, encoded]);
    const warnings = [
      "Surrender IS the enforcement call: safe-transferring the claim NFT to the vault runs the senior-first waterfall in the same transaction. Seniors are paid in full before the surrendering holder's own ask; claims junior to yours are untouched.",
      "There is NO enforcement fee: recoveries are paid per the waterfall with no protocol cut, and the surrendering holder pays nothing on top.",
      "Zero-recovery gate: the surrender executes only if you would recover more than zero after the seniors are paid. If the collateral covers only the seniors (or less), the vault refuses receipt (SurrenderRecoversNothing) — your claim stays with you and nothing is settled or written off.",
    ];
    if (loan.lockoutActive) {
      warnings.unshift(
        `LOCKOUT ACTIVE: this claim's own enforcement lockout runs until unlockTime ${loan.unlockTime} (${new Date(loan.unlockTime * 1000).toISOString()}). The vault will REFUSE receipt of the claim until then — this transaction will revert if sent before that time. (Lockouts are per loan in this generation, set by the lockout years on the borrower's posted terms.)`
      );
    }
    return payload(
      v.target, "safeTransferFrom(address,address,uint256,bytes)", data,
      `Surrender claim token ${tid} (loan ${tid - 1}) to vault ${v.target} to trigger enforcement${amountWei === 0n ? " for the full claim" : ` for ${amountDecimal} ${loan.tokenSymbol ?? loan.token}`}.`,
      warnings
    );
  }

  return {
    provider,
    factoryAddress: factoryAddr,
    protocolInfo,
    listVaults,
    vaultDetail,
    listOffers,
    listLoans,
    getLoan,
    getClaim,
    getFees,
    getBorrowerRep,
    buildCreateVault,
    buildDeposit,
    buildProposeOffer,
    buildFundOffer,
    buildFundOfferWithPermits,
    buildRepayDirect,
    buildTransferClaim,
    buildSurrender,
  };
}
