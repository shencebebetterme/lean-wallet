"""Independent tables, exhaustive small receipt splits and wire mutations."""

from collections import Counter
from copy import deepcopy
from itertools import product
import json
import subprocess
import sys

from records import (
    CHAIN, ID, OTHER, ROOT, SENDER, advertised, fault, fixtures, journal, pair,
    report, request, serial, trace,
)

sys.path.insert(0, str(ROOT / "scripts"))
from verify import project

CLI = ROOT / ".lake/build/bin/wallet"
BOOL = (False, True)
FLAGS = (None, False, True)
PHASE = {100: "pending", 200: "confirmed", 400: "offchain_failure",
         500: "reverted", 600: "partial_revert"}
EXIT = {"invalid": 1, "malformed": 2}


def check(actual, phase, extra):
    expected = {"valid": phase not in EXIT, "confirmed": phase == "confirmed",
                "phase": phase, **extra}
    if phase != "confirmed":
        assert actual.get("transactionByCall", []) == [], actual
    if phase in EXIT:
        expected["fallback"] = "blocked"
        assert actual["reason"], actual
    else:
        assert actual["reason"] is None, actual
    for key, value in expected.items():
        assert actual[key] == value, (actual, expected)


class Runner:
    def __init__(self):
        self.queue = []
        self.totals = Counter()

    def add(self, record, phase, **extra):
        line = record if isinstance(record, str) else json.dumps(record, separators=(",", ":"))
        self.queue.append((line, phase, extra))
        if len(self.queue) == 128:
            self.flush()

    def flush(self):
        if not self.queue:
            return
        text = "".join(line + "\n" for line, _, _ in self.queue)
        p = subprocess.run([CLI], input=text, capture_output=True, text=True, timeout=60)
        assert not p.stderr, p.stderr
        for (line, phase, extra), out in zip(self.queue, p.stdout.splitlines(), strict=True):
            try:
                result = json.loads(out)
                check(result, phase, extra)
                if phase not in EXIT:
                    _, reconstructed = project(line.encode(), "wallet")
                    assert result == reconstructed, (result, reconstructed)
            except Exception:
                print("Failed record", line)
                raise
            self.totals[phase] += 1
        assert p.returncode == max(EXIT.get(phase, 0) for _, phase, _ in self.queue)
        self.queue.clear()


def examples():
    for name, (record, phase) in fixtures().items():
        path = ROOT / "examples" / f"{name}.json"
        assert json.loads(path.read_text()) == record, f"fixture drift at {name}"
        p = subprocess.run([CLI, path], capture_output=True, text=True, timeout=10)
        assert p.returncode == EXIT.get(phase, 0) and not p.stderr, (p, phase)
        extra = {}
        if name == "atomic":
            rows = record["evidence"]["journal"]
            a, b = [row["receipt"]["transactionHash"] for row in rows]
            extra["transactionByCall"] = [a, a, b]
        check(json.loads(p.stdout), phase, extra)


def feature(flag):
    return {"x": {} if flag is None else {"optional": flag}}


def negotiation(run):
    # Reference table of permitted status flags by advertised mode and upgrade.
    modes = ("absent", "unsupported", "ready", "supported")
    upgrades = ("idle", "declined", "completed")
    flags = {
        ("unsupported", "idle"): {False}, ("ready", "idle"): {False},
        ("supported", "idle"): {False, True}, ("ready", "completed"): {False, True},
    }
    for mode, upgrade, required, atomic, published, top, call in product(
            modes, upgrades, BOOL, BOOL, BOOL, FLAGS, FLAGS):
        t = trace(2, mode, required, upgrade)
        advertised(t)[CHAIN]["x"] = {"supported": published}
        request(t)["capabilities"] = feature(top)
        request(t)["calls"][-1]["capabilities"] = feature(call)
        report(t, 100, atomic)
        accepted = (atomic in flags.get((mode, upgrade), set()) and (atomic or not required)
                    and (published or (top is True and call is True)))
        run.add(t, "pending" if accepted else "invalid", atomicCapability=mode)

    t = trace()
    request(t)["calls"][1]["capabilities"] = {"x": {}}
    t["capabilities"]["request"]["params"][1].append("0x1")
    advertised(t)["0x1"] = {"x": {"supported": True}}
    run.add(t, "invalid")
    advertised(t)["0x0"] = {"x": {"supported": True}}
    run.add(t, "submitted")
    advertised(t)[CHAIN]["x"] = {"supported": False}
    run.add(t, "malformed")
    t = trace(mode="absent", required=False)
    advertised(t).clear()
    t["capabilities"]["request"]["params"].pop()
    advertised(t)["0x1"] = {"atomic": {"status": "supported"}}
    run.add(t, "invalid")


