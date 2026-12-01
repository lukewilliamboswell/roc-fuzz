## Tests for liveness rules (`eventually`, `leads_to`), weak and strong
## fairness (`weakly_fair`, `strongly_fair`), and fair lasso counterexamples.
import star.Model
import star.Target

LivenessTests := [].{}

# ---------------------------------------------------------------------------
# Protocol 1: Retrying message link over a lossy/flapping channel.
# ---------------------------------------------------------------------------

LinkState : { status : [Idle, InFlight, Delivered], retries : U8 }

LinkEvent : [Send, Drop, Deliver, Tick]

retrying_link : Bool, List(Model.Rule(LinkState, LinkEvent, Bool)) -> Model.Machine(LinkState, LinkEvent)
retrying_link = |buggy_livelock, rules| {
	init: { status: Idle, retries: 0 },
	enabled: |s| match s.status {
		Idle => [Send, Tick]
		InFlight => if buggy_livelock and s.retries >= 2 {
			[Drop, Tick]
		} else {
			[Drop, Deliver, Tick]
		}
		Delivered => [Tick]
	},
	step: |s, ev| match (s.status, ev) {
		(Idle, Send) => { status: InFlight, retries: 0 }
		(InFlight, Drop) => {
			status: InFlight,
			retries: if s.retries < 2 {
				s.retries + 1
			} else {
				2
			},
		}
		(InFlight, Deliver) => { status: Delivered, retries: s.retries }
		_ => s
	},
	rules,
}

# 1a. Without fairness: `leads_to` is violated by an unfair self-loop while InFlight.
expect match Model.check(
	retrying_link(
		Bool.False,
		[Model.leads_to("sent messages are delivered", |s| s.status == InFlight, |s| s.status == Delivered)],
	),
	{ depth: 20 },
) {
	{ verdict: Unfulfilled({ rule: "sent messages are delivered", stem, cycle }), .. } =>
		stem == [Send] and !cycle.is_empty()
	_ => Bool.False
}

# 1b. With weak fairness on Deliver: Deliver stays continuously enabled while InFlight -> Holds(Exhausted).
expect Model.check(
	retrying_link(
		Bool.False,
		[
			Model.leads_to("sent messages are delivered", |s| s.status == InFlight, |s| s.status == Delivered),
			Model.weakly_fair("channel eventually delivers", |ev| ev == Deliver),
		],
	),
	{ depth: 20 },
).verdict == Holds(Exhausted)

# 1c. With genuine livelock bug (after 2 drops, Deliver is disabled forever): even WITH weak fairness, returns exact lasso.
expect match Model.check(
	retrying_link(
		Bool.True,
		[
			Model.leads_to("sent messages are delivered", |s| s.status == InFlight, |s| s.status == Delivered),
			Model.weakly_fair("channel eventually delivers", |ev| ev == Deliver),
		],
	),
	{ depth: 20 },
) {
	{ verdict: Unfulfilled({ rule: "sent messages are delivered", stem, cycle }), .. } =>
		stem == [Send, Drop, Drop] and (cycle == [Drop] or cycle == [Tick])
	_ => Bool.False
}

# ---------------------------------------------------------------------------
# Protocol 2: Resource lock with transient gate (Weak vs. Strong Fairness).
# ---------------------------------------------------------------------------

GateState : { gate : [Open, Closed], acquired : Bool }

GateEvent : [Toggle, Acquire]

gated_lock : List(Model.Rule(GateState, GateEvent, Bool)) -> Model.Machine(GateState, GateEvent)
gated_lock = |rules| {
	init: { gate: Closed, acquired: Bool.False },
	enabled: |s| if s.acquired {
		[Toggle]
	} else if s.gate == Open {
		[Toggle, Acquire]
	} else {
		[Toggle]
	},
	step: |s, ev| match ev {
		Toggle => {
			..s,
			gate: if s.gate == Open {
				Closed
			} else {
				Open
			},
		}
		Acquire => { ..s, acquired: Bool.True }
	},
	rules,
}

# 2a. Weak fairness on Acquire STILL allows starvation via [Toggle, Toggle] cycle.
expect match Model.check(
	gated_lock([
		Model.eventually("waiter acquires lock", |s| s.acquired),
		Model.weakly_fair("acquire is weakly fair", |ev| ev == Acquire),
	]),
	{ depth: 20 },
) {
	{ verdict: Unfulfilled({ rule: "waiter acquires lock", stem: [], cycle }), .. } =>
		cycle == [Toggle, Toggle]
	_ => Bool.False
}

# 2b. Strong fairness on Acquire rules out the starvation cycle -> Holds(Exhausted).
expect Model.check(
	gated_lock([
		Model.eventually("waiter acquires lock", |s| s.acquired),
		Model.strongly_fair("acquire is strongly fair", |ev| ev == Acquire),
	]),
	{ depth: 20 },
).verdict == Holds(Exhausted)

