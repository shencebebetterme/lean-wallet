import Wallet.Receipts

/-! End-to-end properties of the same decision procedure used by the CLI. -/

namespace Wallet

structure Trace where
  ctx : Context
  batch : Batch
  reply : Reply
  reports : List Report
  lookupFault : Option Int
  journal : Journal
  fallback : Option Fallback
  deriving Repr, DecidableEq

namespace Trace

/-- A failed lookup may leave the outcome unknown. A client must not switch
    to the serial path after observing a batch ID. -/
def lookupOk (t : Trace) : Bool :=
  match t.lookupFault with
  | none => true
  | some code =>
    decide (code ∈ [-32601, -32602, -32603, 4200, 4900, 4901, 5730]) &&
      t.reports.all (fun r => decide (r.stage = .pending))

def noBatch (t : Trace) : Bool :=
  decide (t.reports = [] ∧ t.lookupFault = none ∧ t.journal = [])

def serialOk (t : Trace) : Bool :=
  match t.fallback with
  | none => true
  | some plan =>
    fallbackAllowed t.ctx t.batch t.reply && decide (plan = serialPlan t.batch)

/-- Stable diagnostic codes. The verdict and failure message use these same
    predicates, including the polarity of each test. -/
def checks (t : Trace) : List (String × Bool) :=
  [("empty_calls", !t.batch.calls.isEmpty), ("upgrade", t.ctx.upgradePossible),
   ("serial_fallback", t.serialOk),
   ("reverted_logs", t.journal.receipts.all fun r => r.ok || r.logs.isEmpty)] ++
  match t.reply with
  | .accepted id =>
    [("negotiation_or_id", accepts t.ctx t.batch id),
     ("inclusion_order", t.journal.ordered t.batch.calls.length),
     ("status_or_receipts", history t.reports t.ctx t.batch id t.journal),
     ("lookup_error", t.lookupOk)]
  | .fault code =>
    [("unexpected_error", faultMatches t.ctx t.batch code),
     ("batch_after_error", t.noBatch)]
  | .timeout => [("batch_after_timeout", t.noBatch)]

def valid (t : Trace) : Bool := t.checks.all Prod.snd

def confirmed (t : Trace) : Bool :=
  t.valid && decide (t.reports.getLast?.map Report.stage = some .confirmed)

variable {t : Trace} {id : String} {plan : Fallback} {r : Report}

/-- A tentative trace event of a reverted transaction must never be
presented as a committed receipt log, even in a matching wallet journal. -/
theorem reverted_no_logs (ok : t.valid = true) {r : Receipt}
    (mem : r ∈ t.journal.receipts) (reverted : r.ok = false) : r.logs = [] := by
  have test : ("reverted_logs", t.journal.receipts.all fun e => e.ok || e.logs.isEmpty) ∈ t.checks :=
    by simp [checks]
  have pass := List.all_eq_true.mp ok _ test
  simpa [reverted] using List.all_eq_true.mp pass r mem

theorem valid_serial (ok : t.valid = true) (has : t.fallback = some plan) :
    fallbackAllowed t.ctx t.batch t.reply = true ∧ plan = serialPlan t.batch := by
  have test : ("serial_fallback", t.serialOk) ∈ t.checks := by simp [checks]
  have pass := List.all_eq_true.mp ok _ test
  simpa [serialOk, has] using pass

/-- Fallback cannot silently drop a required extension or move, add, omit
    or reorder payloads. Only method unavailability can authorize this path. -/
theorem serial_safety (ok : t.valid = true) (has : t.fallback = some plan) :
    (t.reply = .fault (-32601) ∨ t.reply = .fault 4200) ∧
    t.ctx.allowFallback = true ∧ t.batch.atomicRequired = false ∧
    (∀ f ∈ t.batch.features, f.optional = true) ∧
    plan.chain = t.batch.chain ∧
    (∀ i : Nat, plan.sent[i]? = t.batch.calls[i]?.map (fun call => Tx.mk t.batch.sender call.payload)) := by
  obtain ⟨allowed, rfl⟩ := valid_serial ok has
  obtain ⟨unsupported, optIn, atomic, _, _, optional⟩ := of_decide_eq_true allowed
  exact ⟨unsupported, optIn, atomic, List.all_eq_true.mp optional, rfl, plan_preserves_order _⟩

theorem no_downgrade (ok : t.valid = true) (required : t.batch.atomicRequired = true) :
    t.fallback = none := by
  cases h : t.fallback with
  | none => rfl
  | some _ =>
    have no := (serial_safety ok h).2.2.1
    simp [required] at no

theorem no_resubmit (ok : t.valid = true)
    (notMissing : t.reply ≠ .fault (-32601) ∧ t.reply ≠ .fault 4200) :
    t.fallback = none := by
  cases h : t.fallback with
  | none => rfl
  | some _ =>
    exact False.elim (notMissing.2 ((serial_safety ok h).1.resolve_left notMissing.1))

theorem no_batch_evidence (ok : t.valid = true)
    (noId : ∀ id, t.reply ≠ .accepted id) :
    t.reports = [] ∧ t.lookupFault = none ∧ t.journal = [] := by
  have pass : t.noBatch = true := by
    cases h : t.reply with
    | accepted id => exact False.elim (noId id h)
    | fault code =>
      exact List.all_eq_true.mp ok ("batch_after_error", t.noBatch) (by simp [checks, h])
    | timeout =>
      exact List.all_eq_true.mp ok ("batch_after_timeout", t.noBatch) (by simp [checks, h])
  exact of_decide_eq_true pass

