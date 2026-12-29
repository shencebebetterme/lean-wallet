import Wallet.Delivery
import Wallet.Rpc

/-! Strict projection of the local Anvil and Viem capture. The proof printer
    handles only typed naturals, booleans, options, records and fixed enums.
    No text provided by the recording is copied into a Lean term. -/

namespace Wallet.Delivery.Wire
open Lean Wallet.Wire

private def num (j : Json) (key : String) : Read Nat := do
  quantity (← j.getObjVal? key)

private def fixed (size : Nat) (j : Json) : Read Nat := do
  let hex ← hexBody j
  unless hex.length == size * 2 do throw s!"expected {size} bytes"
  return hex.foldl (fun n c =>
    n * 16 + if c.isDigit then c.toNat - '0'.toNat else c.toLower.toNat - 'a'.toNat + 10) 0

private def word (j : Json) (key : String) : Read Nat := do
  fixed 32 (← j.getObjVal? key)

private def address (j : Json) (key : String) : Read Nat := do
  fixed 20 (← j.getObjVal? key)

private def items (j : Json) (key : String) (max : Nat) (read : Json → Read α) :
    Read (List α) := do
  let values ← (← j.getObjVal? key).getArr?
  if values.size > max then throw s!"too many entries in {key}"
  values.toList.mapM read

private def position (j : Json) (hash : String := "transactionHash") : Read Position := do
  return ⟨← num j "blockNumber", ← word j "blockHash", ← num j "transactionIndex", ← word j hash⟩

private def optionalPosition (j : Json) : Read (Option Position) := do
  if j == .null then return none
  keys j ["blockNumber", "blockHash", "transactionIndex", "transactionHash"]
  return some (← position j)

private def event (j : Json) : Read Event := do
  keys j ["blockNumber", "blockHash", "transactionIndex", "transactionHash", "logIndex",
    "removed", "address", "topics", "data"]
  return ⟨← position j, ← num j "logIndex", ← j.getObjValAs? Bool "removed",
    ← address j "address", ← items j "topics" 4 (fixed 32), ← word j "data"⟩

private def receipt (j : Json) : Read Receipt := do
  keys j ["blockNumber", "blockHash", "transactionIndex", "transactionHash",
    "from", "to", "status", "logs"]
  let status ← num j "status"
  unless status ≤ 1 do throw "invalid receipt status"
  return ⟨← position j, ← address j "from", ← address j "to", status == 1,
    ← items j "logs" 4 event⟩

private def row (pair : Json) : Read Row := do
  keys pair ["transaction", "receipt"]
  let j ← pair.getObjVal? "transaction"
  keys j ["hash", "blockNumber", "blockHash", "transactionIndex", "chainId", "from",
    "to", "nonce", "gas", "gasPrice", "value", "input"]
  return ⟨← position j "hash", ← num j "chainId", ← address j "from", ← address j "to",
    ← num j "nonce", ← num j "gas", ← num j "gasPrice", ← num j "value",
    ← fixed 68 (← j.getObjVal? "input"), ← receipt (← pair.getObjVal? "receipt")⟩

private def call (units : Json → String → Read Nat) (j : Json) : Read Call := do
  keys j ["item", "units"]
  return ⟨← num j "item", ← units j "units"⟩

private def state (j : Json) : Read State := do
  keys j ["nonce", "total", "credits"]
  return ⟨← num j "nonce", ← word j "total", ← items j "credits" 16 (call word)⟩

private def point (j : Json) : Read Point := do
  keys j ["number", "hash", "state"]
  return ⟨← num j "number", ← word j "hash", ← state (← j.getObjVal? "state")⟩

private def block (j : Json) : Read Block := do
  keys j ["number", "hash", "parentHash", "transactions", "rows", "state"]
  return ⟨← num j "number", ← word j "hash", ← word j "parentHash",
    ← items j "transactions" 16 (fixed 32), ← items j "rows" 16 row, ← state (← j.getObjVal? "state")⟩

private def probe (j : Json) : Read (Nat × Option Position) := do
  keys j ["hash", "result"]
  return (← word j "hash", ← optionalPosition (← j.getObjVal? "result"))

