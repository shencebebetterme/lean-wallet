import Wallet

open Lean Wallet.Wire

private inductive Mode
  | wallet | evm | viem
  deriving BEq

private structure Result where
  verdict : Json
  valid : Bool
  certificate : Option (ByteArray → String)

/-- The Viem path may certify faithful execution of a retry that the
client policy rejects. It still returns exit 1 for that policy decision. -/
private def handle (mode : Mode) (j : Json) : Read Result := do
  if mode == .viem then
    let x ← viem j
    return ⟨viemVerdict x, x.valid,
      if x.executionMatches then some (fun raw => Wallet.Evm.Certificate.renderViem raw x) else none⟩
  if mode == .evm then
    let x ← capture j
    return ⟨evmVerdict x, x.valid,
      if x.valid then some (fun raw => Wallet.Evm.Certificate.render raw x) else none⟩
  let x ← recording j
  return ⟨verdict x.trace, x.valid,
    if x.valid then some (fun raw => Wallet.Evm.Certificate.renderWallet raw x) else none⟩

private def display (r : Result) : IO UInt32 := do
  IO.println r.verdict.compress
  return if r.valid then 0 else 1

private def malformed (msg : String) : IO UInt32 := do
  IO.println (Json.mkObj [("valid", .bool false), ("confirmed", .bool false),
    ("fallback", .str "blocked"), ("phase", .str "malformed"), ("reason", .str msg)]).compress
  return 2

private def emitMode (s : String) (mode : Mode) : IO UInt32 := do
  match parse s >>= handle mode with
  | .ok result => display result
  | .error msg => malformed msg

private def certify (mode : Mode) (dest file : String) : IO UInt32 := do
  if ← System.FilePath.pathExists dest then return ← malformed "certificate path already exists"
  let raw ← IO.FS.readBinFile file
  let some input := String.fromUTF8? raw | return ← malformed "expected UTF-8"
  match parse input >>= handle mode with
  | .error why => malformed why
  | .ok result =>
    if let some render := result.certificate then
      IO.FS.withFile dest .writeNew fun h => h.putStr (render raw)
    display result

def emit (s : String) : IO UInt32 := emitMode s .wallet

def main (args : List String) : IO UInt32 := do
  try
    let (mode, files) : Mode × List String := match args with
      | "--evm" :: tail => (.evm, tail)
      | "--viem" :: tail => (.viem, tail)
      | _ => (.wallet, args)
    match files with
    | ["--certificate", dest, file] => certify mode dest file
    | [file] => emitMode (← IO.FS.readFile file) mode
    | [] =>
      let input ← IO.getStdin
      let mut status := 0
      repeat
        let line ← input.getLine
        if line.isEmpty then break
        status := max status (← emitMode line mode)
      return status
    | _ => malformed "usage: wallet [--evm | --viem] [trace.json] or wallet [--evm | --viem] --certificate NEW.lean trace.json"
  catch e => malformed e.toString
