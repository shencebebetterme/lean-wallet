import Wallet.Attribution

namespace Wallet.Evm.Capture

variable {x : Capture}

/-- Prove the concrete wire equation by definitional reduction first.
This avoids reducing the large decidable string equality in a certificate. -/
theorem envelope_of (h : if x.atomic then
    match x.transactions with
    | [tx] => tx.input = Abi.multicall x.inputs
    | _ => False
    else x.transactions.map Transaction.input = x.inputs) :
    x.envelope = true := by
  unfold envelope
  split <;> simp_all
  split <;> simp_all

theorem gas_floor (ok : x.valid = true) {tx : Transaction} (mem : tx ∈ x.transactions) :
    21000 ≤ tx.receipt.gasUsed := by
  have order := (valid_iff.mp ok).2.2.1
  have floor := (Bool.and_eq_true_iff.mp (Bool.and_eq_true_iff.mp order).1).2
  exact of_decide_eq_true (List.all_eq_true.mp floor _ mem)

theorem confirmed_iff_success (ok : x.valid = true) :
    x.confirmed = true ↔ ∀ tx ∈ x.transactions, tx.receipt.ok = true := by
  refine ⟨success_receipts, ?_⟩
  intro all
  have good := List.all_eq_true.mpr all
  simp [confirmed, ok, Trace.confirmed, trace_valid ok, final_stage ok, terminal, good]

/-- Every reported log has an owner. The owner identifies a committed
request slot at which both the recorded input and the frame event agree. -/
theorem every_log (ok : x.valid = true) {k : Nat} {e : EventLog}
    (mem : (x.trace.journal.receipts.flatMap Receipt.logs)[k]? = some e) :
    ∃ i, x.logOwners[k]? = some i ∧ i ∈ x.committed ∧
      ∃ a, x.actions[i]? = some a ∧ x.inputs[i]? = some a.frame.input ∧
        e ∈ a.events.map FrameLog.event := by
  have projection := log_projection ok
  have len : x.logOwners.length = (x.trace.journal.receipts.flatMap Receipt.logs).length := by
    rw [← projection, logOwners, List.length_map, List.length_map]
  have bound := (List.getElem?_eq_some_iff.mp mem).choose
  have pos : k < x.logOwners.length := len.symm ▸ bound
  have owner := List.getElem?_eq_getElem pos
  exact ⟨_, owner, indexed_log ok owner mem⟩

/-- Derivations from the observations checked by the native Anvil adapter.
No assumption about the expected ownership or committed slots is needed. -/
def Evidence (x : Capture) : Prop :=
  x.attempted ++ x.skipped = List.range x.trace.batch.calls.length ∧
  x.attributed.map Prod.snd = x.trace.journal.receipts.flatMap Receipt.logs ∧
  (∀ (k : Nat) (e : EventLog), (x.trace.journal.receipts.flatMap Receipt.logs)[k]? = some e →
    ∃ i, x.logOwners[k]? = some i ∧ i ∈ x.committed ∧
      ∃ a, x.actions[i]? = some a ∧ x.inputs[i]? = some a.frame.input ∧
        e ∈ a.events.map FrameLog.event) ∧
  (x.confirmed = true ↔ ∀ tx ∈ x.transactions, tx.receipt.ok = true) ∧
  (x.confirmed = true → x.observed = x.inputs ∧
    x.committed = List.range x.trace.batch.calls.length ∧ x.skipped = []) ∧
  (x.atomic = true → ∃ tx, x.transactions = [tx] ∧ tx.input = Abi.multicall x.inputs) ∧
  (∀ tx ∈ x.transactions, 21000 ≤ tx.receipt.gasUsed)

theorem evidence (ok : x.valid = true) : Evidence x :=
  ⟨attempt_partition ok, log_projection ok, fun _ _ => every_log ok,
    confirmed_iff_success ok, confirmed_coverage, atomic_envelope ok, fun _ => gas_floor ok⟩

end Wallet.Evm.Capture
