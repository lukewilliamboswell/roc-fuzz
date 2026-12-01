## Tests for `Model` expressiveness & scalability: symmetry reduction
## (`canonical_bag`, `renumber_ids`), `max_states` (`bounded_reason`), sleep-set
## partial-order reduction (`independent`), and 128-bit fingerprint dedup.
import star.Model
import star.Target

ExpressivenessTests := [].{}

# ---------------------------------------------------------------------------
# 1. Symmetry Reduction: `canonical_bag` & `renumber_ids`
# ---------------------------------------------------------------------------

Slot : [Idle, Waiting, Holding]

slot_idx : Slot -> U64
slot_idx = |s| match s {
	Idle => 0
	Waiting => 1
	Holding => 2
}

expect Model.canonical_bag([], 3, slot_idx) == [0, 0, 0]
expect Model.canonical_bag([Idle, Waiting, Idle, Holding, Waiting, Idle], 3, slot_idx) == [3, 2, 1]
expect Model.canonical_bag([Holding, Waiting, Idle, Idle, Waiting, Idle], 3, slot_idx) == [3, 2, 1]

# `renumber_ids` preserves canonical first-occurrence order and requires only `is_eq`.
empty_u64s : List(U64)
empty_u64s = []

expect Model.renumber_ids(empty_u64s) == []
expect Model.renumber_ids([10.U64, 20, 10, 30, 20]) == [0, 1, 0, 2, 1]
expect Model.renumber_ids([99.U64, 42, 99, 7, 42]) == [0, 1, 0, 2, 1]
expect Model.renumber_ids([OpaqueId("b"), OpaqueId("a"), OpaqueId("b")]) == [0, 1, 0]

# 6-client mutual-exclusion lock table: symmetry key shrinks 256 states -> 13 states.
LockEvent : [Req(U64), Grant(U64), Release(U64)]

lock_table : U64 -> Model.Machine(List(Slot), LockEvent)
lock_table = |n| {
	init: List.repeat(Idle, n),
	enabled: |slots| {
		anyone_holding = slots.any(|s| s == Holding)
		var $evs = []
		for i in 0..<n {
			match slots.get(i) {
				Ok(Idle) => {
					$evs = $evs.append(Req(i))
				}
				Ok(Waiting) => if !anyone_holding {
					$evs = $evs.append(Grant(i))
				}
				Ok(Holding) => {
					$evs = $evs.append(Release(i))
				}
				Err(_) => {}
			}
		}
		$evs
	},
	step: |slots, ev| match ev {
		Req(i) => slots.set(i, Waiting) ?? slots
		Grant(i) => slots.set(i, Holding) ?? slots
		Release(i) => slots.set(i, Idle) ?? slots
	},
	rules: [
		Model.always("mutual exclusion", |slots| slots.count_if(|s| s == Holding) <= 1),
		Model.sometimes("someone holds the lock", |slots| slots.any(|s| s == Holding)),
	],
}

expect {
	m = lock_table(6)
	raw = Model.explore(m, { depth: 30, key: |s| s })
	sym = Model.explore(m, { depth: 30, key: |s| Model.canonical_bag(s, 3, slot_idx) })
	raw.verdict == Holds(Exhausted)
		and sym.verdict == Holds(Exhausted)
		and raw.states == 256
		and sym.states == 13
		and sym.steps < raw.steps
}

# Symmetry reduction via `renumber_ids` on symmetric actor-pointer pairs:
# Two slots each hold an opaque actor tag (`ActorA` or `ActorB`) or `Free`.
# Without renumbering there are 9 ordered pairs; normalizing the active actor IDs
# with `renumber_ids` collapses `[ActorA, ActorB]` == `[ActorB, ActorA]` (9 -> 5 states).
PtrSlot : [Free, Used([ActorA, ActorB])]

