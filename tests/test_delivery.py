"""Offline reorg observations, independent counter replay and certificate controls."""
import copy
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

if not __debug__:
    raise RuntimeError("tests require assertions")

if sys.argv[1:] not in ([], ["--all-proofs"]):
    raise SystemExit("usage: python3 -S tests/test_delivery.py [--all-proofs]")
ALL_PROOFS = len(sys.argv) > 1

ROOT = Path(__file__).resolve().parents[1]
CLI = (sys.executable, "-S", str(ROOT / "scripts/delivery.py"))
SAMPLES = ROOT / "examples/delivery"
NAMES = ("reincluded", "repriced", "redirected")
POSITION = ("transactionHash", "transactionIndex", "blockHash", "blockNumber")
TOPIC = "0x47357acf7cd02d7a69ba4d681fead1ba8015768d36e56cdd2340d1cc0a148d64"


def run(status, *cmd, stdin=None):
    result = subprocess.run(cmd, input=stdin, cwd=ROOT, capture_output=True, timeout=160)
    assert result.returncode == status, (cmd, result.stdout[:600], result.stderr[:600])
    assert not result.stderr, result.stderr[:600]
    return result.stdout


def check(status, path, *args):
    return json.loads(run(status, *CLI, path, *args))


def word(n):
    return f"0x{n:064x}"


def point(receipt):
    return {k: receipt[k] for k in POSITION}


def units(state):
    return {int(c["item"], 16): int(c["units"], 16) for c in state["credits"]}


def independent_branch(trace, blocks):
    """Replay decoded logs into a dictionary and rebuild ABI bytes from them."""
    parent = trace["anchor"]
    ledger = units(parent["state"])
    nonce = int(parent["state"]["nonce"], 16)
    seen = []
    for block in blocks:
        assert block["parentHash"] == parent["hash"]
        assert int(block["number"], 16) == int(parent["number"], 16) + 1
        for i, (txid, pair) in enumerate(zip(block["transactions"], block["rows"], strict=True)):
            tx, receipt = pair["transaction"], pair["receipt"]
            location = dict(transactionHash=txid, transactionIndex=hex(i),
                            blockHash=block["hash"], blockNumber=block["number"])
            assert point(receipt) == location
            assert tx["hash"] == txid and all(tx[k] == location[k] for k in POSITION[1:])
            assert tx["nonce"] == hex(nonce) and receipt["status"] == "0x1"
            assert tx["from"] == receipt["from"] == trace["from"]
            assert tx["to"] == receipt["to"] == trace["to"]
            log, = receipt["logs"]
            signature, sender, item = log["topics"]
            assert signature == TOPIC and sender == word(int(trace["from"], 16))
            assert point(log) == location and log["logIndex"] == hex(i) and not log["removed"]
            assert log["address"] == trace["to"]
            assert tx["input"] == "0x7b8ac66b" + item[2:] + log["data"][2:]
            key, amount = int(item, 16), int(log["data"], 16)
            ledger[key] += amount
            nonce += 1
            seen.append((location, (key, amount)))
        assert units(block["state"]) == ledger
        assert block["state"]["total"] == word(sum(ledger.values()))
        assert block["state"]["nonce"] == hex(nonce)
        parent = block
    return seen


def receipt_windows(trace, name):
    """Check the separate block and range endpoints against per-hash receipts."""
    for branch in ("removed", "adopted"):
        file = ROOT / "examples/windows" / f"{name}-{branch}.json"
        window = json.loads(file.read_bytes())
        blocks = trace[branch]
        assert window["chainId"] == trace["chainId"]
        assert window["query"] == {"fromBlock": blocks[0]["number"], "toBlock": blocks[-1]["number"]}
        events = []
        for frame, block in zip(window["blocks"], blocks, strict=True):
            for key in ("number", "hash", "parentHash", "transactions"):
                assert frame[key] == block[key]
            for receipt, row in zip(frame["receipts"], block["rows"], strict=True):
                assert receipt == {k: row["receipt"][k] for k in (*POSITION, "status", "logs")}
                events.extend(receipt["logs"])
        assert window["observed"] == events
        if branch == "adopted":
            assert [point(e) for e in events] == [wait["resolved"] for wait in trace["waits"]]
        actual = [(int(e["topics"][2], 16), int(e["data"], 16)) for e in events]
        requested = [(int(r["item"], 16), int(r["units"], 16)) for r in trace["requests"]]
        assert (actual != requested) == (branch == "adopted" and name == "redirected")


