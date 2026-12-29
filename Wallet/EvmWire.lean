import Wallet.Attribution
import Wallet.Wire

/-! A separate, strict input format for the pinned local EVM capture.
    The existing EIP-5792 recording stays intact under the trace key. -/

namespace Wallet.Wire
open Lean Evm

private def num (j : Json) (key : String) : Read Nat := do
  quantity (← j.getObjVal? key)

private def address (j : Json) (key : String) : Read String := do
  addr (← j.getObjVal? key)

private def position (j : Json) (hash : String := "transactionHash") : Read Position := do
  return ⟨← hash32 (← j.getObjVal? "blockHash"), ← num j "blockNumber",
    ← hash32 (← j.getObjVal? hash), ← num j "transactionIndex"⟩

private def event (j : Json) : Read EventLog := do
  let topics ← arrayOf hash32 (← j.getObjVal? "topics")
  if topics.length > 4 then throw "too many EVM topics"
  return ⟨← address j "address", ← hexData (← j.getObjVal? "data"), topics⟩

private def minedLog (j : Json) : Read MinedLog := do
  keys j ["address", "topics", "data", "blockHash", "blockNumber", "transactionHash",
    "transactionIndex", "logIndex", "removed"]
  return ⟨← event j, ← position j, ← num j "logIndex", ← j.getObjValAs? Bool "removed"⟩

private def minedReceipt (j : Json) : Read MinedReceipt := do
  keys j ["status", "blockHash", "blockNumber", "gasUsed", "transactionHash",
    "transactionIndex", "from", "to", "effectiveGasPrice", "cumulativeGasUsed", "logs"]
  let status ← num j "status"
  unless status ≤ 1 do throw "invalid receipt status"
  return ⟨← position j, ← address j "from", ← address j "to", status == 1,
    ← num j "gasUsed", ← num j "cumulativeGasUsed", ← num j "effectiveGasPrice", ← arrayOf minedLog (← j.getObjVal? "logs")⟩

private def frameLog (j : Json) : Read FrameLog := do
  keys j ["address", "topics", "data", "position", "index"]
  return ⟨← event j, ← num j "position", ← num j "index"⟩

private def frame (j : Json) (root : Bool := false) : Read Frame := do
  keys j (["type", "from", "to", "input", "value", "error", "logs", "calls"] ++
    if root then ["gasUsed"] else [])
  let kind ← match ← j.getObjValAs? String "type" with
    | "CALL" => pure Kind.call
    | "DELEGATECALL" => pure Kind.delegate
    | _ => throw "unsupported call frame"
  let error ← opt j "error" Json.getStr?
  if error.isSome && error != some "execution reverted" then throw "unsupported frame error"
  return ⟨kind, ← address j "from", ← address j "to", ← hexData (← j.getObjVal? "input"),
    ← num j "value", error.isNone, ← arrayOf frameLog (← j.getObjVal? "logs")⟩

private def leaf (j : Json) : Read Frame := do
  unless (← (← j.getObjVal? "calls").getArr?).isEmpty do throw "unexpected nested call"
  frame j

private def action (j : Json) : Read Action := do
  return ⟨← frame j, ← arrayOf leaf (← j.getObjVal? "calls")⟩

private def transaction (j : Json) : Read Transaction := do
  keys j ["transaction", "receipt", "frame"]
  let tx ← j.getObjVal? "transaction"
  keys tx ["hash", "blockHash", "blockNumber", "transactionIndex", "chainId", "from", "to",
    "input", "value", "nonce", "gasPrice"]
  let root ← j.getObjVal? "frame"
  return ⟨← position tx "hash", ← num tx "chainId", ← address tx "from", ← address tx "to",
    ← hexData (← tx.getObjVal? "input"), ← num tx "value", ← num tx "gasPrice",
    ← num tx "nonce", ← minedReceipt (← j.getObjVal? "receipt"),
    ← frame root true, ← num root "gasUsed", ← arrayOf action (← root.getObjVal? "calls")⟩

def execution (j : Json) : Read (List Transaction) := do
  keys j ["transactions"]
  arrayOf transaction (← j.getObjVal? "transactions")

def capture (j : Json) : Read Capture := do
  keys j ["trace", "execution"]
  let t ← trace (← j.getObjVal? "trace")
  let txs ← execution (← j.getObjVal? "execution")
  return ⟨t, txs⟩

def evmVerdict (x : Capture) : Json :=
  if x.valid then
    (verdict x.trace).mergeObj (Json.mkObj [
      ("attempted", toJson x.attempted), ("committed", toJson x.committed),
      ("skipped", toJson x.skipped), ("logOwners", toJson x.logOwners)])
  else
    Json.mkObj [("valid", .bool false), ("confirmed", .bool false), ("phase", .str "invalid"),
      ("fallback", .str "blocked"), ("transactionByCall", .arr #[]),
      ("attempted", .arr #[]), ("committed", .arr #[]), ("skipped", .arr #[]),
      ("logOwners", .arr #[]), ("reason", toJson ((x.checks.find? fun check => !check.2).map Prod.fst))]

end Wallet.Wire
