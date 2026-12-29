import Wallet
import Main
import Lean

#print axioms Wallet.extension_origin
#print axioms Wallet.atomic_origin
#print axioms Wallet.Batch.needsMet_iff
#print axioms Wallet.accepts_required
#print axioms Wallet.accepts_capabilities
#print axioms Wallet.accepts_fresh
#print axioms Wallet.mandatory_fault_iff
#print axioms Wallet.fallback_iff
#print axioms Wallet.Journal.indices
#print axioms Wallet.Journal.strict_order
#print axioms Wallet.Journal.no_gaps
#print axioms Wallet.Journal.disjoint_rows
#print axioms Wallet.Journal.lookup_unique
#print axioms Wallet.history_persistent
#print axioms Wallet.Report.partial_evidence
#print axioms Wallet.Report.confirmed_coverage
#print axioms Wallet.Trace.reverted_no_logs
#print axioms Wallet.Trace.serial_safety
#print axioms Wallet.Trace.no_downgrade
#print axioms Wallet.Trace.no_resubmit
#print axioms Wallet.Trace.no_batch_evidence
#print axioms Wallet.Trace.atomic_safety
#print axioms Wallet.Trace.confirmed_exactly_once
#print axioms Wallet.Trace.confirmed_attribution
#print axioms Wallet.Trace.required_origin
#print axioms Wallet.Wire.stage_roundtrip
#print axioms Wallet.Trace.reports_persist
#print axioms Wallet.Trace.partial_outcomes
#print axioms Wallet.Recording.submitted
#print axioms Wallet.Recording.evidence

#print axioms Wallet.Evm.Abi.ascii_body
#print axioms Wallet.Evm.Capture.envelope_of
#print axioms Wallet.Evm.Capture.gas_floor
#print axioms Wallet.Evm.Capture.confirmed_iff_success
#print axioms Wallet.Evm.Capture.every_log
#print axioms Wallet.Evm.Capture.evidence
#print axioms Wallet.Evm.Abi.offset_at
#print axioms Wallet.Evm.Abi.consecutive_offsets
#print axioms Wallet.Evm.Action.event_origin
#print axioms Wallet.Evm.Transaction.successful_logs
#print axioms Wallet.Evm.Transaction.reverted_logs
#print axioms Wallet.Evm.derived_calls
#print axioms Wallet.Evm.derived_receipts
#print axioms Wallet.Evm.gas_prefix
#print axioms Wallet.Evm.Capture.tracer_gas
#print axioms Wallet.Evm.Capture.trace_confirmed
#print axioms Wallet.Evm.Capture.journal_agrees
#print axioms Wallet.Evm.Capture.attempted_input
#print axioms Wallet.Evm.Capture.attempt_partition
#print axioms Wallet.Evm.Capture.confirmed_coverage
#print axioms Wallet.Evm.Capture.confirmed_atomic
#print axioms Wallet.Evm.Capture.atomic_rollback
#print axioms Wallet.Evm.Capture.serial_committed
#print axioms Wallet.Evm.Capture.partial_commit
#print axioms Wallet.Evm.Capture.log_projection
#print axioms Wallet.Evm.Capture.indexed_log

#print axioms Wallet.Evm.FallbackRun.sdk_binding
#print axioms Wallet.Evm.FallbackRun.mined_slot
#print axioms Wallet.Evm.FallbackRun.observed_committed
#print axioms Wallet.Evm.FallbackRun.no_native_confirmation
#print axioms Wallet.Evm.FallbackRun.blocked_invalid_params
#print axioms Wallet.Evm.FallbackRun.policy_iff
#print axioms Wallet.Evm.FallbackRun.mixed_outcomes
#print axioms Wallet.Evm.FallbackRun.evidence

-- Also check transitive dependencies of private and generated theorems.
open Lean in
run_cmd do
  let header := (← getEnv).header
  let mut count : Nat := 0
  for mod in header.moduleNames, data in header.moduleData do
    if mod.getRoot == `Wallet || mod == `Main then
      for info in data.constants do
        if info.isAxiom then throwError "unexpected axiom declaration {info.name}"
        if info.isTheorem then
          count := count + 1
          for dep in ← collectAxioms info.name do
            unless [``propext, ``Classical.choice, ``Quot.sound].contains dep do
              throwError "unexpected axiom {dep} in {info.name}"
  if count == 0 then throwError "no theorems imported"
  logInfo m!"Audited {count} theorem declarations including generated lemmas"

#print axioms Wallet.Delivery.sound
#print axioms Wallet.Delivery.wrong_credits
#print axioms Wallet.Delivery.receipt_projection
