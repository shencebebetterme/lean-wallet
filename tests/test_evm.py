"""Replay projected Anvil recordings and reject inconsistent evidence offline."""

from copy import deepcopy
from itertools import islice
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / ".lake/build/bin/wallet"
SAMPLES = ROOT / "examples/evm"
EXPECTED = {
    "atomic": ("confirmed", [0, 1, 2], [0, 1, 2], [], [0, 0, 1, 1]),
    "reverted": ("reverted", [0, 1], [], [2], []),
    "partial": ("partial_revert", [0, 1, 2], [0, 2], [], [0, 0, 2, 2]),
    "mismatch": ("invalid", [], [], [], []),
}
EXAMPLES = {name: json.loads((SAMPLES / (name + ".json")).read_text()) for name in EXPECTED}
ADDRESS = "0x" + "cc" * 20
HASH = "0x" + "dd" * 32


def unhex(s):
    return bytes.fromhex(s[2:])


def multicall(calls):
    """Independent byte-oriented reference for a bytes[] argument."""
    def word(n):
        return n.to_bytes(32, "big")

    head = bytearray()
    tail = bytearray()
    for call in calls:
        data = unhex(call["data"])
        head.extend(word(32 * len(calls) + len(tail)))
        tail.extend(word(len(data)) + data + bytes(-len(data) % 32))
    return "0xac9650d8" + (word(32) + word(len(calls)) + head + tail).hex()


def run(batch, evm=True, code=0):
    lines = [(json.dumps(d, separators=(",", ":")) if isinstance(d, dict) else d)
             for d in batch]
    p = subprocess.run([CLI] + (["--evm"] if evm else []),
                       input="\n".join(lines) + "\n", text=True,
                       capture_output=True, timeout=45)
    assert not p.stderr and p.returncode == code, (p.returncode, p.stderr, p.stdout[:400])
    results = [json.loads(line) for line in p.stdout.splitlines()]
    assert len(results) == len(lines)
    return results


def recordings():
    for name, values in EXPECTED.items():
        recording = EXAMPLES[name]
        p = subprocess.run([CLI, "--evm", SAMPLES / (name + ".json")], capture_output=True,
                           text=True, timeout=15)
        assert p.returncode == (1 if name == "mismatch" else 0) and not p.stderr
        result = json.loads(p.stdout)
        assert tuple(result[k] for k in ("phase", "attempted", "committed", "skipped",
                                         "logOwners")) == values
        assert result["confirmed"] == (name == "atomic")
        if name == "mismatch":
            assert result["reason"] == "calldata"
        txs = recording["execution"]["transactions"]
        body = recording["trace"]["send"]["request"]["params"][0]
        if body["atomicRequired"]:
            envelope = multicall(body["calls"])
            assert (txs[0]["transaction"]["input"] == envelope) == (name != "mismatch")
        else:
            assert [tx["transaction"]["input"] for tx in txs] == [c["data"] for c in body["calls"]]
        total = 0
        for tx in txs:
            total += int(tx["receipt"]["gasUsed"], 16)
            assert int(tx["receipt"]["cumulativeGasUsed"], 16) == total
            assert int(tx["frame"]["gasUsed"], 16) == total
    old = run([ex["trace"] for ex in EXAMPLES.values()], evm=False)
    assert [v["phase"] for v in old] == ["confirmed", "reverted", "partial_revert", "confirmed"]
    mixed = run([*EXAMPLES.values(), "{"], code=2)
    assert [r["phase"] for r in mixed] == [row[0] for row in EXPECTED.values()] + ["malformed"]


def path(root, fields):
    for key in fields:
        root = root[key]
    return root


def changed(name, fields, value):
    obj = deepcopy(EXAMPLES[name])
    path(obj, fields[:-1])[fields[-1]] = value
    return obj


def fields(root, parts=()):
    if isinstance(root, dict):
        for key, child in root.items():
            if key != "error":
                yield parts + (key,)
            yield from fields(child, parts + (key,))
    elif isinstance(root, list):
        for i, child in enumerate(root):
            yield from fields(child, parts + (i,))