def fallbacks(run):
    errors = (-32601, -32602, -32603, 4001, 4100, 4200, 4900, 4901,
              5700, 5710, 5720, 5730, 5740, 5750, 5760, "timeout", None)
    for code, consent, required, top, call in product(errors, BOOL, BOOL, FLAGS, FLAGS):
        t = serial(required, code)
        t["allowFallback"] = consent
        request(t)["capabilities"] = feature(top)
        request(t)["calls"][0]["capabilities"] = feature(call)
        safe = (code in {-32601, 4200} and consent and not required
                and top is True and call is True)
        run.add(t, "serial_submitted" if safe else "invalid")
    t = serial()
    t["evidence"]["priorIds"] = [ID]
    run.add(t, "invalid")
    t = serial()
    del t["fallback"]
    run.add(t, "rpc_error", fallback="eligible")
    del t["allowFallback"]
    run.add(t, "rpc_error", fallback="blocked")
    for key, val in (("from", "0x" + "12" * 20), ("data", "0x"), ("value", "0xf"),
                     ("to", SENDER), ("value", None)):
        t = serial()
        tx = t["fallback"]["transactions"][0]["request"]["params"][0]
        if val is not None:
            tx[key] = val
        else:
            del tx[key]
        run.add(t, "invalid")
    for op in ("swap", "drop", "duplicate", "id", "chain"):
        t = serial()
        sent = t["fallback"]["transactions"]
        if op == "swap":
            sent.reverse()
        elif op == "drop":
            sent.pop()
        elif op == "duplicate":
            sent.append(deepcopy(sent[0]))
            sent[-1]["response"]["result"] = "0x" + "77" * 32
        elif op == "id":
            sent[1]["response"]["result"] = sent[0]["response"]["result"]
        else:
            t["fallback"]["network"]["response"]["result"] = "0x2"
            for pair_ in sent:
                pair_["request"]["params"][0]["chainId"] = "0x2"
        run.add(t, "malformed" if op == "id" else "invalid")


def errors_and_ids(run):
    for code in (-32602, -32603, 4001, 4100, 4900, 4901, 5700, 5710, 5720, 5730, 5740, 5750, 5760):
        t = trace(required=False)
        t["allowFallback"] = True
        fault(t, code)
        run.add(t, "invalid" if code in (5700, 5710, 5720, 5730, 5750, 5760) else "rpc_error",
                rpcError=code, fallback="blocked")
        if code == 5700:
            request(t)["capabilities"] = {"vendor": {}}
        elif code == 5710:
            del advertised(t)[CHAIN]
        elif code == 5720:
            t["evidence"]["priorIds"] = [ID]
        elif code == 5750:
            advertised(t)[CHAIN]["atomic"]["status"] = "ready"
            t["evidence"]["upgrade"] = "declined"
        elif code == 5760:
            advertised(t)[CHAIN]["atomic"]["status"] = "unsupported"
            request(t)["atomicRequired"] = True
        else:
            continue
        run.add(t, "rpc_error", rpcError=code, fallback="blocked")
    for code in ("timeout", 4001):
        t = trace()
        fault(t, code)
        run.add(t, "timeout" if code == "timeout" else "rpc_error", fallback="blocked")
        report(t, 100, True)
        run.add(t, "invalid")
    t = trace()
    t["send"]["response"]["result"]["id"] = OTHER
    run.add(t, "invalid")
    del request(t)["id"]
    run.add(t, "submitted")
    t["evidence"]["priorIds"] = [OTHER]
    run.add(t, "invalid")
    t["evidence"]["priorIds"] = []
    for length in (0, 1, 4096, 4097):
        t["send"]["response"]["result"]["id"] = "0x" + "ab" * length
        run.add(t, "submitted" if length in (1, 4096) else "malformed")
    for code in (-32601, -32602, -32603, 4200, 4900, 4901, 5730, 5750, 5760):
        t = trace()
        t["polls"].append(pair(3, "wallet_getCallsStatus", [ID], error=code))
        run.add(t, "invalid" if code in (5750, 5760) else "lookup_error", fallback="blocked")


