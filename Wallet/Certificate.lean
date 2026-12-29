import Wallet.Evidence
import Wallet.Recording
import Wallet.Retry

namespace Wallet.Evm.Certificate

private def mk (ctor : String) (args : List String) : String :=
  "(" ++ ctor ++ ".mk " ++ String.intercalate " " args ++ ")"

private def many (f : α → String) (xs : List α) : String :=
  "[" ++ String.intercalate ", " (xs.map f) ++ "]"

private def opt (f : α → String) : Option α → String
  | none => "none"
  | some x => "(some " ++ f x ++ ")"

/-- All other string fields are validated hex. Extension names can contain
arbitrary text, so they are encoded as numeric Unicode scalars. -/
private def extension (s : String) : String :=
  "(String.ofList " ++ many (fun c : Char => "(Char.ofNat " ++ toString c.toNat ++ ")") s.toList ++ ")"

private def context (c : Context) : String :=
  let d := c.discovery
  mk "Context" [mk "Discovery" [toString d.chainListed, reprStr d.atomic, many extension d.extensions],
    reprStr c.upgrade, many reprStr c.priorIds, toString c.allowFallback]

private def payload (p : Payload) : String :=
  mk "Payload" [opt reprStr p.target, opt reprStr p.data, opt toString p.value]

private def capability (c : Capability) : String :=
  mk "Capability" [extension c.name, toString c.optional]

private def batch (b : Batch) : String :=
  mk "Batch" [toString b.chain, reprStr b.sender, opt reprStr b.id, toString b.atomicRequired,
    many capability b.wants, many (fun c => mk "Call" [payload c.payload, many capability c.wants]) b.calls]

private def event (e : EventLog) : String :=
  mk "EventLog" [reprStr e.address, reprStr e.data, many reprStr e.topics]

private def receipt (r : Receipt) : String :=
  mk "Receipt" [many event r.logs, toString r.ok, reprStr r.blockHash, toString r.blockNumber,
    toString r.gasUsed, reprStr r.txHash]

private def report (r : Report) : String :=
  mk "Report" [reprStr r.query, reprStr r.id, toString r.chain, toString r.atomic, reprStr r.stage,
    many receipt r.receipts]

private def inclusion (r : Inclusion) : String :=
  mk "Inclusion" [receipt r.receipt, toString r.index, many toString r.callIndices]

private def fallback (f : Fallback) : String :=
  mk "Fallback" [toString f.chain, many (fun t => mk "Tx" [reprStr t.sender, payload t.payload]) f.sent]

private def signed (n : Int) : String := "(" ++ toString n ++ ")"

private def reply : Reply → String
  | .accepted id => "(Wallet.Reply.accepted " ++ reprStr id ++ ")"
  | .fault code => "(Wallet.Reply.fault " ++ signed code ++ ")"
  | .timeout => "Wallet.Reply.timeout"

private def trace (t : Trace) : String :=
  mk "Trace" [context t.ctx, batch t.batch, reply t.reply, many report t.reports,
    opt signed t.lookupFault, many inclusion t.journal, opt fallback t.fallback]

private def position (p : Position) : String :=
  mk "Position" [reprStr p.blockHash, toString p.blockNumber, reprStr p.txHash, toString p.txIndex]

private def minedLog (l : MinedLog) : String :=
  mk "MinedLog" [event l.event, position l.location, toString l.index, toString l.removed]

private def minedReceipt (r : MinedReceipt) : String :=
  mk "MinedReceipt" [position r.location, reprStr r.sender, reprStr r.target, toString r.ok,
    toString r.gasUsed, toString r.cumulativeGasUsed, toString r.gasPrice, many minedLog r.logs]

private def frameLog (l : FrameLog) : String :=
  mk "FrameLog" [event l.event, toString l.position, toString l.index]

private def frame (f : Frame) : String :=
  let kind := match f.kind with | .call => "Kind.call" | .delegate => "Kind.delegate"
  mk "Frame" [kind, reprStr f.sender, reprStr f.target, reprStr f.input, toString f.value,
    toString f.ok, many frameLog f.logs]

private def action (a : Action) : String :=
  mk "Action" [frame a.frame, many frame a.nested]

private def transaction (t : Transaction) : String :=
  mk "Transaction" [position t.location, toString t.chain, reprStr t.sender, reprStr t.target,
    reprStr t.input, toString t.value, toString t.gasPrice, toString t.nonce, minedReceipt t.receipt,
    frame t.root, toString t.gasUsed, many action t.children]

private def wireHex (raw : ByteArray) : String := Id.run do
  let mut out := ""
  for byte in raw do
    out := (out.push (byte.toNat / 16).digitChar).push (byte.toNat % 16).digitChar
  return out

