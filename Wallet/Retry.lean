import Wallet.Viem

/-! The SDK's report, the mined outcomes and the permission to retry
are three distinct questions. A rejected retry can still have effects. -/
namespace Wallet.Evm.FallbackRun

structure Decision where
  valid : Bool
  confirmed : Bool
  executionMatches : Bool
  rpcError : Int
  sdkStatus : Nat
  phase : String
  fallback : String
  transactionByCall : List (Option String)
  observedCommitted : List Nat
  reason : Option String
  deriving DecidableEq

/-- Used only for a matching execution. Other inputs have no observed output. -/
def decision (x : FallbackRun) : Decision :=
  ⟨x.valid, x.trace.confirmed, x.executionMatches, x.code, x.final.code,
   if x.valid then "serial_submitted" else "fallback_blocked",
   if x.valid then "observed" else "blocked",
   x.trace.transactionByCall, x.view.committed,
   if x.valid then none else some "serial_fallback"⟩

variable {x : FallbackRun}

/-- A partial SDK result means the mined transaction vector really contains
both a successful receipt and a reverted one. -/
theorem mixed_outcomes (h : x.executionMatches = true) :
    x.final.code = 600 ↔
      (∃ a ∈ x.transactions, a.receipt.ok = true) ∧
      (∃ b ∈ x.transactions, b.receipt.ok = false) := by
  rw [(sdk_binding h).2.2.2.2]
  unfold terminal
  constructor
  · intro code
    split at code
    · contradiction
    · next failed =>
      split at code
      · next any =>
        refine ⟨List.any_eq_true.mp any, ?_⟩
        simpa using List.all_eq_false.mp (Bool.eq_false_iff.mpr failed)
      · contradiction
  · rintro ⟨success, failure⟩
    have any : x.transactions.any (fun t => t.receipt.ok) = true :=
      List.any_eq_true.mpr success
    have failed : x.transactions.all (fun t => t.receipt.ok) = false := by
      simpa [List.all_eq_false] using failure
    simp [failed, any, Stage.code]

/-- The valid retry decision follows from the actual error and execution.
The theorem also covers blocked retries, with no policy premise. -/
def Evidence (x : FallbackRun) : Prop :=
  (x.valid = true ↔ x.code = -32601) ∧
  x.trace.confirmed = false ∧ x.trace.transactionByCall = [] ∧
  x.id = syntheticId (x.transactions.map (fun tx => tx.location.txHash)) x.batch.chain ∧
  x.hashes.Nodup ∧
  (∀ i (hi : i < x.batch.calls.length), ∃ tx, x.transactions[i]? = some tx ∧
    x.plan.sent[i]? = some ⟨x.batch.sender, x.batch.calls[i].payload⟩ ∧
    tx.input = x.batch.calls[i].payload.data.getD "0x" ∧
    x.hashes[i]? = some tx.location.txHash ∧
    x.final.receipts[i]? = some (tx.location.txHash, tx.receipt.ok)) ∧
  (∀ i, i ∈ x.view.committed ↔ ∃ hash, x.final.receipts[i]? = some (hash, true)) ∧
  (x.final.code = 600 ↔ (∃ a ∈ x.transactions, a.receipt.ok = true) ∧
                       (∃ b ∈ x.transactions, b.receipt.ok = false))

theorem evidence (h : x.executionMatches = true) : x.Evidence := by
  obtain ⟨id, _, _, nodup, _⟩ := sdk_binding h
  exact ⟨policy_iff h, no_native_confirmation x,
    by simp [Trace.transactionByCall, no_native_confirmation], id, nodup,
    mined_slot h, observed_committed h, mixed_outcomes h⟩

end Wallet.Evm.FallbackRun
