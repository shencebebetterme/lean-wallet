import Wallet.Attribution

/-! Viem experimental_fallback on the pinned local Anvil node. The SDK's
    synthetic ID and reports have no native EIP-5792 acceptance or polls.
    We can check the mined effects even when project policy rejects the
    choice to resubmit. This profile covers complete submissions only. -/

namespace Wallet.Evm

structure SdkReport where
  chain : Nat
  atomic : Bool
  label : String
  code : Nat
  receipts : List (String × Bool)
  deriving DecidableEq

structure FallbackRun where
  batch : Batch
  code : Int
  message : String
  optIn : Bool
  plan : Fallback
  hashes : List String
  id : String
  pending : SdkReport
  final : SdkReport
  transactions : List Transaction

namespace FallbackRun

/-- No discovery or upgrades are claimed and no previous ID is in scope.
    There are no native receipts in this trace. -/
def trace (x : FallbackRun) : Trace :=
  ⟨⟨⟨false, .absent, []⟩, .idle, [], x.optIn⟩, x.batch, .fault x.code,
    [], none, [], some x.plan⟩

def view (x : FallbackRun) : Capture := ⟨x.trace, x.transactions⟩

/-- Viem 2.58.15 appends a 32-byte chain word and a 32-byte marker.
    A zero hash is reserved for an unsuccessful submission. -/
def syntheticId (hashes : List String) (chain : Nat) : String :=
  "0x" ++ String.join (hashes.map fun hash => (hash.drop 2).toString) ++
    Abi.word chain ++ String.join (List.replicate 16 "5792")

def expectedReport (x : FallbackRun) : SdkReport :=
  let stage := terminal x.transactions
  ⟨x.batch.chain, false, if stage = .confirmed then "success" else "failure", stage.code,
    x.transactions.map fun tx => (tx.location.txHash, tx.receipt.ok)⟩

def profile (x : FallbackRun) : Bool :=
  decide (((x.code = -32602 ∧
      x.message = "data did not match any variant of untagged enum EthRpcCall") ∨
      (x.code = -32601 ∧ x.message = "Method not found")) ∧
    x.optIn = true ∧ x.batch.atomicRequired = false ∧ x.batch.id.isSome = true ∧
    x.batch.calls ≠ [] ∧ x.batch.features = [] ∧
    x.batch.calls.all (fun c => decide (c.payload.target = some x.view.target ∧
      c.payload.data.isSome = true ∧ c.payload.value.getD 0 = 0)) = true)

def checks (x : FallbackRun) : List (String × Bool) :=
  [("sdk_profile", x.profile), ("serial_plan", decide (x.plan = serialPlan x.batch)),
   ("serial_hashes", decide (x.hashes = x.transactions.map (fun tx => tx.location.txHash) ∧
      x.hashes.Nodup ∧ "0x" ++ Abi.word 0 ∉ x.hashes)),
   ("sdk_id", decide (x.id = syntheticId x.hashes x.batch.chain)),
   ("sdk_pending", decide (x.pending = ⟨x.batch.chain, false, "pending", 100, []⟩)),
   ("sdk_terminal", decide (x.final = x.expectedReport)),
   ("block_order", x.view.blockOrder), ("transaction_binding", x.view.binding),
   ("calldata", x.view.envelope), ("execution_steps", x.view.steps),
   ("frame_logs", x.view.logProjection)]

def executionMatches (x : FallbackRun) := x.checks.all Prod.snd

def valid (x : FallbackRun) := x.executionMatches && x.trace.valid

variable {x : FallbackRun}

theorem matches_iff :
    x.executionMatches = true ↔ x.profile = true ∧ x.plan = serialPlan x.batch ∧
      (x.hashes = x.transactions.map (fun tx => tx.location.txHash) ∧
      x.hashes.Nodup ∧ "0x" ++ Abi.word 0 ∉ x.hashes) ∧
      x.id = syntheticId x.hashes x.batch.chain ∧
      x.pending = ⟨x.batch.chain, false, "pending", 100, []⟩ ∧ x.final = x.expectedReport ∧
      x.view.blockOrder = true ∧ x.view.binding = true ∧ x.view.envelope = true ∧
      x.view.steps = true ∧ x.view.logProjection = true := by
  simp [executionMatches, checks]

/-- The ID, serial RPC results and SDK receipt vector refer to the same
    ordered transaction hashes, even if two requests have equal calldata. -/
