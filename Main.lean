import Wallet

open Lean Wallet.Wire

def emit (s : String) : IO UInt32 := do
  match parse s >>= trace with
  | .ok t =>
    IO.println (verdict t).compress
    return if t.valid then 0 else 1
  | .error msg =>
    IO.println (Json.mkObj [("valid", .bool false), ("confirmed", .bool false),
      ("fallback", .str "blocked"), ("phase", .str "malformed"), ("reason", .str msg)]).compress
    return 2

def main (args : List String) : IO UInt32 := do
  match args with
  | [file] => emit (← IO.FS.readFile file)
  | [] =>
    let input ← IO.getStdin
    let mut status := 0
    repeat
      let line ← input.getLine
      if line.isEmpty then break
      status := max status (← emit line)
    return status
  | _ =>
    IO.eprintln "usage: wallet [trace.json]   (no argument reads JSON lines)"
    return 2
