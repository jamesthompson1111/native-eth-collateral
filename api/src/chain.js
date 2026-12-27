// Pristine Cash — chain layer.
//
// Reads LIVE Sepolia state from the deployed Pristine contracts and builds
// UNSIGNED transactions. This module never sees a private key and never
// signs or sends anything; callers hand the returned payloads to a wallet.
//
// Interface (also imported by the MCP server in ../mcp):
//   createClient({ rpcUrl, factoryAddress }) -> {
//     protocolInfo, listVaults, vaultDetail, listOffers, listLoans,
//     getLoan, getClaim, getFees,
//     buildProposeOffer, buildAcceptOffer, buildRepayDirect,
//     buildTransferClaim, buildSurrender
//   }
//
// All on-chain amounts are returned as decimal strings of base units, plus a
// `formatted` decimal rendering wherever the token (and its decimals) is known.

import { ethers } from "ethers";
import { FACTORY_ABI, VAULT_ABI, VAULT_EVENTS_ABI, ERC20_ABI, STAKING_MANAGER_ABI } from "./abi.js";

export const CHAIN_ID = 11155111;
export const NETWORK = "sepolia";
export const DEFAULT_RPC_URL = "https://sepolia.drpc.org";
export const DEFAULT_FACTORY_ADDRESS = "0x671BC0b7633FE025Dc5D2045D78A14fA15fE1f8F";
// Block the factory + demo vault were deployed in (see REALITY.md). Offer
// enumeration scans OfferProposed logs starting here.
export const DEPLOY_BLOCK = 12420661;