expect {
	m : Model.Machine(List(PtrSlot), [Assign(U64, [ActorA, ActorB]), Clear(U64)])
	m = {
		init: [Free, Free],
		enabled: |slots| {
			var $evs = []
			for i in 0..<2 {
				match slots.get(i) {
					Ok(Free) => {
						$evs = $evs.append(Assign(i, ActorA))
						$evs = $evs.append(Assign(i, ActorB))
					}
					Ok(Used(_)) => {
						$evs = $evs.append(Clear(i))
					}
					Err(_) => {}
				}
			}
			$evs
		},
		step: |slots, ev| match ev {
			Assign(i, actor) => slots.set(i, Used(actor)) ?? slots
			Clear(i) => slots.set(i, Free) ?? slots
		},
		rules: [Model.always("valid slots", |slots| slots.len() == 2)],
	}
	sym_key = |slots| {
		occupied = slots.map(
			|slot| match slot {
				Free => Bool.False
				Used(_) => Bool.True
			},
		)
		actors = slots.keep_if(|slot| slot != Free)
		(occupied, Model.renumber_ids(actors))
	}
	raw = Model.explore(m, { depth: 10, key: |s| s })
	sym = Model.explore(m, { depth: 10, key: sym_key })
	raw.states == 9 and sym.states == 5 and sym.verdict == Holds(Exhausted)
}

# ---------------------------------------------------------------------------
# 2. `max_states` budget and `bounded_reason`
# ---------------------------------------------------------------------------

chain_machine : List(Model.Rule(U64, [Step], Bool)) -> Model.Machine(U64, [Step])
chain_machine = |rules| {
	init: 0,
	enabled: |_| [Step],
	step: |n, _| n + 1,
	rules,
}

expect {
	r = Model.explore(chain_machine([]), { depth: 100, key: |n| n, max_states: 5 })
	r.verdict == Holds(Bounded)
		and r.bounded_reason == States
		and r.states == 5
		and r.depth == 4
		and Model.explain(r) == "Holds up to 5 states visited (depth 4 incomplete), and nothing is known beyond that. The state budget stopped the search: 5 states visited, 4 steps checked, and depth 4 incomplete. Goals reached: 0 of 0."
}

expect {
	r = Model.explore(chain_machine([Model.sometimes("reaches 10", |n| n == 10)]), { depth: 100, key: |n| n, max_states: 5 })
	r.verdict == Unreached({ rule: "reaches 10", extent: Bounded })
		and r.bounded_reason == States
		and r.states == 5
		and Model.explain(r) == "No rule fails in 5 states visited (depth 4 incomplete), and 1 of 1 goals were not reached there: \"reaches 10\". They may be reachable further on. The state budget stopped the search: 5 states visited, 4 steps checked, and depth 4 incomplete."
}

expect {
	r = Model.explore(chain_machine([]), { depth: 4, key: |n| n })
	r.verdict == Holds(Bounded)
		and r.bounded_reason == Depth
		and r.states == 5
		and r.depth == 4
}

# `max_states` matching exact state count on a closed cycle where the last node was
# not yet stepped from MUST report `Bounded` (`States`), NOT false `Exhausted`.
closed_cycle : Model.Machine(U64, [Next])
closed_cycle = {
	init: 0,
	enabled: |_| [Next],
	step: |n, _| (n + 1) % 3,
	rules: [],
}

expect {
	r_bounded = Model.explore(closed_cycle, { depth: 20, key: |n| n, max_states: 3 })
	r_exhausted = Model.explore(closed_cycle, { depth: 20, key: |n| n, max_states: 4 })
	r_bounded.verdict == Holds(Bounded)
		and r_bounded.bounded_reason == States
		and r_exhausted.verdict == Holds(Exhausted)
		and r_exhausted.bounded_reason == None
}

# Atomicity between complete node expansions: `max_states: 2` on a tree with
# branching factor 3 completes node 0 (adding all 3 children) before stopping,
# keeping unexpanded nodes `stepped = False` so `always_reachable` is sound.
branching_reach : Model.Machine(U64, [A, B, C])
branching_reach = {
	init: 0,
	enabled: |n| if n == 0 {
		[A, B, C]
	} else {
		[]
	},
	step: |n, ev| if n == 0 {
		match ev {
			A => 1
			B => 2
			C => 3
		}
	} else {
		n
	},
	rules: [Model.always_reachable("reaches 99", |n| n == 99)],
}

