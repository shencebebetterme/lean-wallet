import Wallet.Batch

/-! Check a wallet's receipt projection against a supplied inclusion journal.
    The host is responsible for sourcing and authenticating that journal.
    Several calls may share one receipt. An atomic batch may span transactions. -/

namespace Wallet

structure EventLog where
  address : String
  data : String
  topics : List String
  deriving Repr, DecidableEq

structure Receipt where
  logs : List EventLog
  ok : Bool
  blockHash : String
  blockNumber : Nat
  gasUsed : Nat
  txHash : String
  deriving Repr, DecidableEq

/-- The host supplies only logs attributed to this batch. The EIP's receipt
    subset has no transaction index or call attribution, so keep both here. -/
structure Inclusion where
  receipt : Receipt
  index : Nat
  callIndices : List Nat
  deriving Repr, DecidableEq

abbrev Journal := List Inclusion

def Journal.receipts (j : Journal) : List Receipt := j.map Inclusion.receipt
def Journal.calls (j : Journal) : List Nat := j.flatMap Inclusion.callIndices

/-- Strict on-chain order. Two heights cannot have the same hash in the
    journal, nor may a single height refer to two competing blocks. -/
def Inclusion.before (a b : Inclusion) : Bool :=
  decide ((a.receipt.blockNumber < b.receipt.blockNumber ∧ a.receipt.blockHash ≠ b.receipt.blockHash)
    ∨ (a.receipt.blockNumber = b.receipt.blockNumber ∧ a.receipt.blockHash = b.receipt.blockHash ∧
        a.index < b.index))

def Journal.ordered (j : Journal) (n : Nat) : Bool :=
  decide (j.Pairwise (fun a b => a.before b = true) ∧
    (j.receipts.map Receipt.txHash).Nodup ∧ j.calls <+: List.range n ∧
    j.all (fun e => !e.callIndices.isEmpty) = true)

def Journal.start (j : Journal) : Nat := (j.head?.map Inclusion.index).getD 0

/-- A sufficient transaction-level profile. Cross-block atomic bundles are
    outside it. Intra-transaction call attribution is a host assumption. -/
