#!/usr/bin/env bash
# Pristine — in-house verification pipeline. Nobody hired; everything here is
# re-runnable by anyone with Foundry + Halmos installed:
#
#   pip install halmos        # open-source symbolic checker (Foundry-native)
#   script/verify.sh          # unit + fuzz + invariant + formal proofs
#
# Layer 1: forge test — unit tests, property fuzz tests, stateful invariants.
# Layer 2: halmos     — symbolic proofs of the properties in VERIFICATION.md
#                       (test/PristineSymbolic.t.sol, check_* functions).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"

echo "== Layer 1: forge test (unit + fuzz + invariant) =="
forge test

echo "== Layer 2: halmos (formal property proofs) =="
HALMOS="${HALMOS:-halmos}"
if ! command -v "$HALMOS" >/dev/null 2>&1; then
    echo "halmos not found. Install the open-source prover:  pip install halmos" >&2
    exit 1
fi
"$HALMOS" --contract PristineSymbolicTest \
    --solver-timeout-assertion 300000 \
    --solver-timeout-branching 60000

echo "== All verification layers passed =="