# 2c. Bounded search soundness: at depth 1 on a 2-state cycle, no full cycle was expanded, so no false Unfulfilled.
expect Model.check(
	gated_lock([
		Model.eventually("waiter acquires lock", |s| s.acquired),
	]),
	{ depth: 1 },
).verdict == Holds(Bounded)

# ---------------------------------------------------------------------------
# Edge case 3: `leads_to(P, Q)` triggers strictly on `P and !Q`, never `P and Q`,
# and constructs stems passing through a trigger state in `P and !Q`.
# ---------------------------------------------------------------------------

# State 0 satisfies BOTH `req` (P) and `ack` (Q). It transitions to State 1 where
# `!req and !ack` loops forever. Because `P and Q` is already fulfilled at
# distance 0, State 0 MUST NOT seed G_{~Q}.
pq_immediate : Model.Machine({ req : Bool, ack : Bool }, [DropBoth, Spin])
pq_immediate = {
	init: { req: Bool.True, ack: Bool.True },
	enabled: |s| if s.req {
		[DropBoth]
	} else {
		[Spin]
	},
	step: |s, ev| match ev {
		DropBoth => { req: Bool.False, ack: Bool.False }
		Spin => s
	},
	rules: [Model.leads_to("requests are acked", |s| s.req, |s| s.ack)],
}

expect Model.check(pq_immediate, { depth: 10 }).verdict == Holds(Exhausted)

# Shortest stem to a cycle node must pass through a `P and !Q` trigger state,
# even when a shorter non-triggered path exists from `init` directly to the cycle.
# Init (S0) -> GoDirect -> S2 (self-loop, !P and !Q) in 1 step,
# AND Init (S0) -> Trigger -> S1 (P and !Q) -> EnterLoop -> S2 in 2 steps.
# Stem MUST be [Trigger, EnterLoop] (NOT [GoDirect]!).
TrigNode : [S0, S1, S2]

TrigEvent : [GoDirect, Trigger, EnterLoop, Loop]

triggered_stem_machine : Model.Machine(TrigNode, TrigEvent)
triggered_stem_machine = {
	init: S0,
	enabled: |s| match s {
		S0 => [GoDirect, Trigger]
		S1 => [EnterLoop]
		S2 => [Loop]
	},
	step: |_, ev| match ev {
		GoDirect => S2
		Trigger => S1
		EnterLoop => S2
		Loop => S2
	},
	rules: [Model.leads_to("S1 recovers", |s| s == S1, |_| Bool.False)],
}

expect Model.check(triggered_stem_machine, { depth: 10 }).verdict == Unfulfilled({
	rule: "S1 recovers",
	stem: [Trigger, EnterLoop],
	cycle: [Loop],
})

# ---------------------------------------------------------------------------
# Edge case 4: Full-machine halting check vs transition leaving `!Q` into `Q`.
# ---------------------------------------------------------------------------

# `Wait` enters `Ready` (!Q), and the ONLY outgoing edge from `Ready` is `Finish`
# entering `Done` (Q). Inside G_{~Q}, `Ready` has zero internal edges, yet in the
# full machine `enabled(Ready)` is `[Finish]` (non-empty) -> NOT halted -> Holds!
nonhalting_into_q : Model.Machine([Start, Ready, Done], [Prep, Finish])
nonhalting_into_q = {
	init: Start,
	enabled: |s| match s {
		Start => [Prep]
		Ready => [Finish]
		Done => []
	},
	step: |_, ev| match ev {
		Prep => Ready
		Finish => Done
	},
	rules: [Model.eventually("always finishes", |s| s == Done)],
}

expect Model.check(nonhalting_into_q, { depth: 10 }).verdict == Holds(Exhausted)

# Genuine halting inside `!Q`: `Ready` has `enabled(Ready) == []` -> `Unfulfilled` with `cycle: []`.
halting_in_neg_q : Model.Machine([Start, Stuck], [Prep])
halting_in_neg_q = {
	init: Start,
	enabled: |s| match s {
		Start => [Prep]
		Stuck => []
	},
	step: |_, _| Stuck,
	rules: [Model.eventually("never stops early", |_| Bool.False)],
}

expect Model.check(halting_in_neg_q, { depth: 10 }).verdict == Unfulfilled({
	rule: "never stops early",
	stem: [Prep],
	cycle: [],
})

# Halting right at `init`: `stem: []`, `cycle: []`.
halting_at_init : Model.Machine(U64, [Nop])
halting_at_init = {
	init: 0,
	enabled: |_| [],
	step: |s, _| s,
	rules: [Model.eventually("unreachable target", |s| s == 1)],
}