theorem sdk_binding (h : x.executionMatches = true) :
    x.id = syntheticId (x.transactions.map (fun tx => tx.location.txHash)) x.batch.chain ∧
    x.final.receipts.map Prod.fst = x.hashes ∧
    x.final.receipts.map Prod.snd = x.transactions.map (fun t => t.receipt.ok) ∧
    x.hashes.Nodup ∧ x.final.code = (terminal x.transactions).code := by
  obtain ⟨_, _, ⟨hashed, distinct, _⟩, id, _, final, _⟩ := matches_iff.mp h
  rw [final, ← hashed]
  exact ⟨id, by simp [expectedReport, hashed, Function.comp_def],
    by simp [expectedReport, Function.comp_def], distinct, rfl⟩

/-- Every requested slot has one mined transaction and one corresponding
    SDK receipt. This also holds when policy would have blocked the retry. -/
theorem mined_slot (h : x.executionMatches = true) (i : Nat) (hi : i < x.batch.calls.length) :
    ∃ tx, x.transactions[i]? = some tx ∧
      x.plan.sent[i]? = some ⟨x.batch.sender, x.batch.calls[i].payload⟩ ∧
      tx.input = x.batch.calls[i].payload.data.getD "0x" ∧
      x.hashes[i]? = some tx.location.txHash ∧
      x.final.receipts[i]? = some (tx.location.txHash, tx.receipt.ok) := by
  obtain ⟨p, plan, ⟨hashed, _⟩, _, _, final, _, _, env, _⟩ := matches_iff.mp h
  have direct := (of_decide_eq_true p).2.2.1
  have bytes : x.transactions.map Transaction.input =
      x.batch.calls.map (fun c => c.payload.data.getD "0x") := by
    apply of_decide_eq_true
    simp [Capture.envelope, Capture.atomic, Capture.inputs, view, trace, direct] at env
    exact env
  have len : x.transactions.length = x.batch.calls.length := by
    simpa using congrArg List.length bytes
  have pos : i < x.transactions.length := by omega
  refine ⟨x.transactions[i], by simp [pos], ?_, ?_, ?_, ?_⟩
  · simp [plan, serialPlan, hi]
  · simpa [pos, hi] using congrArg (fun xs : List String => xs[i]?) bytes
  · simp [hashed, pos]
  · simp [final, expectedReport, pos]

theorem observed_committed (h : x.executionMatches = true) (i : Nat) :
    i ∈ x.view.committed ↔ ∃ hash, x.final.receipts[i]? = some (hash, true) := by
  have direct := (of_decide_eq_true (matches_iff.mp h).1).2.2.1
  have position := congrArg (fun xs : List Bool => xs[i]?) (sdk_binding h).2.2.1
  simp only [List.getElem?_map] at position
  rw [Capture.serial_committed (x := x.view) direct]
  constructor
  · rintro ⟨tx, found, pass⟩
    change x.transactions[i]? = some tx at found
    rw [found, Option.map_some, pass] at position
    obtain ⟨⟨hash, ok⟩, atSlot, rfl⟩ := Option.map_eq_some_iff.mp position
    exact ⟨hash, atSlot⟩
  · rintro ⟨hash, found⟩
    rw [found, Option.map_some] at position
    exact Option.map_eq_some_iff.mp position.symm

theorem no_native_confirmation (x : FallbackRun) : x.trace.confirmed = false := by
  simp [Trace.confirmed, trace]

/-- A message-based retry after invalid parameters can execute and be
    faithfully recorded, but it cannot pass the original serial policy. -/
theorem blocked_invalid_params (err : x.code = -32602) : x.valid = false := by
  apply Bool.eq_false_iff.mpr
  intro h
  have ok := (Bool.and_eq_true_iff.mp h).2
  have no := Trace.no_resubmit ok (by simp [trace, err])
  simp [trace] at no

/-- Within the two concrete error cases recorded here, the explicit
    missing-method control passes exactly when the evidence matches. -/
theorem policy_iff (h : x.executionMatches = true) : x.valid = true ↔ x.code = -32601 := by
  obtain ⟨p, plan, _⟩ := matches_iff.mp h
  obtain ⟨cases, optIn, direct, _, nonempty, features, _⟩ := of_decide_eq_true p
  rcases cases with ⟨err, _⟩ | ⟨err, _⟩
  · simp [blocked_invalid_params err, err]
  · simp [valid, h, Trace.valid, Trace.checks, Journal.receipts, Trace.noBatch, Trace.serialOk,
      trace, err, Context.upgradePossible, nonempty, plan, fallbackAllowed, optIn, direct,
      duplicate, features, faultMatches, methodUnavailable]

end FallbackRun
end Wallet.Evm
