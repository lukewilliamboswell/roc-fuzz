## Tests of `Model`'s symbolic verification engines (`prove_inductive`, `bmc`,
## `prove_k_inductive`, `find_goal`, and symbolic suite targets) backed by `Solve`.
import star.Model
import star.Solve
import star.Target

SymbolicModelTests := [].{}

# ===========================================================================
# Case Study 1: Symbolic Sliding-Window Protocol (`u16` induction + `u64` BMC/goals)
# ===========================================================================

WindowState(n) : { acked : n, got : n, sent : n }

WindowEvent : [Send, Receive, Ack]

window_bound : U64
window_bound = 4

window_same : WindowState(Solve.Uint), WindowState(Solve.Uint) -> Solve.Claim
window_same = |a, b| Solve.all([a.acked.eq(b.acked), a.got.eq(b.got), a.sent.eq(b.sent)])

window_choose : Solve.Claim, WindowState(Solve.Uint), WindowState(Solve.Uint) -> WindowState(Solve.Uint)
window_choose = |c, a, b| {
	acked: Solve.if_else(c, a.acked, b.acked),
	got: Solve.if_else(c, a.got, b.got),
	sent: Solve.if_else(c, a.sent, b.sent),
}

window_share : WindowState(Solve.Uint) -> WindowState(Solve.Uint)
window_share = |s| { acked: s.acked.shared(), got: s.got.shared(), sent: s.sent.shared() }

## Shared unannotated arithmetic helpers: identical for concrete `U64` and symbolic `Solve.Uint`.
bump_sent = |s| { acked: s.acked, got: s.got, sent: s.sent + 1 }

bump_got = |s| { acked: s.acked, got: s.got + 1, sent: s.sent }

bump_acked = |s| { acked: s.acked + 1, got: s.got, sent: s.sent }

WindowSpec : {
	vars : Solve.Vars(WindowState(Solve.Uint)),
	init : WindowState(Solve.Uint),
	safe_send : Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent),
	overflow_send : Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent),
	off_by_one_send : Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent),
	weak_rules : List(Model.Rule(WindowState(Solve.Uint), WindowEvent, Solve.Claim)),
	strong_rules : List(Model.Rule(WindowState(Solve.Uint), WindowEvent, Solve.Claim)),
}

mk_window_spec : Solve.Vars(Solve.Uint), Solve.Uint, U64, U8, U8 -> WindowSpec
mk_window_spec = |uint_var, zero, highest, wire_bits, full_bits| {
	bound_num = Solve.num(window_bound)
	highest_num = Solve.num(highest)
	{
		vars: { acked: uint_var, got: uint_var, sent: uint_var }.Solve,
		init: { acked: zero, got: zero, sent: zero },
		safe_send: Model.symbolic_action(
			Send,
			|s| Solve.all([s.sent.gte(s.acked), (s.sent - s.acked).lt(bound_num), s.sent.lt(highest_num)]),
			bump_sent,
		),

		## Bug 1a: naive guard `sent < acked + bound` overflows near `highest`.
		overflow_send: Model.symbolic_action(
			Send,
			|s| s.sent.lt(s.acked + bound_num),
			bump_sent,
		),

		## Bug 1b: off-by-one guard `sent - acked <= bound` allows `bound + 1` in flight.
		off_by_one_send: Model.symbolic_action(
			Send,
			|s| Solve.all([s.sent.gte(s.acked), (s.sent - s.acked).lte(bound_num), s.sent.lt(highest_num)]),
			bump_sent,
		),
		weak_rules: [
			Model.always("window bounded", |s| s.sent.gte(s.acked).both((s.sent - s.acked).lte(bound_num))),
		],
		strong_rules: [
			Model.always("acked <= got", |s| s.acked.lte(s.got)),
			Model.always("got <= sent", |s| s.got.lte(s.sent)),
			Model.always("window bounded", |s| (s.sent - s.acked).lte(bound_num)),
			Model.always(
				"wire outstanding count matches true count",
				|s| s.sent.to_width_wrap(wire_bits).minus_wrap(s.acked.to_width_wrap(wire_bits)).to_width(full_bits).eq(s.sent - s.acked),
			),
			Model.step_always("acked never decreases", |{ before, event: _, after }| before.acked.lte(after.acked)),
			Model.step_always(
				"only Ack advances acked",
				|{ before, event, after }| if event == Ack {
					after.acked.eq(before.acked + 1)
				} else {
					after.acked.eq(before.acked)
				},
			),
			Model.sometimes("window is full", |s| (s.sent - s.acked).eq(bound_num)),
			Model.step_sometimes("first ack after receive", |{ before, event, after: _ }| Solve.truth(event == Ack).both(before.acked.eq(0))),
		],
	}
}

