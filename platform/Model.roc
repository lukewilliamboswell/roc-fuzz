import Fuzz
import Star
import Target
import Telemetry

## Describe a system as a state machine, say what must be true of it, and check
## that several ways. The engines are pure functions of ordinary Roc values, so
## they run in a plain `expect` under `roc test`, and inside a fuzz target
## unchanged.
##
## A [`Machine`](#Model.Machine) is where the system starts, which events are
## enabled in each state, and what each event does. A state is the whole
## snapshot of the system, not one named node of a chart. Its `rules` say what
## must always be true and, as goals, what some run must reach. Start with a
## search in an `expect`:
##
## ```roc
## counter : Model.Machine(U64, [Up, Down])
## counter = {
## 	init: 0,
## 	enabled: |n| if (n == 0) [Up] else if (n == 3) [Down] else [Up, Down],
## 	step: |n, event| match event {
## 		Up => n + 1
## 		Down => n - 1
## 	},
## 	rules: [Model.always("never above three", |n| n <= 3), Model.sometimes("reaches three", |n| n == 3)],
## }
##
## expect Model.check(counter, { depth: 10 }) == { verdict: Holds(Exhausted), states: 4, depth: 3 }
## ```
##
## The engines, weakest assumption first:
##
## - [`check`](#Model.check) visits every state within a number of steps of `init`,
##   and [`explore`](#Model.explore) is the same search with a full report.
## - [`walk`](#Model.walk) follows one path chosen by a list of bytes: the body of a fuzz target.
## - [`replay`](#Model.replay) follows one path given as a list of events: a regression test.
##   [`apply`](#Model.apply) does the same without asking whether each event is enabled.
## - [`step_from`](#Model.step_from) starts at any state at all and takes each event once.
##
## ## Under a fuzzer
##
## [`walk_target`](#Model.walk_target), [`apply_target`](#Model.apply_target) and
## [`step_target`](#Model.step_target) make a fuzz target from a machine. Each
## checks every rule and reports a broken one as a crash, so the runner
## saves, replays and minimises it like any other finding.
##
## ```roc
## app [target] { star: platform "PLATFORM_URL" }
##
## import star.Model
## import Index
##
## target = Model.apply_target({ name: "index", machine: Index.machine, decode: Index.path, examples: [] })
## ```
##
## Each target declares the machine's goals to the runner and marks the ones
## an input reaches. The campaign report then lists every goal with the first
## input that reached it, and the goals no input reached, and a campaign that
## leaves one unreached is `inconclusive`: it passed every rule without going
## where the model says a run must go. Replay a goal's witness with
## `TARGET replay`, or keep it with `TARGET retain` and add the `Fuzz.saved`
## declaration it prints to the target's `examples`, after which
## `TARGET check` reaches that goal every time.
##
## ## Rules about steps
##
## A rule is about a state or about one step. A rule about a step is handed
## the state before, the event and the state after, and goes in the same
## list:
##
## ```roc
## Model.step_always("one at a time", |{ before, event: _, after }| after == before + 1 or before == after + 1)
## Model.step_sometimes("comes down from three", |{ before, event, after: _ }| event == Down and before == 3)
## ```
##
## Every engine checks every rule of the machine it is given, so a goal is
## written once and a search, a walk, a replayed path and a single step all
## grade it. See [`Transition`](#Model.Transition).
##
## ## What a search remembers
##
## A search keeps the states it has met and does not look at one twice. "The
## same state" is decided by `==` and the hash ([`check`](#Model.check)) or by a key you
## give ([`explore`](#Model.explore)), and by default a state already met is dropped
## before any rule sees it. So if two different states compare equal, the
## second is never checked and nothing reachable only through it is ever
## visited: a broken state can vanish without a word. Write a state's `is_eq`
## by hand only if it compares everything `step` and the rules read. When in
## doubt, search with `verify: EveryStep`, which checks the rules on every
## state a step produces before asking whether it was met before.
##
## ## When the code under test crashes
##
## Roc code cannot catch a crash, so a `crash` or an integer overflow inside
## `enabled`, `step` or a rule ends the engine with no verdict and no trace.
## `roc test` runs each top-level `expect` on its own and reports the crashed
## one as failed with the crash message, and that is all it knows. A fuzz
## campaign does better: the runner saves the input that crashed, and the
## `show` of an [`apply_target`](#Model.apply_target) prints that input's path
## without running it.
Model := [].{

	## Something that must be true of a machine, listed in its `rules`. The
	## `Str` names the rule in every verdict, so write it as the sentence you
	## want to read when it fails.
	##
	## A rule is about a state ([`always`](#Model.always), [`sometimes`](#Model.sometimes),
	## [`at_rest`](#Model.at_rest), [`always_reachable`](#Model.always_reachable)) or about one step
	## ([`step_always`](#Model.step_always), [`step_sometimes`](#Model.step_sometimes)). Every
	## engine checks both kinds, except that only a search can check `always_reachable`.
	##
	## `truth` is what a rule's check returns. Every engine here takes rules
	## whose checks return `Bool`.
	Rule(state, event, truth) := [
		Always(Str, state -> truth),
		Sometimes(Str, state -> truth),
		AtRest(Str, state -> truth),
		AlwaysReachable(Str, state -> truth),
		StepAlways(Str, Transition(state, event) -> truth),
		StepSometimes(Str, Transition(state, event) -> truth),
	]

	## A rule that must hold in every state an engine visits, the first included:
	## what other tools call an invariant.
	##
	## ```roc
	## Model.always("never above three", |n| n <= 3)
	## ```
	always : Str, (state -> truth) -> Rule(state, event, truth)
	always = |name, holds| Always(name, holds)

	## A goal: a rule that some visited state must satisfy. It guards against
	## a model that passes only because it never gets anywhere interesting,
	## as a cover point does in hardware verification.
	## Only a search can say a goal was never reached; a path reports the
	## ones it did reach, and a fuzz campaign reports the ones no input
	## reached.
	##
	## ```roc
	## Model.sometimes("reaches three", |n| n == 3)
	## ```
	sometimes : Str, (state -> truth) -> Rule(state, event, truth)
	sometimes = |name, goal| Sometimes(name, goal)

	## A rule for states where the machine has come to rest: no event is
	## enabled, or every enabled event leaves the state exactly as it was.
	## Such a state must satisfy `allowed`, otherwise the machine is stuck there
	## and the engines report a `Deadlock`. With no `at_rest` rule, resting
	## anywhere is fine.
	##
	## ```roc
	## Model.at_rest("a lift rests only at the ground floor", |floor| floor == 0)
	## ```
	at_rest : Str, (state -> truth) -> Rule(state, event, truth)
	at_rest = |name, allowed| AtRest(name, allowed)

	## A rule that from every visited state, some state satisfying `target` can
	## still be reached. A state from which none can is stranded, and a search
	## reports `Stranded` with a shortest trace to it.
	##
	## A [`sometimes`](#Model.sometimes) goal is met once one run gets there. An
	## [`at_rest`](#Model.at_rest) rule only sees a machine that has stopped. This
	## rule also sees one that is stuck while something else keeps moving, such
	## as a caller that can never finish beside a link that goes up and down.
	## Supervisory control calls a machine that meets this rule nonblocking.
	##
	## A state the depth limit kept the search from stepping from counts as one
	## that can still get there, so `Stranded` is final even when the search is
	## `Bounded`. Only a search checks this rule; the engines that follow one
	## path leave it alone.
	##
	## ```roc
	## Model.always_reachable("the lift can always get back down", |floor| floor == 0)
	## ```
	always_reachable : Str, (state -> truth) -> Rule(state, event, truth)
	always_reachable = |name, target| AlwaysReachable(name, target)

	## A rule that must hold of every step an engine takes. It is handed a
	## [`Transition`](#Model.Transition).
	##
	## ```roc
	## Model.step_always("one at a time", |{ before, event: _, after }| after == before + 1 or before == after + 1)
	## ```
	step_always : Str, (Transition(state, event) -> truth) -> Rule(state, event, truth)
	step_always = |name, holds| StepAlways(name, holds)

	## A goal about a step: some step taken must satisfy it.
	##
	## ```roc
	## Model.step_sometimes("comes down from three", |{ before, event, after: _ }| event == Down and before == 3)
	## ```
	step_sometimes : Str, (Transition(state, event) -> truth) -> Rule(state, event, truth)
	step_sometimes = |name, goal| StepSometimes(name, goal)

	## A transition: the state before, the event, and the state after. To step
	## the machine is to take one transition.
	##
	## A step rule reads all three, so a fact about what just happened ("a live
	## key was removed", "the count never drops by more than one") needs no
	## field in the state to remember it. That matters to a search: memory kept
	## in the state multiplies the states.
	##
	## A search checks a step rule on every step it takes, including a step
	## that leads back to a state already met. [`walk`](#Model.walk), [`replay`](#Model.replay)
	## and [`apply`](#Model.apply) check it on every step of their path, and
	## [`step_from`](#Model.step_from) on each step it takes from its state.
	Transition(state, event) : { before : state, event : event, after : state }

	## The machine: where it starts, which events are enabled in a state, what
	## each event does, and what must be true. `enabled` must list only the
	## events whose guard holds in that state, because every engine but
	## [`apply`](#Model.apply) picks from that list and nowhere else, and calls
	## `step` only with an event it returned for that state.
	Machine(state, event) : {
		init : state,
		enabled : state -> List(event),
		step : state, event -> state,
		rules : List(Rule(state, event, Bool)),
	}

	## The names of a machine's goals, its `sometimes` and `step_sometimes`
	## rules, in the order they are written: the inventory a fuzz target
	## declares to the runner.
	##
	## ```roc
	## expect Model.goals(counter) == ["reaches three"]
	## ```
	goals : Machine(state, event) -> List(Str)
	goals = |machine| {
		rules = sorted(machine.rules)
		waiting(rules.goals, rules.step_goals)
	}

	## How much a search covered.
	##
	## - `Exhausted`: the search ran out of new states. Every reachable state
	##   was visited and every step from every one of them was taken, so the
	##   answer is final for this machine, at this size.
	## - `Bounded`: the depth limit stopped it. Every state within `depth`
	##   events of `init` was visited, and every step of a trace of at most
	##   `depth` events was taken. The states exactly `depth` events away were
	##   visited and not stepped from, so whether anything lies beyond them, or
	##   one of them is stuck, is not known.
	Extent : [Exhausted, Bounded]

	## What a search concluded.
	##
	## - `Holds`: no rule failed, as far as the extent says.
	## - `Violated`: an `always` rule failed. `trace` is a shortest list of
	##   events from `init` to a state, or through a step, that breaks any
	##   `always` rule. The search stopped there.
	## - `Deadlock`: `trace` leads to a resting state its `at_rest` rule
	##   forbids. The search stopped there.
	## - `Stranded`: no `always` rule failed, and `trace` is a shortest list of
	##   events to a state from which this `always_reachable` rule's target can
	##   never be reached. Every state reachable from there was visited, so
	##   this holds whatever the extent.
	## - `Unreached`: no `always` rule failed, and no state visited or step
	##   taken satisfied this `sometimes` rule. When the extent is `Exhausted`
	##   none ever will.
	Verdict(event) : [
		Holds(Extent),
		Violated({ rule : Str, trace : List(event) }),
		Deadlock({ rule : Str, trace : List(event) }),
		Stranded({ rule : Str, trace : List(event) }),
		Unreached({ rule : Str, extent : Extent }),
	]

	## A verdict with the size of the search behind it: the number of distinct
	## states visited, and how many events the farthest of them is from `init`
	## (for `Violated`, the length of the trace).
	Search(event) : { verdict : Verdict(event), states : U64, depth : U64 }

	## Visit every state reachable from `init` in at most `depth` events,
	## nearest first, remembering the states already seen.
	##
	## The states are held in memory and compared by value, so this is for
	## small configurations: shrink the sizes until the search is `Exhausted`.
	##
	## A state equal to one already seen is dropped before any rule sees it, so
	## the state's `==` must not call two different states equal. See "What a
	## search remembers" above, and [`explore`](#Model.explore) for the way out.
	##
	## A broken rule comes back with a shortest trace that breaks it:
	##
	## ```roc
	## expect {
	## 	strict = { ..counter, rules: [Model.always("never reaches two", |n| n < 2)] }
	## 	Model.check(strict, { depth: 10 }) == { verdict: Violated({ rule: "never reaches two", trace: [Up, Up] }), states: 3, depth: 2 }
	## }
	## ```
	check : Machine(state, event), { depth : U64 } -> Search(event)
		where [state.is_eq : state, state -> Bool, state.to_hash : state, Hasher -> Hasher]
	check = |machine, { depth }| {
		report = explore(machine, { depth, key: itself })
		{ verdict: report.verdict, states: report.states, depth: report.depth }
	}

	## How to search. Only `depth` and `key` must be given.
	##
	## - `depth`: stop after this many events from `init`.
	## - `key`: what the search remembers a state by. Two states with equal
	##   keys are one state to the search: the second is not stepped from, and
	##   a step from one to the other is no move at all to an `at_rest` rule.
	##   Pass `|state| state` to remember the whole state, or a part of it when
	##   the rest has no hash, such as a reference kept beside the real
	##   structure. A key that leaves something out is only sound when the
	##   rules pin the rest to it, and then only with `verify: EveryStep`.
	## - `verify`: `NewStates` checks the state rules once for each new key.
	##   `EveryStep` checks them on the state after every step, before asking
	##   whether its key was met, so a broken state can no longer hide behind
	##   an equal key. It costs one round of rules for each step instead of
	##   each state, and it does not step from the hidden state. Rules about
	##   steps are checked on every step either way.
	## - `blame`: with `FirstRule`, `blamed` names the one rule the verdict
	##   names. With `EveryRule` it names every `always` rule the offending
	##   state and step break, so the order of the rules does not decide which
	##   is blamed. Every rule is then called on a state that already broke
	##   one, so they must not crash on such a state.
	Options(state, key) := {
		depth : U64,
		key : state -> key,
		verify : [NewStates, EveryStep] ?? NewStates,
		blame : [FirstRule, EveryRule] ?? FirstRule,
	}

	## Everything a search found.
	##
	## - `verdict`: as [`check`](#Model.check) gives it, naming the first problem.
	## - `states`: the distinct keys visited. `depth`: how many events the
	##   farthest of them is from `init` (for `Violated`, the length of the
	##   trace). `steps`: how many steps were taken and checked.
	## - `blamed`: the `always` or `at_rest` rules the offending state and step
	##   break, state rules first, or for `Stranded` the `always_reachable` rules
	##   some state strands; see `blame` in [`Options`](#Model.Options). Empty unless
	##   the verdict is `Violated`, `Deadlock` or `Stranded`.
	## - `reached`: every goal that was met, in the order the rules are
	##   written, each with a shortest trace that meets it.
	## - `unreached`: every goal that was not met, not only the first. After
	##   `Violated` or `Deadlock` the search stopped early, so these two lists
	##   say only how far it had got.
	Report(event) : {
		verdict : Verdict(event),
		states : U64,
		depth : U64,
		steps : U64,
		blamed : List(Str),
		reached : List({ rule : Str, trace : List(event) }),
		unreached : List(Str),
	}

	## The search behind [`check`](#Model.check), with the whole of what it found and a
	## say in how it runs: see [`Options`](#Model.Options) and [`Report`](#Model.Report).
	##
	## ```roc
	## report = Model.explore(machine, { depth: 100, key: |state| state.reference, verify: EveryStep })
	## ```
	##
	## The state needs no `==` and no hash of its own, only its key does.
	explore : Machine(state, event), Options(state, key) -> Report(event)
		where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
	explore = |machine, options| {
		var $search = match seed_search(machine, options) {
			Ok(search) => search
			Err(report) => return report
		}
		while $search.level < options.depth and !$search.frontier.is_empty() {
			advanced = advance_search(machine, options, $search, empty_activity({}), Bool.False, |_| "", |_| "")
			match advanced.result {
				More(next) => {
					$search = next
				}
				Done(report) => return report
			}
		}
		finish_search(machine, options, $search)
	}

	## Configure a deterministic breadth-first search for `Star.suite`.
	## `state_fields` supplies named values for the comparison between two
	## states in a report. `events` can list event kinds that may stay disabled
	## for the entire search. Set `paired_target_name` to link the report to
	## a companion fuzz target in the same suite.
	ExploreTarget(state, event, key) := {
		name : Str,
		machine : Machine(state, event),
		options : Options(state, key),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		events : List(event) ?? [],
		paired_target_name : Str ?? "",
	}

	## Search a model as a suite member, with coverage and the shortest witness
	## for each reached goal. A depth-limited pass is reported as bounded.
	explore_target : ExploreTarget(state, event, key) -> Target
		where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
	explore_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || explore_report!(config),
	})

	## The shortest trace the search found that meets the goal with this name.
	## Keep it as a regression with [`replay`](#Model.replay), or as a fuzz
	## target's example with [`walk_example`](#Model.walk_example).
	##
	## ```roc
	## expect Model.witness(Model.explore(counter, { depth: 10, key: |n| n }), "reaches three") == Ok([Up, Up, Up])
	## ```
	witness : Report(event), Str -> Try(List(event), [NotReached])
	witness = |report, rule| match report.reached.find_first(|met| met.rule == rule) {
		Ok(met) => Ok(met.trace)
		Err(_) => Err(NotReached)
	}

	## A report in plain words: the verdict, then what the search covered, and
	## so what the verdict does and does not establish.
	##
	## ```roc
	## expect Model.explain(Model.explore(counter, { depth: 10, key: |n| n })) == "Holds for every reachable state. The search ran out of new states: 4 visited, the farthest 3 events from the start, and every step from each of them checked (6 steps). Goals reached: 1 of 1."
	## ```
	explain : Report(event) -> Str
	explain = |report| {
		states = report.states.to_str()
		depth = report.depth.to_str()
		steps = report.steps.to_str()
		total = (report.reached.len() + report.unreached.len()).to_str()
		missed = "${report.unreached.len().to_str()} of ${total}"
		exhausted = "The search ran out of new states: ${states} visited, the farthest ${depth} events from the start, and every step from each of them checked (${steps} steps)."
		bounded = "The depth limit stopped the search: ${states} states visited, ${steps} steps checked, and the farthest states not stepped from."
		stopped = "The search stopped there (states visited: ${states}, steps checked: ${steps})."
		match report.verdict {
			Holds(Exhausted) => "Holds for every reachable state. ${exhausted} Goals reached: ${total} of ${total}."
			Holds(Bounded) => "Holds within ${depth} events of the start, and nothing is known beyond that. ${bounded} Goals reached: ${total} of ${total}."
			Unreached({ rule: _, extent: Exhausted }) => "No rule fails in any reachable state, and ${missed} goals can never be reached: ${quoted(report.unreached)}. ${exhausted}"
			Unreached({ rule: _, extent: Bounded }) => "No rule fails within ${depth} events of the start, and ${missed} goals were not reached there: ${quoted(report.unreached)}. They may be reachable further on. ${bounded}"
			Violated({ rule, trace }) => "Violated: \"${rule}\" fails at the end of a trace of length ${trace.len().to_str()}, and no shorter trace breaks an `always` rule. Rules broken there: ${quoted(report.blamed)}. ${stopped}"
			Deadlock({ rule, trace }) => "Deadlock: a trace of length ${trace.len().to_str()} leaves the machine at rest where \"${rule}\" forbids it, and no shorter trace breaks any rule. ${stopped}"
			Stranded({ rule, trace }) => "Stranded: a trace of length ${trace.len().to_str()} leads to a state from which \"${rule}\" can never be met, and no shorter trace leads to such a state. Every state reachable from there was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
		}
	}

	## What happened along one path.
	##
	## `trace` holds the events actually taken, `state` is where the path
	## ended, and `reached` names the goals met on the way, by a state or by
	## a step.
	##
	## - `Completed`: every choice was taken, or nothing more could happen, and no rule failed.
	## - `Violated`: an `always` rule failed in `state`, or a `step_always`
	##   rule on the step into it. The path stops there.
	## - `Deadlock`: the path ended at rest in a state its `at_rest` rule forbids.
	## - `Disabled`: only from [`replay`](#Model.replay). The event at index `at`
	##   was not enabled in `state`.
	Run(state, event) : {
		trace : List(event),
		state : state,
		reached : List(Str),
		verdict : [Completed, Violated({ rule : Str }), Deadlock({ rule : Str }), Disabled({ at : U64 })],
	}

	## Follow one path from `init`, letting each byte choose among the events
	## enabled at that moment (`byte % count`). Every byte list is therefore a
	## valid path and none is ever rejected. The path ends when the bytes run
	## out, an `always` rule fails, or nothing can happen.
	##
	## This is the body of a fuzz target: pass it the fuzzer's bytes and crash
	## unless the verdict is `Completed`. The same bytes always give the same
	## path, and a shorter byte list gives a prefix of it, so the fuzzer's
	## minimiser shortens the trace. Only the first 256 enabled events in a
	## state can be chosen.
	##
	## ```roc
	## # At 0 only `Up` is enabled; at 1 and 2, byte 0 picks `Up` and byte 1 `Down`.
	## expect Model.walk(counter, [0, 0, 1]) == { trace: [Up, Up, Down], state: 1, reached: [], verdict: Completed }
	## ```
	walk : Machine(state, event), List(U8) -> Run(state, event)
		where [state.is_eq : state, state -> Bool]
	walk = |machine, bytes| strict(
		drive(
			machine,
			bytes,
			|state, byte, _| {
				options = (machine.enabled)(state)
				count = options.len()
				if count == 0 {
					Stop
				} else {
					match options.get(byte.to_u64() % count) {
						Ok(event) => Take({ event, listed: Bool.True })
						Err(_) => Stop
					}
				}
			},
		),
	)

	## Follow a path given as events, checking that each one is enabled when
	## its turn comes. Paste the trace from a failed [`check`](#Model.check) or a
	## fuzzer's finding here to keep it as an ordinary `expect`.
	##
	## ```roc
	## expect Model.replay(counter, [Up, Up, Up]).reached == ["reaches three"]
	## expect Model.replay(counter, [Up, Down, Down]).verdict == Disabled({ at: 2 })
	## ```
	replay : Machine(state, event), List(event) -> Run(state, event)
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	replay = |machine, trace| strict(
		drive(
			machine,
			trace,
			|state, event, at| {
				if ((machine.enabled)(state).contains(event)) Take({ event, listed: Bool.True }) else Refuse(at)
			},
		),
	)

	## What happened along a path of events applied as given.
	##
	## As [`Run`](#Model.Run), and besides: `unreached` names every goal the
	## path did not meet, in the order the rules are written, and `disabled`
	## holds the index of each event that `enabled` did not list when its
	## turn came. Those were applied all the same, so a rule that failed
	## after one may be the path's fault and not the machine's.
	Applied(state, event) : {
		trace : List(event),
		state : state,
		reached : List(Str),
		unreached : List(Str),
		disabled : List(U64),
		verdict : [Completed, Violated({ rule : Str }), Deadlock({ rule : Str })],
	}

	## Follow a path given as events without asking whether each one is
	## enabled: `step` is called with every event in turn, and the rules
	## are checked as it goes. Use it to grade a path made elsewhere against
	## a machine's rules and goals: the schedule of an existing test, or the
	## events a fuzz target decodes from its input. The machine then needs
	## no `enabled` wide enough to list every event such a path may use.
	##
	## Because `enabled` is not consulted first, `step` must accept whatever
	## the path holds.
	##
	## ```roc
	## # At 3 only `Down` is enabled. The fourth `Up` is applied all the same.
	## expect Model.apply(counter, [Up, Up, Up, Up]) == {
	## 	trace: [Up, Up, Up, Up],
	## 	state: 4,
	## 	reached: ["reaches three"],
	## 	unreached: [],
	## 	disabled: [3],
	## 	verdict: Violated({ rule: "never above three" }),
	## }
	## ```
	apply : Machine(state, event), List(event) -> Applied(state, event)
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	apply = |machine, path| {
		ran = drive(machine, path, |state, event, _| Take({ event, listed: (machine.enabled)(state).contains(event) }))
		rules = sorted(machine.rules)
		{
			trace: ran.trace,
			state: ran.state,
			reached: ran.reached,
			unreached: waiting(rules.goals, rules.step_goals).drop_if(|name| ran.reached.contains(name)),
			disabled: ran.disabled,
			verdict: ran.verdict,
		}
	}

	## What [`step_from`](#Model.step_from) concluded about one step from a given state.
	##
	## - `Outside`: the state itself breaks this `always` rule, so it says nothing. A fuzz target rejects it.
	## - `Preserved`: each of the `events` enabled events was a step that keeps
	##   every `step_always` rule, into a state that keeps every `always` rule.
	##   `reached` names the goals met by the state, by one of those steps or
	##   by a state one led to.
	## - `Broken`: after `event`, this `always` rule fails, or the step itself breaks this `step_always` rule.
	## - `Stuck`: the state satisfies every `always` rule but is at rest where its `at_rest` rule forbids.
	StepVerdict(event) : [Outside({ rule : Str }), Preserved({ events : U64, reached : List(Str) }), Broken({ rule : Str, event : event }), Stuck({ rule : Str })]

	## Start from any state at all, reachable or not, and take each enabled
	## event once.
	##
	## If the rules hold in `init`, and no rule-satisfying state can break them
	## in one step, then they hold in every reachable state, however far away.
	## This is the induction step of a proof by induction, and `init` is the
	## base case; a rule set that passes is an inductive invariant.
	## So feed this states from a generator instead of walking to them: a state
	## one step short of a sequence-number wrap is as easy to generate as an
	## empty one.
	##
	## A `Broken` or `Stuck` answer is not yet a bug. Either the state is
	## reachable and it is one, or it is not and the rules are too weak to rule
	## it out: add the missing `always` rule and run again. The rules are strong
	## enough when this only ever answers `Outside` or `Preserved`.
	##
	## ```roc
	## expect Model.step_from(counter, 2) == Preserved({ events: 2, reached: ["reaches three"] })
	## expect Model.step_from(counter, 7) == Outside({ rule: "never above three" })
	## ```
	step_from : Machine(state, event), state -> StepVerdict(event)
		where [state.is_eq : state, state -> Bool]
	step_from = |machine, state| step_report(machine, state).verdict

	## Walks from `init` as a fuzz target. The fuzzer's bytes are the input,
	## each one choosing among the enabled events ([`walk`](#Model.walk)), so
	## no input is rejected and the minimiser shortens the trace by deleting
	## bytes. `show` prints the trace taken, the state it ended in and the
	## verdict. Bound the walk's length with the runner's `--max-input-size`.
	##
	## ```roc
	## target = Model.walk_target({
	## 	name: "counter",
	## 	machine: counter,
	## 	examples: [Model.walk_example(counter, { name: "up to three", revision: "1", trace: [Up, Up, Up] })],
	## })
	## ```
	##
	## `examples` are inputs, checked on every run and added to the corpus.
	## [`walk_example`](#Model.walk_example) makes one from a trace, such as a
	## witness from [`explore`](#Model.explore), and the `Fuzz.saved`
	## declaration that the runner's `retain` prints goes in the same list.
	##
	## When the code under test crashes on a walk, `show` crashes with it,
	## because it has to take the walk to know the trace. Use
	## [`apply_target`](#Model.apply_target) where that matters: its `show`
	## prints the path without running it.
	walk_target : { name : Str, machine : Machine(state, event), examples : List(Fuzz.Example(List(U8))) } -> Target
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	walk_target = |{ name, machine, examples }| Fuzz.target_with!({
		name,
		examples,
		generator: Fuzz.raw_bytes,
		test!: |bytes| {
			run = walk(machine, bytes)
			fuzz_coverage!(Walk, run.trace.len())
			match run.verdict {
				Completed => kept!(run.reached)
				_ => crash "${Str.inspect(run.verdict)} after ${Str.inspect(run.trace)}"
			}
		},
		show: |bytes| Str.inspect(walk(machine, bytes)),
	}).with_goals(goals(machine))

	## An example for a [`walk_target`](#Model.walk_target): the input that
	## makes [`walk`](#Model.walk) take exactly this trace. The bytes are
	## worked out when the runner prepares its examples, and an event that is
	## not enabled when its turn comes, or is not among the first 256 that
	## are, fails that preparation and names the event.
	walk_example : Machine(state, event), { name : Str, revision : Str, trace : List(event) } -> Fuzz.Example(List(U8))
		where [event.is_eq : event, event -> Bool]
	walk_example = |machine, { name, revision, trace }| Fuzz.example({
		name,
		revision,
		make: || match walk_bytes(machine, trace) {
			Ok(bytes) => bytes
			Err(Disabled(stopped)) => crash "example ${name}: event ${stopped.at.to_str()} of its trace is not enabled"
		},
	})

	## A path from `init` made by `decode` from the fuzzer's bytes and applied
	## as it comes ([`apply`](#Model.apply)), as a fuzz target: the machine's
	## `enabled` is not asked whether each event is enabled, so the events
	## can be drawn from a space far too wide to list. `decode` must be total,
	## so that no input is rejected, and should turn a prefix of the bytes
	## into a prefix of the path, so that the minimiser shortens the trace.
	##
	## `examples` are inputs: bytes that `decode` turns into the paths to
	## check on every run. A `Fuzz.saved` declaration that the runner's
	## `retain` prints goes here as it is.
	##
	## ```roc
	## target = Model.apply_target({
	## 	name: "index",
	## 	machine: Index.machine,
	## 	decode: Index.path,
	## 	examples: [Fuzz.saved({ name: "fork-at-bit-32", revision: "1", bytes: [2, 0, 0, 0, 0, 32] })],
	## })
	## ```
	##
	## `show` prints the decoded path and does not run it. The path is in the
	## input, so when the code under test crashes on it, `show` still prints
	## the trace that led there: the last event of the minimised input is
	## the one that crashed. `TARGET replay` names the goals an input reaches.
	apply_target : { name : Str, machine : Machine(state, event), decode : List(U8) -> List(event), examples : List(Fuzz.Example(List(U8))) } -> Target
		where [state.is_eq : state, state -> Bool, event.is_eq : event, event -> Bool]
	apply_target = |{ name, machine, decode, examples }| Fuzz.target_with!({
		name,
		examples,
		generator: Fuzz.raw_bytes,
		test!: |bytes| {
			# The runner adds up the goals of a campaign, so an input says only
			# what it reached, and asks nothing of `enabled`.
			run = drive(machine, decode(bytes), |_, event, _| Take({ event, listed: Bool.True }))
			fuzz_coverage!(Apply, run.trace.len())
			match run.verdict {
				Completed => kept!(run.reached)
				_ => crash "${Str.inspect(run.verdict)} after ${Str.inspect(run.trace)}"
			}
		},
		show: |bytes| Str.inspect(decode(bytes)),
	}).with_goals(goals(machine))

	## One step from a generated state as a fuzz target:
	## [`step_from`](#Model.step_from) on whatever `generator` makes. A state
	## that already breaks an `always` rule is rejected, so the report's
	## rejected count says how often the generator misses. `show` prints the
	## state and what one step from it found.
	##
	## `examples` are states to start the search from. The platform encodes
	## each one as a corpus seed and mutates the encoded state directly, which
	## gives the fuzzer valid states to vary even when the generator almost
	## never makes one.
	##
	## ```roc
	## target = Model.step_target({
	## 	name: "counter steps",
	## 	machine: counter,
	## 	generator: Fuzz.u64_in(0, 3),
	## 	examples: [Fuzz.example({ name: "at the top", revision: "1", make: || 3 })],
	## })
	## ```
	##
	## It is worth its cost when a bug lies further from `init` than a walk
	## goes, and it asks two things of you: `always` rules strong enough that
	## no unreachable state satisfies them (see [`step_from`](#Model.step_from)),
	## and a generator that makes states which satisfy them often.
	step_target : { name : Str, machine : Machine(state, event), generator : Fuzz.Generator(state), examples : List(Fuzz.Example(state)) } -> Target
		where [state.is_eq : state, state -> Bool, state.Fuzz.Encodable, state.Fuzz.Parseable(errs)]
	step_target = |{ name, machine, generator, examples }| Fuzz.target_with!({
		name,
		examples,
		generator,
		test!: |state| {
			report = step_report(machine, state)
			match report.verdict {
				Outside(_) => {
					fuzz_coverage!(Outside, 0)
					Fuzz.reject
				}
				Preserved(found) => {
					fuzz_coverage!(Step, report.steps)
					kept!(found.reached)
				}
				other => {
					fuzz_coverage!(Step, report.steps)
					crash "${Str.inspect(other)} from ${Str.inspect(state)}"
				}
			}
		},
		show: |state| Str.inspect({ state, step: step_from(machine, state) }),
	}).with_goals(goals(machine))
}

