import Wallet

open Lean Wallet.Wire

private inductive Mode
  | wallet | evm | viem
  deriving BEq

private def handle (mode : Mode) (j : Json) : Read (Json × Bool) := do
  if mode == .viem then
    let x ← viem j
    return (viemVerdict x, x.valid)
  if mode == .evm then
    let x ← capture j
    return (evmVerdict x, x.valid)
  let t ← trace j
  return (verdict t, t.valid)

private def emitMode (s : String) (mode : Mode) : IO UInt32 := do
  match parse s >>= handle mode with
  | .ok (result, valid) =>
    IO.println result.compress
    return if valid then 0 else 1
  | .error msg =>
    IO.println (Json.mkObj [("valid", .bool false), ("confirmed", .bool false),
      ("fallback", .str "blocked"), ("phase", .str "malformed"), ("reason", .str msg)]).compress
    return 2

def emit (s : String) : IO UInt32 := emitMode s .wallet

def main (args : List String) : IO UInt32 := do
  let (mode, files) : Mode × List String := match args with
    | "--evm" :: tail => (.evm, tail)
    | "--viem" :: tail => (.viem, tail)
    | _ => (.wallet, args)
  match files with
  | [file] => emitMode (← IO.FS.readFile file) mode
  | [] =>
    let input ← IO.getStdin
    let mut status := 0
    repeat
      let line ← input.getLine
      if line.isEmpty then break
      status := max status (← emitMode line mode)
    return status
  | _ =>
    IO.eprintln "usage: wallet [--evm | --viem] [trace.json]   (no file reads JSON lines)"
    return 2
