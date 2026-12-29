import Wallet.Delivery

namespace Wallet.Delivery

/-! Keep the operational checks separate from the semantic conclusion.
The checker compares locally adjacent blocks, per-row projections, and
a zipped SDK response. The proofs establish facts about arbitrary cuts,
request slots, and disjoint receipt histories. -/

private structure Passed (x : Trace) : Prop where
  positive : 0 < x.minimum
  separate : (x.removed.map Block.hash ++ x.adopted.map Block.hash).Nodup
  linked : ∀ bs ∈ x.branches, links x.anchor.height x.anchor.hash bs = true
  indexed : ∀ bs ∈ x.branches, Delivery.indexed bs = true
  ordered : ∀ bs ∈ x.branches, Delivery.ordered x bs = true
  sent : ∀ bs ∈ x.branches, (rows bs).all (bound x) = true
  receipts : ∀ bs ∈ x.branches, ∀ r ∈ rows bs, r.receipt = expectedReceipt x r.location r.call
  changes : ∀ bs ∈ x.branches, transitions x.anchor.state bs = true
  original : calls x.removed = x.requests
  reset : x.rollback = x.anchor
  dropped : x.probes = (rows x.removed).map (fun r => (r.location.txHash, none))
  hashes : sameHashes x = true
  resolved : x.waits = List.zipWith (expectWait x) (rows x.removed) (rows x.adopted)
  mature : ∀ w ∈ x.waits, x.minimum ≤ w.oldDepth ∧ x.minimum ≤ w.depth
  replacement : calls x.adopted = x.requests

variable {x : Trace} {bs : List Block}

private theorem passed (ok : check x = true) : Passed x := by
  simp only [check, checks, List.all_cons, List.all_nil, Bool.and_eq_true, and_true,
    decide_eq_true_eq] at ok
  obtain ⟨profile, fork, linked, indices, order, sent, receipts, states, original,
    ⟨reset, dropped⟩, hashes, waits, mature, replacement⟩ := ok
  exact ⟨profile.2.2.1, (List.nodup_cons.mp fork).2,
    List.all_eq_true.mp linked, List.all_eq_true.mp indices, List.all_eq_true.mp order,
    List.all_eq_true.mp sent, fun b hb r hr =>
      of_decide_eq_true (List.all_eq_true.mp (List.all_eq_true.mp receipts b hb) r hr),
    List.all_eq_true.mp states, original, reset, dropped, hashes, waits,
    fun w hw => of_decide_eq_true (List.all_eq_true.mp mature w hw), replacement⟩

private theorem oldSide (x : Trace) : x.removed ∈ x.branches := .head _
private theorem newSide (x : Trace) : x.adopted ∈ x.branches := .tail _ (.head _)

private theorem Passed.intent (h : Passed x) (side : bs ∈ x.branches) : calls bs = x.requests := by
  simp only [Trace.branches, List.mem_cons, List.not_mem_nil, or_false] at side
  rcases side with rfl | rfl
  · exact h.original
  · exact h.replacement

private theorem Passed.length (h : Passed x) (side : bs ∈ x.branches) :
    (rows bs).length = x.requests.length := by
  simpa only [calls, List.length_map] using congrArg List.length (h.intent side)

/-- The previously observed block is the parent of each successive block. -/
def tip (hash : Nat) (bs : List Block) := bs.foldl (fun _ b => b.hash) hash

theorem linked_at {height hash : Nat} {b : Block} {rest : List Block} (prior : List Block)
    (h : links height hash (prior ++ b :: rest) = true) :
    b.height = height + prior.length + 1 ∧ b.parent = tip hash prior := by
  induction prior generalizing height hash with
  | nil =>
    simp only [List.nil_append, links, Bool.and_eq_true, decide_eq_true_eq] at h
    exact h.1
  | cons c prior ih =>
    simp only [List.cons_append, links, Bool.and_eq_true, decide_eq_true_eq] at h
    obtain ⟨step, parent⟩ := ih h.2
    exact ⟨by simp only [List.length_cons]; omega, parent⟩

