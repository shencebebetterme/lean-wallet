import Wallet.Multicall
import Wallet.Audit

/-! Derive an inclusion journal from observed transactions. For an atomic
    failure the journal contains the attempted prefix, including the first
    failing operation. All effects of that transaction are rolled back. -/

namespace Wallet.Evm

/-- Allocate indices by traversal, never by looking up a payload. -/
def deriveFrom (atomic : Bool) (start : Nat) : List Transaction → Journal
  | [] => []
  | t :: ts =>
    let n := (t.actions atomic).length
    ⟨t.receipt.project, t.location.txIndex, List.range' start n⟩ ::
      deriveFrom atomic (start + n) ts

theorem derived_calls (atomic : Bool) (start : Nat) (ts : List Transaction) :
    (deriveFrom atomic start ts).calls =
      List.range' start (ts.flatMap (fun t => t.actions atomic)).length := by
  induction ts generalizing start with
  | nil => rfl
  | cons t ts ih =>
    change List.range' start (t.actions atomic).length ++
      (deriveFrom atomic (start + (t.actions atomic).length) ts).calls = _
    rw [ih, List.range'_append_1, List.flatMap_cons, List.length_append]

theorem derived_receipts (atomic : Bool) (start : Nat) (ts : List Transaction) :
    (deriveFrom atomic start ts).receipts = ts.map fun t => t.receipt.project := by
  induction ts generalizing start with
  | nil => rfl
  | cons t ts ih =>
    change t.receipt.project :: (deriveFrom atomic (start + (t.actions atomic).length) ts).receipts = _
    rw [ih, List.map_cons]

/-- Running totals bind the tracer's cumulative figure to the individual
    receipt quantities used by wallet_getCallsStatus. -/
def gasTotals (start : Nat) : List Transaction → List Nat
  | [] => []
  | t :: ts =>
    let total := start + t.receipt.gasUsed
    total :: gasTotals total ts

theorem gas_prefix (start : Nat) (ts : List Transaction) (i : Nat) (h : i < ts.length) :
    (gasTotals start ts)[i]? =
      some (start + ((ts.take (i + 1)).map (fun t => t.receipt.gasUsed)).sum) := by
  induction ts generalizing start i with
  | nil => simp at h
  | cons t ts ih =>
    cases i with
    | zero => simp [gasTotals]
    | succ i =>
      simpa [gasTotals, Nat.add_assoc] using ih (start + t.receipt.gasUsed) i
        (Nat.lt_of_succ_lt_succ h)

def terminal (ts : List Transaction) : Stage :=
  if ts.all (fun tx => tx.receipt.ok) then .confirmed
  else if ts.any (fun tx => tx.receipt.ok) then .partialRevert
  else .reverted

structure Capture where
  trace : Trace
  transactions : List Transaction

namespace Capture

def atomic (x : Capture) := x.trace.batch.atomicRequired
def target (x : Capture) := (x.transactions.head?.map Transaction.target).getD ""
def inputs (x : Capture) := x.trace.batch.calls.map (fun c => c.payload.data.getD "0x")
def actions (x : Capture) := x.transactions.flatMap (fun t => t.actions x.atomic)
def observed (x : Capture) := x.actions.map (fun a => a.frame.input)
def journal (x : Capture) := deriveFrom x.atomic 0 x.transactions
def attempted (x : Capture) := x.journal.calls
def committed (x : Capture) :=
  (x.journal.filter (fun row => row.receipt.ok)).flatMap Inclusion.callIndices
def skipped (x : Capture) := (List.range x.trace.batch.calls.length).drop x.attempted.length

/-- This adapter generates native sends with no extensions or upgrades. It
    uses one Multicall transaction when atomicity is requested, otherwise
    one transaction per call. The EIP permits other wallet implementations. -/
def profile (x : Capture) : Bool :=
  let b := x.trace.batch
  decide (x.transactions ≠ [] ∧ b.id.isSome = true ∧ b.wants = [] ∧
    x.trace.ctx.upgrade = .idle ∧
    x.trace.ctx.discovery.atomic = (if x.atomic then Atomic.supported else Atomic.unsupported) ∧
    b.calls.all (fun c => decide (c.wants = [] ∧ c.payload.target = some x.target ∧
      c.payload.data.isSome = true ∧ c.payload.value.getD 0 = 0)) = true ∧
    x.trace.reports.all (fun r => decide (r.atomic = x.atomic)) = true ∧
    x.trace.reports.getLast?.map Report.stage = some (terminal x.transactions))

/-- The harness mines just this batch in a fresh block. Check both block-wide
    indices (transaction and log) and sender nonce order. -/
def blockOrder (x : Capture) : Bool :=
  let ts : List Transaction := x.transactions
  let logs : List MinedLog := ts.flatMap fun tx => tx.receipt.logs
  let firstNonce : Nat := (ts.head?.map Transaction.nonce).getD 0
  decide (ts.Pairwise (fun a b => a.location.blockHash = b.location.blockHash ∧
      a.location.blockNumber = b.location.blockNumber)) &&
    decide ((ts.map fun t => t.location.txIndex) = List.range ts.length) &&
    decide (ts.map Transaction.nonce = List.range' firstNonce ts.length) &&
    decide (logs.map MinedLog.index = List.range logs.length) &&
    ts.all (fun t => 21000 ≤ t.receipt.gasUsed) &&
    decide (ts.map Transaction.gasUsed = gasTotals 0 ts)

def binding (x : Capture) : Bool :=
  x.transactions.all (fun t => t.bound x.trace.batch.chain x.trace.batch.sender x.target x.atomic)

def envelope (x : Capture) : Bool :=
  if x.atomic then
    match x.transactions with
    | [t] => decide (t.input = Abi.multicall x.inputs)
    | _ => false
  else decide (x.transactions.map Transaction.input = x.inputs)

/-- No trailing attempted calls after an atomic revert. A failed serial call
    does not prevent later calls in the same request. -/
def steps (x : Capture) : Bool :=
  if x.atomic then
    match x.transactions with
    | [t] =>
      if t.receipt.ok then
        decide (x.observed = x.inputs ∧ t.children.all (fun a => a.frame.ok) = true)
      else
        decide (x.observed <+: x.inputs ∧
          t.children.dropLast.all (fun a => a.frame.ok) = true ∧
          t.children.getLast?.map (fun a => a.frame.ok) = some false)
    | _ => false
  else decide (x.observed = x.inputs)

def logProjection (x : Capture) : Bool :=
  x.transactions.all (fun tx => tx.logsMatch x.atomic)

def checks (x : Capture) : List (String × Bool) :=
  [("wallet_transcript", x.trace.valid), ("execution_profile", x.profile),
   ("block_order", x.blockOrder), ("transaction_binding", x.binding),
   ("calldata", x.envelope), ("execution_steps", x.steps),
   ("frame_logs", x.logProjection), ("derived_journal", decide (x.journal = x.trace.journal))]

def valid (x : Capture) : Bool := x.checks.all Prod.snd
def confirmed (x : Capture) : Bool := x.valid && x.trace.confirmed

variable {x : Capture}

theorem valid_iff :
    x.valid = true ↔ x.trace.valid = true ∧ x.profile = true ∧ x.blockOrder = true ∧
      x.binding = true ∧ x.envelope = true ∧ x.steps = true ∧ x.logProjection = true ∧
      x.journal = x.trace.journal := by
  simp [valid, checks]

theorem trace_confirmed (h : x.confirmed = true) : x.trace.confirmed = true :=
  (Bool.and_eq_true_iff.mp h).2

theorem trace_valid (h : x.valid = true) : x.trace.valid = true := (valid_iff.mp h).1

theorem journal_agrees (h : x.valid = true) : x.journal = x.trace.journal := by
  obtain ⟨_, _, _, _, _, _, _, matchRows⟩ := valid_iff.mp h
  exact matchRows

theorem transaction_logs (h : x.valid = true) {tx : Transaction} (mem : tx ∈ x.transactions) :
    tx.logsMatch x.atomic = true := by
  obtain ⟨_, _, _, _, _, _, logs, _⟩ := valid_iff.mp h
  exact List.all_eq_true.mp logs tx mem

theorem transaction_bound (h : x.valid = true) {tx : Transaction} (mem : tx ∈ x.transactions) :
    tx.bound x.trace.batch.chain x.trace.batch.sender x.target x.atomic = true := by
  obtain ⟨_, _, _, bind, _⟩ := valid_iff.mp h
  exact List.all_eq_true.mp bind tx mem

theorem tracer_gas (h : x.valid = true) (i : Nat) (hi : i < x.transactions.length) :
    x.transactions[i].gasUsed =
      ((x.transactions.take (i+1)).map (fun t => t.receipt.gasUsed)).sum := by
  obtain ⟨_, _, ordered, _⟩ := valid_iff.mp h
  have totals : x.transactions.map Transaction.gasUsed = gasTotals 0 x.transactions :=
    of_decide_eq_true (Bool.and_eq_true_iff.mp ordered).2
  have prefixGas := gas_prefix 0 x.transactions i hi
  rw [← totals] at prefixGas
  simpa [hi] using prefixGas

theorem atomic_envelope (h : x.valid = true) (required : x.trace.batch.atomicRequired = true) :
    ∃ tx, x.transactions = [tx] ∧ tx.input = Abi.multicall x.inputs := by
  obtain ⟨_, _, _, _, env, _⟩ := valid_iff.mp h
  unfold envelope at env
  simp only [show x.atomic = true from required, ite_true] at env
  split at env
  · rename_i t only
    exact ⟨t, only, of_decide_eq_true env⟩
  · contradiction

theorem observed_prefix (h : x.valid = true) : x.observed <+: x.inputs := by
  obtain ⟨_, _, _, _, _, run, _⟩ := valid_iff.mp h
  unfold steps at run
  split at run
  · split at run
    · split at run
      · rw [(of_decide_eq_true run).1]
        exact List.prefix_rfl
      · exact (of_decide_eq_true run).1
    · contradiction
  · rw [of_decide_eq_true run]
    exact List.prefix_rfl

/-- Equal bytes in different slots do not collapse attribution. -/
theorem attempted_input (h : x.valid = true) (i : Nat) (hi : i < x.observed.length) :
    x.observed[i] = x.inputs[i]'(Nat.lt_of_lt_of_le hi (observed_prefix h).length_le) :=
  (observed_prefix h).getElem hi

theorem attempted_range (x : Capture) : x.attempted = List.range x.actions.length := by
  rw [attempted, journal, derived_calls, List.range_eq_range']
  rfl

theorem attempt_partition (h : x.valid = true) :
    x.attempted ++ x.skipped = List.range x.trace.batch.calls.length := by
  have le := (observed_prefix h).length_le
  simp only [observed, inputs, List.length_map] at le
  unfold skipped
  rw [attempted_range, List.length_range]
  have take := List.take_append_drop x.actions.length (List.range x.trace.batch.calls.length)
  rwa [List.take_range, Nat.min_eq_left le] at take

theorem success_receipts (h : x.confirmed = true) :
    ∀ tx ∈ x.transactions, tx.receipt.ok = true := by
  have valid := (Bool.and_eq_true_iff.mp h).1
  obtain ⟨_, _, _, success, _⟩ := Trace.confirmed_exactly_once (trace_confirmed h)
  rw [← journal_agrees valid, journal, derived_receipts] at success
  intro tx mem
  exact success tx.receipt.project (List.mem_map.mpr ⟨tx, mem, rfl⟩)

theorem confirmed_coverage (h : x.confirmed = true) :
    x.observed = x.inputs ∧ x.committed = List.range x.trace.batch.calls.length ∧
    x.skipped = [] := by
  have valid := (Bool.and_eq_true_iff.mp h).1
  obtain ⟨_, _, _, _, _, run, _⟩ := valid_iff.mp valid
  have eq : x.observed = x.inputs := by
    by_cases mode : x.atomic = true
    · obtain ⟨tx, only, _⟩ := atomic_envelope valid mode
      have pass := success_receipts h tx (by simp [only])
      simp [steps, mode, only, pass] at run
      exact run.1
    · simpa [steps, mode] using run
  have len := congrArg List.length eq
  simp only [observed, inputs, List.length_map] at len
  obtain ⟨_, _, _, success, _⟩ := Trace.confirmed_exactly_once (trace_confirmed h)
  have whole : x.attempted = List.range x.trace.batch.calls.length := by rw [attempted_range, len]
  have keep : x.journal.filter (fun row => row.receipt.ok) = x.journal := by
    rw [journal_agrees valid]
    apply List.filter_eq_self.mpr
    exact fun row mem => success row.receipt (List.mem_map.mpr ⟨row, mem, rfl⟩)
  refine ⟨eq, ?_, ?_⟩
  · rw [committed, keep]
    exact whole
  · simp [skipped, whole]

/-- A confirmed atomic recording binds every direct frame input, in order,
    to the requested bytes, and commits exactly the supplied frame events. -/
theorem confirmed_atomic (h : x.confirmed = true) (required : x.trace.batch.atomicRequired = true) :
    ∃ tx, x.transactions = [tx] ∧ tx.receipt.ok = true ∧
      tx.input = Abi.multicall x.inputs ∧
      tx.children.map (fun a => a.frame.input) = x.inputs ∧
      (∀ a ∈ tx.children, a.frame.ok = true ∧ a.frame.kind = .delegate ∧ a.frame.target = tx.target) ∧
      tx.receipt.project.logs = (tx.children.flatMap Action.events).map FrameLog.event ∧
      x.committed = List.range x.trace.batch.calls.length := by
  have valid := (Bool.and_eq_true_iff.mp h).1
  have mode : x.atomic = true := required
  obtain ⟨tx, only, abi⟩ := atomic_envelope valid required
  have mem : tx ∈ x.transactions := by simp [only]
  have success := success_receipts h tx mem
  have logs := (Transaction.successful_logs (transaction_logs valid mem) success).1
  obtain ⟨full, committed, _⟩ := confirmed_coverage h
  obtain ⟨_, _, _, _, _, run, _⟩ := valid_iff.mp valid
  simp [steps, mode, only, success] at run
  refine ⟨tx, only, success, abi, ?_, ?_, ?_, committed⟩
  · simpa [observed, actions, only, mode, Transaction.actions] using full
  · intro a ha
    have bound := transaction_bound valid mem
    obtain ⟨_, _, targetEq, _, _, _, _, _, _, _, _, _, _, _, _, _, _, each⟩ :=
      of_decide_eq_true bound
    have member : a ∈ tx.actions x.atomic := by simpa [Transaction.actions, mode] using ha
    have act := List.all_eq_true.mp each a member
    obtain ⟨kind, _, target, _⟩ := of_decide_eq_true act
    exact ⟨run.2 a ha, by simpa [mode] using kind, target.trans targetEq.symm⟩
  · simpa [Transaction.frames, Transaction.actions, mode] using logs

end Capture
end Wallet.Evm
