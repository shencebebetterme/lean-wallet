import Std

/-! Negotiation and opt-in serial fallback for an observed EIP-5792 exchange.
    One trace is scoped to one app and sender. No function sends anything. -/

namespace Wallet

/-- An absent advertisement differs from a wallet offering sequential batches. -/
inductive Atomic
  | absent | unsupported | ready | supported
  deriving Repr, DecidableEq

inductive Upgrade
  | idle | completed | declined
  deriving Repr, DecidableEq

structure Capability where
  name : String
  optional : Bool := false
  deriving Repr, DecidableEq

/-- Fields shared by a requested call and its possible serial transaction. -/
structure Payload where
  target : Option String
  data : Option String
  value : Option Nat
  deriving Repr, DecidableEq

structure Call where
  payload : Payload
  wants : List Capability
  deriving Repr, DecidableEq

structure Batch where
  chain : Nat
  sender : String
  id : Option String
  atomicRequired : Bool
  wants : List Capability
  calls : List Call
  deriving Repr, DecidableEq

structure Discovery where
  chainListed : Bool
  atomic : Atomic
  -- Only the selected chain and applicable chain-independent capabilities.
  extensions : List String
  deriving Repr, DecidableEq

/-- The normalized entry of one chain key in a discovery response. -/
structure Advertisement where
  chain : Nat
  atomic : Atomic
  extensions : List (String × Bool)
  deriving Repr, DecidableEq

/-- Select a chain. Extensions may be global (key zero), while the execution
    guarantee always comes from the selected entry. The adapter rejects
    duplicate chain IDs and ambiguous local and global declarations. -/
def project (n : Nat) (ads : List Advertisement) : Discovery :=
  let localEntry := ads.find? (fun a => decide (a.chain = n))
  let relevant := ads.filter (fun a => decide (a.chain = n ∨ a.chain = 0))
  ⟨localEntry.isSome, (localEntry.map Advertisement.atomic).getD .absent,
    relevant.flatMap fun a => (a.extensions.filter Prod.snd).map Prod.fst⟩

theorem extension_origin {n : Nat} {ads : List Advertisement} {name : String} :
    name ∈ (project n ads).extensions ↔
      ∃ a ∈ ads, (a.chain = n ∨ a.chain = 0) ∧ (name, true) ∈ a.extensions := by
  simp [project, List.mem_flatMap, and_assoc]

theorem atomic_origin {n : Nat} {ads : List Advertisement} {mode : Atomic}
    (seen : (project n ads).atomic = mode) (present : mode ≠ .absent) :
    ∃ a ∈ ads, a.chain = n ∧ a.atomic = mode := by
  have h := (Option.getD_eq_iff.mp seen).resolve_right fun h => present h.2.symm
  obtain ⟨a, find, same⟩ := Option.map_eq_some_iff.mp h
  have scope := List.find?_some find
  exact ⟨a, List.mem_of_find?_eq_some find, of_decide_eq_true scope, same⟩

structure Context where
  discovery : Discovery
  upgrade : Upgrade
  priorIds : List String
  allowFallback : Bool
  deriving Repr, DecidableEq

inductive Reply
  | accepted (id : String)
  | fault (code : Int)
  | timeout
  deriving Repr, DecidableEq

structure Tx where
  sender : String
  payload : Payload
  deriving Repr, DecidableEq

structure Fallback where
  chain : Nat
  sent : List Tx
  deriving Repr, DecidableEq

/-- No deduplication. Even a single mandatory occurrence must be respected. -/
def Batch.features (b : Batch) : List Capability :=
  b.wants ++ b.calls.flatMap Call.wants

theorem Batch.mem_features (b : Batch) (f : Capability) :
    f ∈ b.features ↔ f ∈ b.wants ∨ ∃ c ∈ b.calls, f ∈ c.wants := by
  simp [features]

def Batch.needsMet (b : Batch) (d : Discovery) : Bool :=
  b.features.all fun f => f.optional || decide (f.name ∈ d.extensions)

theorem Batch.needsMet_iff {b : Batch} {d : Discovery} :
    b.needsMet d = true ↔
      ∀ f, (f ∈ b.wants ∨ ∃ c ∈ b.calls, f ∈ c.wants) →
        f.optional = false → f.name ∈ d.extensions := by
  simp only [needsMet, List.all_eq_true, mem_features, Bool.or_eq_true, decide_eq_true_eq]
  exact forall_congr' fun f => forall_congr' fun _ => by cases f.optional <;> simp

def Context.atomicNow (c : Context) : Bool :=
  decide (c.discovery.atomic = .supported ∨
    (c.discovery.atomic = .ready ∧ c.upgrade = .completed))

def Context.upgradePossible (c : Context) : Bool :=
  decide (c.upgrade = .idle ∨ c.discovery.atomic = .ready)

