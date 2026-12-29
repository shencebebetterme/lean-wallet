"""Independently check the SDK's ID, receipt positions and retry policy."""

from copy import deepcopy
import json
import subprocess

from test_evm import ROOT, CLI, HASH, path, fields

SAMPLE = ROOT / "examples/viem/anvil.json"
RAW = json.loads(SAMPLE.read_text())
CONTROL = deepcopy(RAW)
CONTROL["send"]["response"]["error"] = {"code": -32601, "message": "Method not found"}


def check(items, code):
    result = subprocess.run([CLI, "--viem"], input="".join(json.dumps(x) + "\n" for x in items),
                            capture_output=True, text=True, timeout=30)
    assert result.returncode == code and not result.stderr, result
    rows = [json.loads(line) for line in result.stdout.splitlines()]
    assert len(rows) == len(items)
    assert all(not v["confirmed"] and not v.get("transactionByCall") for v in rows)
    return rows


def reference():
    transactions = RAW["execution"]["transactions"]
    hashes = [entry["transaction"]["hash"] for entry in transactions]
    success = [entry["receipt"]["status"] == "0x1" for entry in transactions]
    serial = RAW["fallback"]
    assert hashes == [msg["response"]["result"] for msg in serial["transactions"]]
    chain_id = int(serial["network"]["response"]["result"], 16)
    encoded = b"".join(bytes.fromhex(h[2:]) for h in hashes)
    encoded += chain_id.to_bytes(32, "big") + bytes.fromhex("5792" * 16)
    assert RAW["sdk"]["id"] == "0x" + encoded.hex()
    sent_calls = RAW["send"]["request"]["params"][0]["calls"]
    assert sent_calls[0] == sent_calls[2] and hashes[0] != hashes[2]
    assert [tx["transaction"]["input"] for tx in transactions] == [c["data"] for c in sent_calls]
    assert RAW["sdk"]["final"]["receipts"] == [
        {"transactionHash": h, "status": "success" if ok else "reverted"}
        for h, ok in zip(hashes, success, strict=True)
    ]
    committed = [i for i, ok in enumerate(success) if ok]
    assert committed == [0, 2]
    actual = subprocess.run([CLI, "--viem", SAMPLE], text=True, capture_output=True, timeout=10)
    assert actual.returncode == 1 and not actual.stderr
    direct, control = check([RAW, CONTROL], 1)
    assert json.loads(actual.stdout) == direct
    assert direct["phase"] == "fallback_blocked" and direct["reason"] == "serial_fallback"
    assert direct["rpcError"] == -32602 and direct["fallback"] == "blocked"
    assert control["phase"] == "serial_submitted" and control["fallback"] == "observed"
    for verdict in (direct, control):
        assert verdict["executionMatches"] and verdict["observedCommitted"] == committed
        assert verdict["sdkStatus"] == 600
        assert verdict["valid"] == (verdict["rpcError"] == -32601)
    assert check([CONTROL], 0) == [control]


def changed(loc, value):
    obj = deepcopy(RAW)
    path(obj, loc[:-1])[loc[-1]] = value
    return obj


def inconsistent():
    send = ("send", "request", "params", 0)
    first = ("fallback", "transactions", 0)
    tx = ("execution", "transactions", 0)
    edits = [
        ("sdk_profile", (), {"allowFallback": False}),
        ("sdk_profile", send, {"atomicRequired": True, "capabilities": {"must": {}}}),
        ("sdk_profile", send + ("calls", 0), {"capabilities": {"must": {}}}),
        ("sdk_profile", ("send", "response", "error"), {"code": -32601, "message": "bad params"}),
        ("serial_plan", first + ("request", "params", 0), {"data": "0x", "value": "0x0"}),
        ("serial_plan", ("fallback", "network", "response"), {"result": "0x1"}),
        ("serial_hashes", first + ("response",), {"result": HASH}),
        ("sdk_pending", ("sdk", "pending"), {"receipts": RAW["sdk"]["final"]["receipts"],
                                              "status": "success", "statusCode": 200,
                                              "chainId": 1, "atomic": True}),
        ("sdk_terminal", ("sdk", "final"), {"receipts": [], "status": "success",
                                             "statusCode": 500, "chainId": 1, "atomic": True}),
        ("sdk_terminal", ("sdk", "final", "receipts", 0), {"transactionHash": HASH,
                                                            "status": "reverted"}),
        ("block_order", tx + ("transaction",), {"nonce": "0x0"}),
        ("transaction_binding", tx + ("frame",), {"input": "0x"}),
        ("frame_logs", tx + ("receipt", "logs", 0), {"removed": True}),
    ]
    for reason, prefix, replacements in edits:
        for field, value in replacements.items():
            yield reason, changed(prefix + (field,), value)
    for offset in (0, 31, 32, 95, 96, 127, 128, -1):
        data = bytearray.fromhex(RAW["sdk"]["id"][2:])
        data[offset] ^= 1
        yield "sdk_id", changed(("sdk", "id"), "0x" + data.hex())
    for prefix, reason in ((("fallback", "transactions"), "serial_hashes"),
                           (("sdk", "final", "receipts"), "sdk_terminal")):
        # Swapping equal requests still swaps their distinct hashes.
        obj = deepcopy(RAW)
        rows = path(obj, prefix)
        rows[0], rows[2] = rows[2], rows[0]
        yield reason, obj
    obj = deepcopy(RAW)
    path(obj, first)["request"]["params"][0]["data"] = "0x"
    path(obj, send)["calls"][0]["data"] = "0x"
    yield "calldata", obj


def malformed():
    for prefix in (("sdk",), ("fallback",)):
        for loc in fields(path(RAW, prefix), prefix):
            if loc[-1] in ("data", "to"):
                continue  # Optional payload fields belong to semantic checks.
            obj = deepcopy(RAW)
            del path(obj, loc[:-1])[loc[-1]]
            yield obj
    yield changed(("sdk", "id"), "0x1")
    yield changed(("sdk", "pending", "version"), "1.0")
    yield changed(("sdk", "final", "receipts", 0, "status"), "0x1")
    yield changed(("send", "response"), {"jsonrpc": "2.0", "id": 1, "result": {"id": "0x10"}})
    yield changed(("fallback", "transactions", 1, "response", "result"),
                  RAW["fallback"]["transactions"][0]["response"]["result"])
    yield dict(RAW, polls=[])


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("run tests without Python optimization")
    reference()
    reasons, variants = zip(*inconsistent())
    for reason, verdict in zip(reasons, check(variants, 1), strict=True):
        assert verdict["phase"] == "invalid" and verdict["reason"] == reason, (reason, verdict)
        assert not verdict["executionMatches"] and not verdict["observedCommitted"]
    broken = list(malformed())
    assert all(row["phase"] == "malformed" for row in check(broken, 2))
    print(f"Viem EVM fallback: 1 capture and 1 control, {len(broken)} malformed and "
          f"{len(variants)} inconsistent variants")