SearchState(state, event, key) : {
	rules : Sorted(state, event),
	index : Dict(key, U64),
	graph : List(Visited(event)),
	found : List({ id : U64, rule : Str, trace : List(event) }),
	state_goals : List(Held(state)),
	step_goals : List(Held(Model.Transition(state, event))),
	seen : Set(key),
	frontier : List(SearchNode(state, event, key)),
	level : U64,
	deepest : U64,
	steps : U64,
}

SearchNode(state, event, key) : { state : state, key : key, trace : List(event), id : U64 }

seed_search : Model.Machine(state, event), Model.Options(state, key) -> Try(SearchState(state, event, key), Model.Report(event))
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
seed_search = |machine, options| {
	rules = sorted(machine.rules)
	init = machine.init
	match first_broken(rules.always, init) {
		Broken(rule) => {
			blamed = match options.blame {
				FirstRule => [rule]
				EveryRule => every_broken(rules.always, init)
			}
			return Err({ verdict: Violated({ rule, trace: [] }), states: 1, depth: 0, steps: 0, blamed, reached: [], unreached: waiting(rules.goals, rules.step_goals) })
		}
		Fine => {}
	}

	init_key = (options.key)(init)
	tracking = !rules.reachable.is_empty()
	index = if tracking {
		Dict.empty().insert(init_key, 0)
	} else {
		Dict.empty()
	}
	graph = if tracking {
		[{ trace: [], next: [], stepped: Bool.False, meets: rules.reachable.map(|wanted| (wanted.test)(init)) }]
	} else {
		[]
	}
	found = rules.goals.keep_if(|wanted| (wanted.test)(init)).map(|met| { id: met.id, rule: met.name, trace: [] })
	state_goals = rules.goals.drop_if(|wanted| (wanted.test)(init))
	Ok({
		rules,
		index,
		graph,
		found,
		state_goals,
		step_goals: rules.step_goals,
		seen: Set.empty().insert(init_key),
		frontier: [{ state: init, key: init_key, trace: [], id: 0 }],
		level: 0,
		deepest: 0,
		steps: 0,
	})
}

