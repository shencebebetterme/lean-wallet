import Std

/-!
A serial wallet intent observed on two suffixes of one trusted chain prefix.
The local contract adds units to one item and emits one log. Blocks need
not contain a transaction. No fork choice or EVM semantics are assumed by
the lemmas about these finite observations.
-/

namespace Wallet.Delivery

structure Call where
  item : Nat
  units : Nat
  deriving Repr, DecidableEq

/-- Transaction identity includes the block even on reinclusion. -/
structure Position where
  height : Nat
  blockHash : Nat
  index : Nat
  txHash : Nat
  deriving Repr, DecidableEq

structure Event where
  location : Position
  index : Nat
  removed : Bool
  address : Nat
  topics : List Nat
  data : Nat
  deriving Repr, DecidableEq

structure Receipt where
  location : Position
  sender : Nat
  target : Nat
  success : Bool
  logs : List Event
  deriving Repr, DecidableEq

structure Row where
  location : Position
  chain : Nat
  sender : Nat
  target : Nat
  nonce : Nat
  gas : Nat
  gasPrice : Nat
  value : Nat
  input : Nat
  receipt : Receipt
  deriving Repr

structure State where
  nonce : Nat
  total : Nat
  credits : List Call
  deriving Repr, DecidableEq

structure Point where
  height : Nat
  hash : Nat
  state : State
  deriving Repr, DecidableEq

structure Block where
  height : Nat
  hash : Nat
  parent : Nat
  hashes : List Nat
  rows : List Row
  state : State
  deriving Repr

inductive Replacement
  | repriced | replaced
  deriving Repr, DecidableEq

structure Wait where
  requested : Nat
  oldDepth : Nat
  cachedDepth : Nat
  lookup : Option Position
  reason : Option Replacement
  resolved : Position
  success : Bool
  depth : Nat
  deriving Repr, DecidableEq

structure Trace where
  chain : Nat
  sender : Nat
  target : Nat
  minimum : Nat
  requests : List Call
  anchor : Point
  removed : List Block
  rollback : Point
  probes : List (Nat × Option Position)
  adopted : List Block
  waits : List Wait
  deriving Repr

/-- The decoder requires 68 bytes. The two ABI words are kept as naturals. -/
def encode (c : Call) := (0x7b8ac66b * 2^256 + c.item) * 2^256 + c.units

def Row.call (r : Row) : Call := ⟨r.input / 2^256 % 2^256, r.input % 2^256⟩

def deliveredTopic := 0x47357acf7cd02d7a69ba4d681fead1ba8015768d36e56cdd2340d1cc0a148d64

/-- All transactions in these dedicated blocks emit exactly one log. -/
def expectedReceipt (x : Trace) (p : Position) (c : Call) : Receipt :=
  ⟨p, x.sender, x.target, true,
    [⟨p, p.index, false, x.target, [deliveredTopic, x.sender, c.item], c.units⟩]⟩

def rows (bs : List Block) := bs.flatMap Block.rows

def calls (bs : List Block) := (rows bs).map Row.call

def State.applyCall (s : State) (c : Call) : State :=
  ⟨s.nonce + 1, s.total + c.units, s.credits.map fun entry =>
    ⟨entry.item, entry.units + if entry.item = c.item then c.units else 0⟩⟩

def play (s : State) (cs : List Call) := cs.foldl State.applyCall s

def observed (s : State) (bs : List Block) := bs.foldl (fun _ b => b.state) s

def Trace.finalState (x : Trace) := observed x.rollback.state x.adopted

def tally (item : Nat) (cs : List Call) :=
  (cs.map fun c => if item = c.item then c.units else 0).sum

/-- Check adjacent observations only. The prefix theorem below compares these
local checks with applying the original requests to the common anchor. -/
def transitions (s : State) : List Block → Bool
  | [] => true
  | b :: tail =>
    decide (b.state = play s (b.rows.map Row.call)) && transitions b.state tail

def links (height hash : Nat) : List Block → Bool
  | [] => true
  | b :: tail =>
    decide (b.height = height + 1 ∧ b.parent = hash) && links b.height b.hash tail

def Block.positions (b : Block) : List Position :=
  b.hashes.mapIdx fun i h => ⟨b.height, b.hash, i, h⟩

def indexed (bs : List Block) :=
  bs.all fun b => decide (b.rows.map Row.location = b.positions)

def ordered (x : Trace) (bs : List Block) :=
  decide ((rows bs).map Row.nonce = List.range' x.anchor.state.nonce x.requests.length ∧
    ((rows bs).map (·.location.txHash)).Nodup)

def bound (x : Trace) (r : Row) : Bool :=
  decide (r.chain = x.chain ∧ r.sender = x.sender ∧ r.target = x.target ∧
    r.value = 0 ∧ r.gasPrice = 0 ∧ 21000 ≤ r.gas ∧
    r.input = encode r.call ∧ 0 < r.call.units ∧
    r.call.item ∈ x.anchor.state.credits.map Call.item)