expect {
	r = Model.explore(branching_reach, { depth: 10, key: |n| n, max_states: 2 })
	r.verdict == Holds(Bounded)
		and r.bounded_reason == States
		and r.states == 4
		and r.steps == 3
}

# Mid-frontier `max_states` truncation:
# Level 0: `0 -> {1, 2}` (3 states).
# Level 1 (`frontier = [1, 2]`): node `1` expands to `3` (`seen.len() == 4 >= max_states(4)`),
# then stops BEFORE expanding node `2` (`2.stepped == False`, `3.stepped == False`).
# Because neither `2` nor `3` was expanded, neither `always_reachable` nor `eventually`
# falsely fires `Stranded` / `Unfulfilled`!
expect {
	m = {
		init: 0.U64,
		enabled: |n| if n == 0 {
			[GoA, GoB]
		} else if n <= 2 {
			[GoA]
		} else {
			[]
		},
		step: |n, ev| match (n, ev) {
			(0, GoA) => 1
			(0, GoB) => 2
			(1, GoA) => 3
			(2, GoA) => 99
			_ => n
		},
		rules: [
			Model.always_reachable("reaches 99", |n| n == 99),
			Model.eventually("eventually 99", |n| n == 99),
		],
	}
	r = Model.explore(m, { depth: 10, key: |n| n, max_states: 4 })
	r.verdict == Holds(Bounded)
		and r.bounded_reason == States
		and r.states == 4
		and r.steps == 3
}

# ---------------------------------------------------------------------------
# 3. Sleep-set Partial-Order Reduction (`independent`)
# ---------------------------------------------------------------------------

# Three independent one-shot bits `(b0, b1, b2)`:
# Full BFS takes 12 steps across 8 states; sleep-set POR reduces to 7 steps (spanning tree)
# while still visiting all 8 states and reaching `(True, True, True)`.
BitsState : { b0 : Bool, b1 : Bool, b2 : Bool }

BitsEvent : [Set0, Set1, Set2]

indep_bits : List(Model.Rule(BitsState, BitsEvent, Bool)) -> Model.Machine(BitsState, BitsEvent)
indep_bits = |rules| {
	init: { b0: Bool.False, b1: Bool.False, b2: Bool.False },
	enabled: |s| {
		var $evs = []
		if !s.b0 {
			$evs = $evs.append(Set0)
		}
		if !s.b1 {
			$evs = $evs.append(Set1)
		}
		if !s.b2 {
			$evs = $evs.append(Set2)
		}
		$evs
	},
	step: |s, ev| match ev {
		Set0 => { ..s, b0: Bool.True }
		Set1 => { ..s, b1: Bool.True }
		Set2 => { ..s, b2: Bool.True }
	},
	rules,
}

expect {
	m = indep_bits([
		Model.always("no crash", |_| Bool.True),
		Model.sometimes("all set", |s| s.b0 and s.b1 and s.b2),
		Model.at_rest("only all set rests", |s| s.b0 and s.b1 and s.b2),
	])
	full = Model.explore(m, { depth: 10, key: |s| s })
	por = Model.explore(m, { depth: 10, key: |s| s, independent: Independent(|a, b| a != b) })
	full.verdict == Holds(Exhausted)
		and por.verdict == Holds(Exhausted)
		and full.states == 8
		and por.states == 8
		and full.steps == 12
		and por.steps == 7
}

