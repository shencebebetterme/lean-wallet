# Lean Wallet Calls

[简体中文](README.zh-CN.md) · [LeanFactory](https://github.com/shencebebetterme/LeanFactory) · [EIP-5792](https://eips.ethereum.org/EIPS/eip-5792)

Replay EIP-5792 wallet batches and compare requests with EVM calldata, receipts and logs. Lean 4 checks which calls ran, which effects survived a revert and whether a recorded viem fallback follows the selected policy.

[Replay a proof](https://github.com/shencebebetterme/LeanFactory/blob/main/PROJECTS.md#lean-wallet-calls)

## Follow a call into the EVM

```sh
lake build
lake exe wallet --evm examples/evm/atomic.json
lake exe wallet --evm examples/evm/reverted.json
lake exe wallet --evm examples/evm/partial.json
```

The [local execution guide](integration/evm/README.md) runs Viem against a
small EIP-5792 adapter, deploys OpenZeppelin Multicall on a disposable Anvil
chain and reproduces the fixtures. The offline checker binds actual execution
frames to receipt logs. In the partial case, operations 0 and 2 commit while
operation 1 reverts. In the atomic case the same failure rolls back operation
0 and skips operation 2. See [the proofs](Wallet/Attribution.lean) and
[mutation tests](tests/test_evm.py). No wallet credentials or live chains
are used.

A second path sends `wallet_sendCalls` straight to Anvil. After error
−32602, Viem 2.58.15 with experimental fallback enabled submits three
transactions. Two commit. The [recording](examples/viem/anvil.json) matches
the mined execution, yet the [client policy](Wallet/Viem.lean) rejects that
retry. Run `.lake/build/bin/wallet --viem examples/viem/anvil.json` for the
two judgments. Expect exit 1 and `executionMatches=true`.

## A confirmation for a different call

Can a wallet confirm a batch even when the recorded request contains a
different call? The [changed silent operation](examples/evm/mismatch.json)
still agrees with its wallet response and journal. Rebuilding the on-chain
calldata exposes the mismatch.

## Verify a native EVM certificate

After `lake build`, these commands use only the pinned Lean toolchain and
the Python 3.10+ standard library. Use a fresh output path.

```sh
d=$(mktemp -d)
.lake/build/bin/wallet --evm --certificate "$d/Wallet.lean" examples/evm/atomic.json
python3 scripts/verify.py examples/evm/atomic.json "$d/Wallet.lean"
.lake/build/bin/wallet --evm examples/evm/mismatch.json
# Expected exit 1 with reason "calldata"
```

The [certificate](Wallet/Certificate.lean) proves acceptance of a concrete
typed capture. [Capture.evidence](Wallet/Evidence.lean) derives the full
attempted and skipped partition, event projection, the committed request
slot behind each receipt log, and confirmation exactly when all transactions
succeed. The kernel checks the complete Multicall payload, including inputs
skipped after a revert. It also checks the reported execution indices,
log owners and per-call transaction hashes. A consistent partial execution
or revert can be certified with `confirmed=false`.

The [verifier](scripts/verify.py) compares the supplied file byte for byte
with fresh Lean and Python reconstructions. Python independently encodes
the ABI and computes the execution summary. Only the private reconstruction
is passed to Lean. Never run an untrusted certificate directly. The verifier
returns 0 with `verified`, 1 for a mismatch or failed proof, and 2 for bad
input or invocation. Even appending a newline to valid JSON gives exit 1
and `certificate_mismatch` on stderr with the old certificate.

## Verify ordinary wallet and Viem decisions

The [ordinary recording](examples/sdk/atomic.json) is the exact wallet
part of the first Viem and Anvil execution above. The adapter records
the request, two status polls and their inclusion journal.

```sh
d=$(mktemp -d)
.lake/build/bin/wallet --certificate "$d/Ordinary.lean" examples/sdk/atomic.json
python3 scripts/verify.py --wallet examples/sdk/atomic.json "$d/Ordinary.lean"
.lake/build/bin/wallet --viem --certificate "$d/Control.lean" examples/viem/method-not-found.json
python3 scripts/verify.py --viem examples/viem/method-not-found.json "$d/Control.lean"
```

[Recording.evidence](Wallet/Recording.lean) proves that observed receipts
persist between polls and a terminal report cannot change. A required
atomic batch has contiguous journal positions and excludes partial reverts.
Confirmation attributes every call to exactly one successful journal row. Serial fallback
requires explicit unavailability, opt-in and no required capabilities.
Its separate transaction hashes preserve submission positions and do not
establish inclusion. A [swapped receipt](examples/swapped-receipts.json)
fails with `status_or_receipts` and cannot produce a certificate.

The Viem [control](examples/viem/method-not-found.json) substitutes a
−32601 response only for the initial wallet method. Viem still submits
the transactions to Anvil. The [direct run](examples/viem/anvil.json)
instead received −32602. It commits slots 0 and 2 and reverts slot 1.

```sh
d=$(mktemp -d)
.lake/build/bin/wallet --viem --certificate "$d/Blocked.lean" examples/viem/anvil.json || test "$?" -eq 1
python3 scripts/verify.py --viem examples/viem/anvil.json "$d/Blocked.lean"
```

**The issue command returns 1 on this direct run.** It writes a proof of the
observed execution and the policy rejection with `executionMatches=true`
and `valid=false`. The verifier returns 0 for a correct rejection proof.
Keep checking the issue command's exit code when enforcing retry policy.
A mismatched execution never produces a certificate.

[FallbackRun.evidence](Wallet/Retry.lean) binds identical requests at distinct
positions to their mined transactions and SDK receipts. It proves which
slots committed, that status 600 requires both receipt outcomes, and that
only the −32601 case passes policy within this profile. Neither case has
native confirmation. The supported SDK profile requires complete serial
submission, a stable chain, explicit opt-in, no upgrades and no extensions.

All three L5 paths have distinct trust boundaries. The ordinary path trusts
the journal's attribution. It cannot detect a changed silent call without
execution frames. The two Anvil paths trust a complete, authentic local
capture, the contract identity and the specified tracer conventions. No
certificate establishes chain inclusion, finality or the real state change.
JSON decoding and exact byte comparison are outside the kernel. Protect
certificates like their source recordings because they contain the full
input in hex. The verifier defaults to `--evm`. Longer calldata now gets a
higher recursion budget. An earlier exact EVM template must still pass at
its original budget. Very large captures may exceed kernel resources.
The [tamper tests](tests/test_decisions.py) cover substituted decisions,
altered inputs, untrusted code and wrong reported commitments.

## Check a wallet recording

Use Elan with Lean 4.35.0 and Python 3.10+. The core suite has no external
Lean or Python dependencies and needs no network after toolchain installation.

```sh
lake build
lake exe wallet examples/atomic.json
lake exe wallet examples/partial.json
./scripts/check.sh
```

In [the atomic example](examples/atomic.json), the wallet starts at `ready`,
completes an upgrade and returns status 100 followed by 200. The array
`transactionByCall` contains the first transaction hash twice and the
second hash once. The first transaction covers calls 0 and 1. The second
covers call 2. The user-supplied journal is the source of that attribution.

| Trace | What to look for |
| --- | --- |
| [Atomic](examples/atomic.json) | Three calls, two adjacent transactions, `confirmed=true` |
| [Swapped receipts](examples/swapped-receipts.json) | Same hashes in the wrong order, rejected |
| [Partial revert](examples/partial.json) | A successful prefix followed by a revert, status 600 |
| [Required capability](examples/required-capability.json) | An optional batch hint is mandatory on one call, error 5700 |
| [Upgrade declined](examples/rejected-upgrade.json) | Ready wallet, error 5750, no submission |
| [Unknown bundle](examples/unknown-bundle.json) | Error 5730 after submission leaves the outcome unresolved |
| [Fallback](examples/fallback.json) | Unsupported method, opt-in, two matching serial submissions |
| [Unsafe fallback](examples/unsafe-fallback.json) | Same serial attempts with `atomicRequired=true`, rejected |

```sh
.lake/build/bin/wallet examples/unsafe-fallback.json
# Expected exit 1 and reason "serial_fallback"
```

With a file the executable reads one JSON document. Without one it reads one
document per line. Exit 0 means a consistent recording, 1 a failed model check
and 2 malformed or unsupported input. Streaming returns the greatest exit code.
A user refusal, a timeout or a partial revert can be valid evidence. Only
`confirmed=true` emits a populated `transactionByCall` vector. A serial
submission has no native batch confirmation in this model.

## Standards and the chosen profile

The reference is the [Final Wallet Call API](https://eips.ethereum.org/EIPS/eip-5792)
at [this source revision](https://github.com/ethereum/EIPs/blob/5b0c8dce4bc67d34082eff7950d44be928641207/EIPS/eip-5792.md).
The wire examples use version `2.0.0`. The checks below assume no extension
overrides the base execution rules.

* **Discovery.** The EIP scopes `atomic` to a chain. A missing advertisement
  means no batching on that chain. An explicit `unsupported` still permits
  sequential batching. `ready` requires an upgrade before a required atomic
  submission. `supported` needs none. This profile uses one live query,
  the selected chain and global `0x0` extensions with explicit `supported`
  booleans. It rejects ambiguous global and local definitions. An unavailable
  query supplies no native capability evidence.
* **Request.** The EIP requires support for every mandatory extension,
  including call-level ones. Only `optional: true` opts out. It requires a
  supplied batch ID to be echoed and duplicate IDs to be rejected. Our
  recording fixes one app, one explicit sender and one chain. It requires
  nonempty calls, lowercase hex IDs of 1–4096 bytes and canonical nonzero
  chain IDs. The minimal-hex rule takes precedence over the EIP example
  spelling `0x01`. Data and addresses compare as bytes. Quantities follow
  [EIP-1474](https://eips.ethereum.org/EIPS/eip-1474#quantity) with a local
  256-bit bound. A missing value remains different from an explicit zero.
* **Execution.** Required atomic execution must be contiguous and leave no
  partial material effects. When `atomicRequired=false`, we allow sequential
  execution even on capable wallets under the send method's permissive rule.
  An atomic report always requires support or a completed upgrade. The
  journal checks consecutive transaction indices in one block for an atomic
  batch. This stronger, observable condition excludes cross-block bundles.
* **Fallback.** The EIP permits serial fallback for unavailable methods. This
  client policy additionally requires explicit opt-in, an idle upgrade state,
  no reused app ID, no mandatory capability at either level, no atomic
  requirement and an explicit `wallet_sendCalls` error of
  [−32601](https://www.jsonrpc.org/specification#error_object) or
  [4200](https://eips.ethereum.org/EIPS/eip-1193#provider-errors).
  Timeouts, user refusal, a failed lookup or a missing discovery entry alone
  never justify resubmission. The recorded serial transactions must have
  identical sender, destination, data, value, order and observed chain.
* **Errors.** The checker tests the evidence for send errors 5700, 5710,
  5720, 5750 and 5760. It reserves 5730 for status lookups. It treats user
  choice, authorization, size limits and provider faults as external facts.
  A recorded −32602 never bypasses input validation. There is no priority
  rule when multiple errors apply.

## Recording contract

The [wire adapter](Wallet/Wire.lean) reads a wrapper around ordinary
[JSON-RPC 2.0](https://www.jsonrpc.org/specification) request and response
pairs. The wrapper, journal and fallback policy are local conventions.

| Field | Interpretation |
| --- | --- |
| `capabilities` | `wallet_getCapabilities` for the sender, optionally listing chains |
| `send` | One `wallet_sendCalls` exchange. A lost response is represented by `timeout: true` in the pair |
| `evidence.priorIds` | Complete previous batch IDs for the same app and sender |
| `evidence.upgrade` | Trusted pre-submission observation of `idle`, `completed` or `declined` |
| `evidence.journal` | Inclusions observed by the last successful poll, each with `transactionIndex`, zero-based `callIndices` and a `receipt` containing only attributed logs |
| `polls` | Ordered `wallet_getCallsStatus` exchanges. One final error is permitted before a terminal status |
| `allowFallback` | Explicit client authorization, default false |
| `fallback` | Optional `eth_chainId` observation and complete successful `eth_sendTransaction` submission pairs under `transactions` |

The [parser](Wallet/Json.lean) rejects repeated keys, accepts integer literals
and bounds JSON nesting. The [RPC projection](Wallet/Rpc.lean) checks matching
envelope IDs and rejects unsupported fields outside extension metadata.
Use small traces. Several consistency checks compare all pairs.

Only the five concrete EIP statuses are modeled. The journal attributes a
nonempty group of calls to each included transaction. Groups form a prefix of
the original order. Each receipt status describes every call in its group.

| Status | Receipt policy in this profile |
| --- | --- |
| 100 pending | An ordered prefix, empty for atomic batches |
| 200 confirmed | Complete call coverage, every receipt successful |
| 400 offchain failure | No included transactions |
| 500 total revert | At least one receipt, every included transaction reverted |
| 600 partial revert | Non-atomic with both successful and reverted receipts |

A terminal report must match the full journal projection, including logs and
reverts. Polls preserve receipt prefixes and the atomic flag. Terminal reports
may only be replayed unchanged in the observed fields. This assumes no reorgs.
It excludes partial serial submissions, custom status codes, general
smart-account semantics where outer and inner success differ, and
`wallet_showCallsStatus`.

Each log may have at most four topics. A reverted receipt must contain no
logs, even if the wallet and journal agree on the same spurious event.
[Trace.reverted_no_logs](Wallet/Audit.lean) proves this for every accepted
journal row. Tentative events can still occur in debug frames.

## Proofs and checks

1. [Batch.lean](Wallet/Batch.lean) proves capability origin, ID freshness,
   mandatory-extension checks and the exact fallback predicate.
2. [Receipts.lean](Wallet/Receipts.lean) proves order and disjointness of
   inclusion rows, persistence of observations, and evidence for a partial revert.
3. [Audit.lean](Wallet/Audit.lean) connects those results to the CLI's
   `Trace.valid` and `Trace.confirmed`. Start with `serial_safety`,
   `atomic_safety`, `confirmed_exactly_once` and `confirmed_attribution`.
   The last theorem proves that every emitted call hash comes from its
   unique successful journal row.
4. [Local checks](scripts/check.sh) run Lean examples, the transitive axiom
   audit, `leanchecker` and [Python reference tests](tests/test_cli.py).
   The tests replay the eight files and cover negotiation and fallback
   matrices, all contiguous splits and outcome assignments for prefixes
   of three calls, polling histories and malformed fields.

For a slower offline sweep, run `python3 tests/test_issuance.py`.
It exercises file creation and exit codes on 2,519 generated inputs,
compares each issued proof against an independent reconstruction and
rechecks a witness per distinct phase, fallback decision, capability mode
and RPC error. The [live SDK suite](integration/evm/README.md) checks
matching Viem executions, including rejected retries.

Optional SDK replay with Node 22+ uses the pinned [Viem](https://www.npmjs.com/package/viem/v/2.58.15)
dependency. Only dependency installation needs registry access.

```sh
npm ci --ignore-scripts --no-audit --no-fund
node tests/viem.mjs
# Optional kernel replay for all 14 SDK traces
node tests/viem.mjs --certificates
```

The [in-memory provider](tests/viem.mjs) checks SDK request parameters,
decoded status and receipt order across eight native traces, then six
two-call fallback combinations. It collapses equal chain observations into
one snapshot. This comparison covers the tested subset of
[Viem's API](https://viem.sh/docs/actions/wallet/sendCalls).

**Trust boundary for the original recording.** The proofs begin at the typed projection. The caller
authenticates the transcript, supplies the complete journal independently,
attributes calls and logs, records any upgrade before submission and verifies
network stability. A matching trace alone cannot establish real execution,
internal call contiguity, material effects, finality, ID unpredictability or
wallet privacy. The checker neither signs nor transmits transactions.