/-- The kernel needs more recursion for the 3466-character Multicall
envelope in the live dynamic-length sweep. Keep existing short proofs stable. -/
def render (raw : ByteArray) (x : Capture) : String :=
  let depth := if x.transactions.any (fun tx => tx.input.utf8ByteSize > 1536) then 65536 else 10000
  "import Wallet.Evidence\nopen Wallet Wallet.Evm\n" ++
  s!"set_option maxRecDepth {depth}\nset_option maxHeartbeats 4000000\n" ++
  "-- json-utf8-hex " ++ wireHex raw ++ "\n" ++
  "def sample : Capture := " ++ mk "Capture" [trace x.trace, many transaction x.transactions] ++ "\n" ++
  "theorem accepted : sample.valid = true := by\n" ++
  "  apply Capture.valid_iff.mpr\n" ++
  "  refine ⟨by decide +kernel, by decide +kernel, by decide +kernel, ?_, ?_,\n" ++
  "    by decide +kernel, by decide +kernel, by rfl⟩\n" ++
  "  · simp only [Capture.binding, sample, List.all_cons, List.all_nil, Bool.and_eq_true,\n" ++
  "      Transaction.bound, decide_eq_true_eq, and_true]\n" ++
  "    repeat' first | rfl | apply And.intro | decide +kernel\n" ++
  "  · exact Capture.envelope_of (by rfl)\n" ++
  "theorem certified : sample.Evidence ∧\n" ++
  s!"    sample.attempted = {many toString x.attempted} ∧ sample.committed = {many toString x.committed} ∧\n" ++
  s!"    sample.skipped = {many toString x.skipped} ∧ sample.logOwners = {many toString x.logOwners} ∧\n" ++
  s!"    sample.confirmed = {x.confirmed} ∧ sample.trace.transactionByCall = " ++
  many (opt reprStr) x.trace.transactionByCall ++ " := by\n" ++
  "  refine ⟨Capture.evidence accepted, ?_⟩\n" ++
  "  simp only [Capture.confirmed, Trace.transactionByCall, Trace.confirmed, accepted, Capture.trace_valid accepted]\n" ++
  "  decide +kernel\n#print axioms certified\n"

private def walletDecision (d : Trace.Decision) : String :=
  mk "Trace.Decision" [toString d.valid, toString d.confirmed, reprStr d.phase, reprStr d.fallback,
    opt signed d.rpcError, reprStr d.atomicCapability, toString d.calls, toString d.polls,
    toString d.receipts, many (opt reprStr) d.transactionByCall, opt reprStr d.reason]

def renderWallet (raw : ByteArray) (x : Recording) : String :=
  "import Wallet.Recording\nopen Wallet\n" ++
  "set_option maxRecDepth 10000\nset_option maxHeartbeats 4000000\n" ++
  "-- json-utf8-hex " ++ wireHex raw ++ "\n" ++
  "def sample : Recording := " ++ mk "Recording" [trace x.trace, many reprStr x.serialHashes] ++ "\n" ++
  "theorem accepted : sample.valid = true := by decide +kernel\n" ++
  "theorem certified : sample.Evidence ∧ sample.trace.decision =\n    " ++
    walletDecision x.trace.decision ++ " := by\n" ++
  "  exact ⟨Recording.evidence accepted, by decide +kernel⟩\n#print axioms certified\n"

private def sdkReport (r : SdkReport) : String :=
  let row := fun (p : String × Bool) => "(" ++ reprStr p.1 ++ ", " ++ toString p.2 ++ ")"
  mk "SdkReport" [toString r.chain, toString r.atomic, extension r.label, toString r.code,
    many row r.receipts]

private def sdkDecision (d : FallbackRun.Decision) : String :=
  mk "FallbackRun.Decision" [toString d.valid, toString d.confirmed, toString d.executionMatches,
    signed d.rpcError, toString d.sdkStatus, reprStr d.phase, reprStr d.fallback,
    many (opt reprStr) d.transactionByCall, many toString d.observedCommitted, opt reprStr d.reason]

def renderViem (raw : ByteArray) (x : FallbackRun) : String :=
  let run := mk "FallbackRun" [batch x.batch, signed x.code, extension x.message, toString x.optIn,
    fallback x.plan, many reprStr x.hashes, reprStr x.id, sdkReport x.pending, sdkReport x.final,
    many transaction x.transactions]
  "import Wallet.Retry\nopen Wallet Wallet.Evm\n" ++
  "set_option maxRecDepth 10000\nset_option maxHeartbeats 4000000\n" ++
  "-- json-utf8-hex " ++ wireHex raw ++ "\n" ++
  "def sample : FallbackRun := " ++ run ++ "\n" ++
  "theorem executed : sample.executionMatches = true := by decide +kernel\n" ++
  "theorem policy : sample.valid = " ++ toString x.valid ++ " := by\n" ++
  "  rw [Bool.eq_iff_iff, FallbackRun.policy_iff executed]\n" ++
  "  decide +kernel\n" ++
  "theorem certified : sample.Evidence ∧ sample.decision =\n    " ++
    sdkDecision x.decision ++ " := by\n" ++
  "  refine ⟨FallbackRun.evidence executed, ?_⟩\n" ++
  "  simp only [FallbackRun.decision, policy, executed, Trace.transactionByCall,\n" ++
  "    FallbackRun.no_native_confirmation]\n" ++
  "  decide +kernel\n#print axioms certified\n"

end Wallet.Evm.Certificate