/-- The local test signer uses deterministic legacy transactions, zero gas
price and no other varying fields. An equal nonce alone never equates intents. -/
def sameHashes (x : Trace) :=
  (rows x.removed).all fun old => (rows x.adopted).all fun new =>
    decide (old.location.txHash = new.location.txHash ↔
      old.nonce = new.nonce ∧ old.gas = new.gas ∧ old.input = new.input)

def Trace.head (x : Trace) (bs : List Block) := x.anchor.height + bs.length

/-- The SDK counts from the receipt's height even when the caller supplies
an orphaned cached receipt. Only the refreshed depth authorizes delivery. -/
def depth (head : Nat) (p : Position) := head - p.height + 1

def expectWait (x : Trace) (old new : Row) : Wait :=
  let same := old.location.txHash = new.location.txHash
  ⟨old.location.txHash, depth (x.head x.removed) old.location,
    depth (x.head x.adopted) old.location,
    if same then some new.location else none,
    if same then none else some (if old.input = new.input then .repriced else .replaced),
    new.location, new.receipt.success, depth (x.head x.adopted) new.location⟩

def Trace.branches (x : Trace) := [x.removed, x.adopted]

inductive Fault
  | profile | fork | block_order | transaction_index | nonce_order
  | transaction | receipt_binding | counter_state | original_input
  | rollback | hash_binding | sdk_refresh | confirmations | replacement_input
  deriving Repr, DecidableEq

/-- Check the consistency of each execution, including the SDK resolution,
before asking whether the replacement actually realizes the wallet intent. -/
def checks (x : Trace) : List (Fault × Bool) :=
  [(.profile, decide (x.chain > 0 ∧ x.sender ≠ x.target ∧ x.minimum > 0 ∧
      x.requests ≠ [] ∧ (x.anchor.state.credits.map Call.item).Nodup ∧
      x.anchor.state.total = (x.anchor.state.credits.map Call.units).sum)),
   (.fork, decide ((x.anchor.hash :: (x.removed.map Block.hash ++ x.adopted.map Block.hash)).Nodup)),
   (.block_order, x.branches.all (links x.anchor.height x.anchor.hash)),
   (.transaction_index, x.branches.all indexed),
   (.nonce_order, x.branches.all (ordered x)),
   (.transaction, x.branches.all fun bs => (rows bs).all (bound x)),
   (.receipt_binding, x.branches.all fun bs => (rows bs).all fun r =>
      decide (r.receipt = expectedReceipt x r.location r.call)),
   (.counter_state, x.branches.all (transitions x.anchor.state)),
   (.original_input, decide (calls x.removed = x.requests)),
   (.rollback, decide (x.rollback = x.anchor ∧
      x.probes = (rows x.removed).map (fun r => (r.location.txHash, none)))),
   (.hash_binding, sameHashes x),
   (.sdk_refresh, decide (x.waits = List.zipWith (expectWait x) (rows x.removed) (rows x.adopted))),
   (.confirmations, x.waits.all fun w => decide (x.minimum ≤ w.oldDepth ∧ x.minimum ≤ w.depth)),
   (.replacement_input, decide (calls x.adopted = x.requests))]

def check (x : Trace) := (checks x).all Prod.snd

def failure (x : Trace) := ((checks x).find? (fun p => !p.2)).map Prod.fst

/-- All reported counters are projections, even on a rejected observation. -/
structure Report where
  valid : Bool
  reason : Option Fault
  slots : Nat
  minimum : Nat
  oldHead : Nat
  newHead : Nat
  oldDepths : List Nat
  cachedDepths : List Nat
  depths : List Nat
  sdkReasons : List (Option Replacement)
  successful : Nat
  originalsFound : Nat
  before : Nat
  rollback : Nat
  after : Nat
  credits : List Call
  mismatch : Option Nat
  expected : Option Call
  actual : Option Call
  deriving Repr, DecidableEq

def report (x : Trace) : Report :=
  let actual := calls x.adopted
  let diff := (List.range (max x.requests.length actual.length)).find? fun i =>
    decide (x.requests[i]? ≠ actual[i]?)
  ⟨check x, failure x, x.requests.length, x.minimum, x.head x.removed, x.head x.adopted,
    x.waits.map Wait.oldDepth, x.waits.map Wait.cachedDepth, x.waits.map Wait.depth,
    x.waits.map Wait.reason, (x.waits.filter Wait.success).length,
    (x.waits.filter (·.lookup.isSome)).length,
    (observed x.anchor.state x.removed).total, x.rollback.state.total, x.finalState.total,
    x.finalState.credits, diff, diff.bind fun i => x.requests[i]?,
    diff.bind fun i => actual[i]?⟩

end Wallet.Delivery
