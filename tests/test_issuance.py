"""Optional full sweep of file issuance over the generated diagnostic corpora.

The Viem corpus here contains *inconsistent* executions. Faithful but
policy-blocked executions have a separate test in test_decisions.py.
"""
from collections import Counter
import json
from pathlib import Path
import subprocess
import sys
import tempfile

import test_cli as wallet
import test_evm as evm
import test_viem_evm as viem
from verify import project


class Issuance:
    def __init__(self, directory):
        self.raw = directory / "Input.json"
        self.counts = Counter()
        self.groups = {}

    def add(self, record, phase, **extra):
        self.check("wallet", record, wallet.EXIT.get(phase, 0))

    def check(self, mode, record, status):
        data = record if isinstance(record, str) else json.dumps(record, separators=(",", ":"))
        self.raw.write_bytes(data.encode())
        dest = self.raw.parent / f"Decision{self.counts.total()}.lean"
        flags = [] if mode == "wallet" else ["--" + mode]
        result = subprocess.run([wallet.CLI, *flags, "--certificate", dest, self.raw],
                                capture_output=True, timeout=30)
        assert result.returncode == status, (mode, self.counts, result.stdout[:500])
        assert dest.exists() == (status == 0), (mode, self.counts, dest)
        self.counts[mode, status] += 1
        if status == 0:
            source, report = project(data.encode(), mode)
            assert dest.read_bytes() == source
            assert json.loads(result.stdout) == report
            key = tuple(report[k] for k in ("phase", "fallback", "atomicCapability", "rpcError"))
            self.groups.setdefault(key, (data, dest))

    def replay(self):
        for key, (data, dest) in self.groups.items():
            self.raw.write_bytes(data.encode())
            result = subprocess.run([sys.executable, wallet.ROOT / "scripts/verify.py",
                                     "--wallet", self.raw, dest], capture_output=True, timeout=90)
            assert result.returncode == 0 and b"verified" in result.stdout, (key, result.stderr[:500])


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("tests require assertions")
    with tempfile.TemporaryDirectory(prefix="wallet-issuance-") as directory:
        run = Issuance(Path(directory))
        for suite in (wallet.negotiation, wallet.fallbacks, wallet.errors_and_ids,
                      wallet.status_table, wallet.journal_changes, wallet.malformed):
            suite(run)
        for _, record, _ in evm.malformed():
            run.check("evm", record, 2)
        for _, record, _ in evm.inconsistent():
            run.check("evm", record, 1)
        for record in viem.malformed():
            run.check("viem", record, 2)
        for _, record in viem.inconsistent():
            run.check("viem", record, 1)
        print(f"Checked {run.counts.total()} issuance attempts", run.counts, flush=True)
        assert run.counts["wallet", 0] > 0 and len(run.groups) >= 33
        run.replay()
        print(f"Kernel rechecked {len(run.groups)} distinct wallet decision categories")
