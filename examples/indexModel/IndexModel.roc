import fuzz.Model
import ReadyIndex
import SeededIndex

## `Model` on real code, read top to bottom. Run it with `roc test main.roc`.
##
## The code under test is `ReadyIndex.roc` beside this file: the compressed
## binary radix tree that roc-signals keeps its ready owners in, copied
## unedited from that project (its header names the commit).
##
## A model is a machine that drives the real code (1), rules that must
## always hold (1) and goals that some step must reach (2). An engine then
## runs it: a search of every path (3), one given path (4), the same search
## on a copy of the code with a bug in it (5), and a fuzzer (`IndexPaths.roc`).
IndexModel := [].{
	# -----------------------------------------------------------------------
	# 1. The machine: the real index, and beside it a reference
	# -----------------------------------------------------------------------

	Entry : { key : U64, value : U64 }

	## The state: the real index, and the live entries in key order, a list
	## too plain to get wrong. Every event is applied to both.
	State(index) : { index : index, reference : List(Entry) }

	Event : [Insert(U64, U64), Remove(U64)]

	## Six keys, which part from one another at bits 0, 1, 62 and 63. Each
	## can be inserted with either of two values, so that an overwrite shows.
	keys : List(U64)
	keys = [0, 1, 2, 0x4000000000000000, 0x8000000000000000, 0x8000000000000001]

	events : List(Event)
	events = keys.join_map(|key| [Insert(key, 10), Insert(key, 20), Remove(key)])

	key_of : Event -> U64
	key_of = |event| match event {
		Insert(key, _) => key
		Remove(key) => key
	}

	## Looked up after a step: its own key, two never inserted, the six, the live.
	probes : List(Entry), Event -> List(U64)
	probes = |live, event| [key_of(event), 3, 0xffffffffffffffff].concat(keys).concat(live.map(|entry| entry.key))

	put : List(Entry), Entry -> List(Entry)
	put = |entries, new| entries.keep_if(|old| old.key < new.key).append(new).concat(entries.keep_if(|old| old.key > new.key))

	held : List(Entry), U64 -> Try(U64, [Missing])
	held = |entries, key| entries.find_first(|entry| entry.key == key).map_ok(|entry| entry.value).map_err(|_| Missing)

	## The machine drives any type that has these six operations, so that
	## section 5 can aim it at a copy of the module with a bug in it. The
	## first four `rules` must always hold, three of every state and the
	## lookups of every step. The fourth is the promise in the comment on
	## `ReadyIndex.insert`, "The tree shape is canonical for its key set", and
	## it trusts the module's own `==`. The rest are the goals of section 2.
	machine : index -> Model.Machine(State(index), Event)
		where [
			index.insert : index, Entry -> index,
			index.remove : index, U64 -> index,
			index.get : index, U64 -> Try(U64, [Missing]),
			index.len : index -> U64,
			index.is_valid : index -> Bool,
			index.is_eq : index, index -> Bool,
		]
	machine = |empty| {
		init: { index: empty, reference: [] },
		enabled: |_| events,
		step: |state, event| match event {
			Insert(key, value) => { index: state.index.insert({ key, value }), reference: put(state.reference, { key, value }) }
			Remove(key) => { index: state.index.remove(key), reference: state.reference.drop_if(|entry| entry.key == key) }
		},
		rules: [
			Model.always("the length is the number of live keys", |state| state.index.len() == state.reference.len()),
			Model.step_always("a lookup returns what the reference holds", |{ before: _, event, after }| probes(after.reference, event).all(|key| after.index.get(key) == held(after.reference, key))),
			Model.always("the index calls itself valid", |state| state.index.is_valid()),
			Model.always("the shape is that of a fresh build from the same entries", |state| state.index == state.reference.fold(empty, |index, entry| index.insert(entry))),
		].concat(goals({})),
	}

	# -----------------------------------------------------------------------
	# 2. Goals: one for each structural change, each a rule about one step
	# -----------------------------------------------------------------------

	## What a step does to the tree: whether the key was live, the bit of the
	## fork above it, and whether one leaf or a subtree hangs on that fork's
	## other side. The nodes are private, so this is worked out from the keys
	## live before the step: those that part from `key` at the lowest bit are
	## its fork's other child. The state remembers no step, hence 729 states.
	Change : { did : [Inserted, Overwrote, Removed, Missed], sibling : [Nothing, Leaf, Subtree], bit : U8 }

	change_of : List(Entry), Event -> Change
	change_of = |entries, event| {
		key = key_of(event)
		others = entries.map(|entry| entry.key).drop_if(|other| other == key)
		parts_at = |other| 63 - key.bitwise_xor(other).count_leading_zero_bits()
		bit = others.fold(63, |lowest, other| U8.min(lowest, parts_at(other)))
		beside = others.count_if(|other| parts_at(other) == bit)
		live = others.len() < entries.len()
		{
			did: match event {
				Insert(_, _) => if (live) Overwrote else Inserted
				Remove(_) => if (live) Removed else Missed
			},
			sibling: if (beside == 0) Nothing else if (beside == 1) Leaf else Subtree,
			bit,
		}
	}

	## A goal is a `sometimes` rule about a step: some step taken must do this.
	## Such a rule is handed the state before, the event and the state after.
	goal : Str, (Change -> Bool) -> Model.Rule(State(index), Event, Bool)
	goal = |name, wanted| Model.step_sometimes(name, |{ before, event, after: _ }| wanted(change_of(before.reference, event)))

	## One goal for each arm of `insert` and `remove`. (A function of nothing,
	## because a Roc value has one type and these serve two kinds of index.)
	goals : {} -> List(Model.Rule(State(index), Event, Bool))
	goals = |{}| [
		goal("an insert fills an empty index", |change| change.did == Inserted and change.sibling == Nothing),
		goal("an insert overwrites a live key", |change| change.did == Overwrote),
		goal("an insert forks beside a single leaf", |change| change.did == Inserted and change.sibling == Leaf),
		goal("an insert forks above a whole subtree", |change| change.did == Inserted and change.sibling == Subtree),
		goal("an insert forks at bit 63", |change| change.did == Inserted and change.sibling != Nothing and change.bit == 63),
		goal("an insert forks at bit 0", |change| change.did == Inserted and change.sibling != Nothing and change.bit == 0),
		goal("removing a missing key leaves an empty index alone", |change| change.did == Missed and change.sibling == Nothing),
		goal("removing a missing key leaves a populated index alone", |change| change.did == Missed and change.sibling != Nothing),
		goal("removing the last key empties the index", |change| change.did == Removed and change.sibling == Nothing),
		goal("a removal collapses a fork onto its other leaf", |change| change.did == Removed and change.sibling == Leaf),
		goal("a removal collapses a fork onto its other subtree", |change| change.did == Removed and change.sibling == Subtree),
	]

	## For section 4, the schedule of the third expect in `ReadyIndex.roc`: 96
	## turns over twelve keys, some removing and the others inserting the turn.
	schedule : List(Event)
	schedule = {
		twelve = [0, 1, 2, 3, 255, 256, 257, 0x7fffffffffffffff, 0x8000000000000000, 0x8000000000000001, 0xfffffffffffffffe, 0xffffffffffffffff]
		var $events = []
		for turn in 0.U64..<96 {
			key = twelve.get((turn * 7) % 12) ?? 0
			$events = $events.append(if ((turn // 12) % 3 == 0) Remove(key) else Insert(key, turn))
		}
		$events
	}
}

# ---------------------------------------------------------------------------
# 3. The search: every sequence of events
# ---------------------------------------------------------------------------

real = IndexModel.machine(ReadyIndex.empty())

## `ReadyIndex` has `==` and no hash, so `key` tells the search to remember a
## state by its reference. Two states with one reference and two trees would
## then pass for one, so `verify: EveryStep` checks every state a step makes.
search : Model.Machine(IndexModel.State(index), IndexModel.Event) -> Model.Report(IndexModel.Event)
search = |subject| Model.explore(subject, { depth: 100, key: |state| state.reference, verify: EveryStep, blame: EveryRule })

## What this establishes: over these six keys and two values, no sequence of
## inserts and removals of any length breaks a rule, and every goal can be
## reached. What it does not: anything about a seventh key, or about a fork
## at any of the sixty bits where these six never part. `IndexPaths.roc` does.
expect Model.explain(search(real)) == "Holds for every reachable state. The search ran out of new states: 729 visited, the farthest 6 events from the start, and every step from each of them checked (13122 steps). Goals reached: 11 of 11."

## Every goal comes back with a shortest trace that reaches it.
expect Model.witness(search(real), "a removal collapses a fork onto its other subtree") == Ok([Insert(0, 10), Insert(1, 10), Insert(2, 10), Remove(2)])

# ---------------------------------------------------------------------------
# 4. A finding: the module's own test, graded by the same goals
# ---------------------------------------------------------------------------

## `Model.apply` takes a path as it comes. 80 of the 96 events of `schedule`
## use a key or a value that `events` does not list, and are applied all
## the same. The test breaks no rule and misses one goal: it only ever
## removes a missing key while the index is empty.
expect {
	run = Model.apply(real, IndexModel.schedule)
	run.verdict == Completed and run.disabled.len() == 80 and run.unreached == ["removing a missing key leaves a populated index alone"]
}

## The search reaches that goal in two events.
expect Model.witness(search(real), "removing a missing key leaves a populated index alone") == Ok([Insert(0, 10), Remove(1)])

# ---------------------------------------------------------------------------
# 5. A seeded bug in the arm the test never enters
# ---------------------------------------------------------------------------

## `SeededIndex.roc` is `ReadyIndex.roc` with one line of `remove` changed:
## removing a missing key from a populated index takes one off the count.
## The module's three expects are in that copy too, and pass. The search fails
## on the two-event trace above, and `blame: EveryRule` names every rule
## broken there, so the order they are written in decides nothing.
expect {
	report = search(IndexModel.machine(SeededIndex.empty()))
	report.verdict == Violated({ rule: "the length is the number of live keys", trace: [Insert(0, 10), Remove(1)] }) and report.blamed == [
		"the length is the number of live keys",
		"the index calls itself valid",
		"the shape is that of a fresh build from the same entries",
	]
}