mk_window : WindowSpec, Model.SymbolicAction(WindowState(Solve.Uint), WindowEvent), List(Model.Rule(WindowState(Solve.Uint), WindowEvent, Solve.Claim)) -> Model.SymbolicMachine(WindowState(Solve.Uint), WindowEvent)
mk_window = |spec, send_act, rules| {
	vars: spec.vars,
	init: spec.init,
	same: window_same,
	choose: window_choose,
	share: window_share,
	actions: [
		send_act,
		Model.symbolic_action(Receive, |s| s.got.lt(s.sent), bump_got),
		Model.symbolic_action(Ack, |s| s.acked.lt(s.got), bump_acked),
	],
	rules,
}

concrete_off_by_one_window : Model.Machine(WindowState(U64), WindowEvent)
concrete_off_by_one_window = {
	init: { acked: 0, got: 0, sent: 0 },
	enabled: |s| {
		var $evs = []
		if s.sent >= s.acked and s.sent - s.acked <= window_bound and s.sent < U64.highest {
			$evs = $evs.append(Send)
		}
		if s.got < s.sent {
			$evs = $evs.append(Receive)
		}
		if s.acked < s.got {
			$evs = $evs.append(Ack)
		}
		$evs
	},
	step: |s, ev| match ev {
		Send => bump_sent(s)
		Receive => bump_got(s)
		Ack => bump_acked(s)
	},
	rules: [
		Model.always("acked <= got", |s| s.acked <= s.got),
		Model.always("got <= sent", |s| s.got <= s.sent),
		Model.always("window bounded", |s| s.sent - s.acked <= window_bound),
		Model.sometimes("window is full", |s| s.sent - s.acked == window_bound),
	],
}

# 1. Sliding window: 16-bit (2^48 states) weak induction failure, full inductive proof, and guard overflow;
#    plus 64-bit (2^192 states) BMC counterexample + `Model.replay` and goal synthesis.
expect {
	w16 = mk_window_spec(Solve.u16, Solve.Uint.from_u16(0), 65_535, 8, 16)
	not_inductive_ok = match Model.prove_inductive(mk_window(w16, w16.safe_send, w16.weak_rules), { budget: 100_000 }) {
		Ok(NotInductive({ rule, state, event })) =>
			rule == "window bounded" and event == Ack and state.got.value() > state.sent.value()
		_ => Bool.False
	}
	proved_ok = match Model.prove_inductive(mk_window(w16, w16.safe_send, w16.strong_rules), { budget: 100_000 }) {
		Ok(Proved({ actions_checked: 3, effort: _ })) => Bool.True
		_ => Bool.False
	}
	overflow_ok = match Model.prove_inductive(mk_window(w16, w16.overflow_send, w16.strong_rules), { budget: 100_000 }) {
		Ok(StepCrashes({ origin: Guard, state, event: Send })) =>
			state.acked.value() > 65_535 - window_bound
		_ => Bool.False
	}
	not_inductive_ok and proved_ok and overflow_ok
}

