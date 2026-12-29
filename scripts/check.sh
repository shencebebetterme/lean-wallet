#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LEAN_NUM_THREADS="${LEAN_NUM_THREADS:-4}"
export OPENBLAS_NUM_THREADS="${OPENBLAS_NUM_THREADS:-1}"
export OMP_NUM_THREADS="${OMP_NUM_THREADS:-1}"
export PYTHONOPTIMIZE=0
lake build
lake env lean -DwarningAsError=true tests/Examples.lean
lake env lean -DwarningAsError=true tests/Audit.lean
lake env leanchecker Wallet Main
lake env leanchecker DeliveryMain
python3 tests/test_cli.py
python3 tests/test_evm.py
python3 tests/test_viem_evm.py
python3 tests/test_certificates.py
python3 tests/test_decisions.py
python3 -S tests/test_delivery.py
