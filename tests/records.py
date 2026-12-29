"""Deterministic synthetic JSON-RPC pairs. No keys, connections or signatures."""

from copy import deepcopy
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SENDER = "0x" + "11" * 20
CHAIN = "0x2105"
ID = "0x" + "ab" * 64
OTHER = "0x" + "ff" * 64
VERSION = "2.0.0"


def pair(num, method, params, result=None, error=None):
    req = dict(jsonrpc="2.0", id=num, method=method, params=params)
    res = dict(jsonrpc="2.0", id=num)
    if error is not None:
        res["error"] = dict(code=error, message={
            -32601: "Method not found",
            5700: "Unsupported non-optional capability",
            5730: "Unknown bundle id",
            5750: "Atomic-ready wallet rejected upgrade",
        }.get(error, "Synthetic error"))
    else:
        res["result"] = result
    return dict(request=req, response=res)


def request(t):
    return t["send"]["request"]["params"][0]


def advertised(t):
    return t["capabilities"]["response"]["result"]


def discovery(t, status):
    table = advertised(t)
    table[CHAIN] = {} if status == "absent" else {"atomic": {"status": status}}


def fault(t, code):
    t["send"] = pair(2, "wallet_sendCalls", [request(t)], error=code)
    if code == "timeout":
        del t["send"]["response"]
        t["send"]["timeout"] = True


def trace(n=3, mode="supported", required=True, upgrade="idle"):
    calls = [dict(to="0x" + f"{2 + i:02x}" * 20, data=f"0x0{i}ab", value=hex(10 + i))
             for i in range(n)]
    args = dict(version=VERSION, id=ID, chainId=CHAIN, atomicRequired=required, calls=calls)
    args["from"] = SENDER
    t = dict(capabilities=pair(1, "wallet_getCapabilities", [SENDER, [CHAIN]], {}),
             send=pair(2, "wallet_sendCalls", [args], {"id": ID}),
             evidence=dict(priorIds=[], upgrade=upgrade, journal=[]),
             polls=[])
    discovery(t, mode)
    return t


def journal(groups, outcomes):
    rows = []
    for i, (indices, success) in enumerate(zip(groups, outcomes, strict=True)):
        logs = [dict(address="0x" + "22" * 20, data="0x0abc", topics=["0x" + "33" * 32])]
        receipt = dict(logs=logs if success and i == 0 else [],
                       status=hex(int(success)), blockNumber="0x2a", blockHash="0x" + "aa" * 32,
                       gasUsed="0x5208", transactionHash="0x" + f"{64 + i:02x}" * 32)
        rows.append(dict(transactionIndex=hex(5 + i), callIndices=indices, receipt=receipt))
    return rows


def report(t, status, atomic, count=None):
    res = dict(version=VERSION, id=ID, chainId=CHAIN, status=status, atomic=atomic)
    selected = t["evidence"]["journal"][:count]
    if selected:
        res["receipts"] = [deepcopy(row["receipt"]) for row in selected]
    t["polls"].append(pair(3 + len(t["polls"]), "wallet_getCallsStatus", [ID], res))
    return res


def serial(required=False, error=-32601):
    t = trace(2, mode="absent", required=required)
    t["allowFallback"] = True
    t["capabilities"] = pair(1, "wallet_getCapabilities", [SENDER, [CHAIN]], error=-32601)
    request(t)["capabilities"] = {"hint": {"optional": True}}
    if error is not None:
        fault(t, error)
    txs = []
    for i, call in enumerate(request(t)["calls"]):
        tx = {**call, "from": SENDER, "chainId": CHAIN}
        txs.append(pair(4 + i, "eth_sendTransaction", [tx], "0x" + f"{48 + i:02x}" * 32))
    t["fallback"] = dict(network=pair(3, "eth_chainId", [], CHAIN), transactions=txs)
    return t


def fixtures():
    atomic = trace(mode="ready", upgrade="completed")
    advertised(atomic)["0x0"] = {"flow": {"supported": True}}
    request(atomic)["capabilities"] = {"flow": {}, "hint": {"optional": True}}
    atomic["evidence"]["journal"] = journal([[0, 1], [2]], [True, True])
    report(atomic, 100, True, 0)
    report(atomic, 200, True)
    swapped = deepcopy(atomic)
    swapped["polls"][-1]["response"]["result"]["receipts"].reverse()

    partial = trace(mode="unsupported", required=False)
    request(partial)["calls"][1]["capabilities"] = {"hint": {"optional": True}}
    partial["evidence"]["journal"] = journal([[0, 1], [2]], [True, False])
    partial["evidence"]["journal"][1]["transactionIndex"] = "0x9"
    report(partial, 100, False, 1)
    report(partial, 600, False)

    decline = trace(2, mode="ready", upgrade="declined")
    fault(decline, 5750)
    mandatory = trace(2)
    request(mandatory)["capabilities"] = {"sponsor": {"optional": True}}
    request(mandatory)["calls"][0]["capabilities"] = {"sponsor": {}}
    fault(mandatory, 5700)
    unknown = trace(2)
    unknown["polls"].append(pair(3, "wallet_getCallsStatus", [ID], error=5730))

    return {
        "atomic": (atomic, "confirmed"),
        "swapped-receipts": (swapped, "invalid"),
        "partial": (partial, "partial_revert"),
        "rejected-upgrade": (decline, "rpc_error"),
        "required-capability": (mandatory, "rpc_error"),
        "unknown-bundle": (unknown, "lookup_error"),
        "fallback": (serial(), "serial_submitted"),
        "unsafe-fallback": (serial(required=True), "invalid"),
    }


if __name__ == "__main__":
    for name, (record, _) in fixtures().items():
        path = ROOT / "examples" / (name + ".json")
        path.write_text(json.dumps(record, indent=2) + "\n")