private theorem located (ok : indexed bs = true) {r : Row} (mem : r ∈ rows bs) :
    ∃ b ∈ bs, r.location.blockHash = b.hash ∧ r.location.height = b.height ∧
      b.hashes[r.location.index]? = some r.location.txHash := by
  obtain ⟨b, hb, hr⟩ := List.mem_flatMap.mp mem
  have map : r.location ∈ b.rows.map Row.location := List.mem_map.mpr ⟨r, hr, rfl⟩
  rw [of_decide_eq_true (List.all_eq_true.mp ok b hb)] at map
  obtain ⟨i, hi, eq⟩ := List.mem_mapIdx.mp map
  rw [← eq]
  exact ⟨b, hb, rfl, rfl, List.getElem?_eq_getElem hi⟩

private theorem Passed.height (h : Passed x) (side : bs ∈ x.branches)
    {r : Row} (mem : r ∈ rows bs) : r.location.height ≤ x.head bs := by
  obtain ⟨b, hb, _, numbered, _⟩ := located (h.indexed bs side) mem
  obtain ⟨prior, rest, eq⟩ := List.mem_iff_append.mp hb
  have linksOk := h.linked bs side
  rw [eq] at linksOk
  have := (linked_at prior linksOk).1
  simp only [Trace.head, eq, List.length_append, List.length_cons]
  omega

/-- Prefix correctness needs only adjacent state checks up to the chosen cut. -/
theorem transition_prefix {s : State} (ok : transitions s bs = true) (k : Nat) :
    observed s (bs.take k) = play s (calls (bs.take k)) := by
  induction bs generalizing s k with
  | nil => rw [List.take_nil]; rfl
  | cons b bs ih =>
    cases k with
    | zero => rfl
    | succ k =>
      have step := Bool.and_eq_true_iff.mp ok
      change observed b.state (bs.take k) = play s (calls (b :: bs.take k))
      rw [ih step.2, of_decide_eq_true step.1]
      simp only [calls, rows, List.flatMap_cons, List.map_append, play, List.foldl_append]

private theorem Passed.prefix (h : Passed x) (side : bs ∈ x.branches) (k : Nat) :
    observed x.anchor.state (bs.take k) =
      play x.anchor.state (x.requests.take (rows (bs.take k)).length) := by
  rw [transition_prefix (h.changes bs side), ← h.intent side]
  have eq : calls bs = calls (bs.take k) ++ calls (bs.drop k) := by
    conv => lhs; rw [← List.take_append_drop k bs]
    simp only [calls, rows, List.flatMap_append, List.map_append]
  rw [eq, show (rows (bs.take k)).length = (calls (bs.take k)).length from
    (List.length_map (as := rows (bs.take k)) (f := Row.call)).symm, List.take_left]

private theorem Passed.endState (h : Passed x) (side : bs ∈ x.branches) :
    observed x.anchor.state bs = play x.anchor.state x.requests := by
  have full := transition_prefix (h.changes bs side) bs.length
  rwa [List.take_length, h.intent side] at full

/-- Repeated item IDs and duplicate payloads contribute once per request
position. The formula preserves all other entries and their order. -/
theorem play_exact (s : State) (cs : List Call) :
    (play s cs).nonce = s.nonce + cs.length ∧
    (play s cs).total = s.total + (cs.map Call.units).sum ∧
    (play s cs).credits = s.credits.map fun e => ⟨e.item, e.units + tally e.item cs⟩ := by
  induction cs generalizing s with
  | nil => simp [play, tally]
  | cons c cs ih =>
    have step := ih (s.applyCall c)
    simp only [play, List.foldl_cons] at *
    rw [step.1, step.2.1, step.2.2]
    simp [State.applyCall, tally, Function.comp_def, Nat.add_assoc, Nat.add_comm 1]

/-- What a reorg-aware local journal can do starting from the old tip.
Subtraction is safe on a suffix that replayed from the common anchor. -/
def State.undo (s : State) (c : Call) : State :=
  ⟨s.nonce - 1, s.total - c.units, s.credits.map fun entry =>
    ⟨entry.item, entry.units - if entry.item = c.item then c.units else 0⟩⟩

def unwind (s : State) (cs : List Call) := cs.foldr (fun c acc => acc.undo c) s

theorem undo_apply (s : State) (c : Call) : (s.applyCall c).undo c = s := by
  cases s
  simp [State.applyCall, State.undo, Function.comp_def]

