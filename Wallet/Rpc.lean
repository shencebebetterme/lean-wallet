import Wallet.Json
import Wallet.Batch

/-! JSON-RPC envelope, EIP-5792 request and discovery projection. -/

namespace Wallet.Wire
open Lean

abbrev Read := Except String

def keys (j : Json) (allowed : List String) : Read Unit := do
  for (key, _) in (← j.getObj?).toList do
    unless allowed.contains key do throw s!"unexpected property {key}"

def field? (j : Json) (key : String) : Read (Option Json) := do
  return (← j.getObj?).get? key

def opt (j : Json) (key : String) (read : Json → Read α) : Read (Option α) := do
  (← field? j key).mapM read

def arrayOf (read : Json → Read α) (j : Json) : Read (List α) := do
  (← j.getArr?).toList.mapM read

def single (xs : List Json) : Read Json := do
  let [j] := xs | throw "expected exactly one parameter"
  return j

def hexBody (j : Json) : Read String := do
  let some tail := (← j.getStr?).dropPrefix? "0x" | throw "expected 0x prefix"
  let digits := tail.toString
  unless digits.toList.all Char.isHexDigit do throw "invalid hex digit"
  return digits

def bytes (size : Option Nat) (j : Json) : Read String := do
  let digits ← hexBody j
  if digits.length % 2 != 0 then throw "expected whole bytes"
  if let some n := size then
    unless digits.length == n * 2 do throw s!"expected {n} bytes"
  return "0x" ++ digits.toLower

def identifier (j : Json) : Read String := do
  let digits ← hexBody j
  unless 0 < digits.length && digits.length ≤ 8192 && digits.length % 2 == 0 &&
      digits == digits.toLower do throw "expected a 1 to 4096 byte lowercase batch ID"
  return "0x" ++ digits

def quantity (j : Json) : Read Nat := do
  let digits ← hexBody j
  if digits.isEmpty || digits.length > 64 || (digits.length > 1 && digits.startsWith "0") then
    throw "expected a minimal hex quantity of at most 256 bits"
  return digits.foldl (fun n c =>
    n * 16 + if c.isDigit then c.toNat - '0'.toNat else c.toLower.toNat - 'a'.toNat + 10) 0

def addr := bytes (some 20)
def hash32 := bytes (some 32)
def hexData := bytes none

inductive Response
  | result (j : Json)
  | fault (code : Int)
  | timeout

def Response.read : Response → Read Json
  | .result j => .ok j
  | _ => .error "successful RPC result required here"

/-- Pair each request with its response by the outer JSON-RPC identifier.
    A missing send response requires explicit timeout evidence. -/
def rpc (method : String) (pair : Json) : Read (List Json × Response) := do
  keys pair ["request", "response", "timeout"]
  let req ← pair.getObjVal? "request"
  keys req ["jsonrpc", "id", "method", "params"]
  unless (← req.getObjValAs? String "jsonrpc") == "2.0" &&
      (← req.getObjValAs? String "method") == method do throw s!"expected JSON-RPC 2.0 {method}"
  let params := (← (← req.getObjVal? "params").getArr?).toList
  let reqId ← req.getObjVal? "id"
  unless reqId.getStr?.isOk || reqId.getNat?.isOk do throw "expected a string or natural RPC id"
  if let some timeout ← field? pair "timeout" then
    unless method == "wallet_sendCalls" && (← timeout.getBool?) &&
        (← field? pair "response").isNone do throw "invalid timeout evidence"
    return (params, .timeout)
  let res ← pair.getObjVal? "response"
  keys res ["jsonrpc", "id", "result", "error"]
  unless (← res.getObjValAs? String "jsonrpc") == "2.0" && (← res.getObjVal? "id") == reqId do
    throw s!"{method} response version or RPC id mismatch"
  match ← field? res "result", ← field? res "error" with
  | some j, none => return (params, .result j)
  | none, some e =>
    keys e ["code", "message", "data"]
    let _ ← e.getObjValAs? String "message"
    return (params, .fault (← e.getObjValAs? Int "code"))
  | _, _ => throw "expected exactly one of result and error"

