## Symbolic bounded model checking, 1-step and k-step proved induction, and
## symbolic goal witness synthesis backed by `Solve`. Internal module re-exported
## by `Model`.
import Solve

SymbolicModel := [].{

	## One guarded symbolic transition.
	## - Unit events (no payload): `Model.symbolic_action(Tag, guard, step)`.
	## - Parameterized events: `Model.symbolic_action_with({ event, guard, step, progress_witness })`.
	Action(state, event) : {
		event : Solve.Vars(event),
		is_unit : Bool,
		guard : state, event -> Solve.Claim,
		step : state, event -> state,
		progress_witness : [None, Witness(state -> event)],
	}

	Transition(state, event) : { before : state, event : event, after : state }

	NamedRule(subject, truth) : { id : U64, name : Str, test : subject -> truth }

	SortedRules(state, event, truth) : {
		always : List(NamedRule(state, truth)),
		goals : List(NamedRule(state, truth)),
		rest : List(NamedRule(state, truth)),
		step_always : List(NamedRule(Transition(state, event), truth)),
		step_goals : List(NamedRule(Transition(state, event), truth)),
		unsupported : List({ name : Str, kind : Str }),
	}

	Machine(state, event) : {
		vars : Solve.Vars(state),
		init : state,
		same : state, state -> Solve.Claim,
		choose : Solve.Claim, state, state -> state,
		share : state -> state,
		actions : List(Action(state, event)),
		rules : SortedRules(state, event, Solve.Claim),
	}

	Problem : [
		UnsupportedRule({ name : Str, kind : Str }),
		ParameterizedAtRest(U64),
		ParameterizedBoundedEvent(U64),
		TooManyActions(U64),
		Overflow,
		DivByZero,
		OutOfBounds,
		WidthMismatch({ left : U8, right : U8 }),
		LiteralTooLarge({ literal : U64, width : U8 }),
		BadWidth(U8),
		BadRange({ lo : U64, hi : U64, width : U8 }),
		Unbound(U64),
		NoSuchExtra(U64),
		Malformed,
		GaveUp(Solve.Effort),
		Solver([ZeroLiteral, LiteralOutOfRange(I32), UnknownVariable(I32), VariableLimit]),
		InvalidProof(U64),
		Disagreement,
	]

	InductionVerdict(state, event) : [
		Proved({ actions_checked : U64, effort : Solve.Effort }),
		BaseViolated({ rule : Str, state : state }),
		BaseCrashes({ rule : Str, state : state }),
		BaseDeadlock({ rule : Str, state : state }),
		NotInductive({ rule : Str, state : state, event : event }),
		StepCrashes({ origin : [Guard, Step, Rule(Str)], state : state, event : event }),
		Stuck({ rule : Str, state : state }),
		WeakProgressWitness({ action_index : U64, state : state, missed_event : event }),
		GaveUp({ phase : [Step(U64), Rest, ConfirmWitness(U64)], effort : Solve.Effort }),
	]

	BmcVerdict(state, event) : [
		Holds({ depth : U64, effort : Solve.Effort }),
		Violated({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Deadlock({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Crashes({ depth : U64, trace : List(event), states : List(state) }),
		WeakProgressWitness({ depth : U64, action_index : U64, trace : List(event), states : List(state), missed_event : event }),
		GaveUp({ depth : U64, phase : [Step, Rest, ConfirmWitness(U64)], effort : Solve.Effort }),
	]

	KInductionVerdict(state, event) : [
		Proved({ k : U64, effort : Solve.Effort }),
		Violated({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Deadlock({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
		Crashes({ depth : U64, trace : List(event), states : List(state) }),
		NotInductive({ k : U64, rule : Str, trace : List(event), states : List(state) }),
		InductiveCrashes({ k : U64, trace : List(event), states : List(state) }),
		Stuck({ k : U64, rule : Str, trace : List(event), states : List(state) }),
		WeakProgressWitness({ k : U64, phase : [Base(U64), Step], action_index : U64, trace : List(event), states : List(state), missed_event : event }),
		GaveUp({ k : U64, phase : [Base, Step, Rest, ConfirmWitness(U64)], effort : Solve.Effort }),
	]

	GoalVerdict(state, event) : [
		Reached({ depth : U64, trace : List(event), states : List(state) }),
		Unreached({ depth : U64 }),
		NoSuchGoal,
		GaveUp({ depth : U64, effort : Solve.Effort }),
	]

	ClaimMetric : {
		name : Str,
		query_kind : Str,
		verdict : Str,
		budget : U64,
		bits : U64,
		vars : U64,
		clauses : U64,
		effort : Solve.Effort,
	}

	## Configuration for [`action_with`](#SymbolicModel.action_with).
	ActionConfig(state, event) := {
		event : Solve.Vars(event),
		guard : state, event -> Solve.Claim,
		step : state, event -> state,
		progress_witness : [None, Witness(state -> event)] ?? None,
	}

	## Budget options for 1-step symbolic induction.
	InductiveOptions := { budget : U64 ?? Solve.default_budget }

	## Horizon and budget options for symbolic bounded model checking.
	BmcOptions := { depth : U64, budget : U64 ?? Solve.default_budget }

	## Bound and budget options for k-step induction.
	KInductiveOptions := { max_k : U64, budget : U64 ?? Solve.default_budget }

	## Horizon and budget options for symbolic goal witness synthesis.
	GoalOptions := { depth : U64, budget : U64 ?? Solve.default_budget }

	action : event, (state -> Solve.Claim), (state -> state) -> Action(state, event)
	action = |ev, guard, step| {
		event: solve_pure(ev),
		is_unit: Bool.True,
		guard: |s, _| guard(s),
		step: |s, _| step(s),
		progress_witness: None,
	}

	action_with : ActionConfig(state, event) -> Action(state, event)
	action_with = |cfg| {
		event: cfg.event,
		is_unit: Bool.False,
		guard: cfg.guard,
		step: cfg.step,
		progress_witness: cfg.progress_witness,
	}

	prove_inductive : Machine(state, event), InductiveOptions -> Try(InductionVerdict(state, event), Problem)
	prove_inductive = |machine, cfg| {
		res = prove_inductive_with_metrics(machine, cfg.budget)?
		Ok(res.verdict)
	}

	Counterexample(state, event) : [
		NoCounterexample,
		Counterexample({ rule : Str, states : List(state), trace : List(event) }),
	]

	prove_inductive_with_metrics : Machine(state, event), U64 -> Try({ verdict : InductionVerdict(state, event), claims : List(ClaimMetric), counterexample : Counterexample(state, event) }, Problem)
	prove_inductive_with_metrics = |machine, budget| {
		unit_events = validate_machine(machine)?
		rules = machine.rules
		var $tracker = init_tracker(budget)

		# 1. Base case: `init` satisfies every `always` rule without crashing.
		match first_broken_always(rules.always, machine.init) {
			Broken(name) => return Ok({ verdict: BaseViolated({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
			Crashed(name) => return Ok({ verdict: BaseCrashes({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
			Fine => {}
		}

		# 2. Base deadlock check (if `at_rest` rules exist).
		if !rules.rest.is_empty() {
			if machine.actions.is_empty() {
				match first_broken_always(rules.rest, machine.init) {
					Broken(name) => return Ok({ verdict: BaseDeadlock({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
					Crashed(name) => return Ok({ verdict: BaseCrashes({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
					Fine => {}
				}
			} else {
				match is_at_rest_claim(machine, unit_events, machine.init).eval() {
					Ok(Bool.True) => match first_broken_always(rules.rest, machine.init) {
						Broken(name) => {
							confirmed = confirm_at_rest(machine, machine.init, $tracker)?
							$tracker = confirmed.tracker
							match confirmed.result {
								ConfirmedRest => return Ok({ verdict: BaseDeadlock({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
								MissedWitness({ action_index, missed_event }) =>
									return Ok({ verdict: WeakProgressWitness({ action_index, state: machine.init, missed_event }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
								ConfirmGaveUp(action_index) =>
									return Ok({ verdict: GaveUp({ phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
							}
						}
						Crashed(name) => return Ok({ verdict: BaseCrashes({ rule: name, state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: name, states: [machine.init], trace: [] }) })
						Fine => {}
					}
					Ok(Bool.False) => {}
					Err(_) => return Ok({ verdict: BaseCrashes({ rule: "at_rest", state: machine.init }), claims: $tracker.claims, counterexample: Counterexample({ rule: "at_rest", states: [machine.init], trace: [] }) })
				}
			}
		}

		if machine.actions.is_empty() {
			return Ok({ verdict: Proved({ actions_checked: 0, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
		}

		# 3. Induction step: check each action independently.
		var $checked = 0
		for act in machine.actions {
			if exhausted($tracker) {
				return Ok({ verdict: GaveUp({ phase: Step($checked), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
			}
			vars = { state: machine.vars, event: act.event }.Solve
			claim = |v| {
				after = (act.step)(v.state, v.event)
				premise = Solve.all([all_always(rules.always, v.state), (act.guard)(v.state, v.event)])
				conclusion = Solve.all([
					all_always(rules.always, after),
					all_step_always(rules.step_always, { before: v.state, event: v.event, after }),
				])
				premise.implies(conclusion)
			}
			ran = run_prove($tracker, "inductive_action_${$checked.to_str()}", "symbolic_inductive", vars, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Proved => {
					$checked = $checked + 1
				}
				GaveUp(_) => return Ok({ verdict: GaveUp({ phase: Step($checked), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
				Refuted(v) => {
					after = (act.step)(v.state, v.event)
					rule = match first_broken_always(rules.always, after) {
						Broken(name) => name
						_ => match first_broken_step(rules.step_always, { before: v.state, event: v.event, after }) {
							Broken(name) => name
							_ => "unknown"
						}
					}
					return Ok({ verdict: NotInductive({ rule, state: v.state, event: v.event }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [v.state, after], trace: [v.event] }) })
				}
				Crashes(v) => {
					origin = classify_step_crash(machine, rules, act, v.state, v.event)
					rule = match origin {
						Guard => "guard"
						Step => "step"
						Rule(name) => name
					}
					(states, trace) = match origin {
						Guard => ([v.state], [])
						_ => ([v.state, (act.step)(v.state, v.event)], [v.event])
					}
					return Ok({ verdict: StepCrashes({ origin, state: v.state, event: v.event }), claims: $tracker.claims, counterexample: Counterexample({ rule, states, trace }) })
				}
			}
		}

		# 4. Deadlock-freedom induction check (if `at_rest` rules exist).
		if !rules.rest.is_empty() {
			if exhausted($tracker) {
				return Ok({ verdict: GaveUp({ phase: Rest, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
			}
			claim = |s| Solve.all([all_always(rules.always, s), is_at_rest_claim(machine, unit_events, s)]).implies(all_rest(rules.rest, s))
			ran = run_prove($tracker, "inductive_at_rest", "symbolic_inductive", machine.vars, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Proved => {}
				GaveUp(_) => return Ok({ verdict: GaveUp({ phase: Rest, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
				Refuted(s) => {
					rule = match first_broken_always(rules.rest, s) {
						Broken(name) => name
						_ => "at_rest"
					}
					confirmed = confirm_at_rest(machine, s, $tracker)?
					$tracker = confirmed.tracker
					match confirmed.result {
						ConfirmedRest => return Ok({ verdict: Stuck({ rule, state: s }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [s], trace: [] }) })
						MissedWitness({ action_index, missed_event }) =>
							return Ok({ verdict: WeakProgressWitness({ action_index, state: s, missed_event }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [s], trace: [] }) })
						ConfirmGaveUp(action_index) =>
							return Ok({ verdict: GaveUp({ phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
					}
				}
				Crashes(s) => {
					rule = match first_broken_always(rules.rest, s) {
						Crashed(name) => name
						_ => "at_rest"
					}
					return Ok({ verdict: BaseCrashes({ rule, state: s }), claims: $tracker.claims, counterexample: Counterexample({ rule, states: [s], trace: [] }) })
				}
			}
		}

		Ok({ verdict: Proved({ actions_checked: $checked, effort: $tracker.effort }), claims: $tracker.claims, counterexample: NoCounterexample })
	}

	bmc : Machine(state, event), BmcOptions -> Try(BmcVerdict(state, event), Problem)
	bmc = |machine, cfg| {
		res = bmc_with_metrics(machine, cfg.depth, cfg.budget)?
		Ok(res.verdict)
	}

	bmc_with_metrics : Machine(state, event), U64, U64 -> Try({ verdict : BmcVerdict(state, event), claims : List(ClaimMetric) }, Problem)
	bmc_with_metrics = |machine, depth, budget| {
		unit_events = validate_machine(machine)?
		rules = machine.rules
		var $tracker = init_tracker(budget)

		zero = check_depth_zero(machine, rules, unit_events, $tracker)?
		$tracker = zero.tracker
		match zero.result {
			OkZero => {}
			ViolatedZero(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims })
			DeadlockZero(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims })
			CrashesZero(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims })
			WeakWitnessZero(v) => return Ok({ verdict: WeakProgressWitness(v), claims: $tracker.claims })
			ConfirmGaveUpZero(action_index) =>
				return Ok({ verdict: GaveUp({ depth: 0, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims })
		}

		if machine.actions.is_empty() or depth == 0 {
			return Ok({ verdict: Holds({ depth, effort: $tracker.effort }), claims: $tracker.claims })
		}

		var $d = 1
		while $d <= depth {
			at_d = bmc_at_depth(machine, rules, unit_events, $d, $tracker, "symbolic_bmc")?
			$tracker = at_d.tracker
			match at_d.result {
				OkDepth => {
					$d = $d + 1
				}
				ViolatedDepth(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims })
				DeadlockDepth(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims })
				CrashesDepth(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims })
				WeakWitnessDepth(v) => return Ok({ verdict: WeakProgressWitness(v), claims: $tracker.claims })
				GaveUpDepth(phase) => return Ok({ verdict: GaveUp({ depth: $d, phase, effort: $tracker.effort }), claims: $tracker.claims })
			}
		}

		Ok({ verdict: Holds({ depth, effort: $tracker.effort }), claims: $tracker.claims })
	}

	prove_k_inductive : Machine(state, event), KInductiveOptions -> Try(KInductionVerdict(state, event), Problem)
	prove_k_inductive = |machine, cfg| {
		res = prove_k_inductive_with_metrics(machine, cfg.max_k, cfg.budget)?
		Ok(res.verdict)
	}

	prove_k_inductive_with_metrics : Machine(state, event), U64, U64 -> Try({ verdict : KInductionVerdict(state, event), claims : List(ClaimMetric) }, Problem)
	prove_k_inductive_with_metrics = |machine, max_k, budget| {
		if max_k == 0 {
			return Err(Malformed)
		}
		unit_events = validate_machine(machine)?
		rules = machine.rules
		var $tracker = init_tracker(budget)

		# Depth 0 base case.
		zero = check_depth_zero(machine, rules, unit_events, $tracker)?
		$tracker = zero.tracker
		match zero.result {
			OkZero => {}
			ViolatedZero(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims })
			DeadlockZero(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims })
			CrashesZero(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims })
			WeakWitnessZero({ depth: d, action_index, trace, states, missed_event }) =>
				return Ok({ verdict: WeakProgressWitness({ k: 1, phase: Base(d), action_index, trace, states, missed_event }), claims: $tracker.claims })
			ConfirmGaveUpZero(action_index) =>
				return Ok({ verdict: GaveUp({ k: 1, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims })
		}

		if machine.actions.is_empty() {
			return Ok({ verdict: Proved({ k: 1, effort: $tracker.effort }), claims: $tracker.claims })
		}

		var $k = 1
		var $last_step_fail = None

		while $k <= max_k {
			# Base case for depth `k - 1` (for k >= 2; depth 0 was checked above).
			if $k >= 2 {
				base = bmc_at_depth(machine, rules, unit_events, $k - 1, $tracker, "symbolic_k_inductive")?
				$tracker = base.tracker
				match base.result {
					OkDepth => {}
					ViolatedDepth(v) => return Ok({ verdict: Violated(v), claims: $tracker.claims })
					DeadlockDepth(v) => return Ok({ verdict: Deadlock(v), claims: $tracker.claims })
					CrashesDepth(v) => return Ok({ verdict: Crashes(v), claims: $tracker.claims })
					WeakWitnessDepth({ depth: d, action_index, trace, states, missed_event }) =>
						return Ok({ verdict: WeakProgressWitness({ k: $k, phase: Base(d), action_index, trace, states, missed_event }), claims: $tracker.claims })
					GaveUpDepth(ConfirmWitness(action_index)) =>
						return Ok({ verdict: GaveUp({ k: $k, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims })
					GaveUpDepth(_) =>
						return Ok({ verdict: GaveUp({ k: $k, phase: Base, effort: $tracker.effort }), claims: $tracker.claims })
				}
			}

			# Induction step of length `k`: s_0 -> s_1 -> ... -> s_k.
			if exhausted($tracker) {
				return Ok({ verdict: GaveUp({ k: $k, phase: Step, effort: $tracker.effort }), claims: $tracker.claims })
			}
			vars = { start: machine.vars, choices: Solve.several(step_choice_vars(machine.actions), $k) }.Solve
			step_claim = |v| {
				var $cur = v.start
				var $visited = [v.start]
				var $premises = [all_always(rules.always, v.start)]
				var $prev = v.start
				var $last_choice = v.choices.first() ?? crash "k >= 1"
				var $t = 0
				for choice in v.choices {
					$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
					next = chosen_step(machine, $cur, choice)
					if $t + 1 < $k {
						$premises = $premises.append(all_always(rules.always, next))
						$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
						for earlier in $visited {
							$premises = $premises.append((machine.same)(earlier, next).not())
						}
						$visited = $visited.append(next)
					}
					$prev = $cur
					$cur = next
					$last_choice = choice
					$t = $t + 1
				}
				conclusion = Solve.all([
					all_always(rules.always, $cur),
					chosen_step_always(machine.actions, rules.step_always, $prev, $last_choice, $cur),
				])
				Solve.all($premises).implies(conclusion)
			}

			ran_step = run_prove($tracker, "k_inductive_step_${$k.to_str()}", "symbolic_k_inductive", vars, step_claim)?
			$tracker = ran_step.tracker
			step_ok = match ran_step.outcome {
				Proved => Bool.True
				GaveUp(_) => return Ok({ verdict: GaveUp({ k: $k, phase: Step, effort: $tracker.effort }), claims: $tracker.claims })
				Refuted(v) => {
					rebuilt = reconstruct_trace(machine, v.start, v.choices)
					rule = blame_trace(rules, rebuilt.states, rebuilt.trace)
					$last_step_fail = Refuted({ rule, trace: rebuilt.trace, states: rebuilt.states })
					Bool.False
				}
				Crashes(v) => {
					rebuilt = reconstruct_trace(machine, v.start, v.choices)
					$last_step_fail = Crashed({ trace: rebuilt.trace, states: rebuilt.states })
					Bool.False
				}
			}

			if step_ok {
				if rules.rest.is_empty() {
					return Ok({ verdict: Proved({ k: $k, effort: $tracker.effort }), claims: $tracker.claims })
				} else {
					if exhausted($tracker) {
						return Ok({ verdict: GaveUp({ k: $k, phase: Rest, effort: $tracker.effort }), claims: $tracker.claims })
					}
					# Check `at_rest(s_k)` strictly at `s_k` after k valid steps (base checked 0..=k-1).
					rest_claim = |v| {
						var $cur = v.start
						var $visited = [v.start]
						var $premises = [all_always(rules.always, v.start)]
						var $t = 0
						for choice in v.choices {
							$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
							next = chosen_step(machine, $cur, choice)
							$premises = $premises.append(all_always(rules.always, next))
							$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
							if $t + 1 < $k {
								for earlier in $visited {
									$premises = $premises.append((machine.same)(earlier, next).not())
								}
								$visited = $visited.append(next)
							}
							$cur = next
							$t = $t + 1
						}
						$premises = $premises.append(is_at_rest_claim(machine, unit_events, $cur))
						Solve.all($premises).implies(all_rest(rules.rest, $cur))
					}
					ran_rest = run_prove($tracker, "k_inductive_rest_${$k.to_str()}", "symbolic_k_inductive", vars, rest_claim)?
					$tracker = ran_rest.tracker
					match ran_rest.outcome {
						Proved => return Ok({ verdict: Proved({ k: $k, effort: $tracker.effort }), claims: $tracker.claims })
						GaveUp(_) => return Ok({ verdict: GaveUp({ k: $k, phase: Rest, effort: $tracker.effort }), claims: $tracker.claims })
						Refuted(v) => {
							rebuilt = reconstruct_trace(machine, v.start, v.choices)
							last_state = rebuilt.states.last() ?? v.start
							rule = match first_broken_always(rules.rest, last_state) {
								Broken(name) => name
								_ => "at_rest"
							}
							confirmed = confirm_at_rest(machine, last_state, $tracker)?
							$tracker = confirmed.tracker
							match confirmed.result {
								ConfirmedRest => {
									$last_step_fail = RestStuck({ rule, trace: rebuilt.trace, states: rebuilt.states })
								}
								MissedWitness({ action_index, missed_event }) => {
									$last_step_fail = WeakWitness({ action_index, trace: rebuilt.trace, states: rebuilt.states, missed_event })
								}
								ConfirmGaveUp(action_index) =>
									return Ok({ verdict: GaveUp({ k: $k, phase: ConfirmWitness(action_index), effort: $tracker.effort }), claims: $tracker.claims })
							}
						}
						Crashes(v) => {
							rebuilt = reconstruct_trace(machine, v.start, v.choices)
							$last_step_fail = Crashed({ trace: rebuilt.trace, states: rebuilt.states })
						}
					}
				}
			}

			$k = $k + 1
		}

		verdict = match $last_step_fail {
			Refuted(f) => NotInductive({ k: max_k, rule: f.rule, trace: f.trace, states: f.states })
			Crashed(f) => InductiveCrashes({ k: max_k, trace: f.trace, states: f.states })
			RestStuck(f) => Stuck({ k: max_k, rule: f.rule, trace: f.trace, states: f.states })
			WeakWitness(f) => WeakProgressWitness({ k: max_k, phase: Step, action_index: f.action_index, trace: f.trace, states: f.states, missed_event: f.missed_event })
			None => Proved({ k: max_k, effort: $tracker.effort })
		}
		Ok({ verdict, claims: $tracker.claims })
	}

	find_goal : Machine(state, event), Str, GoalOptions -> Try(GoalVerdict(state, event), Problem)
	find_goal = |machine, goal_name, cfg| {
		depth = cfg.depth
		budget = cfg.budget
		_ = validate_machine(machine)?
		rules = machine.rules
		target_goal = match rules.goals.find_first(|g| g.name == goal_name) {
			Ok(g) => StateGoal(g)
			Err(_) => match rules.step_goals.find_first(|g| g.name == goal_name) {
				Ok(g) => StepGoal(g)
				Err(_) => return Ok(NoSuchGoal)
			}
		}

		match target_goal {
			StateGoal(g) => {
				init_holds = (g.test)(machine.init).eval().map_err(map_problem)?
				if init_holds {
					return Ok(Reached({ depth: 0, trace: [], states: [machine.init] }))
				}
			}
			StepGoal(_) => {}
		}

		if machine.actions.is_empty() or depth == 0 {
			return Ok(Unreached({ depth: depth }))
		}

		var $tracker = init_tracker(budget)
		var $d = 1
		while $d <= depth {
			if exhausted($tracker) {
				return Ok(GaveUp({ depth: $d, effort: $tracker.effort }))
			}
			vars = Solve.several(step_choice_vars(machine.actions), $d)
			claim = |choices| {
				var $cur = machine.init
				var $prev = machine.init
				var $last_choice = choices.first() ?? crash "d >= 1"
				var $conds = []
				for choice in choices {
					$conds = $conds.append(chosen_guard(machine.actions, $cur, choice))
					next = chosen_step(machine, $cur, choice)
					$prev = $cur
					$cur = next
					$last_choice = choice
				}
				goal_cond = match target_goal {
					StateGoal(g) => (g.test)($cur)
					StepGoal(g) => chosen_step_goal(machine.actions, g, $prev, $last_choice, $cur)
				}
				$conds = $conds.append(goal_cond)
				Solve.all($conds)
			}
			ran = run_find($tracker, "find_goal_${$d.to_str()}", "symbolic_find_goal", vars, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Found(choices) => {
					rebuilt = reconstruct_trace(machine, machine.init, choices)
					return Ok(Reached({ depth: $d, trace: rebuilt.trace, states: rebuilt.states }))
				}
				None => {
					$d = $d + 1
				}
				GaveUp(_) => return Ok(GaveUp({ depth: $d, effort: $tracker.effort }))
			}
		}
		Ok(Unreached({ depth: depth }))
	}
}

# -- Solve bridge (temporary 0cff801 shims; swap 1-for-1 to Solve.* at Wave 2 merge) --

## Swap -> `Solve.pure`
solve_pure : v -> Solve.Vars(v)
solve_pure = |val| Solve.map(Solve.several(Solve.bool, 0), |_| val)

## Swap -> `Solve.has_bounded_decls`
solve_has_bounded_decls : Solve.Vars(v) -> Bool
solve_has_bounded_decls = |vars| match Solve.size(vars, |_| Solve.truth(Bool.True)) {
	Ok(sz) => sz.clauses > 3
	Err(_) => Bool.False
}

## Swap -> `Solve.prove_detailed`
solve_prove_detailed : Solve.Vars(v), (v -> Solve.Claim), U64 -> Try({ outcome : [Proved, Refuted(v), Crashes(v), GaveUp(Solve.Effort)], effort : Solve.Effort, bits : U64, vars : U64, clauses : U64, definitions : U64 }, Solve.Problem)
solve_prove_detailed = |vars, claim, budget| {
	outcome = Solve.prove_within(vars, claim, budget)?
	effort = match outcome {
		GaveUp(spent) => spent
		_ => zero_effort
	}
	Ok({ outcome, effort, bits: 0, vars: 0, clauses: 0, definitions: 0 })
}

## Swap -> `Solve.find_detailed`
solve_find_detailed : Solve.Vars(v), (v -> Solve.Claim), U64 -> Try({ outcome : [Found(v), None, GaveUp(Solve.Effort)], effort : Solve.Effort, bits : U64, vars : U64, clauses : U64, definitions : U64 }, Solve.Problem)
solve_find_detailed = |vars, claim, budget| {
	outcome = Solve.find_within(vars, claim, budget)?
	effort = match outcome {
		GaveUp(spent) => spent
		_ => zero_effort
	}
	Ok({ outcome, effort, bits: 0, vars: 0, clauses: 0, definitions: 0 })
}

# -- Budget & effort tracking ------------------------------------------------

zero_effort : Solve.Effort
zero_effort = { conflicts: 0, decisions: 0, propagations: 0, restarts: 0 }

add_effort : Solve.Effort, Solve.Effort -> Solve.Effort
add_effort = |a, b| {
	conflicts: a.conflicts + b.conflicts,
	decisions: a.decisions + b.decisions,
	propagations: a.propagations + b.propagations,
	restarts: a.restarts + b.restarts,
}

Tracker : {
	remaining : U64,
	calls : U64,
	effort : Solve.Effort,
	claims : List(SymbolicModel.ClaimMetric),
}

init_tracker : U64 -> Tracker
init_tracker = |budget| { remaining: budget, calls: 0, effort: zero_effort, claims: [] }

exhausted : Tracker -> Bool
exhausted = |t| t.calls > 0 and t.remaining == 0

record_call : Tracker, Str, Str, Str, U64, { bits : U64, vars : U64, clauses : U64 }, Solve.Effort -> Tracker
record_call = |t, name, query_kind, verdict, budget, metrics, spent| {
	remaining = if spent.conflicts >= t.remaining {
		0
	} else {
		t.remaining - spent.conflicts
	}
	{
		remaining,
		calls: t.calls + 1,
		effort: add_effort(t.effort, spent),
		claims: t.claims.append({
			name,
			query_kind,
			verdict,
			budget,
			bits: metrics.bits,
			vars: metrics.vars,
			clauses: metrics.clauses,
			effort: spent,
		}),
	}
}

run_prove : Tracker, Str, Str, Solve.Vars(v), (v -> Solve.Claim) -> Try({ outcome : [Proved, Refuted(v), Crashes(v), GaveUp(Solve.Effort)], tracker : Tracker }, SymbolicModel.Problem)
run_prove = |tracker, name, query_kind, vars, claim| {
	budget = tracker.remaining
	res = solve_prove_detailed(vars, claim, budget).map_err(map_problem)?
	verdict_name = match res.outcome {
		Proved => "Proved"
		Refuted(_) => "Refuted"
		Crashes(_) => "Crashes"
		GaveUp(_) => "GaveUp"
	}
	next_tracker = record_call(tracker, name, query_kind, verdict_name, budget, { bits: res.bits, vars: res.vars, clauses: res.clauses }, res.effort)
	Ok({ outcome: res.outcome, tracker: next_tracker })
}

run_find : Tracker, Str, Str, Solve.Vars(v), (v -> Solve.Claim) -> Try({ outcome : [Found(v), None, GaveUp(Solve.Effort)], tracker : Tracker }, SymbolicModel.Problem)
run_find = |tracker, name, query_kind, vars, claim| {
	budget = tracker.remaining
	res = solve_find_detailed(vars, claim, budget).map_err(map_problem)?
	verdict_name = match res.outcome {
		Found(_) => "Found"
		None => "None"
		GaveUp(_) => "GaveUp"
	}
	next_tracker = record_call(tracker, name, query_kind, verdict_name, budget, { bits: res.bits, vars: res.vars, clauses: res.clauses }, res.effort)
	Ok({ outcome: res.outcome, tracker: next_tracker })
}

map_problem : Solve.Problem -> SymbolicModel.Problem
map_problem = |problem| match problem {
	Overflow => Overflow
	DivByZero => DivByZero
	OutOfBounds => OutOfBounds
	WidthMismatch(w) => WidthMismatch(w)
	LiteralTooLarge(l) => LiteralTooLarge(l)
	BadWidth(w) => BadWidth(w)
	BadRange(r) => BadRange(r)
	Unbound(id) => Unbound(id)
	NoSuchExtra(id) => NoSuchExtra(id)
	Malformed => Malformed
	GaveUp(eff) => GaveUp(eff)
	Solver(s) => Solver(s)
	InvalidProof(step) => InvalidProof(step)
	Disagreement => Disagreement
}

# -- Validation & unit-event extraction --------------------------------------

validate_machine : SymbolicModel.Machine(state, event) -> Try(List([Unit(event), NonUnit]), SymbolicModel.Problem)
validate_machine = |machine| {
	match machine.rules.unsupported.first() {
		Ok(bad) => return Err(UnsupportedRule(bad))
		Err(_) => {}
	}
	if machine.actions.len() > 256 {
		return Err(TooManyActions(machine.actions.len()))
	}
	_ = Solve.size(machine.vars, |_| Solve.truth(Bool.True)).map_err(map_problem)?
	check_rest = !machine.rules.rest.is_empty()
	var $unit_events = List.with_capacity(machine.actions.len())
	var $idx = 0
	for act in machine.actions {
		sz = Solve.size(act.event, |_| Solve.truth(Bool.True)).map_err(map_problem)?
		if act.is_unit {
			if sz.free_variables > 0 {
				return Err(ParameterizedAtRest($idx))
			}
			if check_rest {
				found = solve_find_detailed(act.event, |_| Solve.truth(Bool.True), 10).map_err(map_problem)?
				match found.outcome {
					Found(ev) => {
						$unit_events = $unit_events.append(Unit(ev))
					}
					_ => return Err(Malformed)
				}
			} else {
				$unit_events = $unit_events.append(NonUnit)
			}
		} else {
			if check_rest {
				match act.progress_witness {
					None => return Err(ParameterizedAtRest($idx))
					Witness(_) => {}
				}
				if solve_has_bounded_decls(act.event) {
					return Err(ParameterizedBoundedEvent($idx))
				}
			}
			$unit_events = $unit_events.append(NonUnit)
		}
		$idx = $idx + 1
	}
	Ok($unit_events)
}

# -- Rule & at_rest helpers --------------------------------------------------

all_always : List(SymbolicModel.NamedRule(state, Solve.Claim)), state -> Solve.Claim
all_always = |rules, state| Solve.all(rules.map(|r| (r.test)(state)))

all_step_always : List(SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim)), SymbolicModel.Transition(state, event) -> Solve.Claim
all_step_always = |rules, tr| Solve.all(rules.map(|r| (r.test)(tr)))

all_rest : List(SymbolicModel.NamedRule(state, Solve.Claim)), state -> Solve.Claim
all_rest = |rules, state| Solve.all(rules.map(|r| (r.test)(state)))

## Sound over-approximation of `at_rest(s)` using unit events or Skolem `progress_witness`:
## `can_progress_i(s) = guard(s, w(s)) and !same(step(s, w(s)), s)` under-approximates
## true progress, so `!can_progress_i(s)` over-approximates true `at_rest`.
is_at_rest_claim : SymbolicModel.Machine(state, event), List([Unit(event), NonUnit]), state -> Solve.Claim
is_at_rest_claim = |machine, unit_events, state| {
	var $clauses = []
	var $idx = 0
	for act in machine.actions {
		ev = if act.is_unit {
			match unit_events.get($idx) {
				Ok(Unit(u)) => u
				_ => crash "unit event extracted during validation"
			}
		} else {
			match act.progress_witness {
				Witness(w) => w(state)
				None => crash "progress_witness validated before at_rest"
			}
		}
		after = (act.step)(state, ev)
		$clauses = $clauses.append((act.guard)(state, ev).implies((machine.same)(after, state)))
		$idx = $idx + 1
	}
	Solve.all($clauses)
}

## Confirm whether candidate resting state `s*` actually has a parameterized action
## that can progress (preventing false `Stuck`/`Deadlock` from a weak Skolem witness),
## and propagate `ConfirmWitness(action_index)` if budget runs out.
confirm_at_rest : SymbolicModel.Machine(state, event), state, Tracker -> Try({ result : [ConfirmedRest, MissedWitness({ action_index : U64, missed_event : event }), ConfirmGaveUp(U64)], tracker : Tracker }, SymbolicModel.Problem)
confirm_at_rest = |machine, state, tracker| {
	var $tracker = tracker
	var $idx = 0
	for act in machine.actions {
		if !act.is_unit {
			if exhausted($tracker) {
				return Ok({ result: ConfirmGaveUp($idx), tracker: $tracker })
			}
			claim = |ev| (act.guard)(state, ev).both((machine.same)((act.step)(state, ev), state).not())
			ran = run_find($tracker, "confirm_witness_${$idx.to_str()}", "symbolic_confirm_witness", act.event, claim)?
			$tracker = ran.tracker
			match ran.outcome {
				Found(missed_event) => return Ok({ result: MissedWitness({ action_index: $idx, missed_event }), tracker: $tracker })
				None => {}
				GaveUp(_) => return Ok({ result: ConfirmGaveUp($idx), tracker: $tracker })
			}
		}
		$idx = $idx + 1
	}
	Ok({ result: ConfirmedRest, tracker: $tracker })
}

first_broken_always : List(SymbolicModel.NamedRule(state, Solve.Claim)), state -> [Fine, Broken(Str), Crashed(Str)]
first_broken_always = |rules, state| {
	for r in rules {
		match (r.test)(state).eval() {
			Ok(Bool.True) => {}
			Ok(Bool.False) => return Broken(r.name)
			Err(_) => return Crashed(r.name)
		}
	}
	Fine
}

first_broken_step : List(SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim)), SymbolicModel.Transition(state, event) -> [Fine, Broken(Str), Crashed(Str)]
first_broken_step = |rules, tr| {
	for r in rules {
		match (r.test)(tr).eval() {
			Ok(Bool.True) => {}
			Ok(Bool.False) => return Broken(r.name)
			Err(_) => return Crashed(r.name)
		}
	}
	Fine
}

classify_step_crash : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), SymbolicModel.Action(state, event), state, event -> [Guard, Step, Rule(Str)]
classify_step_crash = |machine, rules, act, state, event| {
	match first_broken_always(rules.always, state) {
		Crashed(name) => return Rule(name)
		_ => {}
	}
	match (act.guard)(state, event).eval() {
		Err(_) => Guard
		Ok(_) => {
			after = (act.step)(state, event)
			match (machine.same)(after, after).eval() {
				Err(_) => Step
				Ok(_) => match first_broken_always(rules.always, after) {
					Crashed(name) => Rule(name)
					_ => match first_broken_step(rules.step_always, { before: state, event, after }) {
						Crashed(name) => Rule(name)
						_ => Step
					}
				}
			}
		}
	}
}

# -- Functional unrolling & trace decoding -----------------------------------

StepChoice(event) : { tag : Solve.Uint, events : List(event) }

step_choice_vars : List(SymbolicModel.Action(state, event)) -> Solve.Vars(StepChoice(event))
step_choice_vars = |actions| {
	count = actions.len()
	tag_var = Solve.u8_in(0, count - 1)
	events_var = sequence_vars(actions.map(|a| a.event))
	{ tag: tag_var, events: events_var }.Solve
}

sequence_vars : List(Solve.Vars(a)) -> Solve.Vars(List(a))
sequence_vars = |items| {
	var $acc = solve_pure([])
	for item in items {
		$acc = Solve.map2($acc, item, |list, elem| list.append(elem))
	}
	$acc
}

chosen_guard : List(SymbolicModel.Action(state, event)), state, StepChoice(event) -> Solve.Claim
chosen_guard = |actions, state, choice| {
	var $cases = []
	var $i = 0
	for act in actions {
		ev = choice.events.get($i) ?? crash "choice.events length matches actions"
		$cases = $cases.append(choice.tag.eq(Solve.num($i)).both((act.guard)(state, ev)))
		$i = $i + 1
	}
	Solve.any($cases)
}

chosen_step : SymbolicModel.Machine(state, event), state, StepChoice(event) -> state
chosen_step = |machine, state, choice| {
	count = machine.actions.len()
	if count == 0 {
		return state
	}
	last_idx = count - 1
	last_act = machine.actions.get(last_idx) ?? crash "non-empty actions"
	last_ev = choice.events.get(last_idx) ?? crash "choice.events matches actions"
	var $result = (last_act.step)(state, last_ev)
	var $i = last_idx
	while $i > 0 {
		$i = $i - 1
		act = machine.actions.get($i) ?? crash "valid index"
		ev = choice.events.get($i) ?? crash "valid index"
		$result = (machine.choose)(choice.tag.eq(Solve.num($i)), (act.step)(state, ev), $result)
	}
	(machine.share)($result)
}

chosen_step_always : List(SymbolicModel.Action(state, event)), List(SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim)), state, StepChoice(event), state -> Solve.Claim
chosen_step_always = |actions, step_rules, before, choice, after| {
	if step_rules.is_empty() {
		return Solve.truth(Bool.True)
	}
	var $cases = []
	var $i = 0
	for _ in actions {
		ev = choice.events.get($i) ?? crash "choice.events matches actions"
		$cases = $cases.append(choice.tag.eq(Solve.num($i)).implies(all_step_always(step_rules, { before, event: ev, after })))
		$i = $i + 1
	}
	Solve.all($cases)
}

chosen_step_goal : List(SymbolicModel.Action(state, event)), SymbolicModel.NamedRule(SymbolicModel.Transition(state, event), Solve.Claim), state, StepChoice(event), state -> Solve.Claim
chosen_step_goal = |actions, goal, before, choice, after| {
	var $cases = []
	var $i = 0
	for _ in actions {
		ev = choice.events.get($i) ?? crash "choice.events matches actions"
		$cases = $cases.append(choice.tag.eq(Solve.num($i)).both((goal.test)({ before, event: ev, after })))
		$i = $i + 1
	}
	Solve.any($cases)
}

reconstruct_trace : SymbolicModel.Machine(state, event), state, List(StepChoice(event)) -> { trace : List(event), states : List(state) }
reconstruct_trace = |machine, start, choices| {
	var $cur = start
	var $states = [start]
	var $trace = []
	for choice in choices {
		idx = choice.tag.value()
		act = machine.actions.get(idx) ?? crash "solved action tag in range"
		ev = choice.events.get(idx) ?? crash "solved event in range"
		$trace = $trace.append(ev)
		next = (act.step)($cur, ev)
		$states = $states.append(next)
		$cur = next
	}
	{ trace: $trace, states: $states }
}

blame_trace : SymbolicModel.SortedRules(state, event, Solve.Claim), List(state), List(event) -> Str
blame_trace = |rules, states, trace| {
	match states.last() {
		Ok(last_state) => match first_broken_always(rules.always, last_state) {
			Broken(name) => return name
			_ => {}
		}
		Err(_) => {}
	}
	if states.len() >= 2 and !trace.is_empty() {
		before = states.get(states.len() - 2) ?? crash "valid"
		after = states.last() ?? crash "valid"
		ev = trace.last() ?? crash "valid"
		match first_broken_step(rules.step_always, { before, event: ev, after }) {
			Broken(name) => return name
			_ => {}
		}
	}
	"unknown"
}

# -- Shared BMC depth helpers ------------------------------------------------

ZeroResult(state, event) : [
	OkZero,
	ViolatedZero({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	DeadlockZero({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	CrashesZero({ depth : U64, trace : List(event), states : List(state) }),
	WeakWitnessZero({ depth : U64, action_index : U64, trace : List(event), states : List(state), missed_event : event }),
	ConfirmGaveUpZero(U64),
]

check_depth_zero : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), List([Unit(event), NonUnit]), Tracker -> Try({ result : ZeroResult(state, event), tracker : Tracker }, SymbolicModel.Problem)
check_depth_zero = |machine, rules, unit_events, tracker| {
	var $tracker = tracker
	match first_broken_always(rules.always, machine.init) {
		Broken(rule) => return Ok({ result: ViolatedZero({ depth: 0, rule, trace: [], states: [machine.init] }), tracker: $tracker })
		Crashed(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
		Fine => {}
	}
	if !rules.rest.is_empty() {
		if machine.actions.is_empty() {
			match first_broken_always(rules.rest, machine.init) {
				Broken(rule) => return Ok({ result: DeadlockZero({ depth: 0, rule, trace: [], states: [machine.init] }), tracker: $tracker })
				Crashed(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
				Fine => {}
			}
		} else {
			match is_at_rest_claim(machine, unit_events, machine.init).eval() {
				Ok(Bool.True) => match first_broken_always(rules.rest, machine.init) {
					Broken(rule) => {
						confirmed = confirm_at_rest(machine, machine.init, $tracker)?
						$tracker = confirmed.tracker
						match confirmed.result {
							ConfirmedRest =>
								return Ok({ result: DeadlockZero({ depth: 0, rule, trace: [], states: [machine.init] }), tracker: $tracker })
							MissedWitness({ action_index, missed_event }) =>
								return Ok({ result: WeakWitnessZero({ depth: 0, action_index, trace: [], states: [machine.init], missed_event }), tracker: $tracker })
							ConfirmGaveUp(action_index) =>
								return Ok({ result: ConfirmGaveUpZero(action_index), tracker: $tracker })
						}
					}
					Crashed(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
					Fine => {}
				}
				Ok(Bool.False) => {}
				Err(_) => return Ok({ result: CrashesZero({ depth: 0, trace: [], states: [machine.init] }), tracker: $tracker })
			}
		}
	}
	Ok({ result: OkZero, tracker: $tracker })
}

DepthResult(state, event) : [
	OkDepth,
	ViolatedDepth({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	DeadlockDepth({ depth : U64, rule : Str, trace : List(event), states : List(state) }),
	CrashesDepth({ depth : U64, trace : List(event), states : List(state) }),
	WeakWitnessDepth({ depth : U64, action_index : U64, trace : List(event), states : List(state), missed_event : event }),
	GaveUpDepth([Step, Rest, ConfirmWitness(U64)]),
]

bmc_at_depth : SymbolicModel.Machine(state, event), SymbolicModel.SortedRules(state, event, Solve.Claim), List([Unit(event), NonUnit]), U64, Tracker, Str -> Try({ result : DepthResult(state, event), tracker : Tracker }, SymbolicModel.Problem)
bmc_at_depth = |machine, rules, unit_events, depth, tracker, query_kind| {
	var $tracker = tracker
	if machine.actions.is_empty() {
		return Ok({ result: OkDepth, tracker: $tracker })
	}
	if exhausted($tracker) {
		return Ok({ result: GaveUpDepth(Step), tracker: $tracker })
	}
	vars = Solve.several(step_choice_vars(machine.actions), depth)
	claim = |choices| {
		var $cur = machine.init
		var $premises = []
		var $prev = machine.init
		var $last_choice = choices.first() ?? crash "depth >= 1"
		var $step_idx = 0
		for choice in choices {
			$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
			next = chosen_step(machine, $cur, choice)
			if $step_idx + 1 < depth {
				$premises = $premises.append(all_always(rules.always, next))
				$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
			}
			$prev = $cur
			$cur = next
			$last_choice = choice
			$step_idx = $step_idx + 1
		}
		conclusion = Solve.all([
			all_always(rules.always, $cur),
			chosen_step_always(machine.actions, rules.step_always, $prev, $last_choice, $cur),
		])
		Solve.all($premises).implies(conclusion)
	}
	ran = run_prove($tracker, "bmc_step_${depth.to_str()}", query_kind, vars, claim)?
	$tracker = ran.tracker
	match ran.outcome {
		Proved => {}
		GaveUp(_) => return Ok({ result: GaveUpDepth(Step), tracker: $tracker })
		Refuted(choices) => {
			rebuilt = reconstruct_trace(machine, machine.init, choices)
			rule = blame_trace(rules, rebuilt.states, rebuilt.trace)
			return Ok({ result: ViolatedDepth({ depth, rule, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
		}
		Crashes(choices) => {
			rebuilt = reconstruct_trace(machine, machine.init, choices)
			return Ok({ result: CrashesDepth({ depth, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
		}
	}

	if !rules.rest.is_empty() {
		if exhausted($tracker) {
			return Ok({ result: GaveUpDepth(Rest), tracker: $tracker })
		}
		rest_claim = |choices| {
			var $cur = machine.init
			var $premises = []
			for choice in choices {
				$premises = $premises.append(chosen_guard(machine.actions, $cur, choice))
				next = chosen_step(machine, $cur, choice)
				$premises = $premises.append(all_always(rules.always, next))
				$premises = $premises.append(chosen_step_always(machine.actions, rules.step_always, $cur, choice, next))
				$cur = next
			}
			$premises = $premises.append(is_at_rest_claim(machine, unit_events, $cur))
			Solve.all($premises).implies(all_rest(rules.rest, $cur))
		}
		ran_rest = run_prove($tracker, "bmc_rest_${depth.to_str()}", query_kind, vars, rest_claim)?
		$tracker = ran_rest.tracker
		match ran_rest.outcome {
			Proved => {}
			GaveUp(_) => return Ok({ result: GaveUpDepth(Rest), tracker: $tracker })
			Refuted(choices) => {
				rebuilt = reconstruct_trace(machine, machine.init, choices)
				last_state = rebuilt.states.last() ?? machine.init
				rule = match first_broken_always(rules.rest, last_state) {
					Broken(name) => name
					_ => "at_rest"
				}
				confirmed = confirm_at_rest(machine, last_state, $tracker)?
				$tracker = confirmed.tracker
				match confirmed.result {
					ConfirmedRest =>
						return Ok({ result: DeadlockDepth({ depth, rule, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
					MissedWitness({ action_index, missed_event }) =>
						return Ok({ result: WeakWitnessDepth({ depth, action_index, trace: rebuilt.trace, states: rebuilt.states, missed_event }), tracker: $tracker })
					ConfirmGaveUp(action_index) =>
						return Ok({ result: GaveUpDepth(ConfirmWitness(action_index)), tracker: $tracker })
				}
			}
			Crashes(choices) => {
				rebuilt = reconstruct_trace(machine, machine.init, choices)
				return Ok({ result: CrashesDepth({ depth, trace: rebuilt.trace, states: rebuilt.states }), tracker: $tracker })
			}
		}
	}

	Ok({ result: OkDepth, tracker: $tracker })
}
