#!/usr/bin/env python3
"""Bind a wallet EVM certificate to its raw recording and check a private reconstruction."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / ".lake/build/bin/wallet"
STAGES = {100: "pending", 200: "confirmed", 400: "offchain", 500: "reverted", 600: "partialRevert"}


def obj(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON key")
    return result


def mk(ctor, *args):
    return "(" + ctor + ".mk " + " ".join(args) + ")"


def many(items, emit):
    if not isinstance(items, list):
        raise ValueError("expected array")
    return "[" + ", ".join(emit(item) for item in items) + "]"


def opt(item, emit):
    return "none" if item is None else "(some " + emit(item) + ")"


def flag(value):
    if type(value) is not bool:
        raise ValueError("expected boolean")
    return "true" if value else "false"


def count(value):
    if type(value) is not int or value < 0:
        raise ValueError("expected natural number")
    return str(value)


def qty(value):
    if not re.fullmatch(r"0x(?:0|[1-9a-fA-F][0-9a-fA-F]{0,63})", value):
        raise ValueError("malformed quantity")
    return str(int(value, 16))


def octets(value):
    if len(value) % 2 or not re.fullmatch(r"0x[0-9a-fA-F]*", value):
        raise ValueError("malformed bytes")
    return '"' + value.lower() + '"'


def extension(name):
    return "(String.ofList " + many(list(name), lambda c: f"(Char.ofNat {ord(c)})") + ")"


def event(e):
    return mk("EventLog", octets(e["address"]), octets(e["data"]), many(e["topics"], octets))


def receipt(r):
    return mk("Receipt", many(r["logs"], event), flag(r["status"] == "0x1"),
              octets(r["blockHash"]), qty(r["blockNumber"]), qty(r["gasUsed"]),
              octets(r["transactionHash"]))


def inclusion(row):
    return mk("Inclusion", receipt(row["receipt"]), qty(row["transactionIndex"]),
              many(row["callIndices"], count))


def report(row):
    query, = row["request"]["params"]
    r = row["response"]["result"]
    return mk("Report", octets(query), octets(r["id"]), qty(r["chainId"]), flag(r["atomic"]),
              "Wallet.Stage." + STAGES[r["status"]], many(r.get("receipts", []), receipt))


def call(c):
    if c.get("capabilities"):
        raise ValueError("the EVM profile excludes requested extensions")
    payload = mk("Payload", opt(c.get("to"), octets), opt(c.get("data"), octets),
                 opt(c.get("value"), qty))
    return mk("Call", payload, "[]")


def trace(t):
    b, = t["send"]["request"]["params"]
    evidence = t["evidence"]
    if (evidence["upgrade"] != "idle" or b.get("capabilities") or "fallback" in t):
        raise ValueError("expected a native EVM trace")
    table = t["capabilities"]["response"]["result"]
    selected, = [cfg for key, cfg in table.items() if qty(key) == qty(b["chainId"])]
    mode = {"supported": "Wallet.Atomic.supported",
            "unsupported": "Wallet.Atomic.unsupported"}[selected["atomic"]["status"]]
    names = [name for key in sorted(table, reverse=True) if qty(key) in ("0", qty(b["chainId"]))
             for name in sorted(table[key], reverse=True)
             if name != "atomic" and table[key][name]["supported"]]
    context = mk("Context", mk("Discovery", "true", mode, many(names, extension)),
                 "Wallet.Upgrade.idle", many(evidence["priorIds"], octets),
                 flag(t.get("allowFallback", False)))
    batch = mk("Batch", qty(b["chainId"]), octets(b["from"]), opt(b["id"], octets),
               flag(b["atomicRequired"]), "[]", many(b["calls"], call))
    reply = "(Wallet.Reply.accepted " + octets(t["send"]["response"]["result"]["id"]) + ")"
    return mk("Trace", context, batch, reply, many(t["polls"], report), "none",
              many(evidence["journal"], inclusion), "none")


def position(p, key="transactionHash"):
    return mk("Position", octets(p["blockHash"]), qty(p["blockNumber"]),
              octets(p[key]), qty(p["transactionIndex"]))


def mined_log(e):
    return mk("MinedLog", event(e), position(e), qty(e["logIndex"]), flag(e["removed"]))


def mined_receipt(r):
    return mk("MinedReceipt", position(r), octets(r["from"]), octets(r["to"]),
              flag(r["status"] == "0x1"), qty(r["gasUsed"]), qty(r["cumulativeGasUsed"]),
              qty(r["effectiveGasPrice"]), many(r["logs"], mined_log))


def frame_log(e):
    return mk("FrameLog", event(e), qty(e["position"]), qty(e["index"]))


def frame(f):
    kind = {"CALL": "Kind.call", "DELEGATECALL": "Kind.delegate"}[f["type"]]
    return mk("Frame", kind, octets(f["from"]), octets(f["to"]), octets(f["input"]),
              qty(f["value"]), flag("error" not in f), many(f["logs"], frame_log))


def action(a):
    return mk("Action", frame(a), many(a["calls"], frame))


def transaction(row):
    t, f = row["transaction"], row["frame"]
    return mk("Transaction", position(t, "hash"), qty(t["chainId"]), octets(t["from"]),
              octets(t["to"]), octets(t["input"]), qty(t["value"]), qty(t["gasPrice"]),
              qty(t["nonce"]), mined_receipt(row["receipt"]), frame(f), qty(f["gasUsed"]),
              many(f["calls"], action))


def multicall(inputs):
    """Encode bytes[] directly, including any suffix after an early revert."""
    def word(n):
        return n.to_bytes(32, "big")

    head, tail = bytearray(), bytearray()
    for data in inputs:
        head.extend(word(32 * len(inputs) + len(tail)))
        tail.extend(word(len(data)) + data + bytes(-len(data) % 32))
    return bytes.fromhex("ac9650d8") + word(32) + word(len(inputs)) + head + tail


def outcome(batch, rows):
    atomic = batch["atomicRequired"]
    inputs = [bytes.fromhex(c["data"][2:]) for c in batch["calls"]]
    actual = [bytes.fromhex(row["transaction"]["input"][2:]) for row in rows]
    if actual != ([multicall(inputs)] if atomic else inputs):
        raise ValueError("calldata projection mismatch")
    attempted, committed, owners, hashes = [], [], [], []
    totals = 0
    for row in rows:
        r, root = row["receipt"], row["frame"]
        totals += int(r["gasUsed"], 16)
        if (int(r["gasUsed"], 16) < 21000 or int(r["cumulativeGasUsed"], 16) != totals
                or int(root["gasUsed"], 16) != totals):
            raise ValueError("invalid gas projection")
        logs = []
        for op in root["calls"] if atomic else [root]:
            slot = len(attempted)
            attempted.append(slot)
            if bytes.fromhex(op["input"][2:]) != inputs[slot]:
                raise ValueError("incorrect frame slot")
            if r["status"] == "0x1":
                committed.append(slot)
                hashes.append(r["transactionHash"].lower())
                start = len(logs)
                # The frame position is the number of completed child calls.
                for pos in range(len(op["calls"]) + 1):
                    if pos:
                        logs.extend(op["calls"][pos - 1]["logs"])
                    logs.extend(e for e in op["logs"] if int(e["position"], 16) == pos)
                owners.extend([slot] * (len(logs) - start))
        if (list(map(event, logs)) != list(map(event, r["logs"]))
                or [int(l["index"], 16) for l in logs] != list(range(len(logs)))):
            raise ValueError("frame events disagree with receipt")
    confirmed = len(committed) == len(inputs)
    return dict(attempted=attempted, committed=committed, skipped=list(range(len(attempted), len(inputs))),
                logOwners=owners, confirmed=confirmed, transactionByCall=hashes if confirmed else [])


def project(raw):
    doc = json.loads(raw.decode("utf-8"), object_pairs_hook=obj)
    rows = doc["execution"]["transactions"]
    batch, = doc["trace"]["send"]["request"]["params"]
    sample = mk("Capture", trace(doc["trace"]), many(rows, transaction))
    out = outcome(batch, rows)
    hashes = many(out["transactionByCall"], lambda value: opt(value, octets))
    source = (
        "import Wallet.Evidence\nopen Wallet Wallet.Evm\n"
        "set_option maxRecDepth 10000\nset_option maxHeartbeats 4000000\n"
        f"-- json-utf8-hex {raw.hex()}\n"
        f"def sample : Capture := {sample}\n"
        "theorem accepted : sample.valid = true := by\n"
        "  apply Capture.valid_iff.mpr\n"
        "  refine ⟨by decide +kernel, by decide +kernel, by decide +kernel, ?_, ?_,\n"
        "    by decide +kernel, by decide +kernel, by rfl⟩\n"
        "  · simp only [Capture.binding, sample, List.all_cons, List.all_nil, Bool.and_eq_true,\n"
        "      Transaction.bound, decide_eq_true_eq, and_true]\n"
        "    repeat' first | rfl | apply And.intro | decide +kernel\n"
        "  · exact Capture.envelope_of (by rfl)\n"
        "theorem certified : sample.Evidence ∧\n"
        f"    sample.attempted = {many(out['attempted'], count)} ∧ sample.committed = {many(out['committed'], count)} ∧\n"
        f"    sample.skipped = {many(out['skipped'], count)} ∧ sample.logOwners = {many(out['logOwners'], count)} ∧\n"
        f"    sample.confirmed = {flag(out['confirmed'])} ∧ sample.trace.transactionByCall = {hashes} := by\n"
        "  refine ⟨Capture.evidence accepted, ?_⟩\n"
        "  simp only [Capture.confirmed, Trace.transactionByCall, Trace.confirmed, accepted, Capture.trace_valid accepted]\n"
        "  decide +kernel\n#print axioms certified\n"
    )
    return source.encode(), out


def verify(args):
    raw = args.recording.read_bytes()
    supplied = args.certificate.read_bytes()
    with tempfile.TemporaryDirectory(prefix="wallet-proof-") as temp:
        snapshot = Path(temp) / "Raw.json"
        generated = Path(temp) / "Generated.lean"
        snapshot.write_bytes(raw)
        result = subprocess.run([EXE, "--evm", "--certificate", generated, snapshot],
                                cwd=ROOT, capture_output=True)
        if result.returncode == 2:
            print("invalid_recording", result.stdout.decode(errors="replace").strip(), file=sys.stderr)
            return 2
        if result.returncode or supplied != generated.read_bytes():
            print("certificate_mismatch", file=sys.stderr)
            return 1
        source, out = project(raw)
        report = json.loads(result.stdout)
        if supplied != source or not report["valid"] or any(report[k] != v for k, v in out.items()):
            print("projection_mismatch", file=sys.stderr)
            return 1
        # Compile only our own reconstruction. No user-supplied path is given to Lean.
        private = Path(temp) / "Verified.lean"
        private.write_bytes(source)
        proof = subprocess.run(["lake", "env", "lean", "-DwarningAsError=true", private],
                               cwd=ROOT, text=True, capture_output=True)
        axioms = re.search(r"'certified' depends on axioms: \[([^\]]*)\]", proof.stdout)
        if (proof.returncode or not axioms or
                set(axioms[1].split(", ")) - {"propext", "Classical.choice", "Quot.sound"}):
            print("kernel_rejected", proof.stdout, proof.stderr, file=sys.stderr)
            return 1
        print(f"verified mode=evm phase={report['phase']} bytes={len(raw)}")
        print(proof.stdout.strip())
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("recording", type=Path)
    parser.add_argument("certificate", type=Path)
    try:
        return verify(parser.parse_args())
    except (OSError, ValueError, TypeError, KeyError, IndexError, RecursionError) as exc:
        print(f"verification_error {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