def version (j : Json) : Read Unit := do
  unless (← j.getObjValAs? String "version") == "2.0.0" do throw "expected Wallet Call API 2.0.0"

def wants (j : Json) : Read (List Capability) := do
  let some obj ← field? j "capabilities" | return []
  (← obj.getObj?).toList.mapM fun (name, cfg) => do
    if name == "atomic" then throw "use atomicRequired for atomicity"
    return ⟨name, (← opt cfg "optional" Json.getBool?).getD false⟩

def payload (j : Json) : Read Payload := do
  let target ← opt j "to" addr
  let data ← opt j "data" hexData
  if target.isNone && data.getD "0x" == "0x" then throw "missing destination and creation data"
  return ⟨target, data, ← opt j "value" quantity⟩

def requestedCall (j : Json) : Read Call := do
  keys j ["to", "data", "value", "capabilities"]
  return ⟨← payload j, ← wants j⟩

def send (pair : Json) : Read (Batch × Reply) := do
  let (params, res) ← rpc "wallet_sendCalls" pair
  let j ← single params
  keys j ["version", "from", "chainId", "atomicRequired", "id", "calls", "capabilities"]
  version j
  let chain ← quantity (← j.getObjVal? "chainId")
  if chain == 0 then throw "0x0 is reserved for global discovery"
  let b : Batch := ⟨chain, ← addr (← j.getObjVal? "from"), ← opt j "id" identifier,
    ← j.getObjValAs? Bool "atomicRequired", ← wants j,
    ← arrayOf requestedCall (← j.getObjVal? "calls")⟩
  match res with
  | .timeout => return (b, .timeout)
  | .fault code => return (b, .fault code)
  | .result result =>
    keys result ["id", "capabilities"]
    let _ ← opt result "capabilities" Json.getObj?
    return (b, .accepted (← identifier (← result.getObjVal? "id")))

private def atomicStatus (j : Json) : Read Atomic := do
  keys j ["status"]
  match ← j.getObjValAs? String "status" with
  | "supported" => return .supported
  | "ready" => return .ready
  | "unsupported" => return .unsupported
  | _ => throw "invalid atomic status"

private def advertisements (j : Json) : Read (Atomic × List (String × Bool)) := do
  let mut mode := Atomic.absent
  let mut features := []
  for (name, cfg) in (← j.getObj?).toList do
    if name == "atomic" then
      mode ← atomicStatus cfg
    else
      -- This profile understands only the explicit supported-boolean shape.
      features := (name, ← cfg.getObjValAs? Bool "supported") :: features
  return (mode, features)

/-- A missing chain entry and an entry without atomic both lack batching.
    Chain-independent extensions never bestow an atomic guarantee. -/
def discover (b : Batch) (pair : Json) : Read Discovery := do
  let (params, res) ← rpc "wallet_getCapabilities" pair
  let account :: tail := params | throw "missing discovery address"
  unless (← addr account) == b.sender do throw "discovery sender mismatch"
  let requested ← match tail with
    | [] => pure none
    | [ids] => do
      let chains ← arrayOf quantity ids
      unless chains.contains b.chain do throw "selected chain was not queried"
      pure (some chains)
    | _ => throw "invalid discovery parameters"
  if let .fault code := res then
    unless methodUnavailable code do throw "capability query failed"
    return ⟨false, .absent, []⟩
  let mut table : List Advertisement := []
  for (id, cfg) in (← (← res.read).getObj?).toList do
    let key ← quantity (.str id)
    if table.any (fun a => a.chain == key) then throw "duplicate chain id"
    if key != 0 && requested.any (fun xs => !xs.contains key) then throw "unrequested chain"
    let (mode, extensions) ← advertisements cfg
    if key == 0 && mode != .absent then throw "atomic must be chain-specific"
    table := ⟨key, mode, extensions⟩ :: table
  let namesAt := fun n => ((table.find? (fun a => a.chain == n)).map Advertisement.extensions).getD []
  let global := namesAt 0
  if (namesAt b.chain).any (fun (name, _) => (global.lookup name).isSome) then
    throw "ambiguous chain and global extension"
  return project b.chain table

end Wallet.Wire