def observation(trace, name):
    assert trace["anchor"] == trace["rollback"]
    removed, adopted = trace["removed"], trace["adopted"]
    old = independent_branch(trace, removed)
    live = independent_branch(trace, adopted)
    assert trace["probes"] == [dict(hash=loc["transactionHash"], result=None) for loc, _ in old]
    original = [(int(c["item"], 16), int(c["units"], 16)) for c in trace["requests"]]
    assert [c for _, c in old] == original
    assert original[0] == original[2] and old[0][0]["transactionHash"] != old[2][0]["transactionHash"]
    old_head = int(removed[-1]["number"], 16)
    new_head = int(adopted[-1]["number"], 16)
    bad = name == "redirected"
    mismatch = [i for i, (_, actual) in enumerate(live) if actual != original[i]]
    assert mismatch == ([1] if bad else [])
    reasons, old_depths, cached, depths = [], [], [], []
    for (a, prior), (b, current), wait in zip(old, live, trace["waits"], strict=True):
        same = a["transactionHash"] == b["transactionHash"]
        assert a["blockHash"] != b["blockHash"]
        assert wait["requested"] == a["transactionHash"] and wait["status"] == "success"
        assert wait["resolved"] == b and wait["lookup"] == (b if same else None)
        reason = None if same else ("repriced" if prior == current else "replaced")
        assert wait["reason"] == reason
        reasons.append(reason)
        old_depths.append(old_head + 1 - int(a["blockNumber"], 16))
        cached.append(new_head + 1 - int(a["blockNumber"], 16))
        depths.append(new_head + 1 - int(b["blockNumber"], 16))
        assert cached[-1] == depths[-1] + 1
    assert min(depths) == trace["minimum"]
    assert reasons == [None, {"reincluded": None, "repriced": "repriced", "redirected": "replaced"}[name], None]
    return dict(valid=not bad, reason="replacement_input" if bad else None, slots=3,
                minimum=trace["minimum"], oldHead=old_head, newHead=new_head, oldDepths=old_depths,
                cachedDepths=cached, depths=depths, sdkReasons=reasons, successful=3,
                originalsFound=reasons.count(None), before="13", rollback="2", after="13",
                credits=[dict(item=str(k), units=str(v)) for k, v in units(adopted[-1]["state"]).items()],
                mismatch=1 if bad else None, expected=dict(item="9", units="3") if bad else None,
                actual=dict(item="8", units="3") if bad else None)


def mismatch(path, proof):
    before = proof.read_bytes()
    assert check(2, path, "--verify", proof)["error"] == "certificate mismatch"
    assert proof.read_bytes() == before


def proofs(work):
    issued = []
    marker = work / "executed"
    for name in NAMES:
        path = SAMPLES / (name + ".json")
        raw = path.read_bytes()
        trace = json.loads(raw)
        expected = observation(trace, name)
        receipt_windows(trace, name)
        code = int(not expected["valid"])
        proof = work / (name + ".lean")
        assert check(code, path) == expected
        assert check(code, path, "--write", proof) == expected
        source = proof.read_bytes()
        assert sha256(raw).hexdigest().encode() in source
        assert b"theorem metrics" in source
        if code:
            assert b"theorem rejected" in source and b"theorem notRecovered" in source
        else:
            assert b"Wallet.Delivery.sound checked" in source
        moved = work / path.name
        moved.write_bytes(raw)
        assert check(code, moved, "--verify", proof) == expected
        check(2, path, "--write", proof)
        assert proof.read_bytes() == source
        moved.write_bytes(raw + b"\n")
        alternate = work / ("Extra-" + name + ".lean")
        assert check(code, moved, "--write", alternate) == expected
        assert check(code, moved, "--verify", alternate) == expected
        assert source.splitlines()[1:] == alternate.read_bytes().splitlines()[1:]
        mismatch(moved, proof)
        mismatch(path, alternate)
        candidate = work / "Untrusted.lean"
        candidate.write_bytes(source[:-1])
        mismatch(path, candidate)
        candidate.write_bytes(source + f'\n#eval IO.FS.writeFile "{marker}" "ran"\n'.encode())
        mismatch(path, candidate)
        assert not marker.exists()
        issued.append((path, proof))
    for path, proof in issued:
        for other, candidate in issued:
            if path != other:
                mismatch(path, candidate)
    # Swapping only the digest cannot transplant the typed record.
    graft = work / "Graft.lean"
    graft.write_bytes(issued[0][1].read_bytes().replace(
        sha256(issued[0][0].read_bytes()).hexdigest().encode(),
        sha256(issued[1][0].read_bytes()).hexdigest().encode()))
    mismatch(issued[1][0], graft)