def malformed():
    # Every field in the stored execution projection is mandatory, except
    # frame.error. The latter encodes execution outcome and is tested below.
    for name in ("atomic", "reverted", "partial"):
        original = EXAMPLES[name]
        for loc in fields(original["execution"], ("execution",)):
            obj = deepcopy(original)
            del path(obj, loc[:-1])[loc[-1]]
            yield (name, loc), obj, None

    tx = ("execution", "transactions", 0)
    frame = tx + ("frame",)
    log = frame + ("calls", 0, "logs", 0)
    for fields_, value in (
            (tx + ("transaction", "chainId"), "0x01"),
            (tx + ("receipt", "status"), "0x2"),
            (tx + ("receipt", "transactionHash"), ADDRESS),
            (frame + ("type",), "STATICCALL"), (frame + ("error",), "other error"),
            (frame + ("input",), "0x1"), (log + ("index",), -1),
            (log + ("topics",), [HASH] * 5),
            (frame + ("calls", 0, "calls", 0, "calls"), [{}])):
        yield fields_, changed("atomic", fields_, value), None
    line = json.dumps(EXAMPLES["atomic"])
    yield "duplicate frame", line.replace('"frame":', '"frame": {}, "frame":', 1), None
    yield "unknown wrapper", dict(EXAMPLES["atomic"], untrusted=True), None
    yield "bare transcript", EXAMPLES["atomic"]["trace"], None


