import Wallet.Evm

/-! Relate attempted, committed and skipped calls to receipts and frame logs. -/

namespace Wallet.Evm

/-- In the direct mode every transaction consumes exactly one request slot. -/
theorem serial_rows (start : Nat) (ts : List Transaction) :
    deriveFrom false start ts = (ts.zipIdx start).map
      (fun p => Inclusion.mk p.1.receipt.project p.1.location.txIndex [p.2]) := by
  induction ts generalizing start with
  | nil => rfl
  | cons t ts ih => simp [deriveFrom, Transaction.actions, ih]

def committedCalls (j : Journal) :=
  (j.filter (fun row => row.receipt.ok)).flatMap Inclusion.callIndices

def label (start : Nat) (actions : List Action) : List (Nat × EventLog) :=
  (actions.zipIdx start).flatMap fun p => p.1.events.map fun e => (p.2, e.event)

/-- The next transaction starts after all attempted operations, even when
    the current transaction reverted and contributes no committed events. -/
def attributeFrom (atomic : Bool) (start : Nat) : List Transaction → List (Nat × EventLog)
  | [] => []
  | t :: ts =>
    let acts := t.actions atomic
    (if t.receipt.ok then label start acts else []) ++
      attributeFrom atomic (start + acts.length) ts

theorem label_projection (start : Nat) (acts : List Action) :
    (label start acts).map Prod.snd = (acts.flatMap Action.events).map FrameLog.event := by
  induction acts generalizing start with
  | nil => rfl
  | cons a more ih =>
    simp only [label, List.zipIdx_cons, List.flatMap_cons, List.map_append, List.map_map]
    rw [show ((List.zipIdx more (start+1)).flatMap (fun p =>
      p.1.events.map (fun e => (p.2, e.event)))).map Prod.snd = _ from ih (start+1)]
    rfl

theorem label_source {start i : Nat} {acts : List Action} {e : EventLog}
    (mem : (i, e) ∈ label start acts) :
    start ≤ i ∧ i < start + acts.length ∧
    ∃ a, acts[i-start]? = some a ∧ e ∈ a.events.map FrameLog.event := by
  obtain ⟨⟨a, k⟩, indexed, logged⟩ := List.mem_flatMap.mp mem
  obtain ⟨log, atLog, same⟩ := List.mem_map.mp logged
  change (k, log.event) = (i, e) at same
  cases same
  obtain ⟨lo, hi, eq⟩ := List.mem_zipIdx indexed
  exact ⟨lo, hi, a, (List.getElem?_eq_getElem (by omega)).trans (congrArg some eq.symm),
    List.mem_map.mpr ⟨log, atLog, rfl⟩⟩

theorem attributed_projection (atomic : Bool) (start : Nat) (ts : List Transaction)
    (checked : ∀ t ∈ ts, t.logsMatch atomic = true) :
    (attributeFrom atomic start ts).map Prod.snd =
      (deriveFrom atomic start ts).receipts.flatMap Receipt.logs := by
  rw [derived_receipts]
  induction ts generalizing start with
  | nil => rfl
  | cons t ts ih =>
    have ok := checked t (by simp)
    have tail := ih (start + (t.actions atomic).length)
      (fun tx mem => checked tx (List.mem_cons_of_mem _ mem))
    simp only [attributeFrom, List.map_append, List.map_cons, List.flatMap_cons, tail]
    cases status : t.receipt.ok with
    | false => simp [Transaction.reverted_logs ok status]
    | true =>
      simp only [ite_true, label_projection, (Transaction.successful_logs ok status).1]
      rfl

