import Wallet.Receipts

/-! An execution profile for canonical OpenZeppelin Multicall calls and
    individual direct transactions. This is a checker on execution evidence,
    not a Solidity or EVM semantics. All hex strings have already been parsed. -/

namespace Wallet.Evm

namespace Abi

def wordChars (n : Nat) : List Char :=
  let chars := Nat.toDigits 16 n
  List.replicate (64 - chars.length) '0' ++ chars

def word (n : Nat) := String.ofList (wordChars n)

/-- The wire decoder supplies only ASCII hexadecimal. Work on the UTF-8
bytes so the kernel can compute the actual ABI envelope by reduction. -/
def size (s : String) : Nat := (s.utf8ByteSize - 2) / 2

def bodyChars (s : String) : List Char :=
  (s.toByteArray.data.toList.drop 2).map (fun b => Char.ofNat b.toNat)

theorem ascii_chars (s : String) (h : ∀ c ∈ s.toList, c.toNat ≤ 127) :
    s.toByteArray.data.toList.map (fun b => Char.ofNat b.toNat) = s.toList := by
  suffices ∀ xs : List Char, (∀ c ∈ xs, c.toNat ≤ 127) →
      (xs.flatMap String.utf8EncodeChar).map (fun b => Char.ofNat b.toNat) = xs by
    have eq := this s.toList h
    rw [← String.ofList_toList (s := s)] at ⊢
    rw [String.toList_ofList]
    simpa [String.ofList, List.utf8Encode] using eq
  intro xs
  induction xs with
  | nil => simp
  | cons x xs ih =>
    intro hs
    have hx : x.toNat ≤ 127 := hs x (by simp)
    have bound : x.toNat < 256 := by omega
    rw [List.flatMap_cons, List.map_append, ih (fun c hc => hs c (by simp [hc]))]
    simp [String.utf8EncodeChar, hx, Nat.mod_eq_of_lt bound]

theorem ascii_body (s : String) (h : ∀ c ∈ s.toList, c.toNat ≤ 127) :
    bodyChars s = s.toList.drop 2 ∧ size s = (s.length - 2) / 2 := by
  have ascii := ascii_chars s h
  refine ⟨by rw [bodyChars, List.map_drop, ascii], ?_⟩
  have len := congrArg List.length ascii
  rw [List.length_map] at len
  change (s.toByteArray.data.toList.length - 2) / 2 = (s.toList.length - 2) / 2
  rw [len]

/-- A dynamic element consumes a length word followed by whole data words. -/
def span (s : String) : Nat := 32 + 32 * ((size s + 31) / 32)

def tailChars (s : String) : List Char :=
  wordChars (size s) ++ bodyChars s ++ List.replicate (2 * (span s - 32 - size s)) '0'

def tail (s : String) := String.ofList (tailChars s)

def offsets (start : Nat) : List String → List Nat
  | [] => []
  | x :: xs => start :: offsets (start + span x) xs

/-- Canonical calldata for the single dynamic argument of multicall(bytes[]).
    Offsets inside the array are relative to the end of its length word. -/
def multicall (inputs : List String) : String :=
  String.ofList (['0','x','a','c','9','6','5','0','d','8'] ++ wordChars 32 ++
    wordChars inputs.length ++ (offsets (32 * inputs.length) inputs).flatMap wordChars ++
    inputs.flatMap tailChars)

@[simp] theorem offsets_length (start : Nat) (xs : List String) :
    (offsets start xs).length = xs.length := by
  induction xs generalizing start with
  | nil => rfl
  | cons _ _ ih => simp [offsets, ih]

theorem offset_at (start : Nat) (xs : List String) (i : Nat) (h : i < xs.length) :
    (offsets start xs)[i]'(by simpa using h) =
      start + ((xs.take i).map span).sum := by
  induction xs generalizing start i with
  | nil => simp at h
  | cons x xs ih =>
    cases i with
    | zero => simp [offsets]
    | succ i =>
      have hi : i < xs.length := Nat.lt_of_succ_lt_succ h
      simpa [offsets, Nat.add_assoc] using ih (start + span x) i hi

/-- Adjacent offsets delimit disjoint tails even for equal or empty inputs. -/
theorem consecutive_offsets (start : Nat) (xs : List String) (i : Nat) (h : i + 1 < xs.length) :
    let table := offsets start xs
    table[i + 1]'(by simpa [table] using h) =
      table[i]'(by simp [table]; omega) + span xs[i] := by
  simp only [offset_at start xs _ h, offset_at start xs i (by omega),
    List.take_succ_eq_append_getElem (show i < xs.length by omega), List.map_append,
    List.sum_append, List.map_cons, List.map_nil, List.sum_cons, List.sum_nil,
    Nat.add_zero, Nat.add_assoc]

end Abi

structure Position where
  blockHash : String
  blockNumber : Nat
  txHash : String
  txIndex : Nat
  deriving DecidableEq

structure MinedLog where
  event : EventLog
  location : Position
  index : Nat
  removed : Bool
  deriving DecidableEq

structure MinedReceipt where
  location : Position
  sender : String
  target : String
  ok : Bool
  gasUsed : Nat
  cumulativeGasUsed : Nat
  gasPrice : Nat
  logs : List MinedLog
  deriving DecidableEq

/-- Exactly the EIP-5792 receipt subset. -/
def MinedReceipt.project (r : MinedReceipt) : Receipt :=
  ⟨r.logs.map MinedLog.event, r.ok, r.location.blockHash, r.location.blockNumber,
    r.gasUsed, r.location.txHash⟩

