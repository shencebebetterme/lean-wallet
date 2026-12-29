# From wallet calls to local EVM evidence

[简体中文](README.zh-CN.md) · [Back to Lean Wallet Calls](../../README.md)

Two identical calls emit identical events. A third call changes state silently.
The wallet confirms a single transaction. How can a reviewer tell which calls
ran and which survived a revert?

## Replay the four captures

Run these commands at the repository root with Lean 4.35.0 and Python 3.10+.
The saved evidence needs no JavaScript packages or running node.

```sh
lake build
.lake/build/bin/wallet --evm examples/evm/atomic.json
.lake/build/bin/wallet --evm examples/evm/reverted.json
.lake/build/bin/wallet --evm examples/evm/partial.json
python3 tests/test_evm.py
```

| Capture | Attempted | Committed | Skipped | Outcome |
| --- | --- | --- | --- | --- |
| [Atomic](../../examples/evm/atomic.json) | 0, 1, 2 | 0, 1, 2 | — | 200, four events owned by 0, 0, 1, 1 |
| [Reverted](../../examples/evm/reverted.json) | 0, 1 | — | 2 | 500, both contract counters unchanged |
| [Partial](../../examples/evm/partial.json) | 0, 1, 2 | 0, 2 | — | 600, the second transaction reverted |
| [Changed request](../../examples/evm/mismatch.json) | — | — | — | Invalid evidence, no attribution emitted |

Indices start at zero. With no file, `wallet --evm` accepts one JSON object
per line. The [wire decoder](../../Wallet/EvmWire.lean) reads two fields.
`trace` is an ordinary input to the original CLI. `execution.transactions`
pairs projections of the mined transaction, receipt and top-level call frame.
Exit codes are 0 for a consistent recording, 1 for inconsistent evidence and 2
for malformed input. A fully reverted execution can be a consistent recording.

Try the counterexample. Both the response and its journal are intact. Only the
requested silent operation changed from `quiet(4)` to `quiet(5)`. The original
projection has no execution bytes, so it still reports confirmation.

```sh
python3 -c 'import json; print(json.dumps(json.load(open("examples/evm/mismatch.json"))["trace"]))' \
  | .lake/build/bin/wallet
.lake/build/bin/wallet --evm examples/evm/mismatch.json
# Expected exit 1, reason "calldata"
```

## Execute the integration