theorem unwind_play (s : State) (cs : List Call) : unwind (play s cs) cs = s := by
  induction cs generalizing s with
  | nil => rfl
  | cons c cs ih =>
    change (unwind (play (s.applyCall c) cs) cs).undo c = s
    rw [ih, undo_apply]

def Trace.rewound (x : Trace) :=
  unwind (observed x.anchor.state x.removed) (calls x.removed)

def Trace.resume (x : Trace) (k : Nat) := play x.rewound (calls (x.adopted.take k))

/-- One receipt is present for every adopted transaction, in order. -/
private theorem Passed.positions (h : Passed x) :
    x.waits.map Wait.resolved = (rows x.adopted).map Row.location := by
  have len := (h.length (newSide x)).trans (h.length (oldSide x)).symm
  rw [h.resolved, List.map_zipWith]
  have eq := congrArg (List.map Row.location) (List.map_snd_zip (Nat.le_of_eq len))
  simpa only [List.map_map, List.zip_eq_zipWith, List.map_zipWith, Function.comp_def, expectWait] using eq

private theorem Passed.fresh (h : Passed x) (w : Wait) (hw : w ∈ x.waits)
    (r : Row) (hr : r ∈ rows x.removed) : w.resolved.blockHash ≠ r.location.blockHash := by
  have mem : w.resolved ∈ x.waits.map Wait.resolved := List.mem_map.mpr ⟨w, hw, rfl⟩
  rw [h.positions] at mem
  obtain ⟨live, hl, eq⟩ := List.mem_map.mp mem
  obtain ⟨oldBlock, ho, prior, _⟩ := located (h.indexed _ (oldSide x)) hr
  obtain ⟨newBlock, hn, next, _⟩ := located (h.indexed _ (newSide x)) hl
  rw [← eq, next, prior]
  exact Ne.symm ((List.nodup_append.mp h.separate).2.2 _
    (List.mem_map.mpr ⟨_, ho, rfl⟩) _ (List.mem_map.mpr ⟨_, hn, rfl⟩))

/-- The position can be looked up in an actual header's complete hash vector.
The receipt includes the exact event, log position, sender and item. -/
structure Inclusion (x : Trace) (bs : List Block) (i : Nat) (c : Call) (r : Row) : Prop where
  slot : (rows bs)[i]? = some r
  block : ∃ b ∈ bs, r.location.blockHash = b.hash ∧ r.location.height = b.height ∧
    b.hashes[r.location.index]? = some r.location.txHash
  route : r.chain = x.chain ∧ r.sender = x.sender ∧ r.target = x.target ∧ r.value = 0
  nonce : r.nonce = x.anchor.state.nonce + i
  payload : r.input = encode c
  receipt : r.receipt = expectedReceipt x r.location c
  observedItem : c.item ∈ x.anchor.state.credits.map Call.item