def splits(n):
    """All partitions into contiguous receipt groups, including the empty prefix."""
    if n == 0:
        yield []
        return
    for starts in product(BOOL, repeat=n - 1):
        indices = [[0]]
        for i, split in enumerate(starts, 1):
            if split:
                indices.append([])
            indices[-1].append(i)
        yield indices


def status_table(run):
    for covered in range(4):
        for groups in splits(covered):
            for outcomes in product(BOOL, repeat=len(groups)):
                for atomic, code in product(BOOL, PHASE):
                    t = trace(required=False)
                    t["evidence"]["journal"] = journal(groups, outcomes)
                    report(t, code, atomic)
                    allowed = set()
                    if not atomic or covered == 0:
                        allowed.add(100)
                    if covered == 0:
                        allowed.add(400)
                    elif set(outcomes) == {False}:
                        allowed.add(500)
                    elif set(outcomes) == {True}:
                        if covered == 3:
                            allowed.add(200)
                    elif not atomic:
                        allowed.add(600)
                    if code == 200 and code in allowed:
                        by_call = [None] * 3
                        for row in t["evidence"]["journal"]:
                            for i in row["callIndices"]:
                                by_call[i] = row["receipt"]["transactionHash"]
                        run.add(t, "confirmed", transactionByCall=by_call)
                    else:
                        run.add(t, PHASE[code] if code in allowed else "invalid")

    for lengths in product(range(4), repeat=3):
        t = trace(required=False)
        t["evidence"]["journal"] = journal([[0], [1], [2]], [True] * 3)
        for count in lengths:
            report(t, 100, False, count)
        report(t, 200, False)
        run.add(t, "confirmed" if sorted(lengths) == list(lengths) else "invalid")
    t = fixtures()["atomic"][0]
    t["polls"].append(deepcopy(t["polls"][-1]))
    run.add(t, "confirmed")
    t["polls"][-1] = deepcopy(t["polls"][0])
    run.add(t, "invalid")
    t["polls"][-1] = pair(8, "wallet_getCallsStatus", [ID], error=5730)
    run.add(t, "invalid")
    t = trace(required=False)
    report(t, 100, True)
    report(t, 100, False)
    run.add(t, "invalid")
    for override in ({"id": OTHER}, {"chainId": "0x1"}, {"atomic": False}):
        t = trace()
        report(t, 100, True).update(override)
        run.add(t, "invalid")
    t = trace()
    report(t, 100, True)
    t["polls"][0]["request"]["params"] = [OTHER]
    run.add(t, "invalid")


def journal_changes(run):
    # A response copying a fraudulent journal is still inconsistent when a
    # failed transaction claims committed logs.
    t = fixtures()["partial"][0]
    rows = t["evidence"]["journal"]
    rows[1]["receipt"]["logs"] = rows[0]["receipt"]["logs"]
    t["polls"][-1]["response"]["result"]["receipts"][1] = deepcopy(rows[1]["receipt"])
    run.add(t, "invalid", reason="reverted_logs")
    t = fixtures()["atomic"][0]
    t["evidence"]["journal"][0]["receipt"]["logs"][0]["topics"] *= 5
    run.add(t, "malformed")
    for groups in ([[1, 0], [2]], [[0], [2]], [[0, 1], [1]], [[0, 1, 2], [3]], [[], [0, 1, 2]]):
        t = trace()
        t["evidence"]["journal"] = journal(groups, [True] * 2)
        report(t, 200, True)
        run.add(t, "invalid", reason="inclusion_order")
    for op in ("reverse", "gap", "duplicate", "hash", "height", "log", "gas", "missing"):
        t = trace()
        rows = journal([[0, 1], [2]], [True, True])
        t["evidence"]["journal"] = rows
        if op == "reverse":
            rows[1]["transactionIndex"] = "0x4"
        elif op == "gap":
            rows[1]["transactionIndex"] = "0x7"
        elif op == "duplicate":
            rows[1]["receipt"]["transactionHash"] = rows[0]["receipt"]["transactionHash"]
        elif op == "hash":
            rows[1]["receipt"]["blockHash"] = "0x" + "bb" * 32
        elif op == "height":
            rows[1]["receipt"]["blockNumber"] = "0x2b"
        res = report(t, 200, True)
        if op == "log":
            res["receipts"][0]["logs"][0]["data"] = "0xdead"
        elif op == "gas":
            res["receipts"][0]["gasUsed"] = "0xffff"
        elif op == "missing":
            del res["receipts"]
        run.add(t, "invalid")
    t = trace(required=False)
    rows = journal([[0, 1], [2]], [True, True])
    rows[1]["receipt"].update(blockHash="0x" + "bb" * 32, blockNumber="0x2b")
    rows[1]["transactionIndex"] = "0x0"
    t["evidence"]["journal"] = rows
    report(t, 200, False)
    run.add(t, "confirmed")
    t["polls"][-1]["response"]["result"]["atomic"] = True
    run.add(t, "invalid")


