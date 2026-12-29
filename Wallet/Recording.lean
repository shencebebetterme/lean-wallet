import Wallet.Audit

/-! Separate serial RPC responses from confirmed inclusion evidence.
A fallback transaction hash records submission, never native confirmation. -/
namespace Wallet

namespace Trace

structure Decision where
  valid : Bool
  confirmed : Bool
  phase : String
  fallback : String
  rpcError : Option Int
  atomicCapability : Atomic
  calls : Nat
  polls : Nat
  receipts : Nat
  transactionByCall : List (Option String)
  reason : Option String
  deriving DecidableEq

private def phase (t : Trace) : String :=
  if !t.valid then "invalid"
  else if t.fallback.isSome then "serial_submitted"
  else if t.lookupFault.isSome then "lookup_error"
  else match t.reply with
  | .fault _ => "rpc_error"
  | .timeout => "timeout"
  | .accepted _ =>
    match t.reports.getLast?.map Report.stage with
    | none => "submitted"
    | some .pending => "pending"
    | some .confirmed => "confirmed"
    | some .offchain => "offchain_failure"
    | some .reverted => "reverted"
    | some .partialRevert => "partial_revert"

/-- All fields used by the ordinary JSON verdict. -/
def decision (t : Trace) : Decision :=
  let fault := match t.reply with
    | .fault code => some code
    | _ => t.lookupFault
  let fallback :=
    if !t.valid then "blocked"
    else if t.fallback.isSome then "observed"
    else if fallbackAllowed t.ctx t.batch t.reply then "eligible"
    else "blocked"
  ⟨t.valid, t.confirmed, t.phase, fallback, fault, t.ctx.discovery.atomic,
   t.batch.calls.length, t.reports.length, t.journal.length, t.transactionByCall,
   (t.checks.find? fun kv => !kv.2).map Prod.fst⟩

variable {t : Trace}

/-- Polling can add a receipt suffix. A terminal report is immutable
through the rest of this same-chain recording. -/
theorem reports_persist (ok : t.valid = true) {i k : Nat}
    (hi : i < t.reports.length) (hk : k < t.reports.length) (lt : i < k) :
    t.reports[i].receipts <+: t.reports[k].receipts ∧
    (t.reports[i].stage ≠ .pending → t.reports[i] = t.reports[k]) ∧
    t.reports[i].atomic = t.reports[k].atomic := by
  obtain ⟨_, h, _⟩ := binding ok (List.getElem_mem hi)
  exact history_persistent (native ok h).2.2.1 hi hk lt

/-- Partial failure is backed by both outcomes in the same journal. -/
theorem partial_outcomes (ok : t.valid = true) {r : Report}
    (mem : r ∈ t.reports) (stage : r.stage = .partialRevert) :
    t.batch.atomicRequired = false ∧ r.atomic = false ∧
      (∃ x ∈ t.journal.receipts, x.ok = true) ∧ (∃ y ∈ t.journal.receipts, y.ok = false) := by
  obtain ⟨_, _, _, consistent⟩ := binding ok mem
  exact Report.partial_evidence consistent stage

end Trace

structure Recording where
  trace : Trace
  serialHashes : List String

namespace Recording

def bound (x : Recording) : Bool :=
  decide (x.serialHashes.Nodup ∧
    x.serialHashes.length = (x.trace.fallback.map (fun f => f.sent.length)).getD 0)

def valid (x : Recording) : Bool := x.trace.valid && x.bound

variable {x : Recording}

def Submission (x : Recording) (plan : Fallback) : Prop :=
    (x.trace.reply = .fault (-32601) ∨ x.trace.reply = .fault 4200) ∧
    x.trace.ctx.allowFallback = true ∧ x.trace.batch.atomicRequired = false ∧
    (∀ f ∈ x.trace.batch.features, f.optional = true) ∧
    plan.chain = x.trace.batch.chain ∧ x.trace.confirmed = false ∧
    x.trace.transactionByCall = [] ∧ x.serialHashes.Nodup ∧
    x.serialHashes.length = x.trace.batch.calls.length ∧
    (∀ i (hi : i < x.trace.batch.calls.length), ∃ hash,
      x.serialHashes[i]? = some hash ∧
      plan.sent[i]? = some ⟨x.trace.batch.sender, x.trace.batch.calls[i].payload⟩)

