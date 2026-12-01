## Tests for `#140` spec-quality validation: `Model.check_mutants`,
## `Model.mutant_trace`, `Model.explain_mutants`, and `Model.mutants_target`.
import star.Model
import star.Target

MutantsTests := [].{}

# ---------------------------------------------------------------------------
# Queue model + 4 semantic faults (plus capacity limit for GoalUnreached)
# ---------------------------------------------------------------------------

Queue : { front : List(U8), back : List(U8) }

push : Queue, U8 -> Queue
push = |queue, item| { ..queue, back: [item].concat(queue.back) }

pop : Queue -> (Try(U8, [Empty]), Queue)
pop = |queue| match queue.front {
	[first, .. as rest] => (Ok(first), { ..queue, front: rest })
	[] => if (queue.back.is_empty()) (Err(Empty), queue) else pop({ front: turned(queue.back), back: [] })
}

turned : List(U8) -> List(U8)
turned = |items| items.fold([], |out, item| [item].concat(out))

QueueState : { queue : Queue, items : List(U8) }

QueueEvent : [Push(U8), Pop]

queue_machine : List(Model.Rule(QueueState, QueueEvent, Bool)) -> Model.Machine(QueueState, QueueEvent)
queue_machine = |rules| {
	init: { queue: { front: [], back: [] }, items: [] },
	enabled: |state| if (state.items.len() < 3) [Push(1), Push(2), Pop] else [Pop],
	step: |state, event| match event {
		Push(item) => { queue: push(state.queue, item), items: state.items.append(item) }
		Pop => { queue: pop(state.queue).1, items: state.items.drop_first(1) }
	},
	rules,
}

queue_rules : List(Model.Rule(QueueState, QueueEvent, Bool))
queue_rules = [
	Model.step_always("a pop returns the oldest item", |{ before, event, after: _ }| event != Pop or pop(before.queue).0 == before.items.first().map_err(|_| Empty)),
	Model.always("the queue holds its items in order", |state| state.queue.front.concat(turned(state.queue.back)) == state.items),
	Model.sometimes("the queue holds three items", |state| state.items.len() == 3),
]

## Mutant 1: `Pop` forgets to reverse `back`, popping the newest element instead when `front` empties.
lifo_pop : Queue -> (Try(U8, [Empty]), Queue)
lifo_pop = |queue| match queue.front {
	[first, .. as rest] => (Ok(first), { ..queue, front: rest })
	[] => if (queue.back.is_empty()) (Err(Empty), queue) else lifo_pop({ front: queue.back, back: [] })
}

queue_mutants : List(Model.Rule(QueueState, QueueEvent, Bool)) -> List(Model.Mutant(QueueState, QueueEvent))
queue_mutants = |rules| {
	base = queue_machine(rules)
	[
		{
			name: "lifo_flip",
			machine: {
				..base,
				step: |state, event| match event {
					Push(item) => { queue: push(state.queue, item), items: state.items.append(item) }
					Pop => { queue: lifo_pop(state.queue).1, items: state.items.drop_first(1) }
				},
			},
		},
		{
			name: "drop_back_on_flip",
			machine: {
				..base,
				step: |state, event| match event {
					Push(item) => { queue: push(state.queue, item), items: state.items.append(item) }
					Pop => match state.queue.front {
						[_, .. as rest] => { queue: { ..state.queue, front: rest }, items: state.items.drop_first(1) }
						[] => { queue: { front: [], back: [] }, items: state.items.drop_first(1) }
					}
				},
			},
		},
		{
			name: "push_overwrites_back",
			machine: {
				..base,
				step: |state, event| match event {
					Push(item) => { queue: { ..state.queue, back: [item] }, items: state.items.append(item) }
					Pop => { queue: pop(state.queue).1, items: state.items.drop_first(1) }
				},
			},
		},
		{
			name: "shallow_capacity_goal",
			machine: {
				..base,
				enabled: |state| if (state.items.len() < 2) [Push(1), Push(2), Pop] else [Pop],
			},
		},
	]
}

# 1. Strong oracle kills all 4 queue mutants (`Violated` + `GoalUnreached`).
expect {
	base = queue_machine(queue_rules)
	muts = queue_mutants(queue_rules)
	report = Model.check_mutants(base, muts, { depth: 20, key: |s| s, blame: EveryRule })
	report.baseline_ok
		and report.all_killed
		and report.killed == 4
		and report.survived == []
		and Model.mutant_trace(report, "push_overwrites_back") == Ok([Push(1), Push(1)])
		and Model.mutant_trace(report, "shallow_capacity_goal") == Err(GoalOnly)
		and Model.mutant_trace(report, "missing") == Err(NotFound)
		and Str.starts_with(Model.explain_mutants(report), "All 4 of 4 mutants killed.")
}

# 2. Weak length-only oracle catches size-losing bugs, but misses order corruption (`lifo_flip`)!
expect {
	weak_rules = [Model.always("length matches", |s| s.queue.front.len() + s.queue.back.len() == s.items.len())]
	base = queue_machine(weak_rules)
	muts = queue_mutants(weak_rules).take_first(3)
	report = Model.check_mutants(base, muts, { depth: 20, key: |s| s })
	!report.all_killed
		and report.baseline_ok
		and report.killed == 2
		and report.survived == ["lifo_flip"]
		and Model.mutant_trace(report, "lifo_flip") == Err(Survived)
		and Str.starts_with(Model.explain_mutants(report), "Spec quality failure: 1 of 3 mutants survived (\"lifo_flip\"); 2 killed.")
}

