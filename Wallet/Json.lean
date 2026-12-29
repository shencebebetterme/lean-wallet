import Lean.Data.Json

/-! Bounded-depth JSON for synthetic traces. Ordinary `Json.parse` silently
    overwrites repeated object members. Never let a second `atomicRequired`
    or `optional` flag replace the first. The profile uses integer literals. -/

namespace Wallet.Wire
open Lean Std.Internal.Parsec Std.Internal.Parsec.String

private def commaSep (close : Char) (item : Parser α) : Parser (Array α) := do
  ws
  if (← peek!) == close then
    skip
    return #[]
  let first ← item
  let rest ← many (skipChar ',' *> ws *> item)
  skipChar close
  return #[first] ++ rest

private def quoted : Parser String := skipChar '"' *> Json.Parser.str

private def value : Nat → Parser Json
  | 0 => fail "excessive JSON nesting"
  | fuel + 1 => do
    let result ← match ← peek! with
      | '{' => do
        skip
        let fields ← commaSep '}' do
          let k ← quoted
          ws
          skipChar ':'
          ws
          return (k, ← value fuel)
        let mut obj : Std.TreeMap.Raw String Json := ∅
        for (k, v) in fields do
          if obj.contains k then fail "duplicate key"
          obj := obj.insert k v
        pure (.obj obj)
      | '[' => do
        skip
        pure (.arr (← commaSep ']' (value fuel)))
      | '"' => Json.str <$> quoted
      | 't' => skipString "true" *> pure (.bool true)
      | 'f' => skipString "false" *> pure (.bool false)
      | 'n' => skipString "null" *> pure .null
      | _ => do
        let sign ← Json.Parser.numSign
        let n ← Json.Parser.nat
        pure (.num (JsonNumber.fromInt (sign * n)))
    ws
    return result

def parse (input : String) : Except String Json :=
  Parser.run (ws *> value 48 <* eof) input

end Wallet.Wire