theorem native (ok : t.valid = true) (accepted : t.reply = .accepted id) :
    accepts t.ctx t.batch id = true ∧ t.journal.ordered t.batch.calls.length = true ∧
    history t.reports t.ctx t.batch id t.journal = true ∧ t.lookupOk = true := by
  simp only [valid, checks, accepted, List.all_append, Bool.and_eq_true,
    List.all_cons, List.all_nil, and_true] at ok
  exact ok.2

theorem binding (ok : t.valid = true) (mem : r ∈ t.reports) :
    ∃ id, t.reply = .accepted id ∧ accepts t.ctx t.batch id = true ∧
      r.matchesBatch t.ctx t.batch id t.journal = true := by
  by_cases h : ∃ id, t.reply = .accepted id
  · obtain ⟨id, eq⟩ := h
    obtain ⟨accept, _, hist, _⟩ := native ok eq
    exact ⟨id, eq, accept, history_mem hist mem⟩
  · have empty := (no_batch_evidence ok (not_exists.mp h)).1
    simp [empty] at mem

theorem atomic_safety (ok : t.valid = true) (required : t.batch.atomicRequired = true)
    (mem : r ∈ t.reports) :
    (t.ctx.discovery.atomic = .supported ∨
      (t.ctx.discovery.atomic = .ready ∧ t.ctx.upgrade = .completed)) ∧
    r.atomic = true ∧ r.stage ≠ .partialRevert ∧
    (∀ i (hi : i < t.journal.length), t.journal[i].index = t.journal.start + i) := by
  obtain ⟨_, _, accept, consistent⟩ := binding ok mem
  obtain ⟨_, _, _, guarantee, evidence, _⟩ := of_decide_eq_true consistent
  have flag := guarantee required
  refine ⟨accepts_required accept required, flag, ?_, Journal.no_gaps (evidence flag).2⟩
  intro partialStage
  have no := (Report.partial_evidence consistent partialStage).1
  simp [required] at no

/-- When the CLI prints confirmed=true, every requested call index occurs
    exactly once in the supplied inclusion journal, in request order. The
    final wallet report agrees with that journal, including attributed logs. -/
theorem confirmed_exactly_once (yes : t.confirmed = true) :
    t.fallback = none ∧ t.lookupFault = none ∧
    (∃ id r, t.reply = .accepted id ∧ t.reports.getLast? = some r ∧
      r.query = id ∧ r.id = id ∧ r.chain = t.batch.chain ∧ r.receipts = t.journal.receipts) ∧
    (∀ tx ∈ t.journal.receipts, tx.ok = true) ∧
    (∀ i, t.journal.calls.count i = if i < t.batch.calls.length then 1 else 0) ∧
    (∀ i (hi : i < t.journal.calls.length), t.journal.calls[i] = i) := by
  obtain ⟨ok, last⟩ := Bool.and_eq_true_iff.mp yes
  obtain ⟨r, hr, stage⟩ := Option.map_eq_some_iff.mp (of_decide_eq_true last)
  have mem := List.mem_of_getLast? hr
  obtain ⟨id, accepted, _, consistent⟩ := binding ok mem
  obtain ⟨query, result, chain, _⟩ := of_decide_eq_true consistent
  obtain ⟨receipts, rest⟩ := Report.confirmed_coverage consistent stage
  have serial := no_resubmit ok (by simp [accepted])
  have lookup := (native ok accepted).2.2.2
  have noFault : t.lookupFault = none := by
    cases failed : t.lookupFault with
    | none => rfl
    | some code =>
      simp [lookupOk, failed, List.all_eq_true] at lookup
      have := lookup.2 r mem
      simp [stage] at this
  exact ⟨serial, noFault, ⟨id, r, accepted, hr, query, result, chain, receipts⟩, rest⟩

/-- The CLI emits this vector only for a confirmed native trace. Two call
    indices sharing a transaction have the same hash in the output. -/
def transactionByCall (t : Trace) : List (Option String) :=
  if t.confirmed then
    (List.range t.batch.calls.length).map fun i =>
      (t.journal.lookup i).map (fun row => row.receipt.txHash)
  else []

theorem confirmed_attribution (yes : t.confirmed = true) (i : Nat) (hi : i < t.batch.calls.length) :
    ∃ row ∈ t.journal, row.receipt.ok = true ∧
      t.transactionByCall[i]? = some (some row.receipt.txHash) ∧
      (∀ other ∈ t.journal, i ∈ other.callIndices ↔ other = row) := by
  obtain ⟨_, _, ⟨_, _, accepted, _⟩, successes, count, _⟩ := confirmed_exactly_once yes
  have ok := (Bool.and_eq_true_iff.mp yes).1
  have ordered := (native ok accepted).2.1
  have mem : i ∈ t.journal.calls := List.count_pos_iff.mp (by simp [count i, hi])
  obtain ⟨row, inRows, found, unique⟩ := Journal.lookup_unique (Journal.indices ordered).1 mem
  have inReceipts : row.receipt ∈ t.journal.receipts := List.mem_map.mpr ⟨row, inRows, rfl⟩
  refine ⟨row, inRows, successes _ inReceipts, ?_, unique⟩
  simp [transactionByCall, yes, hi, found]

theorem required_origin {ads : List Advertisement} (ok : t.valid = true)
    (accepted : t.reply = .accepted id) (source : t.ctx.discovery = project t.batch.chain ads)
    (f : Capability) (used : f ∈ t.batch.wants ∨ ∃ call ∈ t.batch.calls, f ∈ call.wants)
    (required : f.optional = false) :
    ∃ ad ∈ ads, (ad.chain = t.batch.chain ∨ ad.chain = 0) ∧ (f.name, true) ∈ ad.extensions := by
  have supported := accepts_capabilities (native ok accepted).1 f used required
  rw [source] at supported
  exact extension_origin.mp supported

end Trace
end Wallet