expect {
	w64 = mk_window_spec(Solve.u64, Solve.Uint.from_u64(0), U64.highest, 16, 64)
	bmc_bug_ok = match Model.bmc(mk_window(w64, w64.off_by_one_send, w64.strong_rules), { depth: 6, budget: 100_000 }) {
		Ok(Violated({ depth: 5, rule: "window bounded", trace, states })) =>
			trace == List.repeat(Send, 5) and states.len() == 6 and Model.replay(concrete_off_by_one_window, trace).verdict == Violated({ rule: "window bounded" })
		_ => Bool.False
	}
	bmc_holds_ok = match Model.bmc(mk_window(w64, w64.safe_send, w64.strong_rules), { depth: 4, budget: 100_000 }) {
		Ok(Holds({ depth: 4, effort: _ })) => Bool.True
		_ => Bool.False
	}
	goal_state_ok = match Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "window is full", { depth: 6, budget: 100_000 }) {
		Ok(Reached({ depth: 4, trace, states: _ })) =>
			trace == List.repeat(Send, 4) and Model.replay(concrete_off_by_one_window, trace).reached == ["window is full"]
		_ => Bool.False
	}
	goal_step_ok = match Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "first ack after receive", { depth: 5, budget: 100_000 }) {
		Ok(Reached({ depth: 3, trace: [Send, Receive, Ack], states })) => states.len() == 4
		_ => Bool.False
	}
	goal_zero_ok = Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "first ack after receive", { depth: 0 }) == Ok(Unreached({ depth: 0 }))
	goal_missing_ok = Model.find_goal(mk_window(w64, w64.safe_send, w64.strong_rules), "does not exist", { depth: 5 }) == Ok(NoSuchGoal)
	bmc_bug_ok and bmc_holds_ok and goal_state_ok and goal_step_ok and goal_zero_ok and goal_missing_ok
}

# ===========================================================================
# Case Study 2: 16-bit Wrapping SPSC Ring Buffer (with `at_rest` deadlock check)
# ===========================================================================

RingState : { head : Solve.Uint, tail : Solve.Uint }

RingEvent : [Push, Pop]

ring_cap : U64
ring_cap = 16

ring_machine : Model.SymbolicAction(RingState, RingEvent), Model.SymbolicAction(RingState, RingEvent) -> Model.SymbolicMachine(RingState, RingEvent)
ring_machine = |push_act, pop_act| {
	vars: { head: Solve.u16, tail: Solve.u16 }.Solve,
	init: { head: Solve.Uint.from_u16(0), tail: Solve.Uint.from_u16(0) },
	same: |a, b| a.head.eq(b.head).both(a.tail.eq(b.tail)),
	choose: |c, a, b| { head: Solve.if_else(c, a.head, b.head), tail: Solve.if_else(c, a.tail, b.tail) },
	share: |s| { head: s.head.shared(), tail: s.tail.shared() },
	actions: [push_act, pop_act],
	rules: [
		Model.always("occupancy never exceeds capacity", |s| s.tail.minus_wrap(s.head).lte(Solve.num(ring_cap))),
		Model.step_always(
			"push/pop changes occupancy by 1",
			|{ before, event, after }| match event {
				Push => after.tail.minus_wrap(after.head).eq(before.tail.minus_wrap(before.head) + 1)
				Pop => (after.tail.minus_wrap(after.head) + 1).eq(before.tail.minus_wrap(before.head))
			},
		),
		Model.at_rest("ring buffer never deadlocks", |_| Solve.truth(Bool.False)),
	],
}

good_push : Model.SymbolicAction(RingState, RingEvent)
good_push = Model.symbolic_action(
	Push,
	|s| s.tail.minus_wrap(s.head).lt(Solve.num(ring_cap)),
	|s| { head: s.head, tail: s.tail.plus_wrap(1) },
)

good_pop : Model.SymbolicAction(RingState, RingEvent)
good_pop = Model.symbolic_action(
	Pop,
	|s| s.head.neq(s.tail),
	|s| { head: s.head.plus_wrap(1), tail: s.tail },
)

checked_sub_push : Model.SymbolicAction(RingState, RingEvent)
checked_sub_push = Model.symbolic_action(
	Push,
	|s| (s.tail - s.head).lt(Solve.num(ring_cap)),
	|s| { head: s.head, tail: s.tail.plus_wrap(1) },
)

stuck_push : Model.SymbolicAction(RingState, RingEvent)
stuck_push = Model.symbolic_action(
	Push,
	|s| s.tail.minus_wrap(s.head).lt(1),
	|s| { head: s.head, tail: s.tail.plus_wrap(1) },
)