const LOAN_STATUSES = ["Active", "Repaid", "ResolvedUnrecovered"];
const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";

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
    const [
      originationBps, servicingBps, repaymentBps, enforcementBps, stakingSpreadBps, transferBps,
      maxOriginationBps, maxServicingBps, maxRepaymentBps, maxEnforcementBps, maxStakingSpreadBps, maxTransferBps,
    ] = await Promise.all([
      v.originationFeeBps(), v.servicingFeeBps(), v.repaymentFeeBps(),
      v.enforcementFeeBps(), v.stakingSpreadBps(), v.transferFeeBps(),
      v.MAX_ORIGINATION_BPS(), v.MAX_SERVICING_BPS(), v.MAX_REPAYMENT_BPS(),
      v.MAX_ENFORCEMENT_BPS(), v.MAX_STAKING_SPREAD_BPS(), v.MAX_TRANSFER_FEE_BPS(),
    ]);
    return {
      fees: {
        originationBps: Number(originationBps),
        servicingBps: Number(servicingBps),
        repaymentBps: Number(repaymentBps),
        enforcementBps: Number(enforcementBps),
        stakingSpreadBps: Number(stakingSpreadBps),
        transferBps: Number(transferBps),
      },
      feeMaximums: {
        originationBps: Number(maxOriginationBps),
        servicingBps: Number(maxServicingBps),
        repaymentBps: Number(maxRepaymentBps),
        enforcementBps: Number(maxEnforcementBps),
        stakingSpreadBps: Number(maxStakingSpreadBps),
        transferBps: Number(maxTransferBps),
      },
    };
  }

  async function vaultDetail(address) {
    const v = vaultContract(address);
    const addr = v.target;
    const [
      borrower, admin, feeRecipient, swapAdapter, stakingManager,
      lockoutEnd, epoch, liquidEthWei, loanCount, wsolLoanCap, wsolToken,
      feeData, latestBlock,
    ] = await Promise.all([
      v.borrower(), v.admin(), v.feeRecipient(), v.swapAdapter(), v.stakingManager(),
      v.lockoutEnd(), v.epoch(), v.liquidEth(), v.loanCount(), v.wsolLoanCap(), v.wsolToken(),
      readFees(v), provider.getBlock("latest"),
    ]);
    // Collateral = liquid ETH in the vault + principal locked in the staking
    // manager. If the staking read fails, fall back to liquid only.
    let stakedWei = 0n;
    try {
      const sm = new ethers.Contract(stakingManager, STAKING_MANAGER_ABI, provider);
      stakedWei = await sm.totalLockedPrincipal();
    } catch { /* staked leg unavailable; collateralEthWei = liquid only */ }
    const lockoutEndNum = Number(lockoutEnd);
    const now = latestBlock ? latestBlock.timestamp : Math.floor(Date.now() / 1000);
    return {
      address: addr,
      borrower,
      admin,
      feeRecipient,
      swapAdapter,
      stakingManager,
      lockoutEnd: lockoutEndNum,
      lockoutActive: lockoutEndNum > now,
      epoch: Number(epoch),
      collateralEthWei: (liquidEthWei + stakedWei).toString(),
      liquidEthWei: liquidEthWei.toString(),
      stakedEthWei: stakedWei.toString(),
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
        lender: o.lender,
        token: info.token,
        tokenSymbol: info.tokenSymbol,
        principal: o.principal.toString(),
        principalFormatted: info.formatted,
        rateBps: Number(o.rateBps),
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
    const [l, debt, servicingOwed, claimTokenId] = await Promise.all([
      v.loans(loanId), v.debtOf(loanId), v.servicingOwedOf(loanId), v.claimTokenId(loanId),
    ]);
    let holder = null;
    try { holder = await v.holderOf(loanId); } catch { /* claim burned / not minted */ }
    const info = await tokenInfo(l.token);
    const f = (x) => fmt(x, info.decimals);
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
  // The current PristineVault source exposes public reputation counters —
  // the protocol's underwriting layer. They are read with a minimal ABI
  // fragment because api/src/abi.js tracks the DEPLOYED Sepolia generation,
  // which predates the counters: on those vaults the calls revert and the
  // reputation is reported as unavailable rather than faked.

  const REP_COUNTERS_ABI = [
    "function loansTaken() view returns (uint256)",
    "function loansFullyRepaid() view returns (uint256)",
    "function loansShorted() view returns (uint256)",
    "function totalRepaid() view returns (uint256)",
    "function totalShortfall() view returns (uint256)",
  ];

  async function getBorrowerRep(address) {
    const addr = requireAddress(address, "address");
    const mine = (await listVaults()).filter((v) => ethers.getAddress(v.borrower) === addr);
    const perVault = [];
    let totals = null;
    for (const v of mine) {
      const c = new ethers.Contract(v.address, REP_COUNTERS_ABI, provider);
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
        "This borrower's vault(s) do not expose the reputation counters: the deployed Sepolia generation predates them. The counters exist in the current contract source and will read live on the next deployment.";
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

  async function buildProposeOffer(address, { token, principal, rateBps, expiry } = {}) {
    const v = vaultContract(address);
    const tokenAddr = requireAddress(token, "token");
    const allowed = await v.allowedToken(tokenAddr);
    if (!allowed) {
      throw new Error(`token ${tokenAddr} is not allowlisted on vault ${v.target} — the vault would revert with "vault: token not allowed"`);
    }
    const info = await tokenInfo(tokenAddr);
    const principalWei = parseDecimalAmount(principal, info.decimals, "principal");
    if (principalWei <= 0n) throw new Error(`principal must be greater than zero, got: ${principal}`);
    const rate = requireNonNegativeInt(rateBps, "rateBps");
    if (rate > 10000) throw new Error(`rateBps must be <= 10000 (100%), got: ${rateBps}`);
    const exp = requireNonNegativeInt(expiry, "expiry");
    const now = Math.floor(Date.now() / 1000);
    if (exp <= now) throw new Error(`expiry ${exp} is in the past (now ${now}) — pass a future unix timestamp in seconds`);
    const data = vaultIface.encodeFunctionData("proposeOffer", [tokenAddr, principalWei, rate, exp]);
    return payload(
      v.target, "proposeOffer(address,uint256,uint256,uint256)", data,
      `Propose a loan offer of ${principal} ${info.symbol ?? tokenAddr} at ${rate} bps to vault ${v.target}; funds move only if the borrower accepts.`,
      ["Proposing an offer moves no funds. The lender must hold the principal and approve the vault before the borrower can accept."]
    );
  }

  async function buildAcceptOffer(address, offerId) {
    const v = vaultContract(address);
    const id = requireNonNegativeInt(offerId, "offerId");
    let o;
    try { o = await v.offers(id); } catch { o = null; }
    if (!o || o.lender === ZERO_ADDRESS) throw new Error(`offer ${id} does not exist on vault ${v.target}`);
    if (!o.open) throw new Error(`offer ${id} is not open on vault ${v.target} (already accepted or cancelled)`);
    const info = await tokenInfo(o.token);
    const data = vaultIface.encodeFunctionData("acceptOffer", [id]);
    return payload(
      v.target, "acceptOffer(uint256)", data,
      `Accept offer ${id}: borrow ${fmt(o.principal, info.decimals)} ${info.symbol ?? o.token} at ${Number(o.rateBps)} bps; a claim NFT is minted to the lender.`,
      [
        "Only the vault borrower can send this transaction; anyone else's call reverts.",
        "The borrower pays the origination fee from their own funds in the loan currency on top — fees never come out of collateral.",
        "The lender must have approved the vault to pull the principal, and the borrower the origination fee, or the call reverts.",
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
        "A repayment fee (live repaymentFeeBps) is charged to the borrower ON TOP of this amount in the loan currency — approve principal + fee.",
        "Accrued servicing owed to the fee recipient is collected from the borrower in the same transaction.",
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
    const transferBps = Number(await v.transferFeeBps());
    const data = vaultIface.encodeFunctionData("transferFrom", [fromAddr, toAddr, tid]);
    return payload(
      v.target, "transferFrom(address,address,uint256)", data,
      `Transfer claim token ${tid} (loan ${tid - 1}) from ${fromAddr} to ${toAddr}.`,
      [
        `Every holder-to-holder transfer shaves the transfer fee — currently ${transferBps} bps (${transferBps / 100}%) — off the claim's outstanding balance, and the shaved slice is minted to the protocol fee recipient as its own claim at the same priority rank. The claim the recipient ends up holding is smaller than the claim you send. Repeated transfers compound the haircut.`,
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
      "The surrendering holder pays the enforcement fee (live enforcementFeeBps) ON TOP of recoveries, from their own funds in each recovered claim's currency — hold and approve those currencies or the surrender reverts whole.",
      "Surrender is redemption, not a holder-to-holder transfer: the transfer haircut does NOT apply.",
    ];
    const [lockoutEnd, latestBlock] = await Promise.all([v.lockoutEnd(), provider.getBlock("latest")]);
    const now = latestBlock ? latestBlock.timestamp : Math.floor(Date.now() / 1000);
    if (Number(lockoutEnd) > now) {
      warnings.unshift(
        `LOCKOUT ACTIVE: this vault's enforcement lockout runs until lockoutEnd ${Number(lockoutEnd)} (${new Date(Number(lockoutEnd) * 1000).toISOString()}). The vault will REFUSE receipt of the claim until then — this transaction will revert if sent before that date.`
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
    buildProposeOffer,
    buildAcceptOffer,
    buildRepayDirect,
    buildTransferClaim,
    buildSurrender,
  };
}