expect Model.check(halting_at_init, { depth: 10 }).verdict == Unfulfilled({
	rule: "unreachable target",
	stem: [],
	cycle: [],
})

# Stuttering self-loop vs halting: `enabled` has `[Tick]` with `step(s, Tick) == s` -> `cycle: [Tick]`.
stuttering_loop : Model.Machine([Start, Wait], [Go, Tick])
stuttering_loop = {
	init: Start,
	enabled: |s| match s {
		Start => [Go]
		Wait => [Tick]
	},
	step: |_, ev| match ev {
		Go => Wait
		Tick => Wait
	},
	rules: [Model.eventually("escapes wait", |_| Bool.False)],
}

expect Model.check(stuttering_loop, { depth: 10 }).verdict == Unfulfilled({
	rule: "escapes wait",
	stem: [Go],
	cycle: [Tick],
})

# ---------------------------------------------------------------------------
# Edge case 5: Untaken-`WF` disabling-node routing in fair lasso synthesis.
# ---------------------------------------------------------------------------

# In SCC `{A, B, C}` (`A` is init, `enabled`: A -> [ToB, ToC, Work], B -> [BackA, Work],
# C -> [BackA]):
# - `Work` is enabled at A and B, DISABLED at C, and transitions to `Done` (leaving G_{~Q}).
# - Inside G_{~Q}, `Work` is NEVER taken, and sub-cycle `A -> B -> A` leaves `Work`
#   continuously enabled (unfair!).
# - Only cycles passing through `C` (`A -> C -> A`) witness disabling `Work`!
WfNode : [NodeA, NodeB, NodeC, NodeDone]

WfEvent : [ToB, ToC, BackA, Work]

wf_disable_routing : Model.Machine(WfNode, WfEvent)
wf_disable_routing = {
	init: NodeA,
	enabled: |s| match s {
		NodeA => [ToB, ToC, Work]
		NodeB => [BackA, Work]
		NodeC => [BackA]
		NodeDone => []
	},
	step: |_, ev| match ev {
		ToB => NodeB
		ToC => NodeC
		BackA => NodeA
		Work => NodeDone
	},
	rules: [
		Model.eventually("reaches done", |s| s == NodeDone),
		Model.weakly_fair("work is weakly fair", |ev| ev == Work),
	],
}

expect Model.check(wf_disable_routing, { depth: 10 }).verdict == Unfulfilled({
	rule: "reaches done",
	stem: [],
	cycle: [ToC, BackA],
})

# ---------------------------------------------------------------------------
# Edge case 6: Multi-word bitsets (> 64 fairness rules) & combined WF + SF pruning.
# ---------------------------------------------------------------------------

# 70 weak fairness rules: rules 0..68 match `Other` (never enabled), rule 69 matches `Finish`
# (continuously enabled at state `0`). Rule 69 lies in word index 1 (`69 // 64 == 1`).
expect {
	var $rules = [Model.eventually("reaches done", |s| s == 1)]
	for i in 0..<69 {
		$rules = $rules.append(Model.weakly_fair("other ${i.to_str()}", |ev| ev == Other))
	}
	$rules = $rules.append(Model.weakly_fair("finish is fair", |ev| ev == Finish))
	machine = {
		init: 0.U64,
		enabled: |s| if s == 0 {
			[Spin, Finish]
		} else {
			[Spin]
		},
		step: |s, ev| match ev {
			Spin => s
			Finish => 1
			Other => s
		},
		rules: $rules,
	}
	Model.check(machine, { depth: 10 }).verdict == Holds(Exhausted)
}

# Combined SF + WF fixed-point pruning:
# In SCC `{0, 1}`: `0` enables SF action `Escape` (not taken in `!Q`), `1` does NOT enable `Escape`,
# and WF action `Step0` is enabled at `1` (taken nowhere in `{1}`? Wait: `1 -> 1` keeps `Step0` enabled
# and untaken, while `0` disabled `Step0`!).
# Pruning `0` due to violated SF(`Escape`) leaves `{1}` where WF(`Step0`) IS now continuously enabled
# and untaken -> second iteration discards `{1}` -> Holds(Exhausted)!
PruneState : [P0, P1, PDone]

PruneEvent : [ToP1, ToP0, SelfP1, Escape, Step0]

sf_wf_fixed_point : Model.Machine(PruneState, PruneEvent)
sf_wf_fixed_point = {
	init: P0,
	enabled: |s| match s {
		P0 => [ToP1, Escape]
		P1 => [ToP0, SelfP1, Step0]
		PDone => []
	},
	step: |_, ev| match ev {
		ToP1 => P1
		ToP0 => P0
		SelfP1 => P1
		Escape => PDone
		Step0 => PDone
	},
	rules: [
		Model.eventually("reaches done", |s| s == PDone),
		Model.strongly_fair("escape is strongly fair", |ev| ev == Escape),
		Model.weakly_fair("step0 is weakly fair", |ev| ev == Step0),
	],
}