stuck_pop : Model.SymbolicAction(RingState, RingEvent)
stuck_pop = Model.symbolic_action(
	Pop,
	|s| s.tail.minus_wrap(s.head).gt(1),
	|s| { head: s.head.plus_wrap(1), tail: s.tail },
)

# 2. Wrapping SPSC ring buffer: proved safe + deadlock-free, wrap bug caught, deadlock caught.
expect {
	ring_proved = match Model.prove_inductive(ring_machine(good_push, good_pop), { budget: 100_000 }) {
		Ok(Proved({ actions_checked: 2, effort: _ })) => Bool.True
		_ => Bool.False
	}
	ring_wrap_crash = match Model.prove_inductive(ring_machine(checked_sub_push, good_pop), { budget: 100_000 }) {
		Ok(StepCrashes({ origin: Guard, state, event: Push })) =>
			state.head.value() > state.tail.value() and state.tail.value().to_u16_wrap().minus_wrap(state.head.value().to_u16_wrap()) <= 16
		_ => Bool.False
	}
	ring_stuck = match Model.prove_inductive(ring_machine(stuck_push, stuck_pop), { budget: 100_000 }) {
		Ok(Stuck({ rule: "ring buffer never deadlocks", state })) =>
			state.tail.value().to_u16_wrap().minus_wrap(state.head.value().to_u16_wrap()) == 1
		_ => Bool.False
	}
	ring_bmc_deadlock = match Model.bmc(ring_machine(stuck_push, stuck_pop), { depth: 3, budget: 100_000 }) {
		Ok(Deadlock({ depth: 1, rule: "ring buffer never deadlocks", trace: [Push], states })) =>
			states.len() == 2
		_ => Bool.False
	}
	ring_proved and ring_wrap_crash and ring_stuck and ring_bmc_deadlock
}

# ===========================================================================
# Case Study 3: 64-bit 2-Stage Pipeline (k-Step Induction + Parameterized Event)
# ===========================================================================

PipeState : { stage1 : Solve.Uint, stage2 : Solve.Uint }

PipeEvent : [Load(Solve.Uint), Shift]

pipe_limit : U64
pipe_limit = 1_000

pipe_machine : U64 -> Model.SymbolicMachine(PipeState, PipeEvent)
pipe_machine = |entry_bound| {
	vars: { stage1: Solve.u64, stage2: Solve.u64 }.Solve,
	init: { stage1: Solve.Uint.from_u64(0), stage2: Solve.Uint.from_u64(0) },
	same: |a, b| a.stage1.eq(b.stage1).both(a.stage2.eq(b.stage2)),
	choose: |c, a, b| { stage1: Solve.if_else(c, a.stage1, b.stage1), stage2: Solve.if_else(c, a.stage2, b.stage2) },
	share: |s| { stage1: s.stage1.shared(), stage2: s.stage2.shared() },
	actions: [
		Model.symbolic_action_with({
			event: Solve.map(Solve.u64, |v| Load(v)),
			guard: |_, ev| match ev {
				Load(v) => v.lte(Solve.num(entry_bound))
				Shift => Solve.truth(Bool.False)
			},
			step: |s, ev| match ev {
				Load(v) => { stage1: v, stage2: s.stage2 }
				Shift => s
			},
		}),
		Model.symbolic_action(
			Shift,
			|_| Solve.truth(Bool.True),
			|s| { stage1: Solve.Uint.from_u64(0), stage2: s.stage1 },
		),
	],
	rules: [
		# Deliberately ONLY the output safety invariant — no auxiliary `stage1 <= 1000`.
		Model.always("output stays within limit", |s| s.stage2.lte(Solve.num(pipe_limit))),
	],
}