# Soundness guard 1: `$moved` across ALL enabled events (no false Deadlock when all
# enabled events at a state are in its sleep set!).
# At state `(False, True)` reached via `[Set1]`, `Set0` is in sleep set and is the ONLY
# enabled event, yet it moves to `(True, True)` so it MUST NOT trigger `Deadlock`!
expect {
	m = {
		init: { b0: Bool.False, b1: Bool.False },
		enabled: |s| {
			var $evs = []
			if !s.b0 {
				$evs = $evs.append(Set0)
			}
			if !s.b1 {
				$evs = $evs.append(Set1)
			}
			$evs
		},
		step: |s, ev| match ev {
			Set0 => { ..s, b0: Bool.True }
			Set1 => { ..s, b1: Bool.True }
		},
		rules: [Model.at_rest("must finish both", |s| s.b0 and s.b1)],
	}
	por = Model.explore(m, { depth: 10, key: |s| s, independent: Independent(|a, b| a != b) })
	por.verdict == Holds(Exhausted) and por.states == 4 and por.steps == 3
}

# Non-independent actions sound check: when actions are NOT independent (only
# `Set1` after `Set0` triggers a bug), declaring them dependent finds `Violated`.
expect {
	m = {
		init: { a: Bool.False, b: Bool.False, bad: Bool.False },
		enabled: |s| {
			var $evs = []
			if !s.a {
				$evs = $evs.append(ActA)
			}
			if !s.b {
				$evs = $evs.append(ActB)
			}
			$evs
		},
		step: |s, ev| match ev {
			ActA => { ..s, a: Bool.True }
			ActB => { ..s, b: Bool.True, bad: s.a }
		},
		rules: [Model.always("never bad", |s| !s.bad)],
	}
	por = Model.explore(m, { depth: 10, key: |s| s, independent: Independent(|_, _| Bool.False) })
	por.verdict == Violated({ rule: "never bad", trace: [ActA, ActB] })
}

# Sleep-set shrinking on expanded node wake-up:
# Depth 0 (`CS0`) explores `EvA -> CSA`, `EvB -> CS3` (sleep `[EvA]`), `EvC -> CSD` (sleep `[]`).
# Depth 1 expands `CS3` with sleep `[EvA]` (skipping `EvA -> CSBug`), while `CSD --EvD--> CS3`
# arrives with `sleep = []`, shrinking `CS3`'s sleep set from `[EvA]` to `[]` and re-enqueuing `CS3`.
# Depth 2 expands woken `CS3` and finds `EvA -> CSBug` via `[EvC, EvD, EvA]`!
ConfState : [CS0, CSA, CSD, CS3, CSBug]

ConfEvent : [EvA, EvB, EvC, EvD]

confluence_machine : Model.Machine(ConfState, ConfEvent)
confluence_machine = {
	init: CS0,
	enabled: |s| match s {
		CS0 => [EvA, EvB, EvC]
		CSA => []
		CSD => [EvD]
		CS3 => [EvA]
		CSBug => []
	},
	step: |s, ev| match (s, ev) {
		(CS0, EvA) => CSA
		(CS0, EvB) => CS3
		(CS0, EvC) => CSD
		(CSD, EvD) => CS3
		(CS3, EvA) => CSBug
		_ => s
	},
	rules: [Model.always("no bug", |s| s != CSBug)],
}

expect {
	indep = |x, y| (x == EvA and y == EvB) or (x == EvB and y == EvA)
	Model.explore(confluence_machine, { depth: 10, key: |s| s, independent: Independent(indep) }).verdict == Violated({ rule: "no bug", trace: [EvC, EvD, EvA] })
}

# Auto-disable POR on `step_always`: bug happens ONLY on the edge `(0, True) --Set0--> (True, True)`
# which POR would otherwise sleep! Auto-disabling POR catches it!
expect {
	m = indep_bits([
		Model.step_always(
			"cannot set 0 after 1",
			|{ before, event, after: _ }| !(event == Set0 and before.b1),
		),
	])
	r = Model.explore(m, { depth: 10, key: |s| s, independent: Independent(|a, b| a != b) })
	r.verdict == Violated({ rule: "cannot set 0 after 1", trace: [Set1, Set0] })
}

# Auto-disable POR on `step_sometimes`: goal happens ONLY on the edge `(False, True) --Set0--> (True, True)`.
expect {
	m = indep_bits([
		Model.step_sometimes(
			"set 0 after 1",
			|{ before, event, after: _ }| event == Set0 and before.b1 and !before.b2,
		),
	])
	r = Model.explore(m, { depth: 10, key: |s| s, independent: Independent(|a, b| a != b) })
	r.verdict == Holds(Exhausted) and r.steps == 12
}