expect Model.check(sf_wf_fixed_point, { depth: 10 }).verdict == Holds(Exhausted)

# ---------------------------------------------------------------------------
# Edge case 7: `blame: FirstRule` vs `blame: EveryRule`, precedence, `explain`,
# bounded `max_states`, and single-path engines ignoring liveness/fairness.
# ---------------------------------------------------------------------------

expect {
	m = {
		..stuttering_loop,
		rules: [
			Model.eventually("first fails", |_| Bool.False),
			Model.sometimes("also unreached", |s| s == Wait and Bool.False),
			Model.eventually("second fails", |s| s == Wait and Bool.False),
		],
	}
	r_first = Model.explore(m, { depth: 10, key: |s| s, blame: FirstRule })
	r_every = Model.explore(m, { depth: 10, key: |s| s, blame: EveryRule })
	r_first.verdict == Unfulfilled({ rule: "first fails", stem: [Go], cycle: [Tick] })
		and r_first.blamed == ["first fails"]
		and r_every.blamed == ["first fails", "second fails"]
}

# Precedence: `Violated` > `Deadlock` > `Stranded` > `Unfulfilled` > `Unreached` > `Holds`.
expect {
	m = {
		..halting_in_neg_q,
		rules: [
			Model.eventually("liveness fails", |_| Bool.False),
			Model.always_reachable("stranded beats unfulfilled", |_| Bool.False),
		],
	}
	Model.check(m, { depth: 10 }).verdict == Stranded({ rule: "stranded beats unfulfilled", trace: [] })
}

expect {
	m = {
		..halting_in_neg_q,
		rules: [
			Model.eventually("liveness fails", |_| Bool.False),
			Model.at_rest("deadlock beats unfulfilled", |_| Bool.False),
		],
	}
	Model.check(m, { depth: 10 }).verdict == Deadlock({ rule: "deadlock beats unfulfilled", trace: [Prep] })
}

# Bounded `max_states` soundness: stops before cycle closes -> Holds(Bounded), no false Unfulfilled!
expect {
	r = Model.explore(
		gated_lock([Model.eventually("waiter acquires lock", |s| s.acquired)]),
		{ depth: 20, key: |s| s, max_states: 1 },
	)
	r.verdict == Holds(Bounded) and r.bounded_reason == States
}

# `Model.explain` formats both halting (`cycle == []`) and repeating lasso (`!cycle.is_empty()`).
expect {
	r_halt = Model.explore(halting_in_neg_q, { depth: 10, key: |s| s })
	r_lasso = Model.explore(stuttering_loop, { depth: 10, key: |s| s })
	Model.explain(r_halt) == "Unfulfilled: a trace of length 1 halts without fulfilling \"never stops early\". Every state along it was visited, and no `always` rule fails (states visited: 2, steps checked: 1)."
		and Model.explain(r_lasso) == "Unfulfilled: a fair run follows a stem of length 1 and repeats a cycle of length 1 without fulfilling \"escapes wait\". Every state in the cycle was visited, and no `always` rule fails (states visited: 2, steps checked: 2)."
}

# Single-path engines (`walk`, `replay`, `apply`, `step_from`, `goals`) ignore liveness/fairness rules.
expect {
	m = retrying_link(
		Bool.False,
		[
			Model.leads_to("delivered", |s| s.status == InFlight, |s| s.status == Delivered),
			Model.weakly_fair("deliver fair", |ev| ev == Deliver),
			Model.strongly_fair("send fair", |ev| ev == Send),
			Model.eventually("eventually delivered", |s| s.status == Delivered),
			Model.sometimes("reached delivered", |s| s.status == Delivered),
		],
	)
	Model.goals(m) == ["reached delivered"]
		and Model.walk(m, [0, 0]).verdict == Completed
		and Model.replay(m, [Send, Deliver]).reached == ["reached delivered"]
		and Model.apply(m, [Send, Deliver]).verdict == Completed
		and Model.step_from(m, { status: Idle, retries: 0 }) == Preserved({ events: 2, reached: [] })
}

# `Model.explore_target` compiles cleanly with liveness and fairness rules.
liveness_suite_target : Target
liveness_suite_target = Model.explore_target({
	name: "liveness-smoke",
	machine: retrying_link(
		Bool.False,
		[
			Model.leads_to("sent messages are delivered", |s| s.status == InFlight, |s| s.status == Delivered),
			Model.weakly_fair("channel eventually delivers", |ev| ev == Deliver),
		],
	),
	options: { depth: 20, key: |s| s },
	show_state: |s| Str.inspect(s),
	show_event: |e| Str.inspect(e),
})

expect liveness_suite_target.name() == "liveness-smoke"