# 3. Pipeline: 1-step fails, k-induction proves automatically at k = 2, buggy bound fails at depth 2.
expect {
	one_step_fails = match Model.prove_inductive(pipe_machine(pipe_limit), { budget: 100_000 }) {
		Ok(NotInductive({ rule: "output stays within limit", state, event: Shift })) =>
			state.stage1.value() > pipe_limit and state.stage2.value() <= pipe_limit
		_ => Bool.False
	}
	k_ind_proved = match Model.prove_k_inductive(pipe_machine(pipe_limit), { max_k: 4, budget: 100_000 }) {
		Ok(Proved({ k: 2, effort: _ })) => Bool.True
		_ => Bool.False
	}
	buggy_bmc = match Model.prove_k_inductive(pipe_machine(pipe_limit + 1), { max_k: 4, budget: 100_000 }) {
		Ok(Violated({ depth: 2, rule: "output stays within limit", trace: [Load(v), Shift], states: _ })) =>
			v.value() == 1_001
		_ => Bool.False
	}
	one_step_fails and k_ind_proved and buggy_bmc
}

# ===========================================================================
# Round-3 Soundness Contracts, Edge Cases, & Suite Targets
# ===========================================================================

TinyEvent : [Inc(Solve.Uint), Reset]

PairEvent : [Pair(Solve.Uint, Solve.Uint), Noop]

tiny_machine : List(Model.SymbolicAction(Solve.Uint, TinyEvent)), List(Model.Rule(Solve.Uint, TinyEvent, Solve.Claim)) -> Model.SymbolicMachine(Solve.Uint, TinyEvent)
tiny_machine = |actions, rules| {
	vars: Solve.u8,
	init: Solve.Uint.from_u8(0),
	same: |a, b| a.eq(b),
	choose: |c, a, b| Solve.if_else(c, a, b),
	share: |s| s.shared(),
	actions,
	rules,
}

# R3-1. Reject unsupported temporal/fairness rules explicitly across all 4 engines.
expect {
	r1 = Model.prove_inductive(tiny_machine([], [Model.always_reachable("reach0", |s| s.eq(0))]), {}) == Err(UnsupportedRule({ name: "reach0", kind: "always_reachable" }))
	r2 = Model.bmc(tiny_machine([], [Model.eventually("ev", |s| s.eq(1))]), { depth: 2 }) == Err(UnsupportedRule({ name: "ev", kind: "eventually" }))
	r3 = Model.prove_k_inductive(tiny_machine([], [Model.leads_to("lt", |s| s.eq(0), |s| s.eq(1))]), { max_k: 2 }) == Err(UnsupportedRule({ name: "lt", kind: "leads_to" }))
	r4 = Model.find_goal(tiny_machine([], [Model.weakly_fair("wf", |_| Solve.truth(Bool.True))]), "wf", { depth: 2 }) == Err(UnsupportedRule({ name: "wf", kind: "weakly_fair" }))
	r5 = Model.prove_inductive(tiny_machine([], [Model.strongly_fair("sf", |_| Solve.truth(Bool.True)), Model.always("ok", |s| s.lte(10))]), {}) == Err(UnsupportedRule({ name: "sf", kind: "strongly_fair" }))
	r1 and r2 and r3 and r4 and r5
}

