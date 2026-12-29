"""Replay ordinary and Viem proofs, including a real policy rejection."""

import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

from test_evm import CLI, ROOT

sys.path.insert(0, str(ROOT / "scripts"))
import verify

if not __debug__:
    raise RuntimeError("tests require assertions")

EX = ROOT / "examples"
NATIVE = EX / "sdk/atomic.json"
BLOCKED = EX / "viem/anvil.json"
ALLOWED = EX / "viem/method-not-found.json"
VERIFY = [sys.executable, ROOT / "scripts/verify.py"]


def run(code, *cmd):
    p = subprocess.run(cmd, capture_output=True, timeout=120)
    assert p.returncode == code, (cmd, p.stdout[:600], p.stderr[:600])
    return p


def emit(root, name, source, mode, code):
    flags = [] if mode == "wallet" else ["--viem"]
    dest = root / (name + ".lean")
    p = run(code, CLI, *flags, "--certificate", dest, source)
    assert p.stdout == run(code, CLI, *flags, source).stdout
    report = json.loads(p.stdout)
    content = dest.read_bytes()
    assert source.read_bytes().hex().encode() in content
    assert b"theorem certified : sample.Evidence" in content
    result = run(0, *VERIFY, "--" + mode, source, dest)
    assert result.stdout.startswith(f"verified mode={mode} phase={report['phase']} ".encode())
    assert b"sorryAx" not in result.stdout
    run(2, CLI, *flags, "--certificate", dest, source)
    assert content == dest.read_bytes()
    drift = root / "Drift.json"
    drift.write_bytes(source.read_bytes() + b"\n")
    mismatch(mode, drift, dest)
    return dest, report


def mismatch(mode, source, cert):
    p = run(1, *VERIFY, "--" + mode, source, cert)
    assert p.stderr.strip() == b"certificate_mismatch", p


def kernel_reject(root, mode, source, cert, before, after):
    # Only edit our own fixed proof templates. Never compile a user's file.
    text = cert.read_bytes()
    assert text.count(before) == 1
    wrong = root / "Wrong.lean"
    wrong.write_bytes(text.replace(before, after))
    mismatch(mode, source, wrong)
    proof = run(1, "lake", "env", "lean", wrong)
    assert b"decide" in proof.stdout and b"false" in proof.stdout, proof.stdout[:500]


def altered_report(mode, source, cert, field, value):
    # Simulate a frontend which issues the proper proof but reports a different answer.
    original = subprocess.run

    def substitute(cmd, **kwargs):
        assert cmd[0] == verify.EXE, "mismatched output reached Lean"
        p = original(cmd, **kwargs)
        d = json.loads(p.stdout)
        assert json.dumps(d[field]) != json.dumps(value)
        d[field] = value
        p.stdout = json.dumps(d).encode()
        return p

    args = SimpleNamespace(mode=mode, recording=source, certificate=cert)
    error = io.StringIO()
    with patch.object(verify.subprocess, "run", substitute), contextlib.redirect_stderr(error):
        assert verify.verify(args) == 1
    assert error.getvalue().strip() == "projection_mismatch"


with tempfile.TemporaryDirectory(prefix="wallet-decisions-") as temp:
    root = Path(temp)
    assert json.loads(NATIVE.read_bytes()) == json.loads((EX / "evm/atomic.json").read_bytes())["trace"]
    native, d = emit(root, "Native", NATIVE, "wallet", 0)
    assert d["confirmed"] and len(d["transactionByCall"]) == 3
    assert len(set(d["transactionByCall"])) == 1
    for name in ("atomic", "fallback", "unknown-bundle", "rejected-upgrade",
                 "required-capability", "partial"):
        emit(root, name, EX / (name + ".json"), "wallet", 0)

    blocked, d = emit(root, "Blocked", BLOCKED, "viem", 1)
    assert d["executionMatches"] and not d["valid"] and d["reason"] == "serial_fallback"
    assert d["observedCommitted"] == [0, 2] and d["sdkStatus"] == 600
    allowed, d = emit(root, "Control", ALLOWED, "viem", 0)
    assert d["executionMatches"] and d["valid"] and d["observedCommitted"] == [0, 2]
    assert not d["confirmed"] and not d["transactionByCall"]
    mismatch("viem", BLOCKED, allowed)
    mismatch("viem", ALLOWED, blocked)
    mismatch("wallet", NATIVE, blocked)

    altered_report("wallet", NATIVE, native, "confirmed", 1)
    altered_report("wallet", NATIVE, native, "transactionByCall", [])
    altered_report("viem", BLOCKED, blocked, "valid", True)
    altered_report("viem", BLOCKED, blocked, "observedCommitted", [0, 1])
    altered_report("viem", BLOCKED, blocked, "reason", None)

    broken = root / "Broken.json"
    absent = root / "NotIssued.lean"
    for name in ("swapped-receipts", "unsafe-fallback"):
        run(1, CLI, "--certificate", absent, EX / (name + ".json"))
        assert not absent.exists()

    # The two identical requests at slots 0 and 2 have different hashes.
    forged = json.loads(BLOCKED.read_bytes())
    rows = forged["fallback"]["transactions"]
    rows[0], rows[2] = rows[2], rows[0]
    broken.write_text(json.dumps(forged))
    p = run(1, CLI, "--viem", "--certificate", absent, broken)
    assert json.loads(p.stdout)["reason"] == "serial_hashes"
    assert not absent.exists()
    mismatch("viem", broken, blocked)

    # The same SDK and mined effects with a different retry cause require
    # a different policy proof. Updating only the raw-byte comment fails.
    forged = json.loads(BLOCKED.read_bytes())
    forged["send"]["response"]["error"] = {"code": -32601, "message": "Method not found"}
    broken.write_text(json.dumps(forged))
    assert json.loads(run(0, CLI, "--viem", broken).stdout)["valid"]
    graft = root / "Graft.lean"
    graft.write_bytes(blocked.read_bytes().replace(BLOCKED.read_bytes().hex().encode(),
                                                  broken.read_bytes().hex().encode()))
    mismatch("viem", broken, graft)

    # An arbitrary extension name stays data, even when it looks like code.
    sentinel = root / "Executed"
    payload = f'#eval IO.FS.writeFile "{sentinel}" "executed"'
    doc = json.loads(NATIVE.read_bytes())
    doc["send"]["request"]["params"][0]["capabilities"] = {"测试\n" + payload: {"optional": True}}
    broken.write_text(json.dumps(doc))
    extra, _ = emit(root, "Metadata", broken, "wallet", 0)
    assert payload.encode() not in extra.read_bytes()
    for mode, path, cert in [("wallet", NATIVE, native), ("viem", BLOCKED, blocked)]:
        graft.write_bytes(cert.read_bytes() + (payload + "\n").encode())
        mismatch(mode, path, graft)
        # Change a discarded request ID without changing the typed model.
        same = json.loads(path.read_bytes())
        same["send"]["request"]["id"] = same["send"]["response"]["id"] = 999
        broken.write_text(json.dumps(same))
        mismatch(mode, broken, cert)
    assert not sentinel.exists()

    kernel_reject(root, "wallet", NATIVE, native, b"Trace.Decision.mk true true",
                  b"Trace.Decision.mk true false")
    kernel_reject(root, "viem", BLOCKED, blocked, b"sample.valid = false", b"sample.valid = true")
    kernel_reject(root, "viem", BLOCKED, blocked, b"[] [0, 2] (some", b"[] [0, 1] (some")
    print("Verified 8 wallet decisions and both Viem policies, including rejection and tamper tests")