private def wait (j : Json) : Read Wait := do
  keys j ["requested", "oldDepth", "cachedDepth", "lookup", "reason", "resolved", "status", "depth"]
  let reason ← match ← j.getObjVal? "reason" with
    | .null => pure none
    | .str "repriced" => pure (some Replacement.repriced)
    | .str "replaced" => pure (some Replacement.replaced)
    | _ => throw "unsupported replacement reason"
  let status ← match ← j.getObjValAs? String "status" with
    | "success" => pure true
    | "reverted" => pure false
    | _ => throw "invalid Viem status"
  let some resolved ← optionalPosition (← j.getObjVal? "resolved") | throw "missing resolution"
  return ⟨← word j "requested", ← num j "oldDepth", ← num j "cachedDepth",
    ← optionalPosition (← j.getObjVal? "lookup"), reason, resolved, status, ← num j "depth"⟩

def decode (j : Json) : Read Trace := do
  keys j ["profile", "chainId", "from", "to", "minimum", "requests", "anchor", "removed",
    "rollback", "probes", "adopted", "waits"]
  unless (← j.getObjValAs? String "profile") == "wallet-delivery/1" do throw "unsupported profile"
  let minimum ← j.getObjValAs? Nat "minimum"
  unless minimum ≤ 32 do throw "confirmation threshold exceeds 32"
  let old ← items j "removed" 32 block
  let live ← items j "adopted" 32 block
  for bs in [old, live] do
    if (rows bs).length > 16 || (bs.flatMap Block.hashes).length > 16 then
      throw "too many transactions"
  return ⟨← num j "chainId", ← address j "from", ← address j "to", minimum,
    ← items j "requests" 16 (call num), ← point (← j.getObjVal? "anchor"), old,
    ← point (← j.getObjVal? "rollback"), ← items j "probes" 16 probe, live,
    ← items j "waits" 16 wait⟩

private def outputCall (c : Call) : Json :=
  Json.mkObj [("item", .str (toString c.item)), ("units", .str (toString c.units))]

private def label [Repr α] (v : α) := ((reprStr v).splitOn ".").getLast?.getD ""

def output (r : Report) : Json :=
  Json.mkObj [
    ("valid", .bool r.valid), ("reason", toJson (r.reason.map label)),
    ("slots", toJson r.slots), ("minimum", toJson r.minimum),
    ("oldHead", toJson r.oldHead), ("newHead", toJson r.newHead),
    ("oldDepths", toJson r.oldDepths), ("cachedDepths", toJson r.cachedDepths),
    ("depths", toJson r.depths), ("sdkReasons", toJson (r.sdkReasons.map (·.map label))),
    ("successful", toJson r.successful), ("originalsFound", toJson r.originalsFound),
    ("before", .str (toString r.before)), ("rollback", .str (toString r.rollback)),
    ("after", .str (toString r.after)), ("credits", toJson (r.credits.map outputCall)),
    ("mismatch", toJson r.mismatch), ("expected", toJson (r.expected.map outputCall)),
    ("actual", toJson (r.actual.map outputCall))]

def render (x : Trace) (r : Report) : String :=
  let result := if r.valid then
    "theorem checked : Wallet.Delivery.check sample = true := by decide +kernel\n" ++
    "theorem result : Wallet.Delivery.Recovered sample := Wallet.Delivery.sound checked\n" ++
    "#print axioms result\n"
  else
    "theorem rejected : Wallet.Delivery.check sample = false := by decide +kernel\n" ++
    "#print axioms rejected\n" ++
    if decide (x.finalState.credits ≠ (play x.anchor.state x.requests).credits) then
      "theorem differentDelivery : sample.finalState.credits ≠\n" ++
      "    (Wallet.Delivery.play sample.anchor.state sample.requests).credits := by decide +kernel\n" ++
      "theorem notRecovered : ¬Wallet.Delivery.Recovered sample :=\n" ++
      "  Wallet.Delivery.wrong_credits differentDelivery\n#print axioms notRecovered\n"
    else ""
  "import Wallet.DeliveryProof\n\nnamespace DeliveryReplay\n" ++
  "set_option maxRecDepth 32000\nset_option maxHeartbeats 16000000\n\n" ++
  "def sample : Wallet.Delivery.Trace :=\n  " ++ (repr x).pretty 640 2 2 ++ "\n\n" ++ result ++
  "theorem metrics : Wallet.Delivery.report sample =\n  " ++ (repr r).pretty 640 2 2 ++
  " := by decide +kernel\n#print axioms metrics\nend DeliveryReplay\n"

end Wallet.Delivery.Wire
