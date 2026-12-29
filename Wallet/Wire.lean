import Wallet.Recording
import Wallet.Rpc

/-! Decode the status, inclusion journal and optional fallback recording. -/

namespace Wallet.Wire
open Lean

def eventLog (j : Json) : Read EventLog := do
  keys j ["address", "data", "topics"]
  let topics ← arrayOf hash32 (← j.getObjVal? "topics")
  if topics.length > 4 then throw "too many EVM topics"
  return ⟨← addr (← j.getObjVal? "address"), ← hexData (← j.getObjVal? "data"), topics⟩

def receipt (j : Json) : Read Receipt := do
  keys j ["logs", "status", "blockHash", "blockNumber", "gasUsed", "transactionHash"]
  let status ← quantity (← j.getObjVal? "status")
  if status > 1 then throw "receipt status must be 0x0 or 0x1"
  return ⟨← arrayOf eventLog (← j.getObjVal? "logs"), status == 1,
    ← hash32 (← j.getObjVal? "blockHash"), ← quantity (← j.getObjVal? "blockNumber"),
    ← quantity (← j.getObjVal? "gasUsed"), ← hash32 (← j.getObjVal? "transactionHash")⟩

def inclusion (j : Json) : Read Inclusion := do
  keys j ["receipt", "transactionIndex", "callIndices"]
  return ⟨← receipt (← j.getObjVal? "receipt"), ← quantity (← j.getObjVal? "transactionIndex"),
    ← arrayOf Json.getNat? (← j.getObjVal? "callIndices")⟩

def stage : Nat → Read Stage
  | 100 => .ok .pending
  | 200 => .ok .confirmed
  | 400 => .ok .offchain
  | 500 => .ok .reverted
  | 600 => .ok .partialRevert
  | _ => .error "unsupported batch status"

theorem stage_roundtrip (s : Stage) : stage s.code = .ok s := by cases s <;> rfl

def report (query : String) (j : Json) : Read Report := do
  keys j ["version", "id", "chainId", "atomic", "status", "receipts", "capabilities"]
  version j
  let _ ← opt j "capabilities" Json.getObj?
  return ⟨query, ← identifier (← j.getObjVal? "id"), ← quantity (← j.getObjVal? "chainId"),
    ← j.getObjValAs? Bool "atomic", ← stage (← j.getObjValAs? Nat "status"),
    (← opt j "receipts" (arrayOf receipt)).getD []⟩

def polls (reply : Reply) (j : Json) : Read (List Report × Option Int) := do
  let mut reports := #[]
  let mut fault := none
  for pair in ← j.getArr? do
    if fault.isSome then throw "a failed lookup must end this recording"
    let (params, res) ← rpc "wallet_getCallsStatus" pair
    let query ← identifier (← single params)
    match res with
    | .fault code =>
      unless reply == .accepted query do throw "lookup error for an unrelated batch"
      fault := some code
    | _ => reports := reports.push (← report query (← res.read))
  return (reports.toList, fault)

def serialHashes (j : Json) : Read (Fallback × List String) := do
  keys j ["network", "transactions"]
  let (params, res) ← rpc "eth_chainId" (← j.getObjVal? "network")
  unless params.isEmpty do throw "eth_chainId expects no parameters"
  let chain ← quantity (← res.read)
  let mut sent := #[]
  let mut hashes : List String := []
  for pair in ← (← j.getObjVal? "transactions").getArr? do
    let (args, response) ← rpc "eth_sendTransaction" pair
    let tx ← single args
    keys tx ["from", "to", "data", "value", "chainId"]
    if let some id ← opt tx "chainId" quantity then
      unless id == chain do throw "serial transaction chain mismatch"
    let hash ← hash32 (← response.read)
    if hashes.contains hash then throw "duplicate serial transaction hash"
    hashes := hash :: hashes
    sent := sent.push (Tx.mk (← addr (← tx.getObjVal? "from")) (← payload tx))
  return (⟨chain, sent.toList⟩, hashes.reverse)

def serial (j : Json) : Read Fallback := (serialHashes j).map Prod.fst

def upgrade (j : Json) : Read Upgrade := do
  match ← j.getStr? with
  | "idle" => return .idle
  | "completed" => return .completed
  | "declined" => return .declined
  | _ => throw "invalid upgrade observation"

def recording (j : Json) : Read Recording := do
  keys j ["capabilities", "send", "evidence", "polls", "allowFallback", "fallback"]
  let (b, reply) ← (send (← j.getObjVal? "send")).mapError ("send: " ++ ·)
  let d ← (discover b (← j.getObjVal? "capabilities")).mapError ("capabilities: " ++ ·)
  let evidence ← j.getObjVal? "evidence"
  keys evidence ["upgrade", "priorIds", "journal"]
  let prior ← arrayOf identifier (← evidence.getObjVal? "priorIds")
  unless prior.Nodup do throw "repeated prior ID"
  let obs ← upgrade (← evidence.getObjVal? "upgrade")
  let allow := (← opt j "allowFallback" Json.getBool?).getD false
  let journal ← (arrayOf inclusion (← evidence.getObjVal? "journal")).mapError ("journal: " ++ ·)
  let (rs, fault) ← (polls reply (← j.getObjVal? "polls")).mapError ("polls: " ++ ·)
  let serialRun ← (opt j "fallback" serialHashes).mapError ("fallback: " ++ ·)
  let t := Trace.mk ⟨d, obs, prior, allow⟩ b reply rs fault journal (serialRun.map Prod.fst)
  let x := Recording.mk t ((serialRun.map Prod.snd).getD [])
  unless x.bound do throw "inconsistent serial hash vector"
  return x

def trace (j : Json) : Read Trace := (recording j).map Recording.trace

private def mode : Atomic → String
  | .absent => "absent"
  | .unsupported => "unsupported"
  | .ready => "ready"
  | .supported => "supported"

def verdict (t : Trace) : Json :=
  let d := t.decision
  Json.mkObj [
    ("valid", toJson d.valid), ("confirmed", toJson d.confirmed), ("phase", toJson d.phase),
    ("fallback", toJson d.fallback), ("rpcError", toJson d.rpcError),
    ("atomicCapability", toJson (mode d.atomicCapability)),
    ("calls", toJson d.calls), ("polls", toJson d.polls),
    ("receipts", toJson d.receipts), ("transactionByCall", toJson d.transactionByCall),
    ("reason", toJson d.reason)]

end Wallet.Wire