# R3-2 & R3-3. Parameterized `at_rest` soundness: missing witness, unit-with-free-vars, and bounded payload decls.
expect {
	no_witness_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => d.gt(0).both((s.to_width(16) + d.to_width(16)).lte(10))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
	})
	unit_with_free = {
		event: Solve.map(Solve.u8, |d| Inc(d)),
		is_unit: Bool.True,
		guard: |_, _| Solve.truth(Bool.True),
		step: |s, _| s,
		progress_witness: None,
	}
	bounded_inc_hi = Model.symbolic_action_with({
		event: Solve.map(Solve.u8_in(0, 100), |d| Inc(d)),
		guard: |s, _| s.lt(10),
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	bounded_inc_tight = Model.symbolic_action_with({
		event: Solve.map(Solve.u8_in(0, 15), |d| Inc(d)),
		guard: |s, _| s.lt(10),
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	bounded_inc_lo = Model.symbolic_action_with({
		event: Solve.map(Solve.u8_in(1, 255), |d| Inc(d)),
		guard: |s, _| s.lt(10),
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	rest_rule = [Model.at_rest("never stops", |_| Solve.truth(Bool.False))]
	Model.prove_inductive(tiny_machine([no_witness_inc], rest_rule), {}) == Err(ParameterizedAtRest(0))
		and Model.prove_inductive(tiny_machine([unit_with_free], []), {}) == Err(ParameterizedAtRest(0))
		and Model.prove_inductive(tiny_machine([bounded_inc_hi], rest_rule), {}) == Err(ParameterizedBoundedEvent(0))
		and Model.prove_inductive(tiny_machine([bounded_inc_tight], rest_rule), {}) == Err(ParameterizedBoundedEvent(0))
		and Model.prove_inductive(tiny_machine([bounded_inc_lo], rest_rule), {}) == Err(ParameterizedBoundedEvent(0))
}

# R3-4. Sound Skolem `progress_witness` + `confirm_at_rest`: strong proof, weak-witness confirmation, and genuine deadlock.
expect {
	strong_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => d.eq(1).both(s.lt(5))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	reset_at_5 = Model.symbolic_action(Reset, |s| s.eq(5), |_| Solve.Uint.from_u8(0))
	strong_m = tiny_machine(
		[strong_inc, reset_at_5],
		[Model.always("bounded", |s| s.lte(5)), Model.at_rest("never stops", |_| Solve.truth(Bool.False))],
	)
	strong_ok = match Model.prove_inductive(strong_m, {}) {
		Ok(Proved({ actions_checked: 2, effort: _ })) => Bool.True
		_ => Bool.False
	}

	# Weak witness guesses 0 (fails `d == 1`), triggering `WeakProgressWitness` across Base and Step.
	weak_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |_, ev| match ev {
			Inc(d) => d.eq(1)
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(0))),
	})
	weak_m = tiny_machine([weak_inc], [Model.at_rest("never stops", |_| Solve.truth(Bool.False))])
	weak_ind = match Model.prove_inductive(weak_m, {}) {
		Ok(WeakProgressWitness({ action_index: 0, state: _, missed_event: Inc(ev) })) => ev.value() == 1
		_ => Bool.False
	}
	weak_bmc = match Model.bmc(weak_m, { depth: 1 }) {
		Ok(WeakProgressWitness({ depth: 0, action_index: 0, trace: [], states: _, missed_event: Inc(ev) })) => ev.value() == 1
		_ => Bool.False
	}
	weak_k_base = match Model.prove_k_inductive(weak_m, { max_k: 2 }) {
		Ok(WeakProgressWitness({ k: 1, phase: Base(0), action_index: 0, trace: [], states: _, missed_event: Inc(ev) })) => ev.value() == 1
		_ => Bool.False
	}

	# Step-phase WeakProgressWitness in k-induction when `s <= 1` has valid witness `1`,
	# so Base(0) and Base(1) pass, while unreachable `s >= 2` uses weak witness `0`
	# even though `d = 2` is enabled!
	step_weak_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => Solve.if_else_claim(s.lte(1), d.eq(1), d.eq(2))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|s| Inc(Solve.if_else(s.lte(1), Solve.Uint.from_u8(1), Solve.Uint.from_u8(0)))),
	})
	step_weak_m = tiny_machine([step_weak_inc], [Model.at_rest("never rests", |s| s.eq(99))])
	weak_k_step = match Model.prove_k_inductive(step_weak_m, { max_k: 2 }) {
		Ok(WeakProgressWitness({ k: 2, phase: Step, action_index: 0, trace: _, states: _, missed_event: Inc(ev) })) => ev.value() == 2
		_ => Bool.False
	}

	stalled_inc = Model.symbolic_action_with({
		event: Solve.map(Solve.u8, |d| Inc(d)),
		guard: |s, ev| match ev {
			Inc(d) => d.eq(1).both(s.eq(99))
			Reset => Solve.truth(Bool.False)
		},
		step: |s, ev| match ev {
			Inc(d) => s.plus_wrap(d)
			Reset => s
		},
		progress_witness: Witness(|_| Inc(Solve.Uint.from_u8(1))),
	})
	stalled_m = tiny_machine([stalled_inc], [Model.at_rest("never stops", |_| Solve.truth(Bool.False))])
	deadlock_ok = match Model.bmc(stalled_m, { depth: 1 }) {
		Ok(Deadlock({ depth: 0, rule: "never stops", trace: [], states })) => states.len() == 1
		_ => Bool.False
	}
	strong_ok and weak_ind and weak_bmc and weak_k_base and weak_k_step and deadlock_ok
}

