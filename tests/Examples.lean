import Wallet

namespace Demo
open Wallet

-- Small symbolic fixtures exercise the pure decision procedure. Wire-level
-- address and hash checks are tested independently against actual JSON.
def transfer (dst : String) : Call := ⟨⟨some dst, none, some 1⟩, []⟩

def batch : Batch :=
  ⟨1, "sender", some "id", true, [⟨"optional", true⟩], [transfer "one", transfer "two"]⟩

def ctx : Context := ⟨⟨true, .ready, []⟩, .completed, [], true⟩

def receipt (hash : String) (success : Bool) : Receipt :=
  ⟨[], success, "block", 42, 21000, hash⟩

def journal : Journal :=
  [⟨receipt "a" true, 7, [0]⟩, ⟨receipt "b" true, 8, [1]⟩]

def observed (j : Journal) (stage : Stage) : Trace :=
  ⟨ctx, batch, .accepted "id", [⟨"id", "id", 1, true, .pending, []⟩,
   ⟨"id", "id", 1, true, stage, j.receipts⟩], none, j, none⟩

example : (observed journal .confirmed).confirmed = true := by decide
example : (observed [⟨receipt "c" true, 7, [0, 1]⟩] .confirmed).confirmed = true := by decide
example : (observed [⟨receipt "c" true, 7, [0]⟩] .confirmed).valid = false := by decide
example : (observed [⟨receipt "c" false, 7, [0, 1]⟩] .reverted).valid = true := by decide
example : (observed [⟨receipt "a" true, 7, [0]⟩, ⟨receipt "b" true, 9, [1]⟩]
    .confirmed).valid = false := by decide
example : (observed [⟨receipt "a" true, 7, [0]⟩, ⟨receipt "b" false, 8, [1]⟩]
    .partialRevert).valid = false := by decide
example : accepts {ctx with upgrade := .idle} batch "id" = false := by decide
example : accepts {ctx with priorIds := ["id"]} batch "id" = false := by decide

def legacy : Context := ⟨⟨false, .absent, []⟩, .idle, [], true⟩
def simple : Batch := {batch with atomicRequired := false}
def restricted : Call := {transfer "one" with wants := [⟨"optional", false⟩]}

example : fallbackAllowed legacy simple (.fault 4200) = true := by decide
example : fallbackAllowed legacy batch (.fault 4200) = false := by decide
example : fallbackAllowed legacy simple (.fault 4001) = false := by decide
example : fallbackAllowed legacy simple .timeout = false := by decide
example : fallbackAllowed legacy {simple with calls := [restricted]} (.fault 4200) = false := by decide
example : faultMatches legacy {simple with calls := [restricted]} 5700 = true := by decide

end Demo

namespace LocalExecution
open Wallet Wallet.Evm

-- Two identical inputs still occupy distinct ABI slots and frame positions.
example : Abi.offsets 96 ["0xab", "0xab", "0x"] = [96, 160, 224] := by decide

def event : EventLog := ⟨"probe", "0x", []⟩

def action : Action :=
  ⟨⟨.delegate, "probe", "probe", "0xab", 0, true, [⟨event, 0, 0⟩]⟩, []⟩

example : label 0 [action, action] = [(0, event), (1, event)] := by decide

example : Action.check action "sender" "probe" true = true := by decide

example : Action.check action "sender" "probe" false = false := by decide

end LocalExecution