Use Node 22+ and npm on Linux or macOS with x86-64 or arm64. The lockfile
pins [Anvil 1.7.1](https://github.com/foundry-rs/foundry/releases/tag/v1.7.1),
[OpenZeppelin Contracts 5.6.1](https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v5.6.1/contracts/utils/Multicall.sol),
[Solidity 0.8.35](https://docs.soliditylang.org/en/v0.8.35/abi-spec.html)
and [Viem 2.58.15](https://www.npmjs.com/package/viem/v/2.58.15). This
integration has its own dependency tree. Installation needs registry access.

```sh
npm ci --prefix integration/evm --include=dev --include=optional --ignore-scripts --no-audit --no-fund
node integration/evm/replay.mjs
```

The official x86-64 Linux Anvil binary needs glibc 2.35 or later. On older
hosts run `python3 integration/evm/prepare-libc.py` **after** installation,
then retry the Node command. This optional helper uses `ar` and Python to
extract three libraries from [Debian's libc6 package](https://deb.debian.org/debian/pool/main/g/glibc/libc6_2.36-9+deb12u14_amd64.deb)
after checking its pinned SHA-256. You can pass a local copy as the first
argument. Only the child process uses this loader in `node_modules`.

The [runner](replay.mjs) compiles [Probe.sol](Probe.sol), verifies both
deployed runtimes against compiler output and reproduces the JSON byte for
byte. It checks contract state, decoded events, the SDK's statuses and the
Lean verdict on 37 batches comprising 70 batch transactions and 105 requested
operations. This includes every failure mask for one through three operations
in both modes and dynamic calldata at word boundaries. The first three batches
move the two counters from 0/0 to 10/6, then 10/6 again, then 18/14.
`node integration/evm/replay.mjs --write` deliberately refreshes the fixtures.

Run `node integration/evm/replay.mjs --certificates` to issue and verify
102 proofs on fresh local captures. Each of 37 native runs produces an
ordinary wallet proof and an EVM proof. Each of 28 complete retries produces
a Viem proof, including the 14 blocked by policy. This also exercises the
3,466-character Multicall payload with eight dynamic inputs. The optional
kernel replay takes longer than the bare SDK comparison.

The [ordinary trace](../../examples/sdk/atomic.json) is copied directly
from the first native batch. The [retry control](../../examples/viem/method-not-found.json)
retains its own mined transactions. See [offline decision checks](../../README.md#verify-ordinary-wallet-and-viem-decisions).

## When Viem makes the retry decision

The runner also starts a second, independent test chain. It forwards
`wallet_sendCalls` directly to Anvil, which returns −32602. With
`experimental_fallback` enabled, this version of
[Viem sendCalls](https://github.com/wevm/viem/blob/viem@2.58.15/src/actions/wallet/sendCalls.ts#L172-L272)
recognizes the error text, sends each call separately and constructs a
synthetic ID from the ordered hashes, the chain word and a 32-byte marker.
[Viem getCallsStatus](https://github.com/wevm/viem/blob/viem@2.58.15/src/actions/wallet/getCallsStatus.ts#L68-L108)
queries `eth_getTransactionReceipt` for these hashes. There is no wallet
acceptance, capability discovery or native status response in this path.

```sh
.lake/build/bin/wallet --viem examples/viem/anvil.json
# Expected exit 1
python3 tests/test_viem_evm.py
```

In the [capture](../../examples/viem/anvil.json), calls 0 and 2 have identical
bytes but distinct transaction hashes. `executionMatches=true` and
`observedCommitted=[0,2]` describe what ran. The SDK moves from 100 to 600.
`valid=false` and `fallback=blocked` say the original project policy would
have rejected the retry after −32602. It requires explicit method
unavailability. This difference is a local policy choice. A synthetic ID
never grants `confirmed=true`, even at SDK status 200.

The runner compares 14 direct cases with 14 controls across every failure
mask of one through three calls, for 68 mined transactions. Controls
substitute a −32601 reply for just the initial wallet request. The rest
still runs on Anvil. Separate checks verify zero submissions with fallback
disabled, a required capability (5700), or required atomicity across two
calls (5760). The SDK returns those two capability errors locally.

[FallbackRun](../../Wallet/Viem.lean) checks the two exact error profiles,
one stable chain, complete serial submissions, the SDK's ID, pending and
final snapshots, and the same EVM bindings as the direct transaction path.
It assumes opt-in, no upgrade, no prior IDs and no extension capabilities.
`mined_slot` relates each call, submission, transaction and SDK receipt.
`observed_committed` characterizes committed slots. `policy_iff` proves that
only the −32601 control among these matching recordings passes the original
policy. The model excludes missing transaction hashes, wallet-specific
error heuristics beyond these two cases and partially submitted batches.

## What is observed in the native adapter

[local.mjs](local.mjs) starts a disposable Anvil chain using Cancun, zero
balances, zero gas price and zero value. It speaks to its own node through
a private Unix socket. The HTTP listener is restricted to an ephemeral
loopback port. The runner uses unlocked development accounts, no supplied keys,
no fork and no external RPC. It does not record signatures.

1. Viem calls `getCapabilities`, `sendCalls` and `getCallsStatus` on a small
   project-specific EIP-1193 provider. This provider implements a limited
   [EIP-5792](https://eips.ethereum.org/EIPS/eip-5792) profile. It queues
   actual calls without waiting for finality, polls once while pending, then
   mines one block and polls again. The response uses actual receipts.
2. In atomic mode the provider submits one OpenZeppelin `multicall(bytes[])`
   to the common target. The canonical sender context preserves `msg.sender`
   through self-delegation. The first failing child aborts the whole transaction.
   In direct mode the provider submits one transaction per operation. This is a
   wallet implementation choice. EIP-5792 permits other strategies.
3. A separate collector queries `eth_getTransactionByHash`,
   `eth_getTransactionReceipt` and `debug_traceTransaction` with
   [callTracer and withLog](https://geth.ethereum.org/docs/developers/evm-tracing/built-in-tracers#call-tracer).
   It preserves frame structure, data, error flags and log positions, and
   discards signatures, return bytes, bloom and gas budgets. The journal
   allocates indices by observed frame count. No payload lookup is needed.
4. The Lean projection binds chain, sender, target, nonces, block and
   transaction positions, receipt identity, status and gas. It reconstructs
   the canonical ABI envelope including unattempted calls. It requires the
   journal derived from the frames to equal the supplied journal. It checks
   receipt logs including emitter, data, topics and removal flag. It assigns
   their original call indices to `logOwners`.

Two details matter in this implementation. The pinned [Anvil tracer](https://github.com/foundry-rs/foundry/blob/4072e48705af9d93e3c0f6e29e93b5e9a40caed8/crates/anvil/src/eth/backend/mem/mod.rs#L3567-L3583)
uses the **cumulative block gas** for the top-level frame. The second direct
transaction uses `0x9b1e` gas. Its frame shows `0x13611`, including the first
transaction's `0x9af3`. Also, that reverted frame still shows a tentative log.
Its receipt contains none. Only committed events receive attribution.

For this dedicated Anvil setup, each transaction must also use at least
21,000 gas. The [mutation suite](../../tests/test_evm.py) changes all
copies together, including the cumulative total. This floor detects impossible
low values without attempting to verify the full gas schedule.

## Proofs and limits

* [Multicall.lean](../../Wallet/Multicall.lean) proves the dynamic offset
  formula, adjacent tail boundaries, event origins and the receipt projection.
* [Evm.lean](../../Wallet/Evm.lean) proves `Capture.trace_confirmed`,
  `Capture.confirmed_atomic`, `Capture.attempt_partition` and
  `Capture.tracer_gas`. Successful captures refine the original confirmation
  judgment. The offset lemmas concern this encoder. The live tests compare
  its bytes with Viem.
* [Attribution.lean](../../Wallet/Attribution.lean) proves that a failed
  atomic execution ends at its first failing operation and commits no logs.
  `Capture.partial_commit` supplies both a committed and a failed slot.
  `Capture.indexed_log` binds an output log owner to a committed slot with
  the corresponding input and frame event.
* [Evidence.lean](../../Wallet/Evidence.lean) connects these results to the
  [offline certificate](../../README.md#verify-a-native-evm-certificate).
  [Tamper tests](../../tests/test_certificates.py) separately challenge raw
  bytes, typed execution, skipped calldata and reported log owners.

The model admits zero or one ordinary leaf CALL per direct operation, with
parent events on either side. It assumes a stable, dedicated block, one
sender, one target, canonical context, no value or extension capabilities
and a faithful collector. The raw RPC source, contract identity, internal
data of nested calls and state changes require external verification.
A coordinated forgery of every input could be self-consistent. No bytecode
correctness, proof of inclusion, finality or production wallet guarantee
follows. The Solidity state checks are executable comparisons outside Lean.