def Journal.contiguous (j : Journal) : Bool :=
  decide ((j.map fun e => e.receipt.blockNumber).Pairwise Eq ∧
    j.map Inclusion.index = List.range' j.start j.length)

theorem Journal.indices {j : Journal} {n : Nat} (ok : j.ordered n = true) :
    j.calls.Nodup ∧ ∀ i ∈ j.calls, i < n := by
  obtain ⟨_, _, h, _⟩ := of_decide_eq_true ok
  exact ⟨List.nodup_range.sublist h.sublist, fun _ hi => List.mem_range.mp (h.subset hi)⟩

theorem Journal.strict_order {j : Journal} {n : Nat} (ok : j.ordered n = true)
    {i k : Nat} (hi : i < j.length) (hk : k < j.length) (lt : i < k) :
    j[i].receipt.blockNumber < j[k].receipt.blockNumber ∨
      (j[i].receipt.blockNumber = j[k].receipt.blockNumber ∧ j[i].index < j[k].index) := by
  have before := List.pairwise_iff_getElem.mp (of_decide_eq_true ok).1 i k hi hk lt
  rcases of_decide_eq_true before with h | h
  · exact .inl h.1
  · exact .inr ⟨h.1, h.2.2⟩

theorem Journal.no_gaps {j : Journal} (ok : j.contiguous = true)
    (i : Nat) (hi : i < j.length) : j[i].index = j.start + i := by
  have seq := (of_decide_eq_true ok).2
  have atI := congrArg (fun xs : List Nat => xs[i]?) seq
  simpa [List.getElem?_map, List.getElem?_eq_getElem hi, hi] using atI

/-- Attribute a call to its first matching row. Uniqueness below justifies the
    use of first-match search for a validated journal. -/
def Journal.lookup (j : Journal) (i : Nat) : Option Inclusion :=
  j.find? (fun row => decide (i ∈ row.callIndices))

theorem Journal.disjoint_rows {j : Journal} {a b : Inclusion} {i : Nat}
    (distinct : j.calls.Nodup) (ha : a ∈ j) (hb : b ∈ j)
    (first : i ∈ a.callIndices) (second : i ∈ b.callIndices) : a = b := by
  induction j with
  | nil => simp at ha
  | cons row rest ih =>
    have split : (row.callIndices ++ Journal.calls rest).Nodup := distinct
    obtain ⟨_, tail, apart⟩ := List.nodup_append.mp split
    rcases List.mem_cons.mp ha with rfl | aTail <;> rcases List.mem_cons.mp hb with rfl | bTail
    · rfl
    · exact False.elim (apart i first i (List.mem_flatMap.mpr ⟨b, bTail, second⟩) rfl)
    · exact False.elim (apart i second i (List.mem_flatMap.mpr ⟨a, aTail, first⟩) rfl)
    · exact ih tail aTail bTail

theorem Journal.lookup_unique {j : Journal} {i : Nat} (distinct : j.calls.Nodup)
    (mem : i ∈ j.calls) :
    ∃ row ∈ j, j.lookup i = some row ∧
      (∀ other ∈ j, i ∈ other.callIndices ↔ other = row) := by
  cases found : j.lookup i with
  | none =>
    obtain ⟨a, ha, belongs⟩ := List.mem_flatMap.mp mem
    exact False.elim (List.find?_eq_none.mp found a ha (decide_eq_true belongs))
  | some row =>
    unfold lookup at found
    have ha := List.mem_of_find?_eq_some found
    have pin := List.find?_some found
    have belongs : i ∈ row.callIndices := of_decide_eq_true pin
    exact ⟨row, ha, rfl, fun other hb =>
      ⟨fun h => disjoint_rows distinct hb ha h belongs, fun eq => eq.symm ▸ belongs⟩⟩

inductive Stage
  | pending | confirmed | offchain | reverted | partialRevert
  deriving Repr, DecidableEq

def Stage.code : Stage → Nat
  | .pending => 100
  | .confirmed => 200
  | .offchain => 400
  | .reverted => 500
  | .partialRevert => 600

structure Report where
  query : String
  id : String
  chain : Nat
  atomic : Bool
  stage : Stage
  receipts : List Receipt
  deriving Repr, DecidableEq

/-- In this execution profile, a receipt outcome faithfully describes every
    attributed call. Other effects inside a successful outer transaction are
    outside the profile. Only a confirmed batch must cover the whole request. -/
def Report.summary (r : Report) (j : Journal) (n : Nat) : Bool :=
  match r.stage with
  | .pending => !r.atomic || r.receipts.isEmpty
  | .confirmed => decide (j.calls = List.range n ∧ r.receipts ≠ [] ∧ r.receipts.all Receipt.ok = true)
  | .offchain => r.receipts.isEmpty
  | .reverted => !r.receipts.isEmpty && r.receipts.all (fun x => !x.ok)
  | .partialRevert => !r.atomic && r.receipts.any Receipt.ok && r.receipts.any (fun x => !x.ok)

def Report.matchesBatch (r : Report) (c : Context) (b : Batch) (id : String) (j : Journal) : Bool :=
  decide (r.query = id ∧ r.id = id ∧ r.chain = b.chain ∧
    (b.atomicRequired = true → r.atomic = true) ∧
    (r.atomic = true → c.atomicNow = true ∧ j.contiguous = true) ∧
    r.receipts <+: j.receipts ∧ (r.stage ≠ .pending → r.receipts = j.receipts) ∧
    r.summary j b.calls.length = true)

/-- All observations share one execution mode. After a terminal report the
    only legal observation here is an exact replay. This assumes no reorgs. -/
def Report.precedes (p q : Report) : Bool :=
  decide (p.atomic = q.atomic ∧ p.receipts.length ≤ q.receipts.length ∧
    (p.stage = .pending ∨ p = q))

def history (rs : List Report) (c : Context) (b : Batch) (id : String) (j : Journal) : Bool :=
  decide (rs.all (fun r => r.matchesBatch c b id j) = true ∧
    rs.Pairwise (fun p q => p.precedes q = true) ∧
    (rs.getLast?.map Report.receipts).getD [] = j.receipts)

variable {rs : List Report} {c : Context} {b : Batch} {id : String} {j : Journal} {r : Report}

theorem history_mem (ok : history rs c b id j = true) (mem : r ∈ rs) :
    r.matchesBatch c b id j = true :=
  List.all_eq_true.mp (of_decide_eq_true ok).1 r mem

theorem history_persistent (ok : history rs c b id j = true) {i k : Nat}
    (hi : i < rs.length) (hk : k < rs.length) (lt : i < k) :
    rs[i].receipts <+: rs[k].receipts ∧
    (rs[i].stage ≠ .pending → rs[i] = rs[k]) ∧ rs[i].atomic = rs[k].atomic := by
  have pair := List.pairwise_iff_getElem.mp (of_decide_eq_true ok).2.1 i k hi hk lt
  obtain ⟨same, le, stable⟩ := of_decide_eq_true pair
  refine ⟨?_, fun h => stable.resolve_left h, same⟩
  obtain ⟨_, _, _, _, _, left, _⟩ := of_decide_eq_true
    (history_mem ok (List.getElem_mem hi))
  obtain ⟨_, _, _, _, _, right, _⟩ := of_decide_eq_true
    (history_mem ok (List.getElem_mem hk))
  apply List.prefix_iff_eq_take.mpr
  rw [List.prefix_iff_eq_take.mp right, List.take_take, Nat.min_eq_left le]
  exact List.prefix_iff_eq_take.mp left

theorem Report.partial_evidence (ok : r.matchesBatch c b id j = true) (stage : r.stage = .partialRevert) :
    b.atomicRequired = false ∧ r.atomic = false ∧
      (∃ x ∈ j.receipts, x.ok = true) ∧ (∃ y ∈ j.receipts, y.ok = false) := by
  obtain ⟨_, _, _, required, _, _, terminal, summary⟩ := of_decide_eq_true ok
  have all := terminal (by simp [stage])
  simp [Report.summary, stage, all, List.any_eq_true] at summary
  exact ⟨by by_cases h : b.atomicRequired = true
            · simp [required h] at summary
            · simpa using h, summary.1.1, summary.1.2, summary.2⟩

theorem Report.confirmed_coverage (ok : r.matchesBatch c b id j = true) (stage : r.stage = .confirmed) :
    r.receipts = j.receipts ∧ (∀ tx ∈ j.receipts, tx.ok = true) ∧
    (∀ i, j.calls.count i = if i < b.calls.length then 1 else 0) ∧
    (∀ i (h : i < j.calls.length), j.calls[i] = i) := by
  obtain ⟨_, _, _, _, _, _, terminal, summary⟩ := of_decide_eq_true ok
  have all := terminal (by simp [stage])
  simp only [Report.summary, stage, decide_eq_true_eq, all, List.all_eq_true] at summary
  refine ⟨all, summary.2.2, ?_, ?_⟩
  · simp [summary.1, List.count_range]
  · rw [summary.1]
    exact fun _ h => List.getElem_range h

end Wallet