Advance(state, event, key) : {
	activity : Activity(key),
	revisited : U64,
	self_loops : U64,
	deadlocks : U64,
	next_count : U64,
	result : [More(SearchState(state, event, key)), Done(Model.Report(event))],
}

advance_search : Model.Machine(state, event), Model.Options(state, key), SearchState(state, event, key), Activity(key), Bool, (state -> Str), (event -> Str) -> Advance(state, event, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
advance_search = |machine, options, search, activity, collect, show_state, show_event| {
	rules = search.rules
	count = machine.rules.len()
	every = options.verify == EveryStep
	key = options.key
	tracking = !rules.reachable.is_empty()
	rests = !rules.rest.is_empty()
	var $activity = activity
	var $revisited = 0
	var $self_loops = 0
	var $deadlocks = 0
	var $index = search.index
	var $graph = search.graph
	var $found = search.found
	var $state_goals = search.state_goals
	var $step_goals = search.step_goals
	var $seen = search.seen
	var $deepest = search.deepest
	var $steps = search.steps
	var $next = []
	for node in search.frontier {
		if collect {
			$activity = { ..$activity, expanded: $activity.expanded + 1 }
		}
		var $moved = Bool.False
		var $out = []
		enabled = (machine.enabled)(node.state)
		if collect {
			# A display name identifies an event in the matrix. Count it once
			# per source state even when several parameterized events share it.
			var $names = Set.empty()
			for event in enabled {
				name = show_event(event)
				if !$names.contains(name) {
					$activity = record_enabled($activity, name)
					$names = $names.insert(name)
				}
			}
		}
		for event in enabled {
			after = (machine.step)(node.state, event)
			$steps = $steps + 1
			after_key = key(after)
			if !$moved and after_key != node.key {
				$moved = Bool.True
			}
			new = !$seen.contains(after_key)
			if collect {
				if after_key == node.key {
					$self_loops = $self_loops + 1
				} else if !new {
					$revisited = $revisited + 1
				}
				$activity = record_transition($activity, node, after, after_key, new, $seen.len(), show_state, show_event(event), search.level + 1)
			}
			look = new or every
			step = { before: node.state, event, after }
			state_broken = if (look) first_broken(rules.always, after) else Fine
			either_broken = match state_broken {
				Fine => first_broken(rules.step_always, step)
				Broken(rule) => Broken(rule)
			}
			match either_broken {
				Broken(rule) => {
					blamed = match options.blame {
						FirstRule => [rule]
						EveryRule => every_broken(rules.always, after).concat(every_broken(rules.step_always, step))
					}
					return {
						activity: $activity,
						revisited: $revisited,
						self_loops: $self_loops,
						deadlocks: $deadlocks,
						next_count: $next.len() + (
							if new {
								1
							} else {
								0
							}
						),
						result: Done({
							verdict: Violated({ rule, trace: node.trace.append(event) }),
							states: if (new) $seen.len() + 1 else $seen.len(),
							depth: search.level + 1,
							steps: $steps,
							blamed,
							reached: witnesses($found, count),
							unreached: waiting($state_goals, $step_goals),
						}),
					}
				}
				Fine => {}
			}
			state_hits = if look {
				(
					if collect {
						rules.goals
					} else {
						$state_goals
					}
				).keep_if(|wanted| (wanted.test)(after))
			} else {
				[]
			}
			step_hits = (
				if collect {
					rules.step_goals
				} else {
					$step_goals
				}
			).keep_if(|wanted| (wanted.test)(step))
			if collect {
				hits = state_hits.map(|met| (met.id, met.name)).concat(step_hits.map(|met| (met.id, met.name)))
				$activity = record_goal_hits($activity, show_event(event), hits)
			}
			if !state_hits.is_empty() {
				hit_ids = state_hits.map(|met| met.id)
				trace = node.trace.append(event)
				$found = $found.concat($state_goals.keep_if(|met| hit_ids.contains(met.id)).map(|met| { id: met.id, rule: met.name, trace }))
				$state_goals = $state_goals.drop_if(|met| hit_ids.contains(met.id))
			}
			if !step_hits.is_empty() {
				hit_ids = step_hits.map(|met| met.id)
				trace = node.trace.append(event)
				$found = $found.concat($step_goals.keep_if(|met| hit_ids.contains(met.id)).map(|met| { id: met.id, rule: met.name, trace }))
				$step_goals = $step_goals.drop_if(|met| hit_ids.contains(met.id))
			}
			if tracking {
				if new {
					$out = $out.append($graph.len())
					$index = $index.insert(after_key, $graph.len())
					$graph = $graph.append({ trace: node.trace.append(event), next: [], stepped: Bool.False, meets: rules.reachable.map(|wanted| (wanted.test)(after)) })
				} else {
					$out = $out.append($index.get(after_key) ?? 0)
				}
			}
			if new {
				id = $seen.len()
				$seen = $seen.insert(after_key)
				$next = $next.append({ state: after, key: after_key, id, trace: node.trace.append(event) })
				$deepest = search.level + 1
			}
		}
		if tracking {
			at = $index.get(node.key) ?? 0
			match $graph.get(at) {
				Ok(stepped_from) => {
					$graph = $graph.set(at, { ..stepped_from, next: $out, stepped: Bool.True }) ?? $graph
				}
				Err(_) => {}
			}
		}
		if collect and !$moved and $activity.small {
			$activity = { ..$activity, resting: $activity.resting.insert(node.id) }
		}
		if rests and !$moved {
			match first_broken(rules.rest, node.state) {
				Broken(rule) => {
					$deadlocks = $deadlocks + 1
					blamed = match options.blame {
						FirstRule => [rule]
						EveryRule => every_broken(rules.rest, node.state)
					}
					return {
						activity: $activity,
						revisited: $revisited,
						self_loops: $self_loops,
						deadlocks: $deadlocks,
						next_count: $next.len(),
						result: Done({
							verdict: Deadlock({ rule, trace: node.trace }),
							states: $seen.len(),
							depth: $deepest,
							steps: $steps,
							blamed,
							reached: witnesses($found, count),
							unreached: waiting($state_goals, $step_goals),
						}),
					}
				}
				Fine => {}
			}
		}
	}
	{
		activity: $activity,
		revisited: $revisited,
		self_loops: $self_loops,
		deadlocks: $deadlocks,
		next_count: $next.len(),
		result: More({
			rules,
			index: $index,
			graph: $graph,
			found: $found,
			state_goals: $state_goals,
			step_goals: $step_goals,
			seen: $seen,
			frontier: $next,
			level: search.level + 1,
			deepest: $deepest,
			steps: $steps,
		}),
	}
}

finish_search : Model.Machine(state, event), Model.Options(state, key), SearchState(state, event, key) -> Model.Report(event)
finish_search = |machine, options, search| {
	rules = search.rules
	tracking = !rules.reachable.is_empty()
	extent = if (search.frontier.is_empty()) Exhausted else Bounded
	unreached = waiting(search.state_goals, search.step_goals)
	strands = if (tracking) stranded(search.graph, rules.reachable) else []
	verdict = match strands.first() {
		Ok(strand) => Stranded(strand)
		Err(_) => match unreached.first() {
			Ok(rule) => Unreached({ rule, extent })
			Err(_) => Holds(extent)
		}
	}
	blamed = match (strands.first(), options.blame) {
		(Ok(strand), FirstRule) => [strand.rule]
		(Ok(_), EveryRule) => strands.map(|strand| strand.rule)
		(Err(_), _) => []
	}
	{ verdict, states: search.seen.len(), depth: search.deepest, steps: search.steps, blamed, reached: witnesses(search.found, machine.rules.len()), unreached }
}

Activity(key) : {
	expanded : U64,
	events : Dict(Str, EventCoverage),
	goal_hits : Dict(U64, U64),
	small : Bool,
	ids : Dict(key, U64),
	states : List({ label : Str, depth : U64 }),
	resting : Set(U64),
	edges : Dict(Edge, U64),
}

EventCoverage : { enabled : U64, taken : U64, self_loops : U64, goals : Set(Str) }

Edge : (U64, U64, Str)

empty_activity : {} -> Activity(key)
empty_activity = |{}| {
	expanded: 0,
	events: Dict.empty(),
	goal_hits: Dict.empty(),
	small: Bool.True,
	ids: Dict.empty(),
	states: [],
	resting: Set.empty(),
	edges: Dict.empty(),
}

empty_event : EventCoverage
empty_event = { enabled: 0, taken: 0, self_loops: 0, goals: Set.empty() }

record_enabled : Activity(key), Str -> Activity(key)
record_enabled = |activity, name| {
	previous = activity.events.get(name) ?? empty_event
	{ ..activity, events: activity.events.insert(name, { ..previous, enabled: previous.enabled + 1 }) }
}

record_transition : Activity(key), SearchNode(state, event, key), state, key, Bool, U64, (state -> Str), Str, U64 -> Activity(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
record_transition = |activity, node, after, after_key, new, next_id, show_state, name, next_depth| {
	previous = activity.events.get(name) ?? empty_event
	loops = previous.self_loops + (
		if after_key == node.key {
			1
		} else {
			0
		}
	)
	events = activity.events.insert(name, { ..previous, taken: previous.taken + 1, self_loops: loops })
	if !activity.small {
		return { ..activity, events }
	}
	if new and next_id >= 40 {
		return { ..empty_activity({}), expanded: activity.expanded, events, goal_hits: activity.goal_hits, small: Bool.False }
	}
	ids = if new {
		activity.ids.insert(after_key, next_id)
	} else {
		activity.ids
	}
	states = if new {
		activity.states.append({ label: show_state(after), depth: next_depth })
	} else {
		activity.states
	}
	to = ids.get(after_key) ?? 0
	edge = (node.id, to, name)
	edges = activity.edges.insert(edge, (activity.edges.get(edge) ?? 0) + 1)
	{ ..activity, events, ids, states, edges }
}

record_goal_hits : Activity(key), Str, List((U64, Str)) -> Activity(key)
record_goal_hits = |activity, name, hits| {
	if hits.is_empty() {
		return activity
	}
	previous = activity.events.get(name) ?? empty_event
	var $goals = previous.goals
	var $counts = activity.goal_hits
	for (id, goal) in hits {
		$goals = $goals.insert(goal)
		$counts = $counts.insert(id, ($counts.get(id) ?? 0) + 1)
	}
	{ ..activity, events: activity.events.insert(name, { ..previous, goals: $goals }), goal_hits: $counts }
}

no_fields : state -> List({ key : Str, value : Str })
no_fields = |_| []

explore_report! : Model.ExploreTarget(state, event, key) => U8
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
explore_report! = |config| {
	machine = config.machine
	options = config.options
	init_activity = empty_activity({})
	var $search = match seed_search(machine, options) {
		Ok(search) => search
		Err(report) => {
			frontier_row!(0, 1, 0, 0, 0)
			return report_search!(config, report, init_activity, "null")
		}
	}
	var $initial_hits = Dict.empty()
	for goal in $search.found {
		$initial_hits = $initial_hits.insert(goal.id, 1)
	}
	var $activity = {
		..init_activity,
		ids: Dict.empty().insert((options.key)(machine.init), 0),
		states: [{ label: (config.show_state)(machine.init), depth: 0 }],
		goal_hits: $initial_hits,
	}
	while $search.level < options.depth and !$search.frontier.is_empty() {
		level = $search.level
		count = $search.frontier.len()
		advanced = advance_search(machine, options, $search, $activity, Bool.True, config.show_state, config.show_event)
		$activity = advanced.activity
		frontier_row!(level, count, advanced.revisited, advanced.self_loops, advanced.deadlocks)
		match advanced.result {
			More(next) => {
				$search = next
			}
			Done(report) => {
				if advanced.next_count > 0 {
					frontier_row!(level + 1, advanced.next_count, 0, 0, 0)
				}
				return report_search!(config, report, $activity, "null")
			}
		}
	}
	if !$search.frontier.is_empty() {
		frontier_row!($search.level, $search.frontier.len(), 0, 0, 0)
	}
	extent = if $search.frontier.is_empty() {
		"Exhausted"
	} else {
		"Bounded"
	}
	report_search!(config, finish_search(machine, options, $search), $activity, Telemetry.string(extent))
}

frontier_row! : U64, U64, U64, U64, U64 => {}
frontier_row! = |depth, count, revisited, self_loops, deadlocks| Telemetry.row!(
	2,
	[
		("depth", depth.to_str()),
		("new_states", count.to_str()),
		("revisited_transitions", revisited.to_str()),
		("self_loops", self_loops.to_str()),
		("deadlocks", deadlocks.to_str()),
	],
)

report_search! : Model.ExploreTarget(state, event, key), Model.Report(event), Activity(key), Str => U8
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
report_search! = |config, report, activity, extent| {
	(verdict, status, failure) = match report.verdict {
		Holds(Exhausted) => ("Holds", 0, NoFailure)
		Holds(Bounded) => ("Holds", 4, NoFailure)
		Unreached(_) => ("Unreached", 1, NoFailure)
		Violated(issue) => ("Violated", 2, Failure(issue))
		Deadlock(issue) => ("Deadlock", 2, Failure(issue))
		Stranded(issue) => ("Stranded", 2, Failure(issue))
	}
	Telemetry.row!(
		1,
		[
			("mode", Telemetry.string("bfs_search")),
			("verdict", Telemetry.string(verdict)),
			("extent", extent),
			("depth_limit", Telemetry.unsigned(config.options.depth)),
			("max_depth_reached", report.depth.to_str()),
			("total_states", report.states.to_str()),
			("total_steps", report.steps.to_str()),
			("verify_mode", Telemetry.string(Str.inspect(config.options.verify))),
			("blame_mode", Telemetry.string(Str.inspect(config.options.blame))),
			("paired_target_name", Telemetry.string(config.paired_target_name)),
		],
	)
	report_rules!(config, report, failure, verdict, activity.goal_hits)
	report_events!(config.show_event, config.events, activity, failure)
	if activity.small {
		report_edges!(config, activity, failure, verdict == "Stranded")
	}
	status
}

Failure(event) : [NoFailure, Failure({ rule : Str, trace : List(event) })]

report_rules! : Model.ExploreTarget(state, event, key), Model.Report(event), Failure(event), Str, Dict(U64, U64) => {}
report_rules! = |config, report, failure, result, goal_hits| {
	match failure {
		Failure({ rule, trace }) => report_trace!(config, 1, rule, "counterexample", trace, report.blamed)
		NoFailure => {}
	}
	var $id = 2
	for met in report.reached {
		report_trace!(config, $id, met.rule, "goal_witness", met.trace, [met.rule])
		$id = $id + 1
	}
	var $rule_index = 0
	var $trace_index = 2.U64
	for rule in config.machine.rules {
		(kind, name, goal) = match rule {
			Always(label, _) => ("always", label, Bool.False)
			StepAlways(label, _) => ("step_always", label, Bool.False)
			AtRest(label, _) => ("at_rest", label, Bool.False)
			AlwaysReachable(label, _) => ("always_reachable", label, Bool.False)
			Sometimes(label, _) => ("sometimes", label, Bool.True)
			StepSometimes(label, _) => ("step_sometimes", label, Bool.True)
		}
		blamed = report.blamed.contains(name)
		(primary, failed) = match failure {
			Failure(issue) => (issue.rule == name, Bool.True)
			NoFailure => (Bool.False, Bool.False)
		}
		count = goal_hits.get($rule_index) ?? 0
		(verdict, hit_count, trace_id) = if goal {
			if count > 0 {
				witness_id = $trace_index
				$trace_index = $trace_index + 1
				("reached", count.to_str(), witness_id.to_str())
			} else {
				("unreached", "0", "null")
			}
		} else if blamed {
			(
				if result == "Stranded" {
					"stranded"
				} else {
					"violated"
				},
				"1",
				if primary {
					"1"
				} else {
					"null"
				},
			)
		} else if failed {
			("unchecked", "null", "null")
		} else {
			("held", "null", "null")
		}
		Telemetry.row!(
			3,
			[
				("name", Telemetry.string(name)),
				("rule_kind", Telemetry.string(kind)),
				("verdict", Telemetry.string(verdict)),
				("hit_count", hit_count),
				("blamed", Telemetry.boolean(blamed)),
				("shortest_trace_id", trace_id),
			],
		)
		$rule_index = $rule_index + 1
	}
}

report_events! : (event -> Str), List(event), Activity(key), Failure(event) => {}
report_events! = |show_event, events, activity, failure| {
	var $seen = Set.empty()
	for name in events.map(show_event).concat(activity.events.keys()) {
		if !$seen.contains(name) {
			$seen = $seen.insert(name)
			totals = activity.events.get(name) ?? empty_event
			goals = totals.goals.to_list()
			failed = match failure {
				Failure(issue) => if ends_with_event(issue.trace, show_event, name) {
					[issue.rule]
				} else {
					[]
				}
				NoFailure => []
			}
			Telemetry.row!(
				4,
				[
					("event_name", Telemetry.string(name)),
					("times_enabled", totals.enabled.to_str()),
					("times_taken", totals.taken.to_str()),
					("times_disabled", (activity.expanded - totals.enabled).to_str()),
					("self_loops", totals.self_loops.to_str()),
					("rules_violated_json", json_words(failed)),
					("rules_reached_json", json_words(goals)),
				],
			)
		}
	}
}

ends_with_event : List(event), (event -> Str), Str -> Bool
ends_with_event = |trace, show_event, name| match trace.last() {
	Ok(event) => show_event(event) == name
	Err(_) => Bool.False
}

report_trace! : Model.ExploreTarget(state, event, key), U64, Str, Str, List(event), List(Str) => {}
report_trace! = |config, trace_id, rule, purpose, trace, triggered| {
	machine = config.machine
	var $before = machine.init
	var $step_idx = 0
	empty = if trace.is_empty() {
		triggered
	} else {
		[]
	}
	trace_row!(config, trace_id, rule, purpose, $step_idx, "null", $before, $before, empty)
	for event in trace {
		$step_idx = $step_idx + 1
		after = (machine.step)($before, event)
		hits = if $step_idx == trace.len() {
			triggered
		} else {
			[]
		}
		trace_row!(config, trace_id, rule, purpose, $step_idx, Telemetry.string((config.show_event)(event)), $before, after, hits)
		$before = after
	}
}

trace_row! : Model.ExploreTarget(state, event, key), U64, Str, Str, U64, Str, state, state, List(Str) => {}
trace_row! = |config, trace_id, rule, purpose, index, event, before, after, triggered| {
	before_fields = (config.state_fields)(before)
	after_fields = (config.state_fields)(after)
	# A failure in init can occur before the machine's enabled callback ever runs.
	enabled = if index == 0 and !triggered.is_empty() {
		[]
	} else {
		(config.machine.enabled)(before).map(config.show_event)
	}
	disabled = config.events.map(config.show_event).drop_if(|name| enabled.contains(name))
	Telemetry.row!(
		5,
		[
			("trace_id", trace_id.to_str()),
			("trace_purpose", Telemetry.string(purpose)),
			("rule_name", Telemetry.string(rule)),
			("step_idx", index.to_str()),
			("event_name", event),
			("state_before_json", state_json((config.show_state)(before), before_fields)),
			("state_after_json", state_json((config.show_state)(after), after_fields)),
			("diff_json", state_diff(before_fields, after_fields)),
			("enabled_events_json", json_words(enabled)),
			("disabled_events_json", json_words(disabled)),
			("rules_triggered_json", json_words(triggered)),
		],
	)
}

Field : { key : Str, value : Str }

state_json : Str, List(Field) -> Str
state_json = |summary, fields| Telemetry.string(
	Telemetry.object([
		("summary", Telemetry.string(summary)),
		("fields", Telemetry.object(fields.map(|{ key, value }| (key, Telemetry.string(value))))),
	]),
)

state_diff : List(Field), List(Field) -> Str
state_diff = |before, after| {
	var $changes = []
	for field in before {
		match after.find_first(|next| next.key == field.key) {
			Ok(next) => {
				if next.value != field.value {
					$changes = $changes.append((field.key, Telemetry.array([Telemetry.string(field.value), Telemetry.string(next.value)])))
				}
			}
			Err(_) => {
				$changes = $changes.append((field.key, Telemetry.array([Telemetry.string(field.value), "null"])))
			}
		}
	}
	for field in after {
		if !before.any(|previous| previous.key == field.key) {
			$changes = $changes.append((field.key, Telemetry.array(["null", Telemetry.string(field.value)])))
		}
	}
	Telemetry.string(Telemetry.object($changes))
}

json_words : List(Str) -> Str
json_words = |words| Telemetry.string(Telemetry.array(words.map(Telemetry.string)))

report_edges! : Model.ExploreTarget(state, event, key), Activity(key), Failure(event), Bool => {}
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
report_edges! = |config, activity, failure, is_stranded| {
	var $before = config.machine.init
	var $path = Set.empty()
	path_trace = match failure {
		Failure(issue) => issue.trace
		NoFailure => []
	}
	key = config.options.key
	for event in path_trace {
		after = (config.machine.step)($before, event)
		from = activity.ids.get(key($before)) ?? 0
		to = activity.ids.get(key(after)) ?? 0
		$path = $path.insert((from, to, (config.show_event)(event)))
		$before = after
	}
	edges = activity.edges.keys()
	component = if is_stranded {
		at = activity.ids.get(key($before)) ?? 0
		incoming = reachable_ids(at, edges.map(|(from, to, _)| (to, from)))
		forward = reachable_ids(at, edges.map(|(from, to, _)| (from, to)))
		incoming.to_list().keep_if(|id| forward.contains(id))
	} else {
		[]
	}
	for (from, to, name) in edges {
		source = activity.states.get(from) ?? { label: "", depth: 0 }
		destination = activity.states.get(to) ?? { label: "", depth: 0 }
		Telemetry.row!(
			6,
			[
				("from_state_id", Telemetry.string(from.to_str())),
				("from_label", Telemetry.string(source.label)),
				("from_depth", source.depth.to_str()),
				("to_state_id", Telemetry.string(to.to_str())),
				("to_label", Telemetry.string(destination.label)),
				("to_depth", destination.depth.to_str()),
				("event_name", Telemetry.string(name)),
				("transition_count", (activity.edges.get((from, to, name)) ?? 0).to_str()),
				("is_init", Telemetry.boolean(from == 0)),
				("is_at_rest", Telemetry.boolean(activity.resting.contains(to))),
				("is_stranded_scc", Telemetry.boolean(component.contains(to))),
				("on_counterexample", Telemetry.boolean($path.contains((from, to, name)))),
			],
		)
	}
}

reachable_ids : U64, List((U64, U64)) -> Set(U64)
reachable_ids = |start, edges| {
	var $visited = Set.empty().insert(start)
	var $pending = [start]
	while !$pending.is_empty() {
		current = $pending.last() ?? start
		$pending = $pending.drop_last(1)
		for (from, to) in edges {
			if from == current and !$visited.contains(to) {
				$visited = $visited.insert(to)
				$pending = $pending.append(to)
			}
		}
	}
	$visited
}

step_report : Model.Machine(state, event), state -> { verdict : Model.StepVerdict(event), steps : U64 }
	where [state.is_eq : state, state -> Bool]
step_report = |machine, state| {
	rules = sorted(machine.rules)
	match first_broken(rules.always, state) {
		Broken(rule) => {
			return {
				verdict: Outside({ rule: rule }),
				steps: 0,
			}
		}
		Fine => {}
	}
	options = (machine.enabled)(state)
	var $moved = Bool.False
	var $reached = reached(rules.goals, state, [])
	var $steps = 0
	for event in options {
		$steps = $steps + 1
		next = (machine.step)(state, event)
		step = { before: state, event, after: next }
		either_broken = match first_broken(rules.always, next) {
			Fine => first_broken(rules.step_always, step)
			Broken(rule) => Broken(rule)
		}
		match either_broken {
			Broken(rule) => {
				return { verdict: Broken({ rule, event }), steps: $steps }
			}
			Fine => {}
		}
		$reached = reached(rules.step_goals, step, reached(rules.goals, next, $reached))
		if !$moved and next != state {
			$moved = Bool.True
		}
	}
	if !$moved {
		match first_broken(rules.rest, state) {
			Broken(rule) => {
				return {
					verdict: Stuck({ rule: rule }),
					steps: $steps,
				}
			}
			Fine => {}
		}
	}
	{ verdict: Preserved({ events: $steps, reached: $reached }), steps: $steps }
}

## Pack the mode and path length into the hosted event tag. An empty payload
## avoids allocations in the per-input fuzz loop.
fuzz_coverage! : [Walk, Apply, Step, Outside], U64 => {}
fuzz_coverage! = |mode, steps| {
	kind : U32
	kind = match mode {
		Walk => 24
		Apply => 25
		Step => 26
		Outside => 27
	}
	length = U64.min(steps, 16_777_215).to_u32_wrap()
	Telemetry.emit!(length.shl_wrap(8).bitwise_or(kind), [])
}

## Keep an input that broke no rule, and tell the runner which goals it met.
kept! : List(Str) => Fuzz.Outcome
kept! = |met| {
	for goal in met {
		Star.mark!(goal)
	}
	Fuzz.keep
}

## What `check` remembers a state by: all of it.
itself : state -> state
itself = |state| state

## A rule as the engines hold it: its place in the machine's list, its name
## and its test. What it is about, and what it demands, is told by the list
## it was sorted into.
Held(subject) : { id : U64, name : Str, test : subject -> Bool }

## A machine's rules, sorted by kind.
Sorted(state, event) : {
	always : List(Held(state)),
	goals : List(Held(state)),
	rest : List(Held(state)),
	reachable : List(Held(state)),
	step_always : List(Held(Model.Transition(state, event))),
	step_goals : List(Held(Model.Transition(state, event))),
}

sorted : List(Model.Rule(state, event, Bool)) -> Sorted(state, event)
sorted = |rules| {
	var $always = []
	var $goals = []
	var $rest = []
	var $reachable = []
	var $step_always = []
	var $step_goals = []
	var $id = 0
	for rule in rules {
		match rule {
			Always(name, test) => {
				$always = $always.append({ id: $id, name, test })
			}
			Sometimes(name, test) => {
				$goals = $goals.append({ id: $id, name, test })
			}
			AtRest(name, test) => {
				$rest = $rest.append({ id: $id, name, test })
			}
			AlwaysReachable(name, test) => {
				$reachable = $reachable.append({ id: $id, name, test })
			}
			StepAlways(name, test) => {
				$step_always = $step_always.append({ id: $id, name, test })
			}
			StepSometimes(name, test) => {
				$step_goals = $step_goals.append({ id: $id, name, test })
			}
		}
		$id = $id + 1
	}
	{ always: $always, goals: $goals, rest: $rest, reachable: $reachable, step_always: $step_always, step_goals: $step_goals }
}

## A state a search visited, as an `always_reachable` rule needs it: how it
## was first reached, where its steps lead, whether it was stepped from, and
## which of the rules' targets it satisfies.
Visited(event) : { trace : List(event), next : List(U64), stepped : Bool, meets : List(Bool) }

## For each `always_reachable` rule, in order, a shortest trace to a state
## from which none of its targets can be reached. A state not stepped from
## counts as one that can, so every answer is final. The states are in the
## order the search met them, nearest first, so the first stranded one has
## a shortest trace.
stranded : List(Visited(event)), List(Held(state)) -> List({ rule : Str, trace : List(event) })
stranded = |graph, rules| {
	var $before = graph.map(|_| [])
	var $from = 0
	for visited in graph {
		for to in visited.next {
			$before = $before.set(to, ($before.get(to) ?? []).append($from)) ?? $before
		}
		$from = $from + 1
	}
	var $strands = []
	var $place = 0
	for rule in rules {
		var $can = graph.map(|visited| !visited.stepped or (visited.meets.get($place) ?? Bool.True))
		var $work = []
		var $at = 0
		for can in $can {
			if can {
				$work = $work.append($at)
			}
			$at = $at + 1
		}
		while !$work.is_empty() {
			to = $work.last() ?? 0
			$work = $work.drop_last(1)
			for from in $before.get(to) ?? [] {
				if !($can.get(from) ?? Bool.True) {
					$can = $can.set(from, Bool.True) ?? $can
					$work = $work.append(from)
				}
			}
		}
		match $can.find_first_index(|can| !can) {
			Ok(at) => {
				$strands = $strands.append({ rule: rule.name, trace: graph.get(at).map_ok(|visited| visited.trace) ?? [] })
			}
			Err(_) => {}
		}
		$place = $place + 1
	}
	$strands
}

## The first of these rules that this state, or this step, fails.
first_broken : List(Held(subject)), subject -> [Fine, Broken(Str)]
first_broken = |rules, subject| {
	for rule in rules {
		if !(rule.test)(subject) {
			return Broken(rule.name)
		}
	}
	Fine
}

## Every one of these rules that this state, or this step, fails.
every_broken : List(Held(subject)), subject -> List(Str)
every_broken = |rules, subject| {
	var $broken = []
	for rule in rules {
		if !(rule.test)(subject) {
			$broken = $broken.append(rule.name)
		}
	}
	$broken
}

## Rule names as they read in a sentence: quoted, with commas between.
quoted : List(Str) -> Str
quoted = |rules| Str.join_with(rules.map(|rule| "\"${rule}\""), ", ")

## The names of these goals, about states and about steps, in the order
## their rules were written. Each list is already in that order, so this
## merges the two by their places in the machine's list.
waiting : List(Held(state)), List(Held(step)) -> List(Str)
waiting = |state_goals, step_goals| {
	var $names = []
	var $state_at = 0
	var $step_at = 0
	while $state_at < state_goals.len() or $step_at < step_goals.len() {
		match (state_goals.get($state_at), step_goals.get($step_at)) {
			(Ok(about_state), Ok(about_step)) if about_state.id > about_step.id => {
				$names = $names.append(about_step.name)
				$step_at = $step_at + 1
			}
			(Ok(about_state), _) => {
				$names = $names.append(about_state.name)
				$state_at = $state_at + 1
			}
			(Err(_), Ok(about_step)) => {
				$names = $names.append(about_step.name)
				$step_at = $step_at + 1
			}
			(Err(_), Err(_)) => {
				break
			}
		}
	}
	$names
}

## The goals met, in the order their rules were written.
witnesses : List({ id : U64, rule : Str, trace : List(event) }), U64 -> List({ rule : Str, trace : List(event) })
witnesses = |found, count| {
	var $met = []
	for id in 0..<count {
		match found.find_first(|met| met.id == id) {
			Ok(met) => {
				$met = $met.append({ rule: met.rule, trace: met.trace })
			}
			Err(_) => {}
		}
	}
	$met
}

## Add the goals this state, or this step, meets to the names already
## reached. One plain loop: the list functions here cost a fuzz target many
## times as long to compile, and bought no speed.
reached : List(Held(subject)), subject, List(Str) -> List(Str)
reached = |wanted_goals, subject, seen| {
	var $seen = seen
	for wanted in wanted_goals {
		if !$seen.contains(wanted.name) and (wanted.test)(subject) {
			$seen = $seen.append(wanted.name)
		}
	}
	$seen
}

## Is this state at rest: can nothing happen, or nothing that changes it?
resting : Model.Machine(state, event), state -> Bool
	where [state.is_eq : state, state -> Bool]
resting = |machine, state| (machine.enabled)(state).all(|event| (machine.step)(state, event) == state)

## The bytes that make `walk` take exactly this trace, or the index of the
## first event that is not enabled (or is beyond the 256 a byte can choose).
walk_bytes : Model.Machine(state, event), List(event) -> Try(List(U8), [Disabled({ at : U64 })])
	where [event.is_eq : event, event -> Bool]
walk_bytes = |machine, trace| {
	var $state = machine.init
	var $bytes = []
	for event in trace {
		match position((machine.enabled)($state), event) {
			Ok(index) if index < 256 => {
				$bytes = $bytes.append(index.to_u8_wrap())
			}
			_ => {
				return Err(Disabled({ at: $bytes.len() }))
			}
		}
		$state = (machine.step)($state, event)
	}
	Ok($bytes)
}

position : List(item), item -> Try(U64, [NotFound])
	where [item.is_eq : item, item -> Bool]
position = |items, wanted| {
	var $index = 0
	for item in items {
		if item == wanted {
			return Ok($index)
		}
		$index = $index + 1
	}
	Err(NotFound)
}

## What `drive` found along one path. `refused` is the index of a choice that
## `choose` would not take, which ends the path.
Path(state, event) : {
	trace : List(event),
	state : state,
	reached : List(Str),
	disabled : List(U64),
	verdict : [Completed, Violated({ rule : Str }), Deadlock({ rule : Str })],
	refused : [Nothing, At(U64)],
}

## A path as `walk` and `replay` report it.
strict : Path(state, event) -> Model.Run(state, event)
strict = |path| {
	trace: path.trace,
	state: path.state,
	reached: path.reached,
	verdict: match path.refused {
		At(at) => Disabled({ at: at })
		Nothing => match path.verdict {
			Completed => Completed
			Violated(found) => Violated(found)
			Deadlock(found) => Deadlock(found)
		}
	},
}

## The loop behind `walk`, `replay`, `apply` and the fuzz targets. `choose`
## turns the state and the next choice into the event to take, and says
## whether that event was among the enabled ones. It asks `enabled` only if
## it needs to, so a path that is applied as it comes costs nothing there.
drive : Model.Machine(state, event), List(choice), (state, choice, U64 -> [Take({ event : event, listed : Bool }), Stop, Refuse(U64)]) -> Path(state, event)
	where [state.is_eq : state, state -> Bool]
drive = |machine, choices, choose| {
	rules = sorted(machine.rules)
	var $state = machine.init
	var $trace = []
	var $disabled = []
	var $reached = reached(rules.goals, $state, [])
	match first_broken(rules.always, $state) {
		Broken(rule) => {
			return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Violated({ rule: rule }), refused: Nothing }
		}
		Fine => {}
	}
	for choice in choices {
		match choose($state, choice, $trace.len()) {
			Take({ event, listed }) => {
				if !listed {
					$disabled = $disabled.append($trace.len())
				}
				step = { before: $state, event, after: (machine.step)($state, event) }
				$state = step.after
				$trace = $trace.append(event)
				state_broken = first_broken(rules.always, $state)
				either_broken = match state_broken {
					Fine => first_broken(rules.step_always, step)
					Broken(rule) => Broken(rule)
				}
				match either_broken {
					Broken(rule) => {
						return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Violated({ rule: rule }), refused: Nothing }
					}
					Fine => {}
				}
				$reached = reached(rules.step_goals, step, reached(rules.goals, $state, $reached))
			}
			Refuse(at) => {
				return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Completed, refused: At(at) }
			}
			Stop => {
				break
			}
		}
	}
	# A stuck state can never be left, so if the path entered one it ended there.
	if !rules.rest.is_empty() and resting(machine, $state) {
		match first_broken(rules.rest, $state) {
			Broken(rule) => {
				return { trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Deadlock({ rule: rule }), refused: Nothing }
			}
			Fine => {}
		}
	}
	{ trace: $trace, state: $state, reached: $reached, disabled: $disabled, verdict: Completed, refused: Nothing }
}

