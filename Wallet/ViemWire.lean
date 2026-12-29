import Wallet.Viem
import Wallet.EvmWire

/-! Viem SDK reports and fallback observations are separate from EIP-5792
    status reports. An SDK status never manufactures a wallet confirmation. -/

namespace Wallet.Wire
open Lean Evm

private def sdkReceipt (j : Json) : Read (String × Bool) := do
  keys j ["transactionHash", "status"]
  let ok ← match ← j.getObjValAs? String "status" with
    | "success" => pure true
    | "reverted" => pure false
    | _ => throw "unsupported Viem receipt status"
  return (← hash32 (← j.getObjVal? "transactionHash"), ok)

private def sdkReport (j : Json) : Read SdkReport := do
  keys j ["version", "chainId", "atomic", "status", "statusCode", "receipts"]
  version j
  return ⟨← j.getObjValAs? Nat "chainId", ← j.getObjValAs? Bool "atomic",
    ← j.getObjValAs? String "status", ← j.getObjValAs? Nat "statusCode",
    ← arrayOf sdkReceipt (← j.getObjVal? "receipts")⟩

def viem (j : Json) : Read FallbackRun := do
  keys j ["send", "allowFallback", "fallback", "sdk", "execution"]
  let request ← j.getObjVal? "send"
  let (b, .fault code) ← send request | throw "expected a failed wallet_sendCalls"
  let err ← (← request.getObjVal? "response").getObjVal? "error"
  let (plan, hashes) ← serialHashes (← j.getObjVal? "fallback")
  let sdk ← j.getObjVal? "sdk"
  keys sdk ["id", "pending", "final"]
  return ⟨b, code, ← err.getObjValAs? String "message", ← j.getObjValAs? Bool "allowFallback",
    plan, hashes, ← hexData (← sdk.getObjVal? "id"), ← sdkReport (← sdk.getObjVal? "pending"),
    ← sdkReport (← sdk.getObjVal? "final"), ← execution (← j.getObjVal? "execution")⟩

def viemVerdict (x : FallbackRun) : Json :=
  if x.executionMatches then
    Json.mkObj [("valid", toJson x.valid), ("confirmed", toJson x.trace.confirmed),
      ("executionMatches", .bool true), ("rpcError", toJson x.code), ("sdkStatus", toJson x.final.code),
      ("phase", .str (if x.valid then "serial_submitted" else "fallback_blocked")),
      ("fallback", .str (if x.valid then "observed" else "blocked")),
      ("transactionByCall", .arr #[]), ("observedCommitted", toJson x.view.committed),
      ("reason", if x.valid then .null else .str "serial_fallback")]
  else
    Json.mkObj [("valid", .bool false), ("confirmed", .bool false), ("phase", .str "invalid"),
      ("fallback", .str "blocked"), ("executionMatches", .bool false), ("transactionByCall", .arr #[]),
      ("observedCommitted", .arr #[]), ("reason", toJson ((x.checks.find? fun check => !check.2).map Prod.fst))]

end Wallet.Wire