theorem attributed_source {atomic : Bool} {start i : Nat} {ts : List Transaction} {e : EventLog}
    (mem : (i, e) ∈ attributeFrom atomic start ts) :
    i ∈ committedCalls (deriveFrom atomic start ts) ∧ start ≤ i ∧
      ∃ a, (ts.flatMap (fun t => t.actions atomic))[i-start]? = some a ∧
        e ∈ a.events.map FrameLog.event := by
  induction ts generalizing start with
  | nil => simp [attributeFrom] at mem
  | cons t ts ih =>
    simp only [attributeFrom, List.mem_append] at mem
    simp only [List.flatMap_cons]
    rcases mem with front | rest
    · by_cases ok : t.receipt.ok = true
      · rw [ite_eq_left ok] at front
        obtain ⟨lo, hi, a, ha, log⟩ := label_source front
        refine ⟨?_, lo, a, ?_, log⟩
        · simp only [deriveFrom, committedCalls, List.filter_cons, MinedReceipt.project, ok,
            ite_true, List.flatMap_cons, List.mem_append]
          exact Or.inl (List.mem_range'.mpr ⟨i-start, by omega, by simp; omega⟩)
        · rw [List.getElem?_append_left (by omega)]
          exact ha
      · simp [ok] at front
    · obtain ⟨committed, lo, a, ha, log⟩ := ih rest
      refine ⟨?_, by omega, a, ?_, log⟩
      · cases ok : t.receipt.ok <;>
          simp [committedCalls, deriveFrom, MinedReceipt.project, ok] at committed ⊢
        · exact committed
        · exact Or.inr committed
      · rw [List.getElem?_append_right (by omega), Nat.sub_sub]
        exact ha

namespace Capture

variable {x : Capture}

def attributed (x : Capture) := attributeFrom x.atomic 0 x.transactions
def logOwners (x : Capture) := x.attributed.map Prod.fst

theorem log_projection (ok : x.valid = true) :
    x.attributed.map Prod.snd = x.trace.journal.receipts.flatMap Receipt.logs := by
  rw [← journal_agrees ok]
  exact attributed_projection _ _ _ (fun _ => transaction_logs ok)

/-- Every emitted attribution names a committed request slot and the precise
    frame in that slot, even with duplicate calldata or identical events. -/
theorem log_origin (ok : x.valid = true) {i : Nat} {e : EventLog}
    (mem : (i, e) ∈ x.attributed) :
    i ∈ x.committed ∧ ∃ a, x.actions[i]? = some a ∧ x.inputs[i]? = some a.frame.input ∧
      e ∈ a.events.map FrameLog.event := by
  obtain ⟨committed, _, a, action, logged⟩ := attributed_source mem
  change x.actions[i]? = some a at action
  refine ⟨committed, a, action, ?_, logged⟩
  have observed : x.observed[i]? = some a.frame.input := by
    rw [observed, List.getElem?_map, action]
    rfl
  obtain ⟨hi, atI⟩ := List.getElem?_eq_some_iff.mp observed
  exact List.getElem?_eq_some_iff.mpr ⟨Nat.lt_of_lt_of_le hi (observed_prefix ok).length_le,
    (attempted_input ok i hi).symm.trans atI⟩

theorem serial_committed (mode : x.trace.batch.atomicRequired = false) (i : Nat) :
    i ∈ x.committed ↔ ∃ tx, x.transactions[i]? = some tx ∧ tx.receipt.ok = true := by
  rw [committed, journal, show x.atomic = false from mode, serial_rows]
  rw [List.filter_map, List.flatMap_map]
  simp [List.mem_flatMap, List.mem_filter, List.mem_zipIdx_iff_getElem?, MinedReceipt.project]

theorem final_stage (ok : x.valid = true) :
    x.trace.reports.getLast?.map Report.stage = some (terminal x.transactions) := by
  obtain ⟨_, profile, _⟩ := valid_iff.mp ok
  obtain ⟨_, _, _, _, _, _, _, stage⟩ := of_decide_eq_true profile
  exact stage

/-- In the atomic failure case, one attempted operation fails. All earlier
    operations returned normally but none of their effects are committed. -/
theorem atomic_rollback (ok : x.valid = true) (mode : x.trace.batch.atomicRequired = true)
    (reverted : x.trace.reports.getLast?.map Report.stage = some .reverted) :
    ∃ tx prior failed, x.transactions = [tx] ∧ tx.receipt.ok = false ∧
      tx.children = prior ++ [failed] ∧ (∀ a ∈ prior, a.frame.ok = true) ∧
      failed.frame.ok = false ∧ x.committed = [] ∧ tx.receipt.project.logs = [] ∧
      x.attempted = List.range (prior.length + 1) ∧
      (prior.map (fun a => a.frame.input) ++ [failed.frame.input]) <+: x.inputs := by
  obtain ⟨tx, only, _⟩ := atomic_envelope ok mode
  have atomicMode : x.atomic = true := mode
  have t := Option.some.inj ((final_stage ok).symm.trans reverted)
  have failure : tx.receipt.ok = false := by
    cases success : tx.receipt.ok with
    | false => rfl
    | true => simp [only, terminal, success] at t
  obtain ⟨_, _, _, _, _, stepsOk, _⟩ := valid_iff.mp ok
  simp only [steps, atomicMode, only, failure, ite_true, Bool.false_eq_true, ite_false,
    decide_eq_true_eq] at stepsOk
  obtain ⟨previous, clean, last⟩ := stepsOk
  obtain ⟨failed, atEnd, fault⟩ := Option.map_eq_some_iff.mp last
  obtain ⟨prior, eq⟩ := List.getLast?_eq_some_iff.mp atEnd
  rw [eq, List.dropLast_concat] at clean
  refine ⟨tx, prior, failed, only, failure, eq, List.all_eq_true.mp clean, fault, ?_, ?_, ?_, ?_⟩
  · simp [committed, journal, only, deriveFrom, MinedReceipt.project, failure]
  · exact Transaction.reverted_logs (transaction_logs ok (by simp [only])) failure
  · rw [attempted_range]
    simp [actions, atomicMode, only, Transaction.actions, eq]
  · simpa [observed, actions, atomicMode, only, Transaction.actions, eq] using previous

/-- The k-th output owner identifies the call for the k-th public receipt
    log. Receipt logs remain in exactly the original projection order. -/
theorem indexed_log (ok : x.valid = true) {k i : Nat} {e : EventLog}
    (owner : x.logOwners[k]? = some i)
    (event : (x.trace.journal.receipts.flatMap Receipt.logs)[k]? = some e) :
    i ∈ x.committed ∧ ∃ a, x.actions[i]? = some a ∧ x.inputs[i]? = some a.frame.input ∧
      e ∈ a.events.map FrameLog.event := by
  rw [← log_projection ok, List.getElem?_map] at event
  rw [logOwners, List.getElem?_map] at owner
  obtain ⟨⟨idx, log⟩, atK, rfl⟩ := Option.map_eq_some_iff.mp owner
  rw [atK, Option.map_some] at event
  cases Option.some.inj event
  exact log_origin ok (List.mem_iff_getElem?.mpr ⟨k, atK⟩)

theorem partial_commit (ok : x.valid = true)
    (partialStage : x.trace.reports.getLast?.map Report.stage = some .partialRevert) :
    x.atomic = false ∧ x.skipped = [] ∧
    ∃ i k, i ∈ x.committed ∧ k ∈ x.attempted ∧ k ∉ x.committed := by
  obtain ⟨r, hr, stage⟩ := Option.map_eq_some_iff.mp partialStage
  obtain ⟨_, _, _, consistent⟩ := Trace.binding (trace_valid ok) (List.mem_of_getLast? hr)
  have mode : x.atomic = false := (Report.partial_evidence consistent stage).1
  have summary := Option.some.inj ((final_stage ok).symm.trans partialStage)
  have both : (∃ t ∈ x.transactions, t.receipt.ok = true) ∧
      (∃ t ∈ x.transactions, t.receipt.ok = false) := by
    unfold terminal at summary
    split at summary
    · contradiction
    · rename_i someFail
      split at summary
      · rename_i someSuccess
        exact ⟨List.any_eq_true.mp someSuccess, by
          simpa [List.all_eq_false] using Bool.eq_false_iff.mpr someFail⟩
      · contradiction
  obtain ⟨⟨good, goodMem, positive⟩, ⟨bad, badMem, negative⟩⟩ := both
  obtain ⟨i, atGood⟩ := List.getElem?_of_mem goodMem
  obtain ⟨k, atBad⟩ := List.getElem?_of_mem badMem
  obtain ⟨_, _, _, _, _, run, _⟩ := valid_iff.mp ok
  have eq : x.observed = x.inputs := by simpa [steps, mode] using run
  have len := congrArg List.length eq
  simp only [observed, inputs, List.length_map] at len
  refine ⟨mode, by simp [skipped, attempted_range, len], i, k, ?_, ?_, ?_⟩
  · exact (serial_committed mode i).mpr ⟨good, atGood, positive⟩
  · rw [attempted_range, List.mem_range]
    have le := (List.getElem?_eq_some_iff.mp atBad).choose
    have oneEach (ts : List Transaction) :
        (ts.flatMap (fun t => t.actions false)).length = ts.length := by
      induction ts with
      | nil => rfl
      | cons t ts ih =>
        rw [List.flatMap_cons, List.length_append, ih]
        simp [Transaction.actions, Nat.add_comm]
    rwa [actions, mode, oneEach]
  · rw [serial_committed mode k]
    simp [atBad, negative]

end Capture
end Wallet.Evm
