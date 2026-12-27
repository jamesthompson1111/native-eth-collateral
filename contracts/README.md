# Pristine — smart contracts (v1, Sepolia testnet only)

Solidity implementation of the protocol specified in `../README.md` and
`../PROTOCOL.md`. Read **`REALITY.md`** before anything else: it states plainly
what is real, what is mocked (swap liquidity, staking), and what remains before
mainnet (in-house security review — unit, fuzz, invariant and formal
verification; real Uniswap adapter deployment; staged launch caps). No external
audit and no outside counsel are planned, per the owner's direction — see
REALITY.md. Verification status lives in `VERIFICATION.md`.

## Layout

- `src/PristineVault.sol` — the vault AND the ERC-721 claim registry: ETH
  collateral, offers/loans, claim minting + transfer haircut, repayments,
  lockout, enforcement by claim-NFT surrender (there is no call function),
  waterfall, pending surrenders, shortfall, renewal, fee stack.
- `src/PristineFactory.sol` — protocol admin (token allowlist, fee params);
  deploys the VaultDeployer in its constructor.
- `src/VaultDeployer.sol` — vault creation (split out for EIP-170); clones the
  staking-manager implementation per vault.
- `src/StakingManager.sol` — escrow model of native staking (NOT beacon-chain
  integrated; see REALITY.md).
- `src/interfaces/ISwapAdapter.sol` — exact-output swap boundary.
- `src/adapters/MockSwapAdapter.sol` — deterministic test adapter (deployed on Sepolia).
- `src/adapters/UniswapV3SwapAdapter.sol` — production-path adapter (implemented, not deployed; LP work on hold — see REALITY.md).
- `src/tokens/TestToken.sol` — labeled Sepolia stand-ins for USDC/WBTC/WSOL.
- `test/Pristine.t.sol` — 22 end-to-end tests. `test/PristineClaims.t.sol` —
  13 claim-NFT tests. `test/PristineAgents.t.sol` — 4 agent-wallet tests
  (incl. mocks). `test/PristineFuzz.t.sol` — fuzz properties.
  `test/PristineInvariant.t.sol` — stateful invariants.
  `test/PristineSymbolic.t.sol` — Halmos formal proofs (see VERIFICATION.md).
- `verification/halmos-output.txt` — raw output of the latest formal-proof
  runs (passes and solver timeouts alike).
- `script/Deploy.s.sol` — Sepolia deploy. `script/verify.sh` — the full
  in-house verification pipeline (forge test + halmos).

## Build & test

Requires Foundry. Dependencies are expected under `lib/` (not committed):

```sh
forge install OpenZeppelin/openzeppelin-contracts@v5.2.0
forge install foundry-rs/forge-std@v1.9.7
forge build
forge test
script/verify.sh   # everything, incl. formal proofs (needs: pip install halmos)
```

## Deploy (Sepolia only — the script hard-reverts on any other chain)

```sh
forge script script/Deploy.s.sol --rpc-url sepolia --broadcast --private-key <TESTNET-ONLY KEY>
```

The deployer key is a fresh, testnet-only key held outside this repository.
Never commit a key, and never use a key that has touched mainnet funds.
