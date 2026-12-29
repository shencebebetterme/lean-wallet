import Wallet.DeliveryWire

open Lean Wallet.Delivery

/-- Private interface for scripts/delivery.py. The caller supplies a byte
    snapshot on stdin, never a path to external Lean code. -/
def main (args : List String) : IO UInt32 := do
  unless args.isEmpty || args == ["--source"] do
    IO.println (Json.mkObj [("valid", .bool false), ("error", .str "use scripts/delivery.py")]).compress
    return 2
  let text ← (← IO.getStdin).readToEnd
  match Wallet.Wire.parse text >>= Wire.decode with
  | .error msg =>
    IO.println (Json.mkObj [("valid", .bool false), ("error", .str msg)]).compress
    return 2
  | .ok x =>
    let r := report x
    let out := Wire.output r
    if args == ["--source"] then
      IO.println (out.mergeObj (Json.mkObj [("source", .str (Wire.render x r))])).compress
    else IO.println out.compress
    return if r.valid then 0 else 1