private theorem Passed.included (h : Passed x) (side : bs ∈ x.branches)
    {i : Nat} {c : Call} (slot : x.requests[i]? = some c) : ∃ r, Inclusion x bs i c r := by
  have item := (List.map_eq_iff.mp (h.intent side)) i
  rw [slot] at item
  obtain ⟨r, row, eq⟩ := Option.map_eq_some_iff.mp item.symm
  have mem := List.mem_of_getElem? row
  have nonce := (List.map_eq_iff.mp (of_decide_eq_true (h.ordered _ side)).1) i
  rw [List.getElem?_range' (List.getElem?_eq_some_iff.mp slot).choose, Nat.one_mul, row] at nonce
  obtain ⟨chain, sender, target, value, _, _, input, _, tracked⟩ :=
    of_decide_eq_true (List.all_eq_true.mp (h.sent _ side) r mem)
  rw [← eq]
  exact ⟨r, row, located (h.indexed _ side) mem, ⟨chain, sender, target, value⟩,
    Option.some.inj nonce.symm, input, h.receipts _ side r mem, tracked⟩

/-- Confirmation belongs to this request position. A changed transaction
hash needs identical calldata and a distinct gas limit in the local profile. -/
structure AtSlot (x : Trace) (i : Nat) (c : Call) (old new : Row) (w : Wait) : Prop where
  original : Inclusion x x.removed i c old
  unavailable : x.probes[i]? = some (old.location.txHash, none)
  adopted : Inclusion x x.adopted i c new
  waitSlot : x.waits[i]? = some w
  source : w.requested = old.location.txHash
  confirmed : w.resolved = new.location ∧ w.success = true
  mature : x.minimum ≤ w.oldDepth ∧ x.minimum ≤ w.depth
  oldCount : w.oldDepth + old.location.height = x.head x.removed + 1
  newCount : w.depth + new.location.height = x.head x.adopted + 1
  cachedExcess : old.location.height ≤ new.location.height →
    w.cachedDepth = w.depth + (new.location.height - old.location.height)
  replacement :
    (old.location.txHash = new.location.txHash ∧ w.reason = none ∧ w.lookup = some new.location) ∨
    (old.location.txHash ≠ new.location.txHash ∧ w.reason = some .repriced ∧
      w.lookup = none ∧ old.gas ≠ new.gas)

private theorem Passed.slot (h : Passed x) (i : Nat) (c : Call) (slot : x.requests[i]? = some c) :
    ∃ old new w, AtSlot x i c old new w := by
  obtain ⟨old, a⟩ := h.included (oldSide x) slot
  obtain ⟨new, b⟩ := h.included (newSide x) slot
  have wait : x.waits[i]? = some (expectWait x old new) := by
    rw [h.resolved, List.getElem?_zipWith, a.slot, b.slot]
  have memOld := List.mem_of_getElem? a.slot
  have memNew := List.mem_of_getElem? b.slot
  refine ⟨old, new, expectWait x old new, a, ?_, b, wait, rfl, ⟨rfl, ?_⟩,
    h.mature _ (List.mem_of_getElem? wait), ?_, ?_, ?_, ?_⟩
  · rw [h.dropped, List.getElem?_map, a.slot]
    rfl
  · change new.receipt.success = true
    rw [b.receipt]
    rfl
  · have height := h.height (oldSide x) memOld
    change x.head x.removed - old.location.height + 1 + old.location.height = _
    omega
  · have height := h.height (newSide x) memNew
    change x.head x.adopted - new.location.height + 1 + new.location.height = _
    omega
  · intro delayed
    have height := h.height (newSide x) memNew
    change x.head x.adopted - old.location.height + 1 =
      x.head x.adopted - new.location.height + 1 + _
    omega
  · have bytes := a.payload.trans b.payload.symm
    by_cases same : old.location.txHash = new.location.txHash
    · exact Or.inl ⟨same, by simp [expectWait, same], by simp [expectWait, same]⟩
    · refine Or.inr ⟨same, by simp [expectWait, same, bytes], by simp [expectWait, same], ?_⟩
      have stable := of_decide_eq_true
        (List.all_eq_true.mp (List.all_eq_true.mp h.hashes old memOld) new memNew)
      exact fun gas => same (stable.mpr ⟨a.nonce.trans b.nonce.symm, gas, bytes⟩)

/-- Consequences for a particular selected branch. The rollback point and
observations on both branches are supplied. The model does not choose a fork. -/
structure Recovered (x : Trace) : Prop where
  positive : 0 < x.minimum
  ancestry : ∀ bs ∈ x.branches, ∀ prior b rest, bs = prior ++ b :: rest →
    b.height = x.anchor.height + prior.length + 1 ∧ b.parent = tip x.anchor.hash prior
  fresh : ∀ w ∈ x.waits, ∀ old ∈ rows x.removed, w.resolved.blockHash ≠ old.location.blockHash
  coverage : x.waits.length = x.requests.length
  unique : (x.waits.map (·.resolved.txHash)).Nodup
  slots : ∀ i c, x.requests[i]? = some c → ∃ old new w, AtSlot x i c old new w
  rewound : x.rewound = x.rollback.state ∧ x.rollback = x.anchor
  everyPrefix : ∀ bs ∈ x.branches, ∀ k, observed x.anchor.state (bs.take k) =
    play x.anchor.state (x.requests.take (rows (bs.take k)).length)
  resumed : ∀ k, x.resume k = observed x.rollback.state (x.adopted.take k)
  final : x.finalState = play x.anchor.state x.requests
  nextNonce : x.finalState.nonce = x.anchor.state.nonce + x.requests.length
  total : x.finalState.total = x.anchor.state.total + (x.requests.map Call.units).sum
  credits : x.finalState.credits = x.anchor.state.credits.map fun e =>
    ⟨e.item, e.units + tally e.item x.requests⟩

/-- Every accepted refresh discards the orphaned receipts even if a
transaction hash reappears. Undoing the old suffix and executing any
prefix of the new one agrees with the snapshots and the wallet intent. -/
theorem sound (ok : check x = true) : Recovered x := by
  have h := passed ok
  have reset : x.rewound = x.anchor.state := by
    rw [Trace.rewound, h.original, h.endState (oldSide x), unwind_play]
  have final : x.finalState = play x.anchor.state x.requests := by
    rw [Trace.finalState, h.reset, h.endState (newSide x)]
  have accounting := play_exact x.anchor.state x.requests
  rw [← final] at accounting
  refine ⟨h.positive, ?_, h.fresh, ?_, ?_, h.slot, ⟨by rw [h.reset, reset], h.reset⟩,
    fun _ side => h.prefix side, ?_, final, accounting.1, accounting.2.1, accounting.2.2⟩
  · intro blocks side prior b rest eq
    have linked := h.linked blocks side
    rw [eq] at linked
    exact linked_at prior linked
  · have len := congrArg List.length h.positions
    simp only [List.length_map] at len
    exact len.trans (h.length (newSide x))
  · have distinct := (of_decide_eq_true (h.ordered _ (newSide x))).2
    have eq := congrArg (List.map Position.txHash) h.positions
    simp only [List.map_map, Function.comp_def] at eq
    rw [eq]
    exact distinct
  · intro k
    rw [Trace.resume, reset, h.reset, transition_prefix (h.changes _ (newSide x))]

/-- A concrete counter disagreement refutes the semantic recovery claim,
even if the aggregate total and all transaction statuses agree. -/
theorem wrong_credits (diff : x.finalState.credits ≠ (play x.anchor.state x.requests).credits) :
    ¬Recovered x :=
  fun h => diff (congrArg State.credits h.final)

/-- Preserve full receipt order, including transactions in the same block. -/
def receiptEvents (blocks : List Block) := (rows blocks).flatMap (·.receipt.logs)

/-- The verified Delivered ABI uses the third topic for the item.
    An ill-shaped event alone is not evidence of a delivery. -/
def Event.delivery (e : Event) : Call := ⟨e.topics[2]?.getD 0, e.data⟩

private theorem Passed.events (h : Passed x) (side : bs ∈ x.branches) :
    receiptEvents bs = (rows bs).map (fun r =>
      Event.mk r.location r.location.index false x.target
        [deliveredTopic, x.sender, r.call.item] r.call.units) := by
  unfold receiptEvents
  have valid := h.receipts _ side
  generalize rows bs = rs at valid ⊢
  induction rs with
  | nil => rfl
  | cons r rs ih =>
    rw [List.flatMap_cons, valid r (.head _), ih (fun v hv => valid v (.tail _ hv))]
    rfl

/-- Recovery binds successful receipt logs to requests and refreshed positions.
    The projections here use only receipt logs, independent of calldata. -/
theorem receipt_projection (ok : check x = true) :
    (receiptEvents x.removed).map Event.delivery = x.requests ∧
    (receiptEvents x.adopted).map Event.delivery = x.requests ∧
    (receiptEvents x.adopted).map Event.location = x.waits.map Wait.resolved ∧
    ∀ new ∈ receiptEvents x.adopted, ∀ old ∈ receiptEvents x.removed,
      new.location.blockHash ≠ old.location.blockHash := by
  have h := passed ok
  have first := h.events (oldSide x)
  have second := h.events (newSide x)
  have locations : (receiptEvents x.adopted).map Event.location = x.waits.map Wait.resolved := by
    rw [second, List.map_map, h.positions]
    rfl
  refine ⟨?_, ?_, locations, ?_⟩
  · rw [first, List.map_map]
    exact h.original
  · rw [second, List.map_map]
    exact h.replacement
  · intro new hn old ho
    have pos := List.mem_map_of_mem (f := Event.location) hn
    rw [locations] at pos
    obtain ⟨w, hw, e⟩ := List.mem_map.mp pos
    rw [first] at ho
    obtain ⟨r, hr, rfl⟩ := List.mem_map.mp ho
    rw [← e]
    exact h.fresh w hw r hr

end Wallet.Delivery