structure FrameLog where
  event : EventLog
  -- Position counts completed child calls. Index counts logs in this transaction.
  position : Nat
  index : Nat
  deriving DecidableEq

inductive Kind
  | call | delegate
  deriving DecidableEq

structure Frame where
  kind : Kind
  sender : String
  target : String
  input : String
  value : Nat
  ok : Bool
  logs : List FrameLog
  deriving DecidableEq

structure Action where
  frame : Frame
  nested : List Frame
  deriving DecidableEq

/-- The profile admits zero or one ordinary leaf CALL beneath a requested
    operation. Parent logs can occur on either side of that child. -/
def Action.events (a : Action) : List FrameLog :=
  a.frame.logs.filter (fun e => e.position == 0) ++ a.nested.flatMap Frame.logs ++
    a.frame.logs.filter (fun e => e.position == 1)

def Frame.emits (f : Frame) (numChildren : Nat) : Bool :=
  decide (f.logs.all (fun e => decide (e.event.address = f.target ∧ e.position ≤ numChildren)) = true ∧
    f.logs.Pairwise (fun a b => a.position ≤ b.position ∧ a.index < b.index))

def Action.check (a : Action) (sender target : String) (atomic : Bool) : Bool :=
  decide (a.frame.kind = (if atomic then Kind.delegate else Kind.call) ∧
    a.frame.sender = (if atomic then target else sender) ∧ a.frame.target = target ∧
    a.frame.value = 0 ∧ a.frame.emits a.nested.length = true ∧ a.nested.length ≤ 1 ∧
    a.nested.all (fun f => decide (f.kind = .call ∧ f.sender = target ∧ f.value = 0 ∧
      f.emits 0 = true ∧ (a.frame.ok = true → f.ok = true))) = true)

theorem Action.event_origin {a : Action} {sender target : String} {atomic : Bool}
    (ok : a.check sender target atomic = true) (e : FrameLog) :
    e ∈ a.events ↔ e ∈ a.frame.logs ∨ ∃ f ∈ a.nested, e ∈ f.logs := by
  obtain ⟨_, _, _, _, emits, bound, _⟩ := of_decide_eq_true ok
  have positions : e ∈ a.frame.logs → e.position = 0 ∨ e.position = 1 := by
    intro mem
    have pos := (of_decide_eq_true (List.all_eq_true.mp (of_decide_eq_true emits).1 e mem)).2
    omega
  simp only [events, List.mem_append, List.mem_filter, List.mem_flatMap, beq_iff_eq]
  grind

structure Transaction where
  location : Position
  chain : Nat
  sender : String
  target : String
  input : String
  value : Nat
  gasPrice : Nat
  nonce : Nat
  receipt : MinedReceipt
  root : Frame
  -- Pinned Anvil 1.7.1 reports cumulative block gas here.
  gasUsed : Nat
  children : List Action
  deriving DecidableEq

namespace Transaction

/-- In serial execution the root itself is the user operation. In an atomic
    execution the root wraps the requested operations. -/
def actions (tx : Transaction) (atomic : Bool) : List Action :=
  if atomic then tx.children else [⟨tx.root, tx.children.map Action.frame⟩]

def frames (tx : Transaction) (atomic : Bool) : List FrameLog :=
  (tx.actions atomic).flatMap Action.events

def bound (tx : Transaction) (chain : Nat) (sender target : String) (atomic : Bool) : Bool :=
  decide (tx.chain = chain ∧ tx.sender = sender ∧ tx.target = target ∧
    tx.value = 0 ∧ tx.gasPrice = 0 ∧ tx.receipt.gasPrice = 0 ∧
    tx.receipt.location = tx.location ∧ tx.receipt.sender = sender ∧ tx.receipt.target = target ∧
    tx.root.kind = .call ∧ tx.root.sender = sender ∧ tx.root.target = target ∧
    tx.root.input = tx.input ∧ tx.root.value = 0 ∧ tx.root.ok = tx.receipt.ok ∧
    tx.gasUsed = tx.receipt.cumulativeGasUsed ∧
    (if atomic then tx.root.logs = [] else tx.children.all (fun c => c.nested.isEmpty) = true) ∧
    (tx.actions atomic).all (fun a => a.check sender target atomic) = true)

/-- Only successful outer transactions commit logs. A tracing backend may
    retain tentative events of a reverted frame, with gaps in their indices. -/
def logsMatch (tx : Transaction) (atomic : Bool) : Bool :=
  let events := tx.frames atomic
  tx.receipt.logs.all (fun l => decide (l.location = tx.location ∧ l.removed = false)) &&
  if tx.receipt.ok then
    decide (events.map FrameLog.index = List.range events.length ∧
      tx.receipt.logs.map MinedLog.event = events.map FrameLog.event)
  else tx.receipt.logs.isEmpty

theorem successful_logs {tx : Transaction} {atomic : Bool} (pass : tx.logsMatch atomic = true)
    (success : tx.receipt.ok = true) :
    tx.receipt.project.logs = (tx.frames atomic).map FrameLog.event ∧
    (∀ i (h : i < (tx.frames atomic).length), (tx.frames atomic)[i].index = i) := by
  simp [logsMatch, success] at pass
  refine ⟨pass.2.2, fun i h => ?_⟩
  have eq := congrArg (fun xs : List Nat => xs[i]?) pass.2.1
  simpa [h] using eq

theorem reverted_logs {tx : Transaction} {atomic : Bool} (pass : tx.logsMatch atomic = true)
    (failed : tx.receipt.ok = false) : tx.receipt.project.logs = [] := by
  simp [logsMatch, failed] at pass
  simp [MinedReceipt.project, pass.2]

end Transaction
end Wallet.Evm