/-- The result ID must be fresh even when the wallet picked it. -/
def accepts (c : Context) (b : Batch) (id : String) : Bool :=
  decide (c.discovery.chainListed = true ∧ c.discovery.atomic ≠ .absent ∧
    c.upgradePossible = true ∧ c.upgrade ≠ .declined ∧
    (b.atomicRequired = true → c.atomicNow = true) ∧
    b.needsMet c.discovery = true ∧ id ∉ c.priorIds ∧ (b.id = none ∨ b.id = some id))

theorem accepts_required {c : Context} {b : Batch} {id : String}
    (ok : accepts c b id = true) (required : b.atomicRequired = true) :
    c.discovery.atomic = .supported ∨
      (c.discovery.atomic = .ready ∧ c.upgrade = .completed) := by
  obtain ⟨_, _, _, _, guarantee, _⟩ := of_decide_eq_true ok
  exact of_decide_eq_true (guarantee required)

theorem accepts_capabilities {c : Context} {b : Batch} {id : String}
    (ok : accepts c b id = true) (f : Capability)
    (whereUsed : f ∈ b.wants ∨ ∃ call ∈ b.calls, f ∈ call.wants)
    (required : f.optional = false) : f.name ∈ c.discovery.extensions := by
  obtain ⟨_, _, _, _, _, needs, _⟩ := of_decide_eq_true ok
  exact Batch.needsMet_iff.mp needs f whereUsed required

theorem accepts_fresh {c : Context} {b : Batch} {id : String}
    (ok : accepts c b id = true) :
    id ∉ c.priorIds ∧ ∀ supplied, b.id = some supplied → supplied = id := by
  obtain ⟨_, _, _, _, _, _, fresh, supplied⟩ := of_decide_eq_true ok
  refine ⟨fresh, fun other h => ?_⟩
  rw [h] at supplied
  simpa using supplied

/-- Recognize explicit method unavailability. No inference from a timeout. -/
def methodUnavailable (code : Int) : Bool := decide (code = -32601 ∨ code = 4200)

def duplicate (b : Batch) (prior : List String) : Bool :=
  b.id.any fun id => decide (id ∈ prior)

/-- Observational consistency, with no imposed priority between simultaneous
    error conditions. Authentication, size and user decisions are external. -/
def faultMatches (c : Context) (b : Batch) (code : Int) : Bool :=
  if code == 5700 then !b.needsMet c.discovery
  else if code == 5710 then !c.discovery.chainListed
  else if code == 5720 then duplicate b c.priorIds
  else if code == 5750 then decide (c.discovery.atomic = .ready ∧ c.upgrade = .declined)
  else if code == 5760 then b.atomicRequired &&
    decide (c.discovery.atomic = .unsupported ∨ c.discovery.atomic = .absent)
  else methodUnavailable code || decide (code ∈ [-32602, -32603, 4001, 4100, 4900, 4901, 5740])

theorem mandatory_fault_iff (c : Context) (b : Batch) :
    faultMatches c b 5700 = true ↔
    ∃ f, (f ∈ b.wants ∨ ∃ call ∈ b.calls, f ∈ call.wants) ∧
      f.optional = false ∧ f.name ∉ c.discovery.extensions := by
  simp [faultMatches, Batch.needsMet, Batch.mem_features, List.all_eq_false]

/-- This is a stricter client policy than the EIP's permission to try serial
    calls. Validate every occurrence, even if a wallet advertised support. -/
def fallbackAllowed (c : Context) (b : Batch) (reply : Reply) : Bool :=
  decide ((reply = .fault (-32601) ∨ reply = .fault 4200) ∧
    c.allowFallback = true ∧ b.atomicRequired = false ∧ c.upgrade = .idle ∧
    duplicate b c.priorIds = false ∧ b.features.all Capability.optional = true)

/-- The serialized plan is determined, including identical calls at distinct
    positions. The chain is supplied by a stable network observation. -/
def serialPlan (b : Batch) : Fallback :=
  ⟨b.chain, b.calls.map fun call => ⟨b.sender, call.payload⟩⟩

theorem fallback_iff {c : Context} {b : Batch} {r : Reply} :
    fallbackAllowed c b r = true ↔
      (r = .fault (-32601) ∨ r = .fault 4200) ∧
      c.allowFallback = true ∧ b.atomicRequired = false ∧ c.upgrade = .idle ∧
      duplicate b c.priorIds = false ∧
      (∀ f ∈ b.wants, f.optional = true) ∧
      (∀ call ∈ b.calls, ∀ f ∈ call.wants, f.optional = true) := by
  simp [fallbackAllowed, Batch.features, List.all_eq_true]

theorem plan_preserves_order (b : Batch) (i : Nat) :
    (serialPlan b).sent[i]? =
      b.calls[i]?.map (fun call => Tx.mk b.sender call.payload) := by
  simp [serialPlan]

end Wallet
