import Wallet

open Lean Wallet.Wire

private def handle (evm : Bool) (j : Json) : Read (Json × Bool) := do
  if evm then
    let x ← capture j
    return (evmVerdict x, x.valid)
  let t ← trace j
  return (verdict t, t.valid)

private def emitMode (s : String) (evm : Bool) : IO UInt32 := do
  match parse s >>= handle evm with
  | .ok (result, valid) =>
    IO.println result.compress
    return if valid then 0 else 1
  | .error msg =>
    IO.println (Json.mkObj [("valid", .bool false), ("confirmed", .bool false),
      ("fallback", .str "blocked"), ("phase", .str "malformed"), ("reason", .str msg)]).compress
    return 2

def emit (s : String) : IO UInt32 := emitMode s false

def main (args : List String) : IO UInt32 := do
  let (evm, files) := match args with
    | "--evm" :: tail => (true, tail)
    | _ => (false, args)
  match files with
  | [file] => emitMode (← IO.FS.readFile file) evm
  | [] =>
    let input ← IO.getStdin
    let mut status := 0
    repeat
      let line ← input.getLine
      if line.isEmpty then break
      status := max status (← emitMode line evm)
    return status
  | _ =>
    IO.eprintln "usage: wallet [--evm] [trace.json]   (no file reads JSON lines)"
    return 2