def typed_control(work):
    # Only the locally built issuer's private reconstruction enters Lean.
    raw = (SAMPLES / "reincluded.json").read_bytes()
    rebuilt = json.loads(run(0, ROOT / ".lake/build/bin/delivery", "--source", stdin=raw))["source"]
    file = work / "Stale.lean"
    file.write_text(rebuilt + """
namespace DeliveryReplay
open Wallet.Delivery
example : (receiptEvents sample.adopted).map Event.delivery = sample.requests :=
  (receipt_projection checked).2.1
example : (receiptEvents sample.adopted).map Event.location = sample.waits.map Wait.resolved :=
  (receipt_projection checked).2.2.1

def stale := { sample with waits := sample.waits.modify 0 fun w =>
    { w with resolved := (rows sample.removed)[0].location } }
example : stale.waits.map (·.resolved.txHash) = sample.waits.map (·.resolved.txHash) :=
  by decide +kernel
example : ¬(check stale = true) := by decide +kernel
example : ¬Recovered stale := by
  intro h
  exact h.fresh stale.waits[0] (List.getElem_mem _) (rows stale.removed)[0] (List.getElem_mem _) rfl
end DeliveryReplay
""")
    out = run(0, "lake", "env", "lean", "--trust=0", "-s64000", "-DwarningAsError=true", file)
    assert b"sorryAx" not in out


