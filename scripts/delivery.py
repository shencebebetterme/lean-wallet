#!/usr/bin/env python3
"""Check a local reorg capture. A verified refusal still exits 1."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
ISSUER = ROOT / ".lake/build/bin/delivery"
MAX_SOURCE = 512 * 1024
ALLOWED = {"propext", "Quot.sound", "Classical.choice"}


def kernel(source, valid):
    """Check only a private reconstruction, never a caller's Lean file."""
    with TemporaryDirectory(prefix="wallet-delivery-") as folder:
        path = Path(folder) / "Replay.lean"
        path.write_bytes(source)
        run = subprocess.run(
            ["lake", "env", "lean", "--trust=0", "-s64000", "-DwarningAsError=true", str(path)],
            cwd=ROOT, capture_output=True, timeout=120,
        )
    output = run.stdout.decode("utf-8", "replace")
    if run.returncode:
        raise ValueError("kernel rejected reconstruction")
    expected = {"result" if valid else "rejected", "metrics"}
    if b"theorem differentDelivery " in source:
        expected.add("notRecovered")
    audited = set()
    for line in output.splitlines():
        match = re.fullmatch(
            r"'DeliveryReplay\.(\w+)' (?:does not depend on any axioms|depends on axioms: \[([^\]]*)\])",
            line,
        )
        if not match or (match[2] and set(match[2].split(", ")) - ALLOWED):
            raise ValueError("unexpected kernel output or axiom")
        audited.add(match[1])
    if audited != expected:
        raise ValueError("incomplete kernel audit")


def check(args):
    with args.input.open("rb") as f:
        raw = f.read(MAX_SOURCE + 1)
    if len(raw) > MAX_SOURCE:
        raise ValueError("recording exceeds 512 KiB")
    raw.decode("utf-8")
    proof = args.write or args.verify
    command = [ISSUER, "--source"] if proof else [ISSUER]
    run = subprocess.run(command, input=raw, cwd=ROOT, capture_output=True, timeout=30)
    if run.returncode not in (0, 1, 2) or run.stderr:
        raise ValueError("local Lean issuer failed")
    report = json.loads(run.stdout)
    if run.returncode == 2:
        raise ValueError(report["error"])
    if report["valid"] is not (run.returncode == 0):
        raise ValueError("inconsistent decision")
    if proof:
        digest = hashlib.sha256(raw).hexdigest()
        source = (f"-- input-sha256 {digest}\n" + report.pop("source")).encode()
        if args.verify:
            with proof.open("rb") as f:
                if f.read(len(source) + 1) != source:
                    raise ValueError("certificate mismatch")
        kernel(source, report["valid"])
        if args.write:
            with proof.open("xb") as f:
                f.write(source)
    print(json.dumps(report, sort_keys=True))
    return run.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("input", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", type=Path, help="create a new kernel-checked proof, including refusals")
    mode.add_argument("--verify", type=Path, help="require exact certificate bytes before kernel replay")
    args = parser.parse_args()
    try:
        return check(args)
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as exc:
        print(json.dumps({"valid": False, "error": str(exc)}))
        return 2


if __name__ == "__main__":
    sys.exit(main())