def inconsistent():
    tx = ("execution", "transactions", 0)
    frame = tx + ("frame",)
    receipt = tx + ("receipt",)
    direct = frame + ("calls", 0)
    leaf = direct + ("calls", 0)
    log = receipt + ("logs", 0)
    other = ("execution", "transactions", 1)
    groups = {
        "execution_profile": [(tx + ("transaction",), {"to": ADDRESS})],
        "transaction_binding": [
            (tx + ("transaction",), {"hash": HASH, "from": ADDRESS, "chainId": "0x1",
                                      "value": "0x1", "gasPrice": "0x1"}),
            (receipt, {"from": ADDRESS, "to": ADDRESS, "effectiveGasPrice": "0x1",
                       "transactionHash": HASH, "blockHash": HASH, "blockNumber": "0x7",
                       "transactionIndex": "0x1", "cumulativeGasUsed": "0x1"}),
            (frame, {"type": "DELEGATECALL", "from": ADDRESS, "to": ADDRESS,
                     "input": "0x", "value": "0x1", "error": "execution reverted"}),
            (direct, {"type": "CALL", "from": ADDRESS, "to": ADDRESS, "value": "0x1"}),
            (leaf, {"type": "DELEGATECALL", "from": ADDRESS, "value": "0x1",
                    "error": "execution reverted"}),
            (direct + ("logs", 0), {"address": ADDRESS, "position": "0x2"}),
        ],
        "frame_logs": [
            (log, {"address": ADDRESS, "data": "0x", "topics": [HASH], "removed": True,
                   "transactionIndex": "0x8", "transactionHash": HASH,
                   "blockNumber": "0x4", "blockHash": HASH}),
            (direct + ("logs", 0), {"position": "0x0", "data": "0x", "index": "0x6"}),
            (leaf + ("logs", 0), {"index": "0x2", "data": "0x00"}),
        ],
        "block_order": [(frame, {"gasUsed": "0x1"}), (receipt, {"gasUsed": "0x1"}),
                        (log, {"logIndex": "0x1"})],
        "execution_steps": [(direct, {"input": "0x", "error": "execution reverted"})],
    }
    for reason, edits in groups.items():
        for prefix, replacements in edits:
            for key, value in replacements.items():
                yield prefix + (key,), changed("atomic", prefix + (key,), value), reason

    # Coordinating all four copies of the gas observation cannot make a
    # below-floor receipt pass the dedicated Anvil block profile.
    for value in ("0x0", "0x5207"):
        obj = deepcopy(EXAMPLES["atomic"])
        row = path(obj, tx)
        row["frame"]["gasUsed"] = row["receipt"]["gasUsed"] = value
        row["receipt"]["cumulativeGasUsed"] = value
        obj["trace"]["evidence"]["journal"][0]["receipt"]["gasUsed"] = value
        obj["trace"]["polls"][-1]["response"]["result"]["receipts"][0]["gasUsed"] = value
        yield ("coordinated gas", value), obj, "block_order"

    for field, value in (("nonce", "0x0"), ("transactionIndex", "0x3"),
                         ("blockNumber", "0x0"), ("blockHash", HASH)):
        yield field, changed("partial", other + ("transaction", field), value), "block_order"
    second = path(EXAMPLES["partial"], other)
    yield "single vs cumulative gas", changed("partial", other + ("frame", "gasUsed"),
                                              second["receipt"]["gasUsed"]), "block_order"
    for operation in ("swap", "omit", "duplicate"):
        obj = deepcopy(EXAMPLES["atomic"])
        children = path(obj, frame)["calls"]
        if operation == "swap":
            # First and second payloads are identical, but their log indices differ.
            children[0], children[1] = children[1], children[0]
        elif operation == "omit":
            children.pop()
        else:
            children.append(deepcopy(children[-1]))
        yield operation, obj, "frame_logs" if operation == "swap" else "execution_steps"
    obj = deepcopy(EXAMPLES["reverted"])
    del path(obj, frame)["calls"][1]["error"]
    yield "no failing child", obj, "execution_steps"
    yield "two failures", changed("reverted", direct + ("error",), "execution reverted"), "execution_steps"
    obj = deepcopy(EXAMPLES["partial"])
    path(obj, other)["transaction"]["input"] = "0x"
    path(obj, other)["frame"]["input"] = "0x"
    yield "changed serial data", obj, "calldata"

    for name in ("atomic", "reverted"):
        # Alter both copies of the outer input. The ABI checker independently
        # encodes all calls including the unattempted suffix after a revert.
        for offset in (0, 35, 67, 99, 131, 163, 195, 196, -32, -1):
            obj = deepcopy(EXAMPLES[name])
            t = path(obj, tx)
            raw = bytearray(unhex(t["transaction"]["input"]))
            raw[offset] ^= 1
            t["transaction"]["input"] = t["frame"]["input"] = "0x" + raw.hex()
            yield (name, offset), obj, "calldata"

    obj = deepcopy(EXAMPLES["reverted"])
    obj["trace"]["evidence"]["journal"][0]["callIndices"] = [0]
    assert run([obj["trace"]], evm=False)[0]["valid"]
    yield "omitted reverted call", obj, "derived_journal"
    obj = deepcopy(EXAMPLES["atomic"])
    obj["trace"]["evidence"]["journal"][0]["receipt"]["logs"].pop()
    obj["trace"]["polls"][-1]["response"]["result"]["receipts"][0]["logs"].pop()
    assert run([obj["trace"]], evm=False)[0]["confirmed"]
    yield "consistent omission from both wallet and journal", obj, "derived_journal"
    obj = deepcopy(EXAMPLES["atomic"])
    obj["trace"]["polls"][0]["response"]["result"]["atomic"] = False
    yield "mismatched pending flag", obj, "wallet_transcript"
    obj = deepcopy(EXAMPLES["partial"])
    # This actual reverted root still has one tentative trace event. It must
    # never appear among committed receipt logs.
    bad = path(obj, other)
    tentative = bad["frame"]["logs"][0]
    synthetic = dict(bad["receipt"])
    synthetic = {k: synthetic[k] for k in ("blockHash", "blockNumber", "transactionHash",
                                          "transactionIndex")}
    synthetic.update({k: tentative[k] for k in ("address", "topics", "data")})
    bad["receipt"]["logs"].append(dict(synthetic, removed=False, logIndex="0x2"))
    for i, event in enumerate(obj["execution"]["transactions"][2]["receipt"]["logs"], 3):
        event["logIndex"] = hex(i)
    yield "tentative revert log", obj, "frame_logs"


def rejected(cases, exit_code):
    count = 0
    it = iter(cases)
    while rows := list(islice(it, 48)):
        out = run([record for _, record, _ in rows], code=exit_code)
        for (label, _, reason), verdict in zip(rows, out, strict=True):
            assert verdict["phase"] == ("invalid" if exit_code == 1 else "malformed"), (label, verdict)
            assert not verdict["valid"] and not verdict["confirmed"], (label, verdict)
            for key in ("attempted", "committed", "skipped", "transactionByCall", "logOwners"):
                assert not verdict.get(key), (label, verdict)
            if reason:
                assert verdict["reason"] == reason, (label, reason, verdict)
            count += 1
    return count


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("run tests without Python optimization")
    recordings()
    bad = rejected(malformed(), 2)
    inconsistent_count = rejected(inconsistent(), 1)
    print(f"EVM records: 4 fixtures, {bad} malformed and {inconsistent_count} inconsistent variants")
