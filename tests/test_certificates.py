"""Offline exact-byte and kernel regressions for native --evm captures."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from test_evm import CLI, SAMPLES, multicall

if not __debug__:
    raise RuntimeError("tests require assertions")

VERIFY = [sys.executable, "scripts/verify.py"]
ATOMIC = SAMPLES / "atomic.json"
INVALID = SAMPLES / "mismatch.json"


def run(code, *args):
    result = subprocess.run(args, capture_output=True, timeout=90)
    assert result.returncode == code, (args, result.stdout[:600], result.stderr[:600])
    return result


def mismatch(path, candidate):
    result = run(1, *VERIFY, path, candidate)
    assert result.stderr.strip() == b"certificate_mismatch", result


with tempfile.TemporaryDirectory(prefix="wallet-test-") as directory:
    root = Path(directory)
    fresh = root / "NotIssued.lean"
    run(1, CLI, "--evm", "--certificate", fresh, INVALID)
    run(2, CLI, "--certificate", fresh, ATOMIC)
    run(2, CLI, "--viem", "--certificate", fresh, ATOMIC)
    assert not fresh.exists()
    drift = root / "Drift.json"
    drift.write_bytes(ATOMIC.read_bytes() + b"\xff")
    run(2, CLI, "--evm", "--certificate", fresh, drift)
    assert not fresh.exists()

    for name in ("atomic", "reverted", "partial"):
        path = SAMPLES / (name + ".json")
        cert = root / (name + ".lean")
        issued = run(0, CLI, "--evm", "--certificate", cert, path)
        assert issued.stdout == run(0, CLI, "--evm", path).stdout
        source = cert.read_bytes()
        assert path.read_bytes().hex().encode() in source
        assert b"sample.valid = true" in source and b"Capture.evidence accepted" in source
        result = run(0, *VERIFY, path, cert)
        assert b"verified mode=evm" in result.stdout and b"sorryAx" not in result.stdout
        print(name, result.stdout.splitlines()[0].decode())
        run(2, CLI, "--evm", "--certificate", cert, path)
        assert cert.read_bytes() == source
        drift.write_bytes(path.read_bytes() + b"\n")
        mismatch(drift, cert)

    # Synthetic length stress. The previous release used a smaller recursion
    # budget. A proof that passed with that exact template remains replayable.
    medium = json.loads(ATOMIC.read_bytes())
    calls = medium["trace"]["send"]["request"]["params"][0]["calls"]
    tx = medium["execution"]["transactions"][0]
    calls[-1]["data"] += "00" * 256
    tx["transaction"]["input"] = tx["frame"]["input"] = multicall(calls)
    tx["frame"]["calls"][-1]["input"] = calls[-1]["data"]
    assert len(tx["transaction"]["input"]) == 1546
    drift.write_text(json.dumps(medium))
    current = root / "Extended.lean"
    run(0, CLI, "--evm", "--certificate", current, drift)
    source = current.read_bytes()
    assert source.count(b"maxRecDepth 65536") == 1
    legacy = root / "Legacy.lean"
    legacy.write_bytes(source.replace(b"maxRecDepth 65536", b"maxRecDepth 10000"))
    run(0, *VERIFY, drift, legacy)
    unknown = root / "Unknown.lean"
    unknown.write_bytes(source.replace(b"maxRecDepth 65536", b"maxRecDepth 10001"))
    mismatch(drift, unknown)

    cert = root / "atomic.lean"
    original = cert.read_bytes()
    mismatch(INVALID, cert)
    mismatch(ATOMIC, root / "partial.lean")
    # JSON-RPC IDs are checked by the adapter and then projected out. The
    # exact byte envelope must distinguish even this semantics-preserving edit.
    doc = json.loads(ATOMIC.read_bytes())
    doc["trace"]["send"]["request"]["id"] = doc["trace"]["send"]["response"]["id"] = 92
    drift.write_text(json.dumps(doc))
    assert run(0, CLI, "--evm", drift).stdout == run(0, CLI, "--evm", ATOMIC).stdout
    mismatch(drift, cert)
    # A changed transaction nonce and its new hex comment cannot be grafted
    # onto the old normalized capture, even though a single nonce is unconstrained.
    doc["execution"]["transactions"][0]["transaction"]["nonce"] = "0x99"
    drift.write_text(json.dumps(doc))
    run(0, CLI, "--evm", drift)
    graft = root / "Graft.lean"
    graft.write_bytes(original.replace(ATOMIC.read_bytes().hex().encode(), drift.read_bytes().hex().encode()))
    mismatch(drift, graft)

    # Non-hex metadata is rendered as numeric Unicode scalars. Only trusted
    # reconstructions may reach Lean, even with a valid-looking prefix.
    sentinel = root / "should-not-exist"
    payload = f'#eval IO.FS.writeFile "{sentinel}" "executed"'
    candidate = root / "Untrusted.lean"
    candidate.write_bytes(original + (payload + "\n").encode())
    mismatch(ATOMIC, candidate)
    assert not sentinel.exists()
    extra = root / "Extra.lean"
    key = "测试\n" + payload
    doc["trace"]["capabilities"]["response"]["result"]["0x0"] = {key: {"supported": True}}
    drift.write_text(json.dumps(doc))
    run(0, CLI, "--evm", "--certificate", extra, drift)
    assert payload.encode() not in extra.read_bytes()
    run(0, *VERIFY, drift, extra)
    assert not sentinel.exists()

    # Only alter our own local, fixed proof template for this kernel-only check.
    wrong = root / "WrongOwner.lean"
    old = b"sample.logOwners = [0, 0, 1, 1]"
    assert original.count(old) == 1
    wrong.write_bytes(original.replace(old, b"sample.logOwners = [0, 0, 1, 2]"))
    mismatch(ATOMIC, wrong)
    rejected = run(1, "lake", "env", "lean", wrong)
    assert b"decide" in rejected.stdout and b"false" in rejected.stdout, rejected.stdout[:600]
    # After a revert the last call has no frame, so only the reconstructed
    # Multicall envelope can detect this change to the unattempted suffix.
    path = SAMPLES / "reverted.json"
    reverted = json.loads(path.read_bytes())
    calls = reverted["trace"]["send"]["request"]["params"][0]["calls"]
    sent = reverted["execution"]["transactions"][0]["transaction"]["input"]
    assert sent == multicall(calls)
    last = calls[-1]["data"]
    assert last.endswith("0")
    calls[-1]["data"] = last[:-1] + "1"
    expected = multicall(calls)
    assert len(expected) == len(sent) and expected != sent
    old = json.dumps(last).encode()
    source = (root / "reverted.lean").read_bytes()
    assert source.count(old) == 1
    wrong = root / "WrongSuffix.lean"
    changed = source.replace(old, json.dumps(calls[-1]["data"]).encode())
    wrong.write_bytes(changed)
    mismatch(path, wrong)

    # Prove the changed capture invalid instead of relying on a failed rfl
    # over long strings. The independent encoder supplies two literals. Lean
    # checks both against the modified sample and proves their inequality.
    header, marker, _ = changed.partition(b"theorem accepted :")
    assert marker and header.count(b"def sample : Capture") == 1
    disproof = root / "SkippedCall.lean"
    disproof.write_bytes(header + f"""
theorem suffix_rejected : sample.valid ≠ true := by
  intro ok
  obtain ⟨tx, only, input⟩ := Capture.atomic_envelope ok rfl
  have sent : (sample.transactions.head?.map Transaction.input).getD "" = "{sent}" := rfl
  have expected : Abi.multicall sample.inputs = "{expected}" := rfl
  have different : "{sent}" ≠ "{expected}" := by simp
  rw [only] at sent
  exact different (sent.symm.trans (input.trans expected))
#print axioms suffix_rejected
""".encode())
    checked = run(0, "lake", "env", "lean", "--trust=0", "-DwarningAsError=true", disproof)
    axioms = re.search(rb"'suffix_rejected' depends on axioms: \[([^\]]*)\]", checked.stdout)
    assert axioms and set(axioms[1].split(b", ")) <= {b"propext", b"Classical.choice", b"Quot.sound"}
    print("Rejected altered bytes, evidence substitution, untrusted code, wrong owner and skipped input")
