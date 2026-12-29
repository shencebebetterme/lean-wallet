import Wallet.Evidence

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

private def reply : Reply → String
  | .accepted id => "(Wallet.Reply.accepted " ++ reprStr id ++ ")"
  | .fault code => "(Wallet.Reply.fault " ++ reprStr code ++ ")"
  | .timeout => "Wallet.Reply.timeout"

private def trace (t : Trace) : String :=
  mk "Trace" [context t.ctx, batch t.batch, reply t.reply, many report t.reports,
    opt reprStr t.lookupFault, many inclusion t.journal, opt fallback t.fallback]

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

def render (raw : ByteArray) (x : Capture) : String :=
  "import Wallet.Evidence\nopen Wallet Wallet.Evm\n" ++
  "set_option maxRecDepth 10000\nset_option maxHeartbeats 4000000\n" ++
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

end Wallet.Evm.Certificate