# R3-5, R3-6, R3-7, & R3-8. Empty actions, boundary rejections, budget exhaustion, and suite targets.
expect {
	empty_ok = tiny_machine([], [Model.always("init zero", |s| s.eq(0)), Model.at_rest("rest at zero", |s| s.eq(0)), Model.sometimes("zero", |s| s.eq(0))])
	ind_empty = match Model.prove_inductive(empty_ok, {}) {
		Ok(Proved({ actions_checked: 0, effort: _ })) => Bool.True
		_ => Bool.False
	}
	bmc_empty = match Model.bmc(empty_ok, { depth: 3 }) {
		Ok(Holds({ depth: 3, effort: _ })) => Bool.True
		_ => Bool.False
	}
	k_empty = match Model.prove_k_inductive(empty_ok, { max_k: 3 }) {
		Ok(Proved({ k: 1, effort: _ })) => Bool.True
		_ => Bool.False
	}
	goal_empty = match Model.find_goal(empty_ok, "zero", { depth: 3 }) {
		Ok(Reached({ depth: 0, trace: [], states })) => states.len() == 1
		_ => Bool.False
	}
	empty_dead = tiny_machine([], [Model.at_rest("forbid zero", |s| s.neq(0))])
	dead_zero = Model.prove_inductive(empty_dead, {}) == Ok(BaseDeadlock({ rule: "forbid zero", state: Solve.Uint.from_u8(0) }))
		and Model.bmc(empty_dead, { depth: 2 }) == Ok(Deadlock({ depth: 0, rule: "forbid zero", trace: [], states: [Solve.Uint.from_u8(0)] }))

	max_k_zero = Model.prove_k_inductive(tiny_machine([], []), { max_k: 0 }) == Err(Malformed)
	noop = Model.symbolic_action(Reset, |_| Solve.truth(Bool.True), |s| s)
	too_many = Model.prove_inductive(tiny_machine(List.repeat(noop, 257), []), {}) == Err(TooManyActions(257))

	mul_machine = {
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		init: { a: Solve.Uint.from_u16(0), b: Solve.Uint.from_u16(0) },
		same: |x, y| x.a.eq(y.a).both(x.b.eq(y.b)),
		choose: |c, x, y| { a: Solve.if_else(c, x.a, y.a), b: Solve.if_else(c, x.b, y.b) },
		share: |x| { a: x.a.shared(), b: x.b.shared() },
		actions: [Model.symbolic_action(Reset, |_| Solve.truth(Bool.True), |s| s)],
		rules: [
			Model.step_always("mul commutes", |{ before, event: _, after }| after.a.times_wrap(after.b).eq(before.b.times_wrap(before.a))),
		],
	}
	step_gave_up = match Model.prove_inductive(mul_machine, { budget: 5 }) {
		Ok(GaveUp({ phase: Step(0), effort: _ })) => Bool.True
		_ => Bool.False
	}

	hard_confirm = {
		vars: Solve.u8,
		init: Solve.Uint.from_u8(0),
		same: |a, b| a.eq(b),
		choose: |c, a, b| Solve.if_else(c, a, b),
		share: |s| s.shared(),
		actions: [
			Model.symbolic_action_with({
				event: Solve.map2(Solve.uint(10), Solve.uint(10), |a, b| Pair(a, b)),
				guard: |_, ev| match ev {
					Pair(a, b) => a.times_wrap(b).neq(b.times_wrap(a))
					Noop => Solve.truth(Bool.False)
				},
				step: |s, _| s.plus_wrap(1),
				progress_witness: Witness(|_| Pair(Solve.Uint.from_u16(0), Solve.Uint.from_u16(0))),
			}),
		],
		rules: [Model.at_rest("never rests", |_| Solve.truth(Bool.False))],
	}
	confirm_gave_up = match Model.prove_inductive(hard_confirm, { budget: 5 }) {
		Ok(GaveUp({ phase: ConfirmWitness(0), effort: _ })) => Bool.True
		_ => Bool.False
	}
	bmc_confirm_gave_up = match Model.bmc(hard_confirm, { depth: 1, budget: 5 }) {
		Ok(GaveUp({ depth: 0, phase: ConfirmWitness(0), effort: _ })) => Bool.True
		_ => Bool.False
	}
	k_confirm_gave_up = match Model.prove_k_inductive(hard_confirm, { max_k: 2, budget: 5 }) {
		Ok(GaveUp({ k: 1, phase: ConfirmWitness(0), effort: _ })) => Bool.True
		_ => Bool.False
	}

	base_violated = Model.prove_inductive(tiny_machine([], [Model.always("nonzero", |s| s.neq(0))]), {})
		== Ok(BaseViolated({ rule: "nonzero", state: Solve.Uint.from_u8(0) }))
	base_crashes = Model.prove_inductive(tiny_machine([], [Model.always("underflow", |s| (s - 1).gte(0))]), {})
		== Ok(BaseCrashes({ rule: "underflow", state: Solve.Uint.from_u8(0) }))
	step_crashes = match Model.prove_inductive(
		tiny_machine([Model.symbolic_action(Reset, |_| Solve.truth(Bool.True), |s| s + 1)], [Model.always("nonneg", |s| s.gte(0))]),
		{},
	) {
		Ok(StepCrashes({ origin: Step, state, event: Reset })) => state.value() == 255
		_ => Bool.False
	}
	post_rule_crashes = match Model.prove_inductive(
		tiny_machine(
			[Model.symbolic_action(Reset, |s| s.eq(1), |s| s - 1)],
			[Model.always("ok", |s| s.lte(1)), Model.step_always("post_sub", |{ before: _, event: _, after }| (after - 1).gte(0))],
		),
		{},
	) {
		Ok(StepCrashes({ origin: Rule("post_sub"), state, event: Reset })) => state.value() == 1
		_ => Bool.False
	}

	w64 = mk_window_spec(Solve.u64, Solve.Uint.from_u64(0), U64.highest, 16, 64)
	t_ind = Model.prove_inductive_target({
		name: "window_inductive",
		machine: mk_window(w64, w64.safe_send, w64.strong_rules),
		show_state: |_| "s",
		show_event: |_| "e",
		paired_target_name: "window",
	})
	t_bmc = Model.bmc_target({
		name: "window_bmc",
		machine: mk_window(w64, w64.off_by_one_send, w64.strong_rules),
		depth: 6,
		show_state: |_| "s",
		show_event: |_| "e",
		paired_target_name: "window",
	})
	t_k = Model.prove_k_inductive_target({
		name: "pipe_k",
		machine: pipe_machine(pipe_limit),
		max_k: 4,
		show_state: |_| "s",
		show_event: |_| "e",
		paired_target_name: "pipe",
	})
	sorted = Model.sort_rules(w64.strong_rules)
	targets_ok = Target.count(t_ind) == 1
		and Target.kind(t_ind) == ModelExplore
		and Target.name(t_ind) == "window_inductive"
		and Target.paired_target(t_ind) == "window"
		and Target.kind(t_bmc) == ModelExplore
		and Target.paired_target(t_bmc) == "window"
		and Target.kind(t_k) == ModelExplore
		and Target.paired_target(t_k) == "pipe"
		and sorted.always.len() == 4
		and sorted.step_always.len() == 2
		and sorted.goals.len() == 1
		and sorted.step_goals.len() == 1

	ind_empty
		and bmc_empty
		and k_empty
		and goal_empty
		and dead_zero
		and max_k_zero
		and too_many
		and step_gave_up
		and confirm_gave_up
		and bmc_confirm_gave_up
		and k_confirm_gave_up
		and base_violated
		and base_crashes
		and step_crashes
		and post_rule_crashes
		and targets_ok
}