def mutations(work):
    path = work / "Changed.json"
    base = json.loads((SAMPLES / "reincluded.json").read_bytes())
    stale = point(base["removed"][0]["rows"][0]["receipt"])
    zero = word(0)
    tx = "adopted.1.rows.0.transaction."
    receipt = "adopted.1.rows.0.receipt."
    event = receipt + "logs.0."
    edits = [
        ("minimum", 0, "profile"),
        ("anchor.state.credits.2.item", "0x7", "profile"),
        ("adopted.0.hash", base["removed"][0]["hash"], "fork"),
        ("adopted.0.parentHash", zero, "block_order"),
        ("adopted.2.number", "0x6", "block_order"),
        ("removed.1.transactions", [], "transaction_index"),
        ("adopted.2.rows", [], "transaction_index"),
        (tx + "transactionIndex", "0x1", "transaction_index"),
        (tx + "nonce", "0x4", "nonce_order"),
        (tx + "chainId", "0x1", "transaction"),
        (tx + "value", "0x1", "transaction"),
        (tx + "gasPrice", "0x1", "transaction"),
        (tx + "from", base["to"], "transaction"),
        (tx + "to", base["from"], "transaction"),
        (tx + "input", "0x" + "00" * 68, "transaction"),
        (receipt + "status", "0x0", "receipt_binding"),
        (receipt + "transactionHash", zero, "receipt_binding"),
        (receipt + "logs", [], "receipt_binding"),
        (event + "address", base["from"], "receipt_binding"),
        (event + "removed", True, "receipt_binding"),
        (event + "logIndex", "0x1", "receipt_binding"),
        (event + "topics.2", word(9), "receipt_binding"),
        (event + "data", word(5), "receipt_binding"),
        ("adopted.0.state.total", word(3), "counter_state"),
        ("adopted.2.state.nonce", "0x1", "counter_state"),
        ("removed.0.state.credits.0.units", word(10), "counter_state"),
        ("requests.1.units", "0x4", "original_input"),
        ("rollback.state.credits.0.units", word(0), "rollback"),
        ("probes.0.result", stale, "rollback"),
        ("probes.0.hash", zero, "rollback"),
        (tx + "gas", "0x40000", "hash_binding"),
        ("waits.0.resolved", stale, "sdk_refresh"),
        ("waits.2.status", "reverted", "sdk_refresh"),
        ("waits.1.lookup", None, "sdk_refresh"),
        ("waits.0.depth", base["waits"][0]["cachedDepth"], "sdk_refresh"),
        ("waits.1.cachedDepth", base["waits"][1]["depth"], "sdk_refresh"),
        ("waits.1.reason", "repriced", "sdk_refresh"),
        ("waits", base["waits"][:-1], "sdk_refresh"),
        ("minimum", 3, "confirmations"),
    ]
    invalid = [
        ("profile", "other"), ("unexpected", True), ("waits.0.reason", "cancelled"),
        ("waits.0.resolved", None), ("minimum", 33), ("minimum", -1), ("minimum", True),
        ("chainId", "0x01"), ("requests.1.units", "0x1" + "0" * 64),
        ("from", "0x11"), (event + "removed", 0), (receipt + "status", "0x2"),
        (tx + "input", "0x" + "00" * 69), ("anchor.state.total", "0x2"),
        ("waits", base["waits"] * 6), ("removed", base["removed"] * 9),
        ("requests.1.units", '#eval IO.println "not a term"'),
    ]
    cases = edits + [(k, v, None) for k, v in invalid]
    for number, (field, value, reason) in enumerate(cases):
        modified = copy.deepcopy(base)
        obj = modified
        *prefix, last = [int(k) if k.isdigit() else k for k in field.split(".")]
        for key in prefix:
            obj = obj[key]
        obj[last] = value
        path.write_text(json.dumps(modified))
        if reason:
            result = check(1, path)
            assert result["reason"] == reason, (field, result)
            if ALL_PROOFS:
                refusal = work / f"Refusal-{number}.lean"
                assert check(1, path, "--write", refusal) == result
                assert check(1, path, "--verify", refusal) == result
        else:
            assert "error" in check(2, path)
    original = (SAMPLES / "reincluded.json").read_bytes()
    for raw in [b"{", b"\xff", b" " * (512 * 1024 + 1), original.replace(b'{', b'{"minimum":2,', 1),
                original.replace(b'"minimum": 2', b'"minimum": 2.0')]:
        path.write_bytes(raw)
        dest = work / "Malformed.lean"
        assert "error" in check(2, path, "--write", dest)
        assert not dest.exists()
    # Cut the last empty block. Height-only counts for the old receipts
    # still meet the threshold, but the last new receipt is one block short.
    early = copy.deepcopy(base)
    assert early["adopted"].pop()["transactions"] == []
    for w in early["waits"]:
        for key in ("depth", "cachedDepth"):
            w[key] = hex(int(w[key], 16) - 1)
    path.write_text(json.dumps(early))
    refused = work / "Premature.lean"
    early_result = check(1, path, "--write", refused)
    assert check(1, path, "--verify", refused) == early_result
    assert early_result["reason"] == "confirmations"
    assert min(early_result["cachedDepths"]) == 2 and min(early_result["depths"]) == 1
    # A supported change outside the fixed example values.
    base["minimum"] = 1
    path.write_text(json.dumps(base))
    fresh = work / "Relaxed.lean"
    assert check(0, path, "--write", fresh)["minimum"] == 1
    assert check(0, path, "--verify", fresh)["minimum"] == 1
    print("Delivery controls:", len(edits) + 1, "invalid observations,", len(invalid) + 5, "malformed inputs")
    if ALL_PROOFS:
        print("Issued and verified every delivery refusal")


with TemporaryDirectory(prefix="wallet-delivery-test-") as folder:
    work = Path(folder)
    mutations(work)
    proofs(work)
    typed_control(work)
    print("Verified three Anvil delivery proofs, six crossed pairs, byte edits and typed stale receipt")
