#!/usr/bin/env python3
"""Bind a wallet, EVM or Viem certificate to its raw recording and check a private reconstruction."""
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


def signed(value):
    if type(value) is not int:
        raise ValueError("expected integer")
    return f"({value})"


def payload(c):
    return mk("Payload", opt(c.get("to"), octets), opt(c.get("data"), octets),
              opt(c.get("value"), qty))


def wants(body):
    items = body.get("capabilities", {})
    return many(sorted(items), lambda k: mk("Capability", extension(k), flag(items[k].get("optional", False))))


def batch(b):
    def call(c):
        return mk("Call", payload(c), wants(c))

    return mk("Batch", qty(b["chainId"]), octets(b["from"]), opt(b.get("id"), octets),
              flag(b["atomicRequired"]), wants(b), many(b["calls"], call))


def serial(record):
    if "fallback" not in record:
        return None, []
    plan = record["fallback"]
    chain = qty(plan["network"]["response"]["result"])
    hashes, sent = [], []
    for pair in plan["transactions"]:
        tx, = pair["request"]["params"]
        if "chainId" in tx and qty(tx["chainId"]) != chain:
            raise ValueError("wrong serial chain")
        sent.append(mk("Tx", octets(tx["from"]), payload(tx)))
        hashes.append(pair["response"]["result"].lower())
    if len(set(hashes)) != len(hashes):
        raise ValueError("repeated serial hash")
    return mk("Fallback", chain, "[" + ", ".join(sent) + "]"), hashes


def discovery(response, chain):
    table = response.get("result", {})
    selected = [item for key, item in table.items() if qty(key) == qty(chain)]
    label = selected[0].get("atomic", {}).get("status", "absent") if selected else "absent"
    if label not in ("absent", "supported", "unsupported", "ready"):
        raise ValueError("unknown atomic mode")
    names = [name for key in sorted(table, reverse=True) if qty(key) in ("0", qty(chain))
             for name in sorted(table[key], reverse=True)
             if name != "atomic" and table[key][name]["supported"]]
    return mk("Discovery", flag(bool(selected)), "Wallet.Atomic." + label, many(names, extension)), label


def trace(t):
    """Reproject all typed recording fields and derive the ordinary CLI verdict."""
    b, = t["send"]["request"]["params"]
    e = t["evidence"]
    found, mode = discovery(t["capabilities"]["response"], b["chainId"])
    upgrade = e["upgrade"]
    if upgrade not in ("idle", "completed", "declined"):
        raise ValueError("unknown upgrade")
    allow = t.get("allowFallback", False)
    context = mk("Context", found, "Wallet.Upgrade." + upgrade, many(e["priorIds"], octets), flag(allow))
    plan, hashes = serial(t)
    send = t["send"].get("response", {})
    code = send.get("error", {}).get("code")
    lookup = None
    polls = []
    for pair in t["polls"]:
        if "error" in pair["response"]:
            lookup = pair["response"]["error"]["code"]
        else:
            polls.append(pair)
    if t["send"].get("timeout"):
        reply = "Wallet.Reply.timeout"
        phase = "timeout"
    elif code is not None:
        reply = "(Wallet.Reply.fault " + signed(code) + ")"
        phase = "serial_submitted" if plan is not None else "rpc_error"
    else:
        reply = "(Wallet.Reply.accepted " + octets(send["result"]["id"]) + ")"
        phase = "submitted"
        if polls:
            stage = polls[-1]["response"]["result"]["status"]
            phase = {100: "pending", 200: "confirmed", 400: "offchain_failure",
                     500: "reverted", 600: "partial_revert"}[stage]
        if lookup is not None:
            phase = "lookup_error"
    sample = mk("Trace", context, batch(b), reply, many(polls, report), opt(lookup, signed),
                many(e["journal"], inclusion), "none" if plan is None else "(some " + plan + ")")
    features = [cfg for item in [b, *b["calls"]] for cfg in item.get("capabilities", {}).values()]
    eligible = (code in (-32601, 4200) and allow and not b["atomicRequired"] and upgrade == "idle"
                and b.get("id") not in e["priorIds"] and all(c.get("optional", False) for c in features))
    fallback = "observed" if plan is not None else "eligible" if eligible else "blocked"
    confirmed = phase == "confirmed"
    assigned = []
    if confirmed:
        receipts = []
        for row in e["journal"]:
            r = row["receipt"]
            if r["status"] != "0x1":
                raise ValueError("reverted receipt on a confirmed call")
            receipts.append(receipt(r))
            for slot in row["callIndices"]:
                if slot != len(assigned):
                    raise ValueError("incorrect call slot")
                assigned.append(r["transactionHash"].lower())
        if (len(assigned) != len(b["calls"]) or
                receipts != list(map(receipt, polls[-1]["response"]["result"]["receipts"]))):
            raise ValueError("confirmation disagrees with journal")
    result = dict(valid=True, confirmed=confirmed, phase=phase, fallback=fallback,
                  rpcError=lookup if code is None else code, atomicCapability=mode, calls=len(b["calls"]),
                  polls=len(polls), receipts=len(e["journal"]), transactionByCall=assigned, reason=None)
    return sample, hashes, result