# ---------------------------------------------------------------------------
# The toolbox checked against a machine small enough to work out by hand: a
# counter that may go up to `top`, and a rule that says it stays below `limit`.
# ---------------------------------------------------------------------------

counter : U64, U64 -> Model.Machine(U64, [Up, Down])
counter = |top, limit| {
	init: 0,
	enabled: |n| if (n == 0) [Up] else if (n == top) [Down] else [Up, Down],
	step: |n, event| match event {
		Up => n + 1
		Down => n - 1
	},
	rules: [Model.always("stays below the limit", |n| n < limit), Model.sometimes("reaches three", |n| n == 3)],
}

expect Model.check(counter(3, 4), { depth: 10 }) == { verdict: Holds(Exhausted), states: 4, depth: 3 }
expect Model.check(counter(9, 10), { depth: 5 }) == { verdict: Holds(Bounded), states: 6, depth: 5 }
expect Model.check(counter(9, 5), { depth: 10 }) == { verdict: Violated({ rule: "stays below the limit", trace: [Up, Up, Up, Up, Up] }), states: 6, depth: 5 }
expect Model.check(counter(2, 4), { depth: 10 }) == { verdict: Unreached({ rule: "reaches three", extent: Exhausted }), states: 3, depth: 2 }
expect Model.check(counter(9, 10), { depth: 2 }) == { verdict: Unreached({ rule: "reaches three", extent: Bounded }), states: 3, depth: 2 }
expect Model.check(counter(9, 0), { depth: 10 }) == { verdict: Violated({ rule: "stays below the limit", trace: [] }), states: 1, depth: 0 }