# 3. Broken baseline reports `baseline_ok == Bool.False` and `all_killed == Bool.False`.
expect {
	impossible_goal = [Model.sometimes("impossible", |s| s.items.len() == 99)]
	report = Model.check_mutants(queue_machine(impossible_goal), queue_mutants(impossible_goal).take_first(1), { depth: 10, key: |s| s })
	!report.baseline_ok
		and !report.all_killed
		and Str.starts_with(Model.explain_mutants(report), "Baseline failed before mutant validation could trust the spec")
}

# ---------------------------------------------------------------------------
# Deadlock, Stranded (`always_reachable`), and Unfulfilled (`eventually`) Kills
# ---------------------------------------------------------------------------

SmallState : { phase : [Start, StuckState, Recovered, CycleA, CycleB] }

SmallEvent : [Go, Fail, Loop]

small_base : List(Model.Rule(SmallState, SmallEvent, Bool)) -> Model.Machine(SmallState, SmallEvent)
small_base = |rules| {
	init: { phase: Start },
	enabled: |s| match s.phase {
		Start => [Go]
		Recovered => [Loop]
		CycleA => [Loop]
		CycleB => [Loop]
		StuckState => []
	},
	step: |s, ev| match (s.phase, ev) {
		(Start, Go) => { phase: Recovered }
		(Start, Fail) => { phase: CycleA }
		(Recovered, Loop) => { phase: Recovered }
		(CycleA, Loop) => { phase: CycleB }
		(CycleB, Loop) => { phase: CycleA }
		_ => s
	},
	rules,
}

expect {
	rules = [
		Model.at_rest("only rests at recovered", |s| s.phase == Recovered),
		Model.always_reachable("can always recover", |s| s.phase == Recovered),
		Model.eventually("eventually recovers", |s| s.phase == Recovered),
	]
	base = small_base(rules)
	deadlock_mut = {
		name: "jams_on_go",
		machine: { ..base, step: |_, _| { phase: StuckState } },
	}
	stranded_mut = {
		name: "traps_in_cycle",
		machine: {
			..base,
			enabled: |s| match s.phase {
				Start => [Go, Fail]
				Recovered => [Loop]
				CycleA => [Loop]
				CycleB => [Loop]
				StuckState => []
			},
		},
	}
	report = Model.check_mutants(base, [deadlock_mut, stranded_mut], { depth: 10, key: |s| s, blame: EveryRule })
	deadlock_ok = match report.results.get(0) {
		Ok({ outcome: Killed(Deadlock({ rule: "only rests at recovered", trace: [Go], blamed: ["only rests at recovered"] })), .. }) => Bool.True
		_ => Bool.False
	}
	stranded_ok = match report.results.get(1) {
		Ok({ outcome: Killed(Stranded({ rule: "can always recover", trace: [Fail], blamed: ["can always recover"] })), .. }) => Bool.True
		_ => Bool.False
	}
	report.all_killed and deadlock_ok and stranded_ok
}

expect {
	live_rules = [Model.eventually("eventually recovers", |s| s.phase == Recovered)]
	base = small_base(live_rules)
	liveness_mut = {
		name: "loops_without_recovering",
		machine: {
			..base,
			step: |s, _| if s.phase == Start {
				{ phase: CycleA }
			} else if s.phase == CycleA {
				{ phase: CycleB }
			} else {
				{ phase: CycleA }
			},
		},
	}
	report = Model.check_mutants(base, [liveness_mut], { depth: 10, key: |s| s, blame: EveryRule })
	unfulfilled_ok = match report.results.get(0) {
		Ok({ outcome: Killed(Unfulfilled({ rule: "eventually recovers", stem: [Go], cycle: [Loop, Loop], blamed: ["eventually recovers"] })), .. }) => Bool.True
		_ => Bool.False
	}
	trace_ok = Model.mutant_trace(report, "loops_without_recovering") == Ok([Go, Loop, Loop])
	report.all_killed and unfulfilled_ok and trace_ok
}

# ---------------------------------------------------------------------------
# Suite target: `Model.mutants_target` (`ModelMutants` + subtargets)
# ---------------------------------------------------------------------------

expect {
	show_state = |s| Str.inspect(s.items)
	show_event = |ev| match ev {
		Push(n) => "Push(${n.to_str()})"
		Pop => "Pop"
	}
	muts = queue_mutants(queue_rules).take_first(2)
	target = Model.mutants_target({
		name: "queue_mutants",
		baseline: queue_machine(queue_rules),
		mutants: muts,
		options: { depth: 20, key: |s| s },
		show_state,
		show_event,
		seconds_per_mutant: 3,
		paired_target_name: "queue_spec",
	})
	base_sub = Target.mutant_target(target, 0)
	first_mut = Target.mutant_target(target, 1)
	second_mut = Target.mutant_target(target, 2)
	Target.kind(target) == ModelMutants
		and Target.name(target) == "queue_mutants"
		and Target.paired_target(target) == "queue_spec"
		and Target.mutant_count(target) == 2
		and Target.mutant_seconds(target) == 3
		and Target.mutant_name(target, 0) == "baseline"
		and Target.mutant_name(target, 1) == "lifo_flip"
		and Target.mutant_name(target, 2) == "drop_back_on_flip"
		and Target.kind(base_sub) == ModelExplore
		and Target.name(base_sub) == "queue_mutants::baseline"
		and Target.kind(first_mut) == ModelExplore
		and Target.name(first_mut) == "queue_mutants::lifo_flip"
		and Target.kind(second_mut) == ModelExplore
}