# Auto-disable POR on `always_reachable` / `eventually`: full graph is explored cleanly.
expect {
	m = indep_bits([
		Model.eventually("reaches all", |s| s.b0 and s.b1 and s.b2),
		Model.always_reachable("can reach all", |s| s.b0 and s.b1 and s.b2),
	])
	r = Model.explore(m, { depth: 10, key: |s| s, independent: Independent(|a, b| a != b) })
	r.verdict == Holds(Exhausted) and r.steps == 12
}

# ---------------------------------------------------------------------------
# 4. 128-bit Fingerprint Deduplication (`Fingerprint128` + `blake3_fingerprint`)
# ---------------------------------------------------------------------------

expect Model.blake3_fingerprint("hello") == Model.blake3_fingerprint("hello")
expect Model.blake3_fingerprint("hello") != Model.blake3_fingerprint("world")
expect Model.blake3_fingerprint({ a: 1.U64, b: [1.U8, 2] }) != Model.blake3_fingerprint({ a: 1.U64, b: [2.U8, 1] })

expect {
	m = lock_table(6)
	fp = Model.explore(
		m,
		{
			depth: 30,
			key: |s| Model.canonical_bag(s, 3, slot_idx),
			dedup: Fingerprint128(Model.blake3_fingerprint),
		},
	)
	fp.verdict == Holds(Exhausted) and fp.states == 13
}

# `Fingerprint128` automatically pairs with `verify: EveryStep` even when `verify: NewStates`
# is requested: a deliberately colliding fingerprint catches a step into a broken state!
expect {
	m = {
		init: 0.U64,
		enabled: |n| if n < 2 {
			[Up]
		} else {
			[]
		},
		step: |n, _| n + 1,
		rules: [Model.always("stays zero", |n| n == 0)],
	}
	r = Model.explore(
		m,
		{
			depth: 10,
			key: |n| n,
			verify: NewStates,
			dedup: Fingerprint128(|_| (0, 0)),
		},
	)
	r.verdict == Violated({ rule: "stays zero", trace: [Up] })
}

# `Fingerprint128` + `independent` auto-disables POR cleanly.
expect {
	m = indep_bits([Model.sometimes("all set", |s| s.b0 and s.b1 and s.b2)])
	r = Model.explore(
		m,
		{
			depth: 10,
			key: |s| s,
			independent: Independent(|a, b| a != b),
			dedup: Fingerprint128(Model.blake3_fingerprint),
		},
	)
	r.verdict == Holds(Exhausted) and r.states == 8 and r.steps == 12
}

# `Fingerprint128` works with `always_reachable` and `eventually` tracking graphs (`Index(key)`).
expect {
	m = {
		init: 0.U64,
		enabled: |n| if n < 2 {
			[Up]
		} else {
			[Loop]
		},
		step: |n, ev| match ev {
			Up => n + 1
			Loop => n
		},
		rules: [
			Model.always_reachable("can reach two", |n| n == 2),
			Model.eventually("reaches two", |n| n == 2),
		],
	}
	r = Model.explore(
		m,
		{
			depth: 10,
			key: |n| n,
			dedup: Fingerprint128(Model.blake3_fingerprint),
		},
	)
	r.verdict == Holds(Exhausted) and r.states == 3
}

# `ExploreTarget` smoke check for all new options (`max_states`, `independent`, `dedup`).
expressive_target : Target
expressive_target = Model.explore_target({
	name: "expressive-smoke",
	machine: indep_bits([Model.always("ok", |_| Bool.True)]),
	options: {
		depth: 10,
		key: |s| s,
		max_states: 100,
		independent: Independent(|a, b| a != b),
		dedup: Fingerprint128(Model.blake3_fingerprint),
	},
	show_state: |s| Str.inspect(s),
	show_event: |e| Str.inspect(e),
})

expect expressive_target.name() == "expressive-smoke"