# A depth that is exactly the distance of the farthest state is still
# `Bounded`: all four states were visited, and the last was not stepped from.
expect Model.check(counter(3, 4), { depth: 3 }) == { verdict: Holds(Bounded), states: 4, depth: 3 }
expect Model.check(counter(3, 4), { depth: 4 }) == { verdict: Holds(Exhausted), states: 4, depth: 3 }
expect Model.check(counter(3, 4), { depth: 0 }) == { verdict: Unreached({ rule: "reaches three", extent: Bounded }), states: 1, depth: 0 }

# Byte 0 picks the first enabled event, byte 1 the second.
expect Model.walk(counter(9, 10), [0, 0, 1, 0]) == { trace: [Up, Up, Down, Up], state: 2, reached: [], verdict: Completed }
expect Model.walk(counter(9, 2), [0, 0, 0, 0]) == { trace: [Up, Up], state: 2, reached: [], verdict: Violated({ rule: "stays below the limit" }) }
expect Model.walk(counter(9, 10), [0, 0, 0]).reached == ["reaches three"]

expect Model.replay(counter(9, 10), [Up, Up, Down]).verdict == Completed
expect Model.replay(counter(9, 10), [Up, Down, Down]) == { trace: [Up, Down], state: 0, reached: [], verdict: Disabled({ at: 2 }) }