def project_wallet(raw, doc):
    typed, hashes, d = trace(doc)
    sample = mk("Recording", typed, many(hashes, octets))
    decision = mk("Trace.Decision", flag(d["valid"]), flag(d["confirmed"]),
                  json.dumps(d["phase"]), json.dumps(d["fallback"]), opt(d["rpcError"], signed),
                  "Wallet.Atomic." + d["atomicCapability"], count(d["calls"]), count(d["polls"]),
                  count(d["receipts"]), many(d["transactionByCall"], lambda h: opt(h, octets)), "none")
    source = (
        "import Wallet.Recording\nopen Wallet\n"
        "set_option maxRecDepth 10000\nset_option maxHeartbeats 4000000\n"
        f"-- json-utf8-hex {raw.hex()}\n"
        f"def sample : Recording := {sample}\n"
        "theorem accepted : sample.valid = true := by decide +kernel\n"
        "theorem certified : sample.Evidence ∧ sample.trace.decision =\n"
        f"    {decision} := by\n"
        "  exact ⟨Recording.evidence accepted, by decide +kernel⟩\n#print axioms certified\n"
    )
    return source.encode(), d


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


def project_evm(raw, doc):
    rows = doc["execution"]["transactions"]
    batch, = doc["trace"]["send"]["request"]["params"]
    typed, _, ordinary = trace(doc["trace"])
    sample = mk("Capture", typed, many(rows, transaction))
    out = outcome(batch, rows)
    if any(ordinary[k] != out[k] for k in ("confirmed", "transactionByCall")):
        raise ValueError("wallet and execution disagree")
    out.update(ordinary)
    hashes = many(out["transactionByCall"], lambda value: opt(value, octets))
    depth = 65536 if any(len(r["transaction"]["input"]) > 1536 for r in rows) else 10000
    source = (
        "import Wallet.Evidence\nopen Wallet Wallet.Evm\n"
        f"set_option maxRecDepth {depth}\nset_option maxHeartbeats 4000000\n"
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


def sdk_report(r):
    def row(item):
        ok = {"success": True, "reverted": False}[item["status"]]
        return "(" + octets(item["transactionHash"]) + ", " + flag(ok) + ")"

    return mk("SdkReport", count(r["chainId"]), flag(r["atomic"]), extension(r["status"]),
              count(r["statusCode"]), many(r["receipts"], row))


def project_viem(raw, doc):
    b, = doc["send"]["request"]["params"]
    error = doc["send"]["response"]["error"]
    code = error["code"]
    if code not in (-32601, -32602) or not doc["allowFallback"] or b["atomicRequired"]:
        raise ValueError("unsupported retry profile")
    plan, hashes = serial(doc)
    rows = doc["execution"]["transactions"]
    sdk = doc["sdk"]
    sample = mk("FallbackRun", batch(b), signed(code), extension(error["message"]),
                flag(doc["allowFallback"]), plan, many(hashes, octets), octets(sdk["id"]),
                sdk_report(sdk["pending"]), sdk_report(sdk["final"]), many(rows, transaction))
    if (hashes != [r["transaction"]["hash"].lower() for r in rows] or
            hashes != [r["receipt"]["transactionHash"].lower() for r in rows]):
        raise ValueError("submitted and mined transaction order differ")
    chain = int(b["chainId"], 16)
    actual_id = b"".join(bytes.fromhex(h[2:]) for h in hashes)
    actual_id += chain.to_bytes(32, "big") + bytes.fromhex("5792" * 16)
    if sdk["id"].lower() != "0x" + actual_id.hex():
        raise ValueError("synthetic ID mismatch")
    # Derive the SDK report from the mined evidence, independently of the
    # retry policy and the status label in the input transcript.
    committed = outcome(b, rows)["committed"]
    status = 200 if len(committed) == len(rows) else 600 if committed else 500
    actual = dict(chainId=chain, atomic=False, statusCode=status,
                  status="success" if status == 200 else "failure",
                  receipts=[dict(transactionHash=h, status="success" if i in committed else "reverted")
                            for i, h in enumerate(hashes)])
    pending = dict(chainId=chain, atomic=False, statusCode=100, status="pending", receipts=[])
    if (sdk_report(sdk["final"]) != sdk_report(actual) or
            sdk_report(sdk["pending"]) != sdk_report(pending)):
        raise ValueError("SDK report mismatch")
    allowed = code == -32601
    phase = "serial_submitted" if allowed else "fallback_blocked"
    fallback = "observed" if allowed else "blocked"
    reason = None if allowed else "serial_fallback"
    decision = mk("FallbackRun.Decision", flag(allowed), "false", "true", signed(code), count(status),
                  json.dumps(phase), json.dumps(fallback), "[]", many(committed, count),
                  opt(reason, json.dumps))
    out = dict(valid=allowed, confirmed=False, executionMatches=True, rpcError=code, sdkStatus=status,
               phase=phase, fallback=fallback, transactionByCall=[], observedCommitted=committed,
               reason=reason)
    source = (
        "import Wallet.Retry\nopen Wallet Wallet.Evm\n"
        "set_option maxRecDepth 10000\nset_option maxHeartbeats 4000000\n"
        f"-- json-utf8-hex {raw.hex()}\n"
        f"def sample : FallbackRun := {sample}\n"
        "theorem executed : sample.executionMatches = true := by decide +kernel\n"
        f"theorem policy : sample.valid = {flag(allowed)} := by\n"
        "  rw [Bool.eq_iff_iff, FallbackRun.policy_iff executed]\n"
        "  decide +kernel\n"
        "theorem certified : sample.Evidence ∧ sample.decision =\n"
        f"    {decision} := by\n"
        "  refine ⟨FallbackRun.evidence executed, ?_⟩\n"
        "  simp only [FallbackRun.decision, policy, executed, Trace.transactionByCall,\n"
        "    FallbackRun.no_native_confirmation]\n"
        "  decide +kernel\n#print axioms certified\n"
    )
    return source.encode(), out


def project(raw, mode="evm"):
    doc = json.loads(raw.decode("utf-8"), object_pairs_hook=obj)
    return {"wallet": project_wallet, "viem": project_viem, "evm": project_evm}[mode](raw, doc)


def compatible_template(mode, candidate, rebuilt):
    """The first EVM release used a fixed recursion budget on all inputs.
    Reconstruct that exact version on request. Only constants are substituted
    and the original budget must still suffice for the kernel check.
    """
    header = b"import Wallet.Evidence\nopen Wallet Wallet.Evm\nset_option maxRecDepth "
    old, current = header + b"10000\n", header + b"65536\n"
    if mode == "evm" and rebuilt.startswith(current) and candidate.startswith(old):
        return old + rebuilt[len(current):]
    return rebuilt


def verify(args):
    raw = args.recording.read_bytes()
    supplied = args.certificate.read_bytes()
    with tempfile.TemporaryDirectory(prefix="wallet-proof-") as temp:
        snapshot = Path(temp) / "Raw.json"
        generated = Path(temp) / "Generated.lean"
        snapshot.write_bytes(raw)
        options = [] if args.mode == "wallet" else ["--" + args.mode]
        result = subprocess.run([EXE, *options, "--certificate", generated, snapshot],
                                cwd=ROOT, capture_output=True)
        if result.returncode == 2:
            print("invalid_recording", result.stdout.decode(errors="replace").strip(), file=sys.stderr)
            return 2
        if (not generated.is_file() or
                supplied != compatible_template(args.mode, supplied, generated.read_bytes())):
            print("certificate_mismatch", file=sys.stderr)
            return 1
        source, out = project(raw, args.mode)
        source = compatible_template(args.mode, supplied, source)
        report = json.loads(result.stdout, object_pairs_hook=obj)
        # Serial retries rejected by policy still produce a proof of rejection.
        # Compare the complete typed verdict, including booleans versus numbers.
        if (supplied != source or result.returncode != int(not out["valid"]) or
                json.dumps(report, sort_keys=True) != json.dumps(out, sort_keys=True)):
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
        print(f"verified mode={args.mode} phase={report['phase']} bytes={len(raw)}")
        print(proof.stdout.strip())
        return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    for mode in ("wallet", "viem", "evm"):
        modes.add_argument("--" + mode, dest="mode", action="store_const", const=mode)
    parser.set_defaults(mode="evm")
    parser.add_argument("recording", type=Path)
    parser.add_argument("certificate", type=Path)
    try:
        return verify(parser.parse_args())
    except (OSError, ValueError, TypeError, KeyError, IndexError, RecursionError) as exc:
        print(f"verification_error {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