theorem submitted (ok : x.valid = true) {plan : Fallback} (has : x.trace.fallback = some plan) :
    x.Submission plan := by
  obtain ⟨good, hashes⟩ := Bool.and_eq_true_iff.mp ok
  obtain ⟨distinct, len⟩ := of_decide_eq_true hashes
  obtain ⟨missing, optIn, direct, optional, chain, order⟩ := Trace.serial_safety good has
  have no : x.trace.confirmed = false := by
    apply Bool.eq_false_iff.mpr
    intro yes
    have clear := (Trace.confirmed_exactly_once yes).1
    simp [has] at clear
  have planEq := (Trace.valid_serial good has).2
  have size : x.serialHashes.length = x.trace.batch.calls.length := by
    simpa [has, planEq, serialPlan] using len
  refine ⟨missing, optIn, direct, optional, chain, no,
    by simp [Trace.transactionByCall, no], distinct, size, ?_⟩
  intro i hi
  have pos := size.symm ▸ hi
  exact ⟨_, List.getElem?_eq_getElem pos, by simp [order, hi]⟩

/-- Safety across all ordinary outcomes. These conclusions use the
validated recording alone, with no expected verdict supplied by the user. -/
def Evidence (x : Recording) : Prop :=
  let t := x.trace
  (∀ i k (hi : i < t.reports.length) (hk : k < t.reports.length), i < k →
    t.reports[i].receipts <+: t.reports[k].receipts ∧
    (t.reports[i].stage ≠ .pending → t.reports[i] = t.reports[k]) ∧
    t.reports[i].atomic = t.reports[k].atomic) ∧
  (∀ r ∈ t.journal.receipts, r.ok = false → r.logs = []) ∧
  (∀ r ∈ t.reports, r.stage = .partialRevert → t.batch.atomicRequired = false ∧
    r.atomic = false ∧ (∃ a ∈ t.journal.receipts, a.ok = true) ∧
    (∃ b ∈ t.journal.receipts, b.ok = false)) ∧
  (t.batch.atomicRequired = true → ∀ r ∈ t.reports,
    (t.ctx.discovery.atomic = .supported ∨
      (t.ctx.discovery.atomic = .ready ∧ t.ctx.upgrade = .completed)) ∧
    r.atomic = true ∧ r.stage ≠ .partialRevert ∧
    (∀ i (hi : i < t.journal.length), t.journal[i].index = t.journal.start + i)) ∧
  (∀ id, t.reply = .accepted id → id ∉ t.ctx.priorIds ∧ t.fallback = none ∧
    (∀ f ∈ t.batch.features, f.optional = false → f.name ∈ t.ctx.discovery.extensions)) ∧
  ((∀ id, t.reply ≠ .accepted id) → t.reports = [] ∧ t.lookupFault = none ∧ t.journal = []) ∧
  (t.confirmed = true → (∀ i, t.journal.calls.count i =
    if i < t.batch.calls.length then 1 else 0) ∧
    ∀ i (hi : i < t.batch.calls.length), ∃ row ∈ t.journal, row.receipt.ok = true ∧
      t.transactionByCall[i]? = some (some row.receipt.txHash) ∧
      ∀ other ∈ t.journal, i ∈ other.callIndices ↔ other = row) ∧
  (∀ plan, t.fallback = some plan → x.Submission plan)

theorem evidence (ok : x.valid = true) : x.Evidence := by
  have good := (Bool.and_eq_true_iff.mp ok).1
  refine ⟨fun _ _ => Trace.reports_persist good,
    fun _ => Trace.reverted_no_logs good, fun _ => Trace.partial_outcomes good,
    fun required _ => Trace.atomic_safety good required,
    ?_, Trace.no_batch_evidence good,
    fun yes => ⟨(Trace.confirmed_exactly_once yes).2.2.2.2.1, Trace.confirmed_attribution yes⟩,
    fun _ => submitted ok⟩
  intro id accepted
  have accept := (Trace.native good accepted).1
  exact ⟨(accepts_fresh accept).1, Trace.no_resubmit good (by simp [accepted]),
    fun f mem => accepts_capabilities accept f ((Batch.mem_features _ _).mp mem)⟩

end Recording
end Wallet