# `walk_bytes` and `walk` are inverses on traces of enabled events.
expect walk_bytes(counter(9, 10), [Up, Up, Down, Up]) == Ok([0, 0, 1, 0])
expect walk_bytes(counter(9, 10), [Down]) == Err(Disabled({ at: 0 }))

# One step from anywhere: 3 is fine below a limit of 5, 4 steps over it, 7 is outside.
expect Model.step_from(counter(9, 5), 3) == Preserved({ events: 2, reached: ["reaches three"] })
expect Model.step_from(counter(9, 5), 4) == Broken({ rule: "stays below the limit", event: Up })
expect Model.step_from(counter(9, 5), 7) == Outside({ rule: "stays below the limit" })
expect step_report(counter(9, 5), 3).steps == 2
expect step_report(counter(9, 5), 4).steps == 1
expect step_report(counter(9, 5), 7).steps == 0

## A lift that jams when it reaches the top floor: every button still responds
## and nothing moves.
lift : Model.Machine(U64, [Up, Down])
lift = {
	init: 0,
	enabled: |_| [Up, Down],
	step: |floor, event| match event {
		Up => if (floor < 2) floor + 1 else floor
		Down => if (floor == 2 or floor == 0) floor else floor - 1
	},
	rules: [Model.at_rest("the lift never jams", |_| Bool.False)],
}

expect Model.check(lift, { depth: 10 }) == { verdict: Deadlock({ rule: "the lift never jams", trace: [Up, Up] }), states: 3, depth: 2 }
expect Model.walk(lift, [0, 1, 0, 0, 1, 1]).verdict == Deadlock({ rule: "the lift never jams" })
expect Model.walk(lift, [0, 1, 0]).verdict == Completed
expect Model.step_from(lift, 2) == Stuck({ rule: "the lift never jams" })