def malformed(run):
    for key in ("atomicRequired", "from", "version", "chainId", "calls"):
        t = trace()
        del request(t)[key]
        run.add(t, "malformed")
    t = trace(0)
    run.add(t, "invalid", reason="empty_calls")
    for key, value in (("atomicRequired", 1), ("version", "1.0"), ("chainId", "0x01"),
                       ("chainId", "1"), ("chainId", "0x"), ("chainId", "0x0"),
                       ("chainId", "0xz"), ("chainId", "0x" + "a" * 65),
                       ("capabilities", {"pay": {"optional": "true"}}),
                       ("capabilities", {"pay": {"optional": None}}),
                       ("capabilities", {"atomic": {}}), ("calls", None), ("id", None),
                       ("calls", [{"data": "0xf"}]), ("calls", [{}])):
        t = trace()
        request(t)[key] = value
        run.add(t, "malformed")
    for key in ("version", "id", "chainId", "atomic", "status"):
        t = trace()
        del report(t, 100, True)[key]
        run.add(t, "malformed")
    for key in ("transactionHash", "blockHash", "blockNumber", "logs", "status", "gasUsed"):
        t = fixtures()["atomic"][0]
        del t["polls"][-1]["response"]["result"]["receipts"][0][key]
        run.add(t, "malformed")
    for status in (0, 101, 201, 300, 499, 599, 601, 700, -1, True, "200"):
        t = trace()
        report(t, status, True)
        run.add(t, "malformed")
    t = trace()
    t["capabilities"]["request"]["params"][0] = "0x" + "88" * 20
    run.add(t, "malformed")
    t = trace()
    advertised(t)["0x0"] = {"atomic": {"status": "supported"}}
    run.add(t, "malformed")
    t = trace()
    advertised(t)[CHAIN]["atomic"]["status"] = "available"
    run.add(t, "malformed")
    t = trace()
    t["capabilities"]["request"]["params"][1].clear()
    run.add(t, "malformed")
    t = trace()
    t["send"]["response"]["id"] = 9
    run.add(t, "malformed")
    t = trace()
    t["send"]["response"]["error"] = {"code": 4001, "message": "Rejected"}
    run.add(t, "malformed")
    t = trace()
    fault(t, 4001)
    del t["send"]["response"]["error"]["message"]
    run.add(t, "malformed")
    # Preserve duplicate members in the raw bytes, including escaped variants.
    line = json.dumps(trace())
    for bad in ('"atomicRequired": false, "atomicRequired"',
                r'"ato\u006dicRequired": false, "atomicRequired"'):
        run.add(line.replace('"atomicRequired"', bad), "malformed")
    for raw in ("", "[]", "1.5", "null", line + "!", "[" * 70 + "]" * 70,
                line.replace('"id": 1', '"id": 1e0')):
        run.add(raw, "malformed")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("run tests without Python optimization")
    examples()
    run = Runner()
    for suite in (negotiation, fallbacks, errors_and_ids, status_table, journal_changes, malformed):
        before = run.totals.total()
        suite(run)
        run.flush()
        print(f"{suite.__name__}: {run.totals.total() - before} records")
    print(f"Validated {len(fixtures())} fixtures and {run.totals.total()} generated records")
