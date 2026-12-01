import Fuzz
import Health
import Solve
import Star
import SymbolicModel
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
	## [`at_rest`](#Model.at_rest), [`always_reachable`](#Model.always_reachable)),
	## about eventual progress and fairness ([`eventually`](#Model.eventually),
	## [`leads_to`](#Model.leads_to), [`weakly_fair`](#Model.weakly_fair),
	## [`strongly_fair`](#Model.strongly_fair)), or about one step
	## ([`step_always`](#Model.step_always), [`step_sometimes`](#Model.step_sometimes)). Every
	## engine checks state and step rules, while only a search checks
	## `always_reachable`, liveness, and fairness rules.
	##
	## `truth` is what a rule's check returns. Every engine here takes rules
	## whose checks return `Bool`.
	Rule(state, event, truth) := [
		Always(Str, state -> truth),
		Sometimes(Str, state -> truth),
		AtRest(Str, state -> truth),
		AlwaysReachable(Str, state -> truth),
		Eventually(Str, state -> truth),
		LeadsTo(Str, state -> truth, state -> truth),
		WeaklyFair(Str, event -> truth),
		StronglyFair(Str, event -> truth),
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

	## A liveness rule: along every maximal fair run from `init`, some state
	## must satisfy `target`. A fair run that loops forever or halts without
	## meeting `target` is reported as `Unfulfilled` with a lasso (`stem` and
	## repeating `cycle`, or an empty `cycle` if the machine halted).
	##
	## Only a search checks this rule; single-path engines leave it alone.
	eventually : Str, (state -> truth) -> Rule(state, event, truth)
	eventually = |name, target| Eventually(name, target)

	## A response liveness rule (`trigger ~> response`): whenever a reachable
	## state satisfies `trigger`, every maximal fair continuation from that
	## state must reach a state satisfying `response`.
	##
	## Only a search checks this rule; single-path engines leave it alone.
	leads_to : Str, (state -> truth), (state -> truth) -> Rule(state, event, truth)
	leads_to = |name, trigger, response| LeadsTo(name, trigger, response)

	## A weak fairness assumption for liveness rules: if an event matching
	## `matches` stays continuously enabled along a cycle, it must eventually
	## be taken. Unfair cycles that starve it are ruled out as counterexamples.
	weakly_fair : Str, (event -> truth) -> Rule(state, event, truth)
	weakly_fair = |name, matches| WeaklyFair(name, matches)

	## A strong fairness assumption for liveness rules: if an event matching
	## `matches` is enabled infinitely often along a cycle, it must eventually
	## be taken. Unfair cycles that starve it are ruled out as counterexamples.
	strongly_fair : Str, (event -> truth) -> Rule(state, event, truth)
	strongly_fair = |name, matches| StronglyFair(name, matches)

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
	## - `Unfulfilled`: no safety, deadlock, or reachability rule failed, and a
	##   fair run along `stem` halts (`cycle == []`) or repeats `cycle` forever
	##   without fulfilling this `eventually` or `leads_to` rule.
	## - `Unreached`: no `always` rule failed, and no state visited or step
	##   taken satisfied this `sometimes` rule. When the extent is `Exhausted`
	##   none ever will.
	Verdict(event) : [
		Holds(Extent),
		Violated({ rule : Str, trace : List(event) }),
		Deadlock({ rule : Str, trace : List(event) }),
		Stranded({ rule : Str, trace : List(event) }),
		Unfulfilled({ rule : Str, stem : List(event), cycle : List(event) }),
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
		where [state.is_eq : state, state -> Bool, state.to_hash : state, Hasher -> Hasher, event.is_eq : event, event -> Bool]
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
	## - `max_states`: stop after reaching at least this many distinct states,
	##   checked between complete node expansions so `Bounded` never leaves
	##   partially-expanded states.
	## - `independent`: opt-in sleep-set partial-order reduction. Requires an
	##   injective `key`, symmetry, irreflexivity, and global commutativity with
	##   enabledness preservation on all reachable states. Automatically disabled
	##   when step rules, temporal/liveness rules, or `Fingerprint128` are used.
	## - `dedup`: `Exact` stores full keys in `seen`, while `Fingerprint128(fp)`
	##   stores 128-bit `(U64, U64)` fingerprints paired automatically with
	##   `verify: EveryStep`.
	Options(state, event, key) := {
		depth : U64,
		key : state -> key,
		verify : [NewStates, EveryStep] ?? NewStates,
		blame : [FirstRule, EveryRule] ?? FirstRule,
		max_states : U64 ?? U64.highest,
		independent : [None, Independent((event, event -> Bool))] ?? None,
		dedup : [Exact, Fingerprint128(key -> (U64, U64))] ?? Exact,
	}

	## Everything a search found.
	##
	## - `verdict`: as [`check`](#Model.check) gives it, naming the first problem.
	## - `states`: the distinct keys visited. `depth`: how many events the
	##   farthest of them is from `init` (for `Violated`, the length of the
	##   trace). `steps`: how many steps were taken and checked.
	## - `blamed`: the `always` or `at_rest` rules the offending state and step
	##   break, state rules first, or for `Stranded`/`Unfulfilled` the rules
	##   violated; see `blame` in [`Options`](#Model.Options). Empty unless the
	##   verdict is `Violated`, `Deadlock`, `Stranded` or `Unfulfilled`.
	## - `reached`: every goal that was met, in the order the rules are
	##   written, each with a shortest trace that meets it.
	## - `unreached`: every goal that was not met, not only the first. After
	##   `Violated` or `Deadlock` the search stopped early, so these two lists
	##   say only how far it had got.
	## - `bounded_reason`: `None` when `Exhausted` or stopped by a safety
	##   finding, `Depth` when stopped by `depth`, or `States` when stopped by
	##   `max_states`.
	Report(event) : {
		verdict : Verdict(event),
		states : U64,
		depth : U64,
		steps : U64,
		blamed : List(Str),
		reached : List({ rule : Str, trace : List(event) }),
		unreached : List(Str),
		bounded_reason : [None, Depth, States],
	}

	## The search behind [`check`](#Model.check), with the whole of what it found and a
	## say in how it runs: see [`Options`](#Model.Options) and [`Report`](#Model.Report).
	##
	## ```roc
	## report = Model.explore(machine, { depth: 100, key: |state| state.reference, verify: EveryStep })
	## ```
	##
	## The state needs no `==` and no hash of its own, only its key does.
	explore : Machine(state, event), Options(state, event, key) -> Report(event)
		where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	explore = |machine, options| {
		var $search = match seed_search(machine, options) {
			Ok(search) => search
			Err(report) => return report
		}
		while $search.level < options.depth and !$search.frontier.is_empty() and !$search.budget_stopped and dedup_len($search.seen) < options.max_states {
			advanced = advance_search(machine, options, $search, empty_activity(options.dedup), Bool.False, |_| "", |_| "")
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
		options : Options(state, event, key),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		events : List(event) ?? [],
		paired_target_name : Str ?? "",
	}

	## Search a model as a suite member, with coverage and the shortest witness
	## for each reached goal. A depth-limited pass is reported as bounded.
	explore_target : ExploreTarget(state, event, key) -> Target
		where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	explore_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || explore_report!(config),
	}).with_paired_target(config.paired_target_name)

	## Canonical multiset counts for symmetric finite-state actors (ordered by
	## `tag_index : a -> U64`, given `tag_count : U64`), returning a hashable
	## `List(U64)` of length `tag_count`.
	canonical_bag : List(a), U64, (a -> U64) -> List(U64)
	canonical_bag = |items, tag_count, tag_index| {
		var $counts = List.repeat(0, tag_count)
		for item in items {
			idx = tag_index(item)
			if idx >= tag_count {
				crash "Model.canonical_bag: tag_index (${idx.to_str()}) must be less than tag_count (${tag_count.to_str()})"
			}
			prev = $counts.get(idx) ?? 0
			$counts = $counts.set(idx, prev + 1) ?? $counts
		}
		$counts
	}

	## Canonical first-occurrence ID renumbering for lists of opaque actor or
	## key IDs (`0, 1, 2, ...`).
	renumber_ids : List(id) -> List(U64)
		where [id.is_eq : id, id -> Bool]
	renumber_ids = |ids| {
		var $seen = []
		var $out = []
		for id in ids {
			match position($seen, id) {
				Ok(idx) => {
					$out = $out.append(idx)
				}
				Err(NotFound) => {
					idx = $seen.len()
					$seen = $seen.append(id)
					$out = $out.append(idx)
				}
			}
		}
		$out
	}

	## Compute a deterministic 128-bit BLAKE3 fingerprint `(lo, hi)` of any
	## encodable key via `Fuzz.encode`. Keys containing `Dict` or `Set` must
	## canonicalize entry order before fingerprinting.
	blake3_fingerprint : key -> (U64, U64)
		where [key.Fuzz.Encodable]
	blake3_fingerprint = |value| {
		digest = Crypto.BLAKE3.hash(Fuzz.encode(value)).to_bytes()
		(read_le_u64(digest, 0), read_le_u64(digest, 8))
	}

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
		bounded_states = "The state budget stopped the search: ${states} states visited, ${steps} steps checked, and depth ${depth} incomplete."
		stopped = "The search stopped there (states visited: ${states}, steps checked: ${steps})."
		match report.verdict {
			Holds(Exhausted) => "Holds for every reachable state. ${exhausted} Goals reached: ${total} of ${total}."
			Holds(Bounded) => match report.bounded_reason {
				States => "Holds up to ${states} states visited (depth ${depth} incomplete), and nothing is known beyond that. ${bounded_states} Goals reached: ${total} of ${total}."
				_ => "Holds within ${depth} events of the start, and nothing is known beyond that. ${bounded} Goals reached: ${total} of ${total}."
			}
			Unreached({ rule: _, extent: Exhausted }) => "No rule fails in any reachable state, and ${missed} goals can never be reached: ${quoted(report.unreached)}. ${exhausted}"
			Unreached({ rule: _, extent: Bounded }) => match report.bounded_reason {
				States => "No rule fails in ${states} states visited (depth ${depth} incomplete), and ${missed} goals were not reached there: ${quoted(report.unreached)}. They may be reachable further on. ${bounded_states}"
				_ => "No rule fails within ${depth} events of the start, and ${missed} goals were not reached there: ${quoted(report.unreached)}. They may be reachable further on. ${bounded}"
			}
			Violated({ rule, trace }) => "Violated: \"${rule}\" fails at the end of a trace of length ${trace.len().to_str()}, and no shorter trace breaks an `always` rule. Rules broken there: ${quoted(report.blamed)}. ${stopped}"
			Deadlock({ rule, trace }) => "Deadlock: a trace of length ${trace.len().to_str()} leaves the machine at rest where \"${rule}\" forbids it, and no shorter trace breaks any rule. ${stopped}"
			Stranded({ rule, trace }) => "Stranded: a trace of length ${trace.len().to_str()} leads to a state from which \"${rule}\" can never be met, and no shorter trace leads to such a state. Every state reachable from there was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
			Unfulfilled({ rule, stem, cycle }) => if cycle.is_empty() {
				"Unfulfilled: a trace of length ${stem.len().to_str()} halts without fulfilling \"${rule}\". Every state along it was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
			} else {
				"Unfulfilled: a fair run follows a stem of length ${stem.len().to_str()} and repeats a cycle of length ${cycle.len().to_str()} without fulfilling \"${rule}\". Every state in the cycle was visited, and no `always` rule fails (states visited: ${states}, steps checked: ${steps})."
			}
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
			run = walk_run_with_diagnostic!(machine, bytes, Telemetry.diagnostic_mode!())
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
					fuzz_coverage!(Outside, report.outside_index)
					Fuzz.reject
				}
				Preserved(found) => {
					fuzz_coverage!(Step, report.steps)
					kept!(found.reached)
				}
				Broken(found) => {
					fuzz_coverage!(Step, report.steps)
					after_text = match report.after {
						Some(after) => Str.inspect(after)
						None => ""
					}
					Health.breadcrumb!(
						"step_target_failure",
						[
							{ key: "kind", value: "Broken" },
							{ key: "broken_rule", value: found.rule },
							{ key: "state", value: Str.inspect(state) },
							{ key: "event", value: Str.inspect(found.event) },
							{ key: "after", value: after_text },
						],
					)
					crash "${Str.inspect(report.verdict)} from ${Str.inspect(state)}"
				}
				Stuck(found) => {
					fuzz_coverage!(Step, report.steps)
					Health.breadcrumb!(
						"step_target_failure",
						[
							{ key: "kind", value: "Stuck" },
							{ key: "broken_rule", value: found.rule },
							{ key: "state", value: Str.inspect(state) },
							{ key: "event", value: "" },
							{ key: "after", value: "" },
						],
					)
					crash "${Str.inspect(report.verdict)} from ${Str.inspect(state)}"
				}
			}
		},
		show: |state| Str.inspect({ state, step: step_from(machine, state) }),
	}).with_goals(goals(machine))

	# -- Spec quality: mutant oracle validation ------------------------------

	## A deliberately broken variant of a machine, used to test whether a
	## model's rules and search options actually detect the fault.
	Mutant(state, event) : {
		name : Str,
		machine : Machine(state, event),
	}

	## How a mutant was caught by the model's rules.
	Kill(event) : [
		Violated({ rule : Str, trace : List(event), blamed : List(Str) }),
		Deadlock({ rule : Str, trace : List(event), blamed : List(Str) }),
		Stranded({ rule : Str, trace : List(event), blamed : List(Str) }),
		Unfulfilled({ rule : Str, stem : List(event), cycle : List(event), blamed : List(Str) }),
		GoalUnreached({ rule : Str, extent : Extent }),
	]

	## Outcome for one mutant under [`check_mutants`](#Model.check_mutants).
	MutantResult(event) : {
		name : Str,
		outcome : [
			Killed(Kill(event)),
			Survived({ extent : Extent, states : U64, depth : U64 }),
		],
		states : U64,
		steps : U64,
	}

	## Summary of testing a specification against a list of named mutants.
	## `all_killed` is `Bool.True` only when the baseline holds and every
	## mutant is killed.
	MutantReport(event) : {
		baseline : Report(event),
		baseline_ok : Bool,
		results : List(MutantResult(event)),
		killed : U64,
		survived : List(Str),
		all_killed : Bool,
	}

	## Verify that `baseline` holds and that every named mutant in `mutants`
	## fails under the same search `options`, recording the shortest
	## counterexample trace (and blamed rules) for each killed mutant.
	check_mutants : Machine(state, event), List(Mutant(state, event)), Options(state, event, key) -> MutantReport(event)
		where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	check_mutants = |baseline, mutants, options| {
		base_report = explore(baseline, options)
		baseline_ok = match base_report.verdict {
			Holds(_) => Bool.True
			_ => Bool.False
		}
		var $results = List.with_capacity(mutants.len())
		var $killed = 0.U64
		var $survived = []
		for mutant in mutants {
			report = explore(mutant.machine, options)
			outcome = match report.verdict {
				Holds(extent) => {
					$survived = $survived.append(mutant.name)
					Survived({ extent, states: report.states, depth: report.depth })
				}
				Violated({ rule, trace }) => {
					$killed = $killed + 1
					Killed(Violated({ rule, trace, blamed: report.blamed }))
				}
				Deadlock({ rule, trace }) => {
					$killed = $killed + 1
					Killed(Deadlock({ rule, trace, blamed: report.blamed }))
				}
				Stranded({ rule, trace }) => {
					$killed = $killed + 1
					Killed(Stranded({ rule, trace, blamed: report.blamed }))
				}
				Unfulfilled({ rule, stem, cycle }) => {
					$killed = $killed + 1
					Killed(Unfulfilled({ rule, stem, cycle, blamed: report.blamed }))
				}
				Unreached({ rule, extent }) => {
					$killed = $killed + 1
					Killed(GoalUnreached({ rule, extent }))
				}
			}
			$results = $results.append({
				name: mutant.name,
				outcome,
				states: report.states,
				steps: report.steps,
			})
		}
		{
			baseline: base_report,
			baseline_ok,
			results: $results,
			killed: $killed,
			survived: $survived,
			all_killed: baseline_ok and $survived.is_empty(),
		}
	}

	## The shortest counterexample trace that killed the named mutant, if it
	## was killed by a safety, deadlock, reachability or liveness violation.
	mutant_trace : MutantReport(event), Str -> Try(List(event), [NotFound, Survived, GoalOnly])
	mutant_trace = |report, name| match report.results.find_first(|entry| entry.name == name) {
		Err(_) => Err(NotFound)
		Ok(entry) => match entry.outcome {
			Survived(_) => Err(Survived)
			Killed(Violated({ trace, .. })) => Ok(trace)
			Killed(Deadlock({ trace, .. })) => Ok(trace)
			Killed(Stranded({ trace, .. })) => Ok(trace)
			Killed(Unfulfilled({ stem, cycle, .. })) => Ok(stem.concat(cycle))
			Killed(GoalUnreached(_)) => Err(GoalOnly)
		}
	}

	## A mutant-check report in plain words.
	explain_mutants : MutantReport(event) -> Str
	explain_mutants = |report| {
		total = report.results.len().to_str()
		killed = report.killed.to_str()
		if !report.baseline_ok {
			"Baseline failed before mutant validation could trust the spec (${explain(report.baseline)})."
		} else if report.survived.is_empty() {
			"All ${killed} of ${total} mutants killed. Baseline: ${explain(report.baseline)}"
		} else {
			"Spec quality failure: ${report.survived.len().to_str()} of ${total} mutants survived (${quoted(report.survived)}); ${killed} killed."
		}
	}

	## Configuration for [`mutants_target`](#Model.mutants_target).
	MutantsTarget(state, event, key) := {
		name : Str,
		baseline : Machine(state, event),
		mutants : List(Mutant(state, event)),
		options : Options(state, event, key),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		events : List(event) ?? [],
		seconds_per_mutant : U64 ?? 5,
		paired_target_name : Str ?? "",
	}

	## Suite target checking a model's oracle against named mutated machines,
	## running the baseline first and each mutant in an isolated subtarget.
	mutants_target : MutantsTarget(state, event, key) -> Target
		where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
	mutants_target = |config| {
		validate_mutant_names(config.mutants)
		Target.new_mutants({
			name: config.name,
			kind: ModelMutants,
			baseline: || explore_target({
				name: "${config.name}::baseline",
				machine: config.baseline,
				options: config.options,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
				events: config.events,
				paired_target_name: config.paired_target_name,
			}),
			mutants: config.mutants.map(
				|mutant| {
					name: mutant.name,
					target: || explore_target({
						name: "${config.name}::${mutant.name}",
						machine: mutant.machine,
						options: config.options,
						show_state: config.show_state,
						show_event: config.show_event,
						state_fields: config.state_fields,
						events: config.events,
						paired_target_name: config.paired_target_name,
					}),
				},
			),
			seconds_per_mutant: config.seconds_per_mutant,
			paired_target_name: config.paired_target_name,
		})
	}

	# -- Symbolic verification (`Solve`-backed proofs and BMC) ----------------

	## One guarded symbolic transition. Construct with [`symbolic_action`](#Model.symbolic_action)
	## for unit events or [`symbolic_action_with`](#Model.symbolic_action_with) for parameterized events.
	SymbolicAction(state, event) : SymbolicModel.Action(state, event)

	## Configuration for [`symbolic_action_with`](#Model.symbolic_action_with).
	SymbolicActionConfig(state, event) : SymbolicModel.ActionConfig(state, event)

	## Options for [`prove_inductive`](#Model.prove_inductive).
	InductiveOptions : SymbolicModel.InductiveOptions

	## Options for [`bmc`](#Model.bmc).
	BmcOptions : SymbolicModel.BmcOptions

	## Options for [`prove_k_inductive`](#Model.prove_k_inductive).
	KInductiveOptions : SymbolicModel.KInductiveOptions

	## Options for [`find_goal`](#Model.find_goal).
	GoalOptions : SymbolicModel.GoalOptions

	## Symbolic state machine sharing `Rule(state, event, Solve.Claim)` with
	## concrete `Model` machines.
	SymbolicMachine(state, event) : {
		vars : Solve.Vars(state),
		init : state,
		same : state, state -> Solve.Claim,
		choose : Solve.Claim, state, state -> state,
		share : state -> state,
		actions : List(SymbolicAction(state, event)),
		rules : List(Rule(state, event, Solve.Claim)),
	}

	## Problem returned when a symbolic machine or `Solve` query is invalid or unsolvable.
	SymbolicProblem : SymbolicModel.Problem

	## Result of [`prove_inductive`](#Model.prove_inductive).
	InductionVerdict(state, event) : SymbolicModel.InductionVerdict(state, event)

	## Result of [`bmc`](#Model.bmc).
	BmcVerdict(state, event) : SymbolicModel.BmcVerdict(state, event)

	## Result of [`prove_k_inductive`](#Model.prove_k_inductive).
	KInductionVerdict(state, event) : SymbolicModel.KInductionVerdict(state, event)

	## Result of [`find_goal`](#Model.find_goal).
	GoalVerdict(state, event) : SymbolicModel.GoalVerdict(state, event)

	## Symbolic rules partitioned by kind.
	SortedRules(state, event, truth) : SymbolicModel.SortedRules(state, event, truth)

	## Partition a rule list into symbolic rule buckets and unsupported temporal rules.
	sort_rules : List(Rule(state, event, truth)) -> SortedRules(state, event, truth)
	sort_rules = |rules| {
		var $always = []
		var $goals = []
		var $rest = []
		var $step_always = []
		var $step_goals = []
		var $unsupported = []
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
				StepAlways(name, test) => {
					$step_always = $step_always.append({ id: $id, name, test })
				}
				StepSometimes(name, test) => {
					$step_goals = $step_goals.append({ id: $id, name, test })
				}
				AlwaysReachable(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "always_reachable" })
				}
				Eventually(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "eventually" })
				}
				LeadsTo(name, _, _) => {
					$unsupported = $unsupported.append({ name, kind: "leads_to" })
				}
				WeaklyFair(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "weakly_fair" })
				}
				StronglyFair(name, _) => {
					$unsupported = $unsupported.append({ name, kind: "strongly_fair" })
				}
			}
			$id = $id + 1
		}
		{ always: $always, goals: $goals, rest: $rest, step_always: $step_always, step_goals: $step_goals, unsupported: $unsupported }
	}

	## Build a unit symbolic action with a constant tag `event`, `guard`, and `step`.
	symbolic_action : event, (state -> Solve.Claim), (state -> state) -> SymbolicAction(state, event)
	symbolic_action = SymbolicModel.action

	## Build a parameterized symbolic action with declared `event` variables,
	## `guard`, `step`, and optional `progress_witness` for `at_rest` checks.
	symbolic_action_with : SymbolicActionConfig(state, event) -> SymbolicAction(state, event)
	symbolic_action_with = SymbolicModel.action_with

	## Prove `always`, `step_always`, and `at_rest` rules by 1-step induction across
	## the full symbolic state space within a total conflict `budget`.
	prove_inductive : SymbolicMachine(state, event), InductiveOptions -> Try(InductionVerdict(state, event), SymbolicProblem)
	prove_inductive = |machine, cfg| SymbolicModel.prove_inductive(lower_machine(machine), cfg)

	## Bounded model checking from `init` up to `depth` symbolic steps within a total conflict `budget`.
	bmc : SymbolicMachine(state, event), BmcOptions -> Try(BmcVerdict(state, event), SymbolicProblem)
	bmc = |machine, cfg| SymbolicModel.bmc(lower_machine(machine), cfg)

	## Prove safety and `at_rest` by k-step simple-path induction for `k = 1..=max_k`.
	prove_k_inductive : SymbolicMachine(state, event), KInductiveOptions -> Try(KInductionVerdict(state, event), SymbolicProblem)
	prove_k_inductive = |machine, cfg| SymbolicModel.prove_k_inductive(lower_machine(machine), cfg)

	## Find a shortest concrete trace up to `depth` reaching the named `sometimes`
	## or `step_sometimes` goal.
	find_goal : SymbolicMachine(state, event), Str, GoalOptions -> Try(GoalVerdict(state, event), SymbolicProblem)
	find_goal = |machine, goal_name, cfg| SymbolicModel.find_goal(lower_machine(machine), goal_name, cfg)

	## Configuration for [`prove_inductive_target`](#Model.prove_inductive_target).
	ProveInductiveTarget(state, event) := {
		name : Str,
		machine : SymbolicMachine(state, event),
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		budget : U64 ?? Solve.default_budget,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`bmc_target`](#Model.bmc_target).
	BmcTarget(state, event) := {
		name : Str,
		machine : SymbolicMachine(state, event),
		depth : U64,
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		budget : U64 ?? Solve.default_budget,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`prove_k_inductive_target`](#Model.prove_k_inductive_target).
	ProveKInductiveTarget(state, event) := {
		name : Str,
		machine : SymbolicMachine(state, event),
		max_k : U64,
		show_state : state -> Str,
		show_event : event -> Str,
		state_fields : state -> List({ key : Str, value : Str }) ?? no_fields,
		budget : U64 ?? Solve.default_budget,
		paired_target_name : Str ?? "",
	}

	## Run symbolic 1-step induction as a suite verification target.
	prove_inductive_target : ProveInductiveTarget(state, event) -> Target
	prove_inductive_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || run_prove_inductive_target!(config),
	}).with_paired_target(config.paired_target_name)

	## Run symbolic bounded model checking as a suite verification target.
	## Passing within `depth` exits with status `4` (`passed_bounded`).
	bmc_target : BmcTarget(state, event) -> Target
	bmc_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || run_bmc_target!(config),
	}).with_paired_target(config.paired_target_name)

	## Run k-step simple-path induction as a suite verification target.
	prove_k_inductive_target : ProveKInductiveTarget(state, event) -> Target
	prove_k_inductive_target = |config| Target.new_verification({
		name: config.name,
		kind: ModelExplore,
		run!: || run_prove_k_inductive_target!(config),
	}).with_paired_target(config.paired_target_name)
}

DedupId(key) : [ExactId(key), FpId((U64, U64))]

Seen(key) : [ExactSeen(Set(key)), FpSeen(Set((U64, U64)))]

Index(key) : [ExactIndex(Dict(key, U64)), FpIndex(Dict((U64, U64), U64))]

SleepEntry(event) : { id : U64, sleep : List(event), expanded : Bool }

PorStatus(event) : [
	Disabled,
	Active((event, event -> Bool)),
	AutoDisabled(List(Str)),
]

SearchState(state, event, key) : {
	rules : Sorted(state, event),
	index : Index(key),
	graph : List(Visited(event)),
	liveness : List(LivenessNode(event)),
	found : List({ id : U64, rule : Str, trace : List(event) }),
	state_goals : List(Held(state)),
	step_goals : List(Held(Model.Transition(state, event))),
	seen : Seen(key),
	sleep_info : Dict(key, SleepEntry(event)),
	frontier : List(SearchNode(state, event, key)),
	level : U64,
	deepest : U64,
	steps : U64,
	budget_stopped : Bool,
}

SearchNode(state, event, key) : { state : state, id_key : DedupId(key), trace : List(event), id : U64, sleep : List(event) }

seed_search : Model.Machine(state, event), Model.Options(state, event, key) -> Try(SearchState(state, event, key), Model.Report(event))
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
			return Err({
				verdict: Violated({ rule, trace: [] }),
				states: 1,
				depth: 0,
				steps: 0,
				blamed,
				reached: [],
				unreached: waiting(rules.goals, rules.step_goals),
				bounded_reason: None,
			})
		}
		Fine => {}
	}

	(init_id, exact_init) = make_dedup_id(options.key, options.dedup, init)
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	tracking = track_reachable or track_liveness
	index = empty_index(options.dedup)
	seeded_index = if tracking {
		index_insert(index, init_id, 0)
	} else {
		index
	}
	graph = if track_reachable {
		[{ trace: [], next: [], stepped: Bool.False, meets: rules.reachable.map(|wanted| (wanted.test)(init)) }]
	} else {
		[]
	}
	liveness = if track_liveness {
		[make_liveness_node([], rules.liveness, init)]
	} else {
		[]
	}
	por_active = match resolve_por(options, rules) {
		Active(_) => Bool.True
		_ => Bool.False
	}
	sleep_info = match (por_active, exact_init) {
		(Bool.True, Ok(k)) => Dict.empty().insert(k, { id: 0, sleep: [], expanded: Bool.False })
		_ => Dict.empty()
	}
	found = rules.goals.keep_if(|wanted| (wanted.test)(init)).map(|met| { id: met.id, rule: met.name, trace: [] })
	state_goals = rules.goals.drop_if(|wanted| (wanted.test)(init))
	Ok({
		rules,
		index: seeded_index,
		graph,
		liveness,
		found,
		state_goals,
		step_goals: rules.step_goals,
		seen: dedup_insert(empty_seen(options.dedup), init_id),
		sleep_info,
		frontier: [{ state: init, id_key: init_id, trace: [], id: 0, sleep: [] }],
		level: 0,
		deepest: 0,
		steps: 0,
		budget_stopped: Bool.False,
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

BatchAcc(state, event, key) : {
	activity : Activity(key),
	revisited : U64,
	self_loops : U64,
	deadlocks : U64,
	index : Index(key),
	graph : List(Visited(event)),
	liveness : List(LivenessNode(event)),
	found : List({ id : U64, rule : Str, trace : List(event) }),
	state_goals : List(Held(state)),
	step_goals : List(Held(Model.Transition(state, event))),
	seen : Seen(key),
	sleep_info : Dict(key, SleepEntry(event)),
	deepest : U64,
	steps : U64,
	budget_stopped : Bool,
	next : List(SearchNode(state, event, key)),
}

NodeAcc(event) : {
	moved : Bool,
	out : List(U64),
	liveness_out : List(LivenessEdge(event)),
	wf_enabled : List(U64),
	sf_enabled : List(U64),
	cur_sleep : List(event),
	slept_events : List(event),
}

init_batch_acc : SearchState(state, event, key), Activity(key) -> BatchAcc(state, event, key)
init_batch_acc = |search, activity| {
	activity,
	revisited: 0,
	self_loops: 0,
	deadlocks: 0,
	index: search.index,
	graph: search.graph,
	liveness: search.liveness,
	found: search.found,
	state_goals: search.state_goals,
	step_goals: search.step_goals,
	seen: search.seen,
	sleep_info: search.sleep_info,
	deepest: search.deepest,
	steps: search.steps,
	budget_stopped: search.budget_stopped,
	next: [],
}

prepare_node : BatchAcc(state, event, key), SearchNode(state, event, key), Bool, Bool, U64, U64 -> { batch : BatchAcc(state, event, key), nacc : NodeAcc(event) }
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
prepare_node = |batch, node, collect, por_active, wf_words, sf_words| {
	(node_sleep, next_sleep_info) = if por_active {
		match node.id_key {
			ExactId(k) => {
				s = match batch.sleep_info.get(k) {
					Ok(info) => info.sleep
					Err(_) => node.sleep
				}
				(s, batch.sleep_info.insert(k, { id: node.id, sleep: s, expanded: Bool.True }))
			}
			FpId(_) => (node.sleep, batch.sleep_info)
		}
	} else {
		([], batch.sleep_info)
	}
	next_activity = if collect {
		{ ..batch.activity, expanded: batch.activity.expanded + 1 }
	} else {
		batch.activity
	}
	{
		batch: { ..batch, activity: next_activity, sleep_info: next_sleep_info },
		nacc: {
			moved: Bool.False,
			out: [],
			liveness_out: [],
			wf_enabled: bs_empty(wf_words),
			sf_enabled: bs_empty(sf_words),
			cur_sleep: node_sleep,
			slept_events: [],
		},
	}
}

record_enabled_activity : BatchAcc(state, event, key), List(event), (event -> Str) -> BatchAcc(state, event, key)
record_enabled_activity = |batch, enabled, show_event| {
	# A display name identifies an event in the matrix. Count it once
	# per source state even when several parameterized events share it.
	var $activity = batch.activity
	var $names = Set.empty()
	for event in enabled {
		name = show_event(event)
		if !$names.contains(name) {
			$activity = record_enabled($activity, name)
			$names = $names.insert(name)
		}
	}
	{ ..batch, activity: $activity }
}

process_transition : BatchAcc(state, event, key), NodeAcc(event), Model.Options(state, event, key), Sorted(state, event), SearchNode(state, event, key), event, state, U64, Bool, (state -> Str), (event -> Str), U64, Bool, Bool, Bool, Bool, (event, event -> Bool) -> [Continue({ batch : BatchAcc(state, event, key), nacc : NodeAcc(event) }), DoneAdvance(Advance(state, event, key))]
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
process_transition = |batch, nacc, options, rules, node, event, after, count, collect, show_state, show_event, search_level, every, track_reachable, track_liveness, por_active, indep_fn| {
	next_steps = batch.steps + 1
	(after_id, exact_after) = make_dedup_id(options.key, options.dedup, after)
	next_moved = nacc.moved or !dedup_id_eq(after_id, node.id_key)
	new = !dedup_contains(batch.seen, after_id)
	(next_activity, next_revisited, next_self_loops) = if collect {
		sl = if dedup_id_eq(after_id, node.id_key) {
			batch.self_loops + 1
		} else {
			batch.self_loops
		}
		rev = if !dedup_id_eq(after_id, node.id_key) and !new {
			batch.revisited + 1
		} else {
			batch.revisited
		}
		act = record_transition(batch.activity, node, after, after_id, new, dedup_len(batch.seen), show_state, show_event(event), search_level + 1)
		(act, rev, sl)
	} else {
		(batch.activity, batch.revisited, batch.self_loops)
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
			return DoneAdvance({
				activity: next_activity,
				revisited: next_revisited,
				self_loops: next_self_loops,
				deadlocks: batch.deadlocks,
				next_count: batch.next.len() + (
					if new {
						1
					} else {
						0
					}
				),
				result: Done({
					verdict: Violated({ rule, trace: node.trace.append(event) }),
					states: if (new) dedup_len(batch.seen) + 1 else dedup_len(batch.seen),
					depth: search_level + 1,
					steps: next_steps,
					blamed,
					reached: witnesses(batch.found, count),
					unreached: waiting(batch.state_goals, batch.step_goals),
					bounded_reason: None,
				}),
			})
		}
		Fine => {}
	}
	state_hits = if look {
		(
			if collect {
				rules.goals
			} else {
				batch.state_goals
			}
		).keep_if(|wanted| (wanted.test)(after))
	} else {
		[]
	}
	step_hits = (
		if collect {
			rules.step_goals
		} else {
			batch.step_goals
		}
	).keep_if(|wanted| (wanted.test)(step))
	final_activity = if collect {
		hits = state_hits.map(|met| (met.id, met.name)).concat(step_hits.map(|met| (met.id, met.name)))
		record_goal_hits(next_activity, show_event(event), hits)
	} else {
		next_activity
	}
	var $found = batch.found
	var $state_goals = batch.state_goals
	var $step_goals = batch.step_goals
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
	var $index = batch.index
	var $graph = batch.graph
	var $liveness = batch.liveness
	var $out = nacc.out
	var $liveness_out = nacc.liveness_out
	var $wf_enabled = nacc.wf_enabled
	var $sf_enabled = nacc.sf_enabled
	if track_reachable or track_liveness {
		to_id = if new {
			next_id = dedup_len(batch.seen)
			$index = index_insert($index, after_id, next_id)
			if track_reachable {
				$graph = $graph.append({ trace: node.trace.append(event), next: [], stepped: Bool.False, meets: rules.reachable.map(|wanted| (wanted.test)(after)) })
			}
			if track_liveness {
				$liveness = $liveness.append(make_liveness_node(node.trace.append(event), rules.liveness, after))
			}
			next_id
		} else {
			match index_get($index, after_id) {
				Ok(existing) => existing
				Err(_) => 0
			}
		}
		if track_reachable {
			$out = $out.append(to_id)
		}
		if track_liveness {
			edge_wf = bs_from_tests(rules.weakly_fair, event)
			edge_sf = bs_from_tests(rules.strongly_fair, event)
			$wf_enabled = bs_or($wf_enabled, edge_wf)
			$sf_enabled = bs_or($sf_enabled, edge_sf)
			$liveness_out = $liveness_out.append({ event, to: to_id, wf_taken: edge_wf, sf_taken: edge_sf })
		}
	}
	var $seen = batch.seen
	var $sleep_info = batch.sleep_info
	var $next = batch.next
	var $deepest = batch.deepest
	var $cur_sleep = nacc.cur_sleep
	if por_active {
		child_sleep = $cur_sleep.keep_if(|slept| indep_fn(slept, event))
		$cur_sleep = $cur_sleep.append(event)
		match exact_after {
			Ok(ak) => {
				if new {
					id = dedup_len($seen)
					$seen = dedup_insert($seen, after_id)
					$sleep_info = $sleep_info.insert(ak, { id, sleep: child_sleep, expanded: Bool.False })
					$next = $next.append({ state: after, id_key: after_id, id, trace: node.trace.append(event), sleep: child_sleep })
					$deepest = search_level + 1
				} else {
					match $sleep_info.get(ak) {
						Ok(info) => {
							inter = info.sleep.keep_if(|e| list_contains(child_sleep, e))
							if inter.len() < info.sleep.len() {
								$sleep_info = $sleep_info.insert(ak, { id: info.id, sleep: inter, expanded: Bool.False })
								if info.expanded {
									$next = $next.append({ state: after, id_key: after_id, id: info.id, trace: node.trace.append(event), sleep: inter })
								}
							}
						}
						Err(_) => {}
					}
				}
			}
			Err(_) => {}
		}
	} else if new {
		id = dedup_len($seen)
		$seen = dedup_insert($seen, after_id)
		$next = $next.append({ state: after, id_key: after_id, id, trace: node.trace.append(event), sleep: [] })
		$deepest = search_level + 1
	}
	Continue({
		batch: {
			activity: final_activity,
			revisited: next_revisited,
			self_loops: next_self_loops,
			deadlocks: batch.deadlocks,
			index: $index,
			graph: $graph,
			liveness: $liveness,
			found: $found,
			state_goals: $state_goals,
			step_goals: $step_goals,
			seen: $seen,
			sleep_info: $sleep_info,
			deepest: $deepest,
			steps: next_steps,
			budget_stopped: batch.budget_stopped,
			next: $next,
		},
		nacc: {
			moved: next_moved,
			out: $out,
			liveness_out: $liveness_out,
			wf_enabled: $wf_enabled,
			sf_enabled: $sf_enabled,
			cur_sleep: $cur_sleep,
			slept_events: nacc.slept_events,
		},
	})
}

finalize_node : BatchAcc(state, event, key), NodeAcc(event), SearchNode(state, event, key), Bool, Bool, Bool, Bool -> BatchAcc(state, event, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
finalize_node = |batch, nacc, node, tracking, track_reachable, track_liveness, collect| {
	var $graph = batch.graph
	var $liveness = batch.liveness
	if tracking {
		at = match index_get(batch.index, node.id_key) {
			Ok(existing) => existing
			Err(_) => 0
		}
		if track_reachable {
			match $graph.get(at) {
				Ok(stepped_from) => {
					$graph = $graph.set(at, { ..stepped_from, next: nacc.out, stepped: Bool.True }) ?? $graph
				}
				Err(_) => {}
			}
		}
		if track_liveness {
			match $liveness.get(at) {
				Ok(stepped_from) => {
					$liveness = $liveness.set(at, { ..stepped_from, edges: nacc.liveness_out, stepped: Bool.True, wf_enabled: nacc.wf_enabled, sf_enabled: nacc.sf_enabled }) ?? $liveness
				}
				Err(_) => {}
			}
		}
	}
	next_activity = if collect and !nacc.moved and batch.activity.small {
		{ ..batch.activity, resting: batch.activity.resting.insert(node.id) }
	} else {
		batch.activity
	}
	{ ..batch, graph: $graph, liveness: $liveness, activity: next_activity }
}

check_node_rest : BatchAcc(state, event, key), NodeAcc(event), Sorted(state, event), Model.Options(state, event, key), SearchNode(state, event, key), U64 -> [ContinueRest(BatchAcc(state, event, key)), DoneRest(Advance(state, event, key))]
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
check_node_rest = |batch, nacc, rules, options, node, count| {
	if !rules.rest.is_empty() and !nacc.moved {
		match first_broken(rules.rest, node.state) {
			Broken(rule) => {
				next_deadlocks = batch.deadlocks + 1
				blamed = match options.blame {
					FirstRule => [rule]
					EveryRule => every_broken(rules.rest, node.state)
				}
				DoneRest({
					activity: batch.activity,
					revisited: batch.revisited,
					self_loops: batch.self_loops,
					deadlocks: next_deadlocks,
					next_count: batch.next.len(),
					result: Done({
						verdict: Deadlock({ rule, trace: node.trace }),
						states: dedup_len(batch.seen),
						depth: batch.deepest,
						steps: batch.steps,
						blamed,
						reached: witnesses(batch.found, count),
						unreached: waiting(batch.state_goals, batch.step_goals),
						bounded_reason: None,
					}),
				})
			}
			Fine => ContinueRest(batch)
		}
	} else {
		ContinueRest(batch)
	}
}

finish_advance : BatchAcc(state, event, key), Sorted(state, event), U64 -> Advance(state, event, key)
finish_advance = |batch, rules, next_level| {
	activity: batch.activity,
	revisited: batch.revisited,
	self_loops: batch.self_loops,
	deadlocks: batch.deadlocks,
	next_count: batch.next.len(),
	result: More({
		rules,
		index: batch.index,
		graph: batch.graph,
		liveness: batch.liveness,
		found: batch.found,
		state_goals: batch.state_goals,
		step_goals: batch.step_goals,
		seen: batch.seen,
		sleep_info: batch.sleep_info,
		frontier: batch.next,
		level: next_level,
		deepest: batch.deepest,
		steps: batch.steps,
		budget_stopped: batch.budget_stopped,
	}),
}

advance_search : Model.Machine(state, event), Model.Options(state, event, key), SearchState(state, event, key), Activity(key), Bool, (state -> Str), (event -> Str) -> Advance(state, event, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
advance_search = |machine, options, search, activity, collect, show_state, show_event| {
	rules = search.rules
	count = machine.rules.len()
	every = options.verify == EveryStep or is_fingerprint128(options.dedup)
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	tracking = track_reachable or track_liveness
	wf_words = bs_word_count(rules.weakly_fair.len())
	sf_words = bs_word_count(rules.strongly_fair.len())
	rests = !rules.rest.is_empty()
	(por_active, indep_fn) = match resolve_por(options, rules) {
		Active(fn) => (Bool.True, fn)
		_ => (Bool.False, |_, _| Bool.False)
	}
	var $batch = init_batch_acc(search, activity)
	for node in search.frontier {
		if dedup_len($batch.seen) >= options.max_states {
			$batch = { ..$batch, budget_stopped: Bool.True }
			break
		}
		prepared = prepare_node($batch, node, collect, por_active, wf_words, sf_words)
		$batch = prepared.batch
		var $nacc = prepared.nacc
		enabled = (machine.enabled)(node.state)
		if collect {
			$batch = record_enabled_activity($batch, enabled, show_event)
		}
		for event in enabled {
			if por_active and list_contains($nacc.cur_sleep, event) {
				$nacc = { ..$nacc, slept_events: $nacc.slept_events.append(event) }
			} else {
				after = (machine.step)(node.state, event)
				match process_transition($batch, $nacc, options, rules, node, event, after, count, collect, show_state, show_event, search.level, every, track_reachable, track_liveness, por_active, indep_fn) {
					Continue(updated) => {
						$batch = updated.batch
						$nacc = updated.nacc
					}
					DoneAdvance(done) => return done
				}
			}
		}
		if por_active and !$nacc.moved and (rests or (collect and $batch.activity.small)) {
			for slept_ev in $nacc.slept_events {
				if !$nacc.moved {
					after = (machine.step)(node.state, slept_ev)
					(after_id, _) = make_dedup_id(options.key, options.dedup, after)
					if !dedup_id_eq(after_id, node.id_key) {
						$nacc = { ..$nacc, moved: Bool.True }
					}
				}
			}
		}
		$batch = finalize_node($batch, $nacc, node, tracking, track_reachable, track_liveness, collect)
		match check_node_rest($batch, $nacc, rules, options, node, count) {
			ContinueRest(updated) => {
				$batch = updated
			}
			DoneRest(done) => return done
		}
	}
	finish_advance($batch, rules, search.level + 1)
}

## Effectful BFS frontier step for suite exploration: writes tag-28 `"MSNP"`
## crash snapshots into shared memory immediately before user callbacks run.
advance_search_report! : Model.Machine(state, event), Model.Options(state, event, key), SearchState(state, event, key), Activity(key), (state -> Str), (event -> Str) => Advance(state, event, key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
advance_search_report! = |machine, options, search, activity, show_state, show_event| {
	rules = search.rules
	count = machine.rules.len()
	every = options.verify == EveryStep or is_fingerprint128(options.dedup)
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	tracking = track_reachable or track_liveness
	wf_words = bs_word_count(rules.weakly_fair.len())
	sf_words = bs_word_count(rules.strongly_fair.len())
	rests = !rules.rest.is_empty()
	(por_active, indep_fn) = match resolve_por(options, rules) {
		Active(fn) => (Bool.True, fn)
		_ => (Bool.False, |_, _| Bool.False)
	}
	var $batch = init_batch_acc(search, activity)
	for node in search.frontier {
		if dedup_len($batch.seen) >= options.max_states {
			$batch = { ..$batch, budget_stopped: Bool.True }
			break
		}
		prepared = prepare_node($batch, node, Bool.True, por_active, wf_words, sf_words)
		$batch = prepared.batch
		var $nacc = prepared.nacc
		state_str = show_state(node.state)
		trace_str = join_trace_lines(node.trace, show_event, msnp_trace_cap)
		depth = node.trace.len()
		emit_msnp!(1, depth, state_str, "", trace_str)
		enabled = (machine.enabled)(node.state)
		$batch = record_enabled_activity($batch, enabled, show_event)
		for event in enabled {
			if por_active and list_contains($nacc.cur_sleep, event) {
				$nacc = { ..$nacc, slept_events: $nacc.slept_events.append(event) }
			} else {
				ev_str = show_event(event)
				emit_msnp!(2, depth, state_str, ev_str, trace_str)
				after = (machine.step)(node.state, event)
				emit_msnp!(3, depth, show_state(after), ev_str, trace_str)
				match process_transition($batch, $nacc, options, rules, node, event, after, count, Bool.True, show_state, show_event, search.level, every, track_reachable, track_liveness, por_active, indep_fn) {
					Continue(updated) => {
						$batch = updated.batch
						$nacc = updated.nacc
					}
					DoneAdvance(done) => return done
				}
			}
		}
		if por_active and !$nacc.moved and (rests or $batch.activity.small) {
			for slept_ev in $nacc.slept_events {
				if !$nacc.moved {
					emit_msnp!(2, depth, state_str, show_event(slept_ev), trace_str)
					after = (machine.step)(node.state, slept_ev)
					(after_id, _) = make_dedup_id(options.key, options.dedup, after)
					if !dedup_id_eq(after_id, node.id_key) {
						$nacc = { ..$nacc, moved: Bool.True }
					}
				}
			}
		}
		$batch = finalize_node($batch, $nacc, node, tracking, track_reachable, track_liveness, Bool.True)
		if rests and !$nacc.moved {
			emit_msnp!(3, depth, state_str, "", trace_str)
		}
		match check_node_rest($batch, $nacc, rules, options, node, count) {
			ContinueRest(updated) => {
				$batch = updated
			}
			DoneRest(done) => return done
		}
	}
	finish_advance($batch, rules, search.level + 1)
}

finish_search : Model.Machine(state, event), Model.Options(state, event, key), SearchState(state, event, key) -> Model.Report(event)
finish_search = |machine, options, search| {
	rules = search.rules
	track_reachable = !rules.reachable.is_empty()
	track_liveness = !rules.liveness.is_empty()
	seen_count = dedup_len(search.seen)
	is_bounded = search.budget_stopped or !search.frontier.is_empty()
	extent = if (is_bounded) Bounded else Exhausted
	bounded_by_states = search.budget_stopped or (seen_count >= options.max_states and (search.level < options.depth or options.max_states == 0))
	bounded_reason = if !is_bounded {
		None
	} else if bounded_by_states {
		States
	} else {
		Depth
	}
	unreached = waiting(search.state_goals, search.step_goals)
	strands = if (track_reachable) stranded(search.graph, rules.reachable) else []
	unfulfilled = if strands.is_empty() and track_liveness {
		check_liveness(search.liveness, rules.liveness, rules.weakly_fair.len(), rules.strongly_fair.len())
	} else {
		[]
	}
	verdict = match strands.first() {
		Ok(strand) => Stranded(strand)
		Err(_) => match unfulfilled.first() {
			Ok(issue) => Unfulfilled(issue)
			Err(_) => match unreached.first() {
				Ok(rule) => Unreached({ rule, extent })
				Err(_) => Holds(extent)
			}
		}
	}
	blamed = match (strands.first(), unfulfilled.first(), options.blame) {
		(Ok(strand), _, FirstRule) => [strand.rule]
		(Ok(_), _, EveryRule) => strands.map(|strand| strand.rule)
		(Err(_), Ok(issue), FirstRule) => [issue.rule]
		(Err(_), Ok(_), EveryRule) => unfulfilled.map(|issue| issue.rule)
		(Err(_), Err(_), _) => []
	}
	{ verdict, states: seen_count, depth: search.deepest, steps: search.steps, blamed, reached: witnesses(search.found, machine.rules.len()), unreached, bounded_reason }
}

Activity(key) : {
	expanded : U64,
	events : Dict(Str, EventCoverage),
	goal_hits : Dict(U64, U64),
	small : Bool,
	ids : Index(key),
	states : List({ label : Str, depth : U64 }),
	resting : Set(U64),
	edges : Dict(Edge, U64),
}

EventCoverage : { enabled : U64, taken : U64, self_loops : U64, goals : Set(Str) }

Edge : (U64, U64, Str)

empty_activity : [Exact, Fingerprint128(key -> (U64, U64))] -> Activity(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_activity = |dedup| {
	expanded: 0,
	events: Dict.empty(),
	goal_hits: Dict.empty(),
	small: Bool.True,
	ids: empty_index(dedup),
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

record_transition : Activity(key), SearchNode(state, event, key), state, DedupId(key), Bool, U64, (state -> Str), Str, U64 -> Activity(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
record_transition = |activity, node, after, after_id, new, next_id, show_state, name, next_depth| {
	previous = activity.events.get(name) ?? empty_event
	loops = previous.self_loops + (
		if dedup_id_eq(after_id, node.id_key) {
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
		return {
			expanded: activity.expanded,
			events,
			goal_hits: activity.goal_hits,
			small: Bool.False,
			ids: empty_index_like(activity.ids),
			states: [],
			resting: Set.empty(),
			edges: Dict.empty(),
		}
	}
	ids = if new {
		index_insert(activity.ids, after_id, next_id)
	} else {
		activity.ids
	}
	states = if new {
		activity.states.append({ label: show_state(after), depth: next_depth })
	} else {
		activity.states
	}
	to = match index_get(ids, after_id) {
		Ok(found_id) => found_id
		Err(_) => 0
	}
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

emit_search_notes! : Model.Options(state, event, key), Sorted(state, event) => {}
emit_search_notes! = |options, rules| {
	if is_fingerprint128(options.dedup) {
		Telemetry.row!(
			29,
			[
				("severity", Telemetry.string("caveat")),
				("code", Telemetry.string("probabilistic_state_dedup")),
				("message", Telemetry.string("Using 128-bit fingerprint state deduplication (`Fingerprint128`) paired with `verify: EveryStep`; distinct states have a ~2^-128 collision probability.")),
				("trust_downgrade", Telemetry.string("caveat")),
			],
		)
	}
	match resolve_por(options, rules) {
		AutoDisabled(reasons) => {
			reason_list = Str.join_with(reasons, ", ")
			Telemetry.row!(
				29,
				[
					("severity", Telemetry.string("info")),
					("code", Telemetry.string("por_auto_disabled")),
					("message", Telemetry.string("Sleep-set partial-order reduction (`independent`) was automatically disabled because the search uses ${reason_list}.")),
					("trust_downgrade", Telemetry.string("none")),
				],
			)
		}
		_ => {}
	}
}

explore_report! : Model.ExploreTarget(state, event, key) => U8
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher, event.is_eq : event, event -> Bool]
explore_report! = |config| {
	machine = config.machine
	options = config.options
	rules = sorted(machine.rules)
	emit_search_notes!(options, rules)
	init_activity = empty_activity(options.dedup)
	emit_msnp!(0, 0, (config.show_state)(machine.init), "", "")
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
	(init_id, _) = make_dedup_id(options.key, options.dedup, machine.init)
	var $activity = {
		..init_activity,
		ids: index_insert(empty_index(options.dedup), init_id, 0),
		states: [{ label: (config.show_state)(machine.init), depth: 0 }],
		goal_hits: $initial_hits,
	}
	while $search.level < options.depth and !$search.frontier.is_empty() and !$search.budget_stopped and dedup_len($search.seen) < options.max_states {
		level = $search.level
		count = $search.frontier.len()
		advanced = advance_search_report!(machine, options, $search, $activity, config.show_state, config.show_event)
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
	report = finish_search(machine, options, $search)
	extent = match report.bounded_reason {
		None => "Exhausted"
		Depth | States => "Bounded"
	}
	report_search!(config, report, $activity, Telemetry.string(extent))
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
	(verdict, status, failure, cycle_start_step) = match report.verdict {
		Holds(Exhausted) => ("Holds", 0, NoFailure, "null")
		Holds(Bounded) => ("Holds", 4, NoFailure, "null")
		Unreached(_) => ("Unreached", 1, NoFailure, "null")
		Violated(issue) => ("Violated", 2, Failure({ rule: issue.rule, trace: issue.trace, stem_len: 0, is_lasso: Bool.False }), "null")
		Deadlock(issue) => ("Deadlock", 2, Failure({ rule: issue.rule, trace: issue.trace, stem_len: 0, is_lasso: Bool.False }), "null")
		Stranded(issue) => ("Stranded", 2, Failure({ rule: issue.rule, trace: issue.trace, stem_len: 0, is_lasso: Bool.False }), "null")
		Unfulfilled({ rule, stem, cycle }) => (
			"Unfulfilled",
			2,
			Failure({ rule, trace: stem.concat(cycle), stem_len: stem.len(), is_lasso: !cycle.is_empty() }),
			if cycle.is_empty() {
				"null"
			} else {
				(stem.len() + 1).to_str()
			},
		)
	}
	bounded_reason = match report.bounded_reason {
		None => "null"
		Depth => Telemetry.string("max_steps")
		States => Telemetry.string("max_states")
	}
	Telemetry.row!(
		1,
		[
			("mode", Telemetry.string("bfs_search")),
			("verdict", Telemetry.string(verdict)),
			("extent", extent),
			("bounded_reason", bounded_reason),
			("cycle_start_step", cycle_start_step),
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

Failure(event) : [NoFailure, Failure({ rule : Str, trace : List(event), stem_len : U64, is_lasso : Bool })]

RuleRole : [Check, Goal, Assumption]

rule_meta : Model.Rule(state, event, truth) -> (Str, Str, RuleRole)
rule_meta = |rule| match rule {
	Always(label, _) => ("always", label, Check)
	StepAlways(label, _) => ("step_always", label, Check)
	AtRest(label, _) => ("at_rest", label, Check)
	AlwaysReachable(label, _) => ("always_reachable", label, Check)
	Eventually(label, _) => ("eventually", label, Check)
	LeadsTo(label, _, _) => ("leads_to", label, Check)
	WeaklyFair(label, _) => ("weakly_fair", label, Assumption)
	StronglyFair(label, _) => ("strongly_fair", label, Assumption)
	Sometimes(label, _) => ("sometimes", label, Goal)
	StepSometimes(label, _) => ("step_sometimes", label, Goal)
}

emit_rule_row! : Str, Str, Str, Str, Bool, Str => {}
emit_rule_row! = |name, kind, verdict, hit_count, blamed, trace_id| Telemetry.row!(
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

report_rules! : Model.ExploreTarget(state, event, key), Model.Report(event), Failure(event), Str, Dict(U64, U64) => {}
report_rules! = |config, report, failure, result, goal_hits| {
	match failure {
		Failure({ rule, trace, stem_len, is_lasso }) => report_trace!(config, 1, rule, "counterexample", trace, report.blamed, stem_len, is_lasso)
		NoFailure => {}
	}
	var $id = 2
	for met in report.reached {
		report_trace!(config, $id, met.rule, "goal_witness", met.trace, [met.rule], 0, Bool.False)
		$id = $id + 1
	}
	var $rule_index = 0
	var $trace_index = 2.U64
	for rule in config.machine.rules {
		(kind, name, role) = rule_meta(rule)
		blamed = report.blamed.contains(name)
		(primary, failed) = match failure {
			Failure(issue) => (issue.rule == name, Bool.True)
			NoFailure => (Bool.False, Bool.False)
		}
		count = goal_hits.get($rule_index) ?? 0
		(verdict, hit_count, trace_id) = match role {
			Assumption => ("assumption", "null", "null")
			Goal => if count > 0 {
				witness_id = $trace_index
				$trace_index = $trace_index + 1
				("reached", count.to_str(), witness_id.to_str())
			} else {
				("unreached", "0", "null")
			}
			Check => if blamed {
				(
					if result == "Stranded" {
						"stranded"
					} else if result == "Unfulfilled" {
						"unfulfilled"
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
		}
		emit_rule_row!(name, kind, verdict, hit_count, blamed, trace_id)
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

step_trace_purpose : Str, Bool, U64, U64 -> Str
step_trace_purpose = |purpose, is_lasso, stem_len, step_idx| {
	if !is_lasso {
		purpose
	} else if step_idx == 0 {
		if (stem_len > 0) "lasso_stem" else "lasso_cycle"
	} else if step_idx <= stem_len {
		"lasso_stem"
	} else {
		"lasso_cycle"
	}
}

report_trace! : Model.ExploreTarget(state, event, key), U64, Str, Str, List(event), List(Str), U64, Bool => {}
report_trace! = |config, trace_id, rule, purpose, trace, triggered, stem_len, is_lasso| {
	machine = config.machine
	var $before = machine.init
	var $step_idx = 0
	empty = if trace.is_empty() {
		triggered
	} else {
		[]
	}
	trace_row!(config, trace_id, rule, step_trace_purpose(purpose, is_lasso, stem_len, $step_idx), $step_idx, "null", $before, $before, empty)
	for event in trace {
		$step_idx = $step_idx + 1
		after = (machine.step)($before, event)
		hits = if $step_idx == trace.len() {
			triggered
		} else {
			[]
		}
		trace_row!(config, trace_id, rule, step_trace_purpose(purpose, is_lasso, stem_len, $step_idx), $step_idx, Telemetry.string((config.show_event)(event)), $before, after, hits)
		$before = after
	}
}

emit_trace_step_row! : U64, Str, Str, U64, Str, Str, List(Field), Str, List(Field), List(Str), List(Str), List(Str) => {}
emit_trace_step_row! = |trace_id, purpose, rule, index, event, before_sum, before_fields, after_sum, after_fields, enabled, disabled, triggered| Telemetry.row!(
	5,
	[
		("trace_id", trace_id.to_str()),
		("trace_purpose", Telemetry.string(purpose)),
		("rule_name", Telemetry.string(rule)),
		("step_idx", index.to_str()),
		("event_name", event),
		("state_before_json", state_json(before_sum, before_fields)),
		("state_after_json", state_json(after_sum, after_fields)),
		("diff_json", state_diff(before_fields, after_fields)),
		("enabled_events_json", json_words(enabled)),
		("disabled_events_json", json_words(disabled)),
		("rules_triggered_json", json_words(triggered)),
	],
)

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
	emit_trace_step_row!(
		trace_id,
		purpose,
		rule,
		index,
		event,
		(config.show_state)(before),
		before_fields,
		(config.show_state)(after),
		after_fields,
		enabled,
		disabled,
		triggered,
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
	dedup = config.options.dedup
	for event in path_trace {
		after = (config.machine.step)($before, event)
		(from_id, _) = make_dedup_id(key, dedup, $before)
		(to_id, _) = make_dedup_id(key, dedup, after)
		from = match index_get(activity.ids, from_id) {
			Ok(found_id) => found_id
			Err(_) => 0
		}
		to = match index_get(activity.ids, to_id) {
			Ok(found_id) => found_id
			Err(_) => 0
		}
		$path = $path.insert((from, to, (config.show_event)(event)))
		$before = after
	}
	edges = activity.edges.keys()
	component = if is_stranded {
		(at_id, _) = make_dedup_id(key, dedup, $before)
		at = match index_get(activity.ids, at_id) {
			Ok(found_id) => found_id
			Err(_) => 0
		}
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

step_report : Model.Machine(state, event), state -> { verdict : Model.StepVerdict(event), steps : U64, outside_index : U64, after : [None, Some(state)] }
	where [state.is_eq : state, state -> Bool]
step_report = |machine, state| {
	rules = sorted(machine.rules)
	match first_broken_indexed(rules.always, state) {
		Broken({ index, rule }) => {
			return {
				verdict: Outside({ rule: rule }),
				steps: 0,
				outside_index: index,
				after: None,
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
				return { verdict: Broken({ rule, event }), steps: $steps, outside_index: 0, after: Some(next) }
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
					outside_index: 0,
					after: None,
				}
			}
			Fine => {}
		}
	}
	{ verdict: Preserved({ events: $steps, reached: $reached }), steps: $steps, outside_index: 0, after: None }
}

first_broken_indexed : List(Held(subject)), subject -> [Fine, Broken({ index : U64, rule : Str })]
first_broken_indexed = |rules, subject| {
	var $idx = 0
	for rule in rules {
		if !(rule.test)(subject) {
			return Broken({ index: $idx, rule: rule.name })
		}
		$idx = $idx + 1
	}
	Fine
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

## A liveness rule held in declaration order.
LivenessRule(state) : {
	id : U64,
	name : Str,
	kind : [Eventually(state -> Bool), LeadsTo(state -> Bool, state -> Bool)],
}

## A machine's rules, sorted by kind.
Sorted(state, event) : {
	always : List(Held(state)),
	goals : List(Held(state)),
	rest : List(Held(state)),
	reachable : List(Held(state)),
	liveness : List(LivenessRule(state)),
	weakly_fair : List(Held(event)),
	strongly_fair : List(Held(event)),
	step_always : List(Held(Model.Transition(state, event))),
	step_goals : List(Held(Model.Transition(state, event))),
}

sorted : List(Model.Rule(state, event, Bool)) -> Sorted(state, event)
sorted = |rules| {
	var $always = []
	var $goals = []
	var $rest = []
	var $reachable = []
	var $liveness = []
	var $weakly_fair = []
	var $strongly_fair = []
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
			Eventually(name, target) => {
				$liveness = $liveness.append({ id: $id, name, kind: Eventually(target) })
			}
			LeadsTo(name, trigger, response) => {
				$liveness = $liveness.append({ id: $id, name, kind: LeadsTo(trigger, response) })
			}
			WeaklyFair(name, matches) => {
				$weakly_fair = $weakly_fair.append({ id: $id, name, test: matches })
			}
			StronglyFair(name, matches) => {
				$strongly_fair = $strongly_fair.append({ id: $id, name, test: matches })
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
	{
		always: $always,
		goals: $goals,
		rest: $rest,
		reachable: $reachable,
		liveness: $liveness,
		weakly_fair: $weakly_fair,
		strongly_fair: $strongly_fair,
		step_always: $step_always,
		step_goals: $step_goals,
	}
}

read_le_u64 : List(U8), U64 -> U64
read_le_u64 = |bytes, offset| {
	var $acc = 0.U64
	for i in 0..<8 {
		b = (bytes.get(offset + i) ?? 0).to_u64()
		$acc = $acc.bitwise_or(b.shl_wrap((i * 8).to_u8_wrap()))
	}
	$acc
}

is_fingerprint128 : [Exact, Fingerprint128(key -> (U64, U64))] -> Bool
is_fingerprint128 = |dedup| match dedup {
	Exact => Bool.False
	Fingerprint128(_) => Bool.True
}

resolve_por : Model.Options(state, event, key), Sorted(state, event) -> PorStatus(event)
resolve_por = |options, rules| match options.independent {
	None => Disabled
	Independent(fn) => {
		var $reasons = []
		if !rules.step_always.is_empty() or !rules.step_goals.is_empty() {
			$reasons = $reasons.append("step rules (`step_always`/`step_sometimes`)")
		}
		if !rules.reachable.is_empty() or !rules.liveness.is_empty() or !rules.weakly_fair.is_empty() or !rules.strongly_fair.is_empty() {
			$reasons = $reasons.append("temporal/liveness/fairness rules")
		}
		if is_fingerprint128(options.dedup) {
			$reasons = $reasons.append("128-bit fingerprint deduplication (`Fingerprint128`)")
		}
		if $reasons.is_empty() {
			Active(fn)
		} else {
			AutoDisabled($reasons)
		}
	}
}

make_dedup_id : (state -> key), [Exact, Fingerprint128(key -> (U64, U64))], state -> (DedupId(key), Try(key, [NotExact]))
make_dedup_id = |key_fn, dedup, state| {
	k = key_fn(state)
	match dedup {
		Exact => (ExactId(k), Ok(k))
		Fingerprint128(fp) => (FpId(fp(k)), Err(NotExact))
	}
}

empty_seen : [Exact, Fingerprint128(key -> (U64, U64))] -> Seen(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_seen = |dedup| match dedup {
	Exact => ExactSeen(Set.empty())
	Fingerprint128(_) => FpSeen(Set.empty())
}

dedup_contains : Seen(key), DedupId(key) -> Bool
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
dedup_contains = |seen, id_key| match (seen, id_key) {
	(ExactSeen(s), ExactId(k)) => s.contains(k)
	(FpSeen(s), FpId(fp)) => s.contains(fp)
	_ => Bool.False
}

dedup_insert : Seen(key), DedupId(key) -> Seen(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
dedup_insert = |seen, id_key| match (seen, id_key) {
	(ExactSeen(s), ExactId(k)) => ExactSeen(s.insert(k))
	(FpSeen(s), FpId(fp)) => FpSeen(s.insert(fp))
	_ => seen
}

dedup_len : Seen(key) -> U64
dedup_len = |seen| match seen {
	ExactSeen(s) => s.len()
	FpSeen(s) => s.len()
}

dedup_id_eq : DedupId(key), DedupId(key) -> Bool
	where [key.is_eq : key, key -> Bool]
dedup_id_eq = |a, b| match (a, b) {
	(ExactId(ka), ExactId(kb)) => ka == kb
	(FpId(fa), FpId(fb)) => fa == fb
	_ => Bool.False
}

empty_index : [Exact, Fingerprint128(key -> (U64, U64))] -> Index(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_index = |dedup| match dedup {
	Exact => ExactIndex(Dict.empty())
	Fingerprint128(_) => FpIndex(Dict.empty())
}

empty_index_like : Index(key) -> Index(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
empty_index_like = |index| match index {
	ExactIndex(_) => ExactIndex(Dict.empty())
	FpIndex(_) => FpIndex(Dict.empty())
}

index_get : Index(key), DedupId(key) -> Try(U64, [KeyNotFound])
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
index_get = |index, id_key| match (index, id_key) {
	(ExactIndex(d), ExactId(k)) => d.get(k)
	(FpIndex(d), FpId(fp)) => d.get(fp)
	_ => Err(KeyNotFound)
}

index_insert : Index(key), DedupId(key), U64 -> Index(key)
	where [key.is_eq : key, key -> Bool, key.to_hash : key, Hasher -> Hasher]
index_insert = |index, id_key, val| match (index, id_key) {
	(ExactIndex(d), ExactId(k)) => ExactIndex(d.insert(k, val))
	(FpIndex(d), FpId(fp)) => FpIndex(d.insert(fp, val))
	_ => index
}

list_contains : List(item), item -> Bool
	where [item.is_eq : item, item -> Bool]
list_contains = |items, wanted| items.contains(wanted)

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

## A labeled transition in the liveness graph, tagged with which weak and strong
## fairness predicates this event satisfies.
LivenessEdge(event) : {
	event : event,
	to : U64,
	wf_taken : List(U64),
	sf_taken : List(U64),
}

## A state in the liveness graph. `wf_enabled` and `sf_enabled` record which
## fairness predicates are enabled on at least one outgoing transition in the
## full state graph (before filtering by `response`), so enabledness stays exact
## inside any restricted subgraph.
LivenessNode(event) : {
	trace : List(event),
	stepped : Bool,
	edges : List(LivenessEdge(event)),
	wf_enabled : List(U64),
	sf_enabled : List(U64),
	trigger : List(Bool),
	response : List(Bool),
}

make_liveness_node : List(event), List(LivenessRule(state)), state -> LivenessNode(event)
make_liveness_node = |trace, rules, state| {
	var $trigger = []
	var $response = []
	for rule in rules {
		match rule.kind {
			Eventually(target) => {
				$trigger = $trigger.append(Bool.False)
				$response = $response.append(target(state))
			}
			LeadsTo(trig, resp) => {
				$trigger = $trigger.append(trig(state))
				$response = $response.append(resp(state))
			}
		}
	}
	{ trace, stepped: Bool.False, edges: [], wf_enabled: [], sf_enabled: [], trigger: $trigger, response: $response }
}

bs_word_count : U64 -> U64
bs_word_count = |bits| if bits == 0 {
	0
} else {
	(bits + 63) // 64
}

bs_empty : U64 -> List(U64)
bs_empty = |words| List.repeat(0, words)

bs_all : U64 -> List(U64)
bs_all = |bits| {
	words = bs_word_count(bits)
	var $out = []
	for i in 0..<words {
		base = i * 64
		rem = bits - base
		word = if rem >= 64 {
			U64.highest
		} else {
			U64.shl_wrap(1, rem.to_u8_wrap()) - 1
		}
		$out = $out.append(word)
	}
	$out
}

bs_from_tests : List(Held(item)), item -> List(U64)
bs_from_tests = |rules, item| {
	words = bs_word_count(rules.len())
	if words == 0 {
		return []
	}
	var $out = List.repeat(0, words)
	var $bit = 0
	for rule in rules {
		if (rule.test)(item) {
			w_idx = $bit // 64
			mask = U64.shl_wrap(1, ($bit % 64).to_u8_wrap())
			prev = $out.get(w_idx) ?? 0
			$out = $out.set(w_idx, prev.bitwise_or(mask)) ?? $out
		}
		$bit = $bit + 1
	}
	$out
}

bs_or : List(U64), List(U64) -> List(U64)
bs_or = |a, b| {
	var $out = []
	for i in 0..<a.len() {
		$out = $out.append((a.get(i) ?? 0).bitwise_or(b.get(i) ?? 0))
	}
	$out
}

bs_and : List(U64), List(U64) -> List(U64)
bs_and = |a, b| {
	var $out = []
	for i in 0..<a.len() {
		$out = $out.append((a.get(i) ?? 0).bitwise_and(b.get(i) ?? 0))
	}
	$out
}

bs_and_not : List(U64), List(U64) -> List(U64)
bs_and_not = |a, b| {
	var $out = []
	for i in 0..<a.len() {
		bw = b.get(i) ?? 0
		$out = $out.append((a.get(i) ?? 0).bitwise_and(bw.bitwise_xor(U64.highest)))
	}
	$out
}

bs_is_empty : List(U64) -> Bool
bs_is_empty = |a| a.all(|w| w == 0)

bs_intersects : List(U64), List(U64) -> Bool
bs_intersects = |a, b| {
	for i in 0..<a.len() {
		if (a.get(i) ?? 0).bitwise_and(b.get(i) ?? 0) != 0 {
			return Bool.True
		}
	}
	Bool.False
}

SubNode(event) : {
	orig_id : U64,
	edges : List(LivenessEdge(event)),
	wf_enabled : List(U64),
	sf_enabled : List(U64),
}

StemParent(event) : [Root, Via({ from : U64, event : event })]

## Check every liveness rule in declaration order and return a lasso
## counterexample (`stem` + `cycle`) for each one that has a fair violation.
## States that were not stepped from (at the depth limit or state budget of a
## bounded search) are excluded from violating subgraphs so every reported lasso
## is final.
check_liveness : List(LivenessNode(event)), List(LivenessRule(state)), U64, U64 -> List({ rule : Str, stem : List(event), cycle : List(event) })
check_liveness = |nodes, rules, wf_count, sf_count| {
	var $issues = []
	var $place = 0
	for rule in rules {
		is_eventually = match rule.kind {
			Eventually(_) => Bool.True
			LeadsTo(_, _) => Bool.False
		}
		match check_liveness_rule(nodes, rule.name, $place, is_eventually, wf_count, sf_count) {
			Ok(issue) => {
				$issues = $issues.append(issue)
			}
			Err(_) => {}
		}
		$place = $place + 1
	}
	$issues
}

check_liveness_rule : List(LivenessNode(event)), Str, U64, Bool, U64, U64 -> Try({ rule : Str, stem : List(event), cycle : List(event) }, [Holds])
check_liveness_rule = |nodes, rule_name, rule_idx, is_eventually, wf_count, sf_count| {
	n = nodes.len()
	if n == 0 {
		return Err(Holds)
	}
	in_neg_q = nodes.map(|node| node.stepped and !(node.response.get(rule_idx) ?? Bool.False))
	var $triggers = []
	if is_eventually {
		if in_neg_q.get(0) ?? Bool.False {
			$triggers = [0]
		}
	} else {
		for u in 0..<n {
			if in_neg_q.get(u) ?? Bool.False {
				match nodes.get(u) {
					Ok(node) if node.trigger.get(rule_idx) ?? Bool.False => {
						$triggers = $triggers.append(u)
					}
					_ => {}
				}
			}
		}
	}
	if $triggers.is_empty() {
		return Err(Holds)
	}

	# Two-queue shortest-stem BFS inside G_{~Q}. `nodes` is ordered by BFS depth
	# from `init`, so `$triggers` is already sorted by `trace.len()`.
	unreached = U64.highest
	var $stem_len = List.repeat(unreached, n)
	var $parent = List.repeat(Root, n)
	var $t_idx = 0
	var $q = []
	var $q_head = 0

	while $t_idx < $triggers.len() or $q_head < $q.len() {
		t_dist = if $t_idx < $triggers.len() {
			t = $triggers.get($t_idx) ?? 0
			match nodes.get(t) {
				Ok(node) => node.trace.len()
				Err(_) => unreached
			}
		} else {
			unreached
		}
		q_dist = match $q.get($q_head) {
			Ok(item) => item.dist
			Err(_) => unreached
		}
		if t_dist <= q_dist and $t_idx < $triggers.len() {
			t = $triggers.get($t_idx) ?? 0
			$t_idx = $t_idx + 1
			if ($stem_len.get(t) ?? unreached) == unreached {
				$stem_len = $stem_len.set(t, t_dist) ?? $stem_len
				$parent = $parent.set(t, Root) ?? $parent
				match nodes.get(t) {
					Ok(node) => {
						for edge in node.edges {
							if (in_neg_q.get(edge.to) ?? Bool.False) and (($stem_len.get(edge.to) ?? unreached) == unreached) {
								$q = $q.append({ u: edge.to, dist: t_dist + 1, from: t, event: edge.event })
							}
						}
					}
					Err(_) => {}
				}
			}
		} else {
			match $q.get($q_head) {
				Ok(item) => {
					$q_head = $q_head + 1
					if ($stem_len.get(item.u) ?? unreached) == unreached {
						$stem_len = $stem_len.set(item.u, item.dist) ?? $stem_len
						$parent = $parent.set(item.u, Via({ from: item.from, event: item.event })) ?? $parent
						match nodes.get(item.u) {
							Ok(node) => {
								for edge in node.edges {
									if (in_neg_q.get(edge.to) ?? Bool.False) and (($stem_len.get(edge.to) ?? unreached) == unreached) {
										$q = $q.append({ u: edge.to, dist: item.dist + 1, from: item.u, event: edge.event })
									}
								}
							}
							Err(_) => {}
						}
					}
				}
				Err(_) => {
					break
				}
			}
		}
	}

	# Check halted states (no enabled events in the full graph) and build the
	# compact reachable subgraph H <= G_{~Q}.
	var $best_halt_len = unreached
	var $best_halt_u = 0
	var $keep = []
	for u in 0..<n {
		d = $stem_len.get(u) ?? unreached
		if d != unreached {
			$keep = $keep.append(u)
			match nodes.get(u) {
				Ok(node) if node.edges.is_empty() => {
					if d < $best_halt_len {
						$best_halt_len = d
						$best_halt_u = u
					}
				}
				_ => {}
			}
		}
	}

	# Build initial compact subgraph H from `$keep`.
	k = $keep.len()
	var $remap = List.repeat(k, n)
	for local_i in 0..<k {
		orig = $keep.get(local_i) ?? 0
		$remap = $remap.set(orig, local_i) ?? $remap
	}
	var $initial_sub = []
	for orig in $keep {
		match nodes.get(orig) {
			Ok(node) => {
				var $sub_edges = []
				for edge in node.edges {
					mapped = $remap.get(edge.to) ?? k
					if mapped < k {
						$sub_edges = $sub_edges.append({ event: edge.event, to: mapped, wf_taken: edge.wf_taken, sf_taken: edge.sf_taken })
					}
				}
				$initial_sub = $initial_sub.append({
					orig_id: orig,
					edges: $sub_edges,
					wf_enabled: node.wf_enabled,
					sf_enabled: node.sf_enabled,
				})
			}
			Err(_) => {}
		}
	}

	# Emerson-Lei SCC pruning for combined Weak + Strong Fairness.
	all_wf = bs_all(wf_count)
	wf_words = bs_word_count(wf_count)
	sf_words = bs_word_count(sf_count)
	var $worklist = [$initial_sub]
	var $best_scc_len = unreached
	var $best_scc_nodes = []
	var $best_scc_entry = 0

	while !$worklist.is_empty() {
		match $worklist.last() {
			Ok(sub) => {
				$worklist = $worklist.drop_last(1)
				sccs = tarjan_sccs(sub)
				for comp in sccs {
					m = sub.len()
					var $in_comp = List.repeat(Bool.False, m)
					for u in comp {
						$in_comp = $in_comp.set(u, Bool.True) ?? $in_comp
					}
					var $all_wf_en = all_wf
					var $any_wf_taken = bs_empty(wf_words)
					var $any_sf_en = bs_empty(sf_words)
					var $any_sf_taken = bs_empty(sf_words)
					for u in comp {
						match sub.get(u) {
							Ok(node) => {
								if wf_words > 0 {
									$all_wf_en = bs_and($all_wf_en, node.wf_enabled)
								}
								if sf_words > 0 {
									$any_sf_en = bs_or($any_sf_en, node.sf_enabled)
								}
								for edge in node.edges {
									if $in_comp.get(edge.to) ?? Bool.False {
										if wf_words > 0 {
											$any_wf_taken = bs_or($any_wf_taken, edge.wf_taken)
										}
										if sf_words > 0 {
											$any_sf_taken = bs_or($any_sf_taken, edge.sf_taken)
										}
									}
								}
							}
							Err(_) => {}
						}
					}
					violated_wf = bs_and_not($all_wf_en, $any_wf_taken)
					if bs_is_empty(violated_wf) {
						violated_sf = bs_and_not($any_sf_en, $any_sf_taken)
						if bs_is_empty(violated_sf) {
							# Fair non-trivial SCC! Pick the vertex with shortest stem.
							var $entry_local = 0
							var $entry_dist = unreached
							var $idx = 0
							for u in comp {
								match sub.get(u) {
									Ok(node) => {
										d = $stem_len.get(node.orig_id) ?? unreached
										if d < $entry_dist {
											$entry_dist = d
											$entry_local = $idx
										}
									}
									Err(_) => {}
								}
								$idx = $idx + 1
							}
							if $entry_dist < $best_scc_len {
								$best_scc_len = $entry_dist
								$best_scc_nodes = compact_subgraph(sub, comp)
								$best_scc_entry = $entry_local
							}
						} else {
							# Prune every vertex where a violated SF predicate is enabled
							# and re-check the remaining sub-SCCs.
							var $survivors = []
							for u in comp {
								match sub.get(u) {
									Ok(node) => {
										if !bs_intersects(node.sf_enabled, violated_sf) {
											$survivors = $survivors.append(u)
										}
									}
									Err(_) => {}
								}
							}
							if !$survivors.is_empty() {
								$worklist = $worklist.append(compact_subgraph(sub, $survivors))
							}
						}
					}
				}
			}
			Err(_) => {
				break
			}
		}
	}

	if $best_halt_len == unreached and $best_scc_len == unreached {
		return Err(Holds)
	}
	if $best_halt_len <= $best_scc_len {
		stem = reconstruct_stem(nodes, $parent, $best_halt_u)
		Ok({ rule: rule_name, stem, cycle: [] })
	} else {
		entry_orig = match $best_scc_nodes.get($best_scc_entry) {
			Ok(node) => node.orig_id
			Err(_) => 0
		}
		stem = reconstruct_stem(nodes, $parent, entry_orig)
		cycle = build_fair_cycle($best_scc_nodes, $best_scc_entry, wf_count, sf_count)
		Ok({ rule: rule_name, stem, cycle })
	}
}

reconstruct_stem : List(LivenessNode(event)), List(StemParent(event)), U64 -> List(event)
reconstruct_stem = |nodes, parent, target| {
	var $rev = []
	var $cur = target
	while Bool.True {
		match parent.get($cur) {
			Ok(Via({ from, event })) => {
				$rev = $rev.append(event)
				$cur = from
			}
			_ => {
				break
			}
		}
	}
	prefix = match nodes.get($cur) {
		Ok(node) => node.trace
		Err(_) => []
	}
	var $out = prefix
	var $i = $rev.len()
	while $i > 0 {
		$i = $i - 1
		match $rev.get($i) {
			Ok(ev) => {
				$out = $out.append(ev)
			}
			Err(_) => {}
		}
	}
	$out
}

compact_subgraph : List(SubNode(event)), List(U64) -> List(SubNode(event))
compact_subgraph = |sub, keep| {
	m = sub.len()
	k = keep.len()
	var $remap = List.repeat(k, m)
	for local_i in 0..<k {
		u = keep.get(local_i) ?? 0
		$remap = $remap.set(u, local_i) ?? $remap
	}
	var $out = []
	for u in keep {
		match sub.get(u) {
			Ok(node) => {
				var $edges = []
				for edge in node.edges {
					mapped = $remap.get(edge.to) ?? k
					if mapped < k {
						$edges = $edges.append({ ..edge, to: mapped })
					}
				}
				$out = $out.append({ ..node, edges: $edges })
			}
			Err(_) => {}
		}
	}
	$out
}

## Iterative Tarjan's SCC algorithm. Returns all non-trivial strongly connected
## components (those with at least two vertices, or a single vertex with a
## self-loop) in O(|V| + |E|) time without recursion.
tarjan_sccs : List(SubNode(event)) -> List(List(U64))
tarjan_sccs = |nodes| {
	k = nodes.len()
	if k == 0 {
		return []
	}
	var $disc = List.repeat(k, k)
	var $low = List.repeat(k, k)
	var $on_stack = List.repeat(Bool.False, k)
	var $tstack = []
	var $next_disc = 0
	var $sccs = []
	var $frames = []

	for start in 0..<k {
		if ($disc.get(start) ?? k) == k {
			$disc = $disc.set(start, $next_disc) ?? $disc
			$low = $low.set(start, $next_disc) ?? $low
			$next_disc = $next_disc + 1
			$tstack = $tstack.append(start)
			$on_stack = $on_stack.set(start, Bool.True) ?? $on_stack
			$frames = [{ u: start, edge_idx: 0 }]

			while !$frames.is_empty() {
				top_i = $frames.len() - 1
				frame = $frames.get(top_i) ?? { u: 0, edge_idx: 0 }
				u = frame.u
				ei = frame.edge_idx
				edge_count = match nodes.get(u) {
					Ok(node) => node.edges.len()
					Err(_) => 0
				}
				if ei < edge_count {
					$frames = $frames.set(top_i, { u, edge_idx: ei + 1 }) ?? $frames
					v = match nodes.get(u) {
						Ok(node) => match node.edges.get(ei) {
							Ok(edge) => edge.to
							Err(_) => u
						}
						Err(_) => u
					}
					if ($disc.get(v) ?? k) == k {
						$disc = $disc.set(v, $next_disc) ?? $disc
						$low = $low.set(v, $next_disc) ?? $low
						$next_disc = $next_disc + 1
						$tstack = $tstack.append(v)
						$on_stack = $on_stack.set(v, Bool.True) ?? $on_stack
						$frames = $frames.append({ u: v, edge_idx: 0 })
					} else if $on_stack.get(v) ?? Bool.False {
						lu = $low.get(u) ?? k
						dv = $disc.get(v) ?? k
						if dv < lu {
							$low = $low.set(u, dv) ?? $low
						}
					}
				} else {
					$frames = $frames.drop_last(1)
					if !$frames.is_empty() {
						parent_u = ($frames.last() ?? { u: 0, edge_idx: 0 }).u
						lp = $low.get(parent_u) ?? k
						lu = $low.get(u) ?? k
						if lu < lp {
							$low = $low.set(parent_u, lu) ?? $low
						}
					}
					if ($low.get(u) ?? k) == ($disc.get(u) ?? k) {
						var $comp = []
						while !$tstack.is_empty() {
							w = $tstack.last() ?? 0
							$tstack = $tstack.drop_last(1)
							$on_stack = $on_stack.set(w, Bool.False) ?? $on_stack
							$comp = $comp.append(w)
							if w == u {
								break
							}
						}
						has_self_loop = if $comp.len() == 1 {
							match nodes.get(u) {
								Ok(node) => node.edges.any(|e| e.to == u)
								Err(_) => Bool.False
							}
						} else {
							Bool.False
						}
						if $comp.len() > 1 or has_self_loop {
							$sccs = $sccs.append($comp)
						}
					}
				}
			}
		}
	}
	$sccs
}

EdgeStep(event) : { from : U64, edge : LivenessEdge(event) }

build_fair_cycle : List(SubNode(event)), U64, U64, U64 -> List(event)
build_fair_cycle = |scc, entry_idx, wf_count, sf_count| {
	wf_words = bs_word_count(wf_count)
	sf_words = bs_word_count(sf_count)
	var $wf_need = match scc.get(entry_idx) {
		Ok(node) => if wf_words > 0 {
			node.wf_enabled
		} else {
			[]
		}
		Err(_) => bs_empty(wf_words)
	}
	var $sf_need = bs_empty(sf_words)
	if sf_words > 0 {
		for node in scc {
			$sf_need = bs_or($sf_need, node.sf_enabled)
		}
	}
	var $cur = entry_idx
	var $cycle = []

	while !bs_is_empty($wf_need) or !bs_is_empty($sf_need) {
		segment = find_nearest_obligation(scc, $cur, $wf_need, $sf_need)
		if segment.is_empty() {
			break
		}
		for edge in segment {
			$cycle = $cycle.append(edge.event)
			if wf_words > 0 {
				$wf_need = bs_and_not($wf_need, edge.wf_taken)
				match scc.get(edge.to) {
					Ok(dst) => {
						$wf_need = bs_and($wf_need, dst.wf_enabled)
					}
					Err(_) => {}
				}
			}
			if sf_words > 0 {
				$sf_need = bs_and_not($sf_need, edge.sf_taken)
			}
			$cur = edge.to
		}
	}

	if $cycle.is_empty() {
		shortest_nonempty_cycle(scc, entry_idx)
	} else if $cur != entry_idx {
		$cycle.concat(shortest_path_events(scc, $cur, entry_idx))
	} else {
		$cycle
	}
}

find_nearest_obligation : List(SubNode(event)), U64, List(U64), List(U64) -> List(LivenessEdge(event))
find_nearest_obligation = |scc, start, wf_need, sf_need| {
	m = scc.len()
	var $seen = List.repeat(Bool.False, m)
	$seen = $seen.set(start, Bool.True) ?? $seen
	var $pred = List.repeat(None, m)
	var $q = [start]
	var $head = 0

	while $head < $q.len() {
		u = $q.get($head) ?? 0
		$head = $head + 1
		match scc.get(u) {
			Ok(node) => {
				for edge in node.edges {
					edge_helps = bs_intersects(wf_need, edge.wf_taken) or bs_intersects(sf_need, edge.sf_taken)
					dest_helps = match scc.get(edge.to) {
						Ok(dst) => !bs_is_empty(bs_and_not(wf_need, dst.wf_enabled))
						Err(_) => Bool.False
					}
					if edge_helps or dest_helps {
						return unwind_edges($pred, u).append(edge)
					}
					if !($seen.get(edge.to) ?? Bool.True) {
						$seen = $seen.set(edge.to, Bool.True) ?? $seen
						$pred = $pred.set(edge.to, Some({ from: u, edge })) ?? $pred
						$q = $q.append(edge.to)
					}
				}
			}
			Err(_) => {}
		}
	}
	[]
}

shortest_nonempty_cycle : List(SubNode(event)), U64 -> List(event)
shortest_nonempty_cycle = |scc, start| {
	m = scc.len()
	var $seen = List.repeat(Bool.False, m)
	var $pred = List.repeat(None, m)
	var $q = []
	match scc.get(start) {
		Ok(node) => {
			for edge in node.edges {
				if edge.to == start {
					return [edge.event]
				}
				if !($seen.get(edge.to) ?? Bool.True) {
					$seen = $seen.set(edge.to, Bool.True) ?? $seen
					$pred = $pred.set(edge.to, Some({ from: start, edge })) ?? $pred
					$q = $q.append(edge.to)
				}
			}
		}
		Err(_) => {}
	}
	var $head = 0
	while $head < $q.len() {
		u = $q.get($head) ?? 0
		$head = $head + 1
		match scc.get(u) {
			Ok(node) => {
				for edge in node.edges {
					if edge.to == start {
						return unwind_edges($pred, u).append(edge).map(|e| e.event)
					}
					if !($seen.get(edge.to) ?? Bool.True) {
						$seen = $seen.set(edge.to, Bool.True) ?? $seen
						$pred = $pred.set(edge.to, Some({ from: u, edge })) ?? $pred
						$q = $q.append(edge.to)
					}
				}
			}
			Err(_) => {}
		}
	}
	[]
}

shortest_path_events : List(SubNode(event)), U64, U64 -> List(event)
shortest_path_events = |scc, start, goal| {
	if start == goal {
		return []
	}
	m = scc.len()
	var $seen = List.repeat(Bool.False, m)
	$seen = $seen.set(start, Bool.True) ?? $seen
	var $pred = List.repeat(None, m)
	var $q = [start]
	var $head = 0
	while $head < $q.len() {
		u = $q.get($head) ?? 0
		$head = $head + 1
		match scc.get(u) {
			Ok(node) => {
				for edge in node.edges {
					if edge.to == goal {
						return unwind_edges($pred, u).append(edge).map(|e| e.event)
					}
					if !($seen.get(edge.to) ?? Bool.True) {
						$seen = $seen.set(edge.to, Bool.True) ?? $seen
						$pred = $pred.set(edge.to, Some({ from: u, edge })) ?? $pred
						$q = $q.append(edge.to)
					}
				}
			}
			Err(_) => {}
		}
	}
	[]
}

unwind_edges : List([None, Some(EdgeStep(event))]), U64 -> List(LivenessEdge(event))
unwind_edges = |pred, target| {
	var $rev = []
	var $cur = target
	while Bool.True {
		match pred.get($cur) {
			Ok(Some({ from, edge })) => {
				$rev = $rev.append(edge)
				$cur = from
			}
			_ => {
				break
			}
		}
	}
	var $out = []
	var $i = $rev.len()
	while $i > 0 {
		$i = $i - 1
		match $rev.get($i) {
			Ok(ev) => {
				$out = $out.append(ev)
			}
			Err(_) => {}
		}
	}
	$out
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

# Telemetry lasso step-purpose alignment (`cycle_start_step = stem.len() + 1`).
expect step_trace_purpose("counterexample", Bool.False, 0, 0) == "counterexample"
expect step_trace_purpose("counterexample", Bool.True, 0, 0) == "lasso_cycle"
expect step_trace_purpose("counterexample", Bool.True, 0, 1) == "lasso_cycle"
expect step_trace_purpose("counterexample", Bool.True, 2, 0) == "lasso_stem"
expect step_trace_purpose("counterexample", Bool.True, 2, 1) == "lasso_stem"
expect step_trace_purpose("counterexample", Bool.True, 2, 2) == "lasso_stem"
expect step_trace_purpose("counterexample", Bool.True, 2, 3) == "lasso_cycle"

# Little-endian 64-bit word assembly for 128-bit BLAKE3 fingerprints.
expect read_le_u64([1, 2, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0], 0) == 513
expect read_le_u64([1, 2, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0], 8) == 3

# POR auto-disable reasons on step, temporal/liveness, and Fingerprint128 rules.
expect {
	opts : Model.Options(U64, [Up, Down], U64)
	opts = { depth: 5, key: itself, independent: Independent(|a, b| a != b) }
	match resolve_por(opts, sorted([Model.step_always("s", |_| Bool.True), Model.eventually("e", |_| Bool.True)])) {
		AutoDisabled(reasons) => reasons.len() == 2
		_ => Bool.False
	}
}

# -- Mutant target name validation -------------------------------------------

validate_mutant_names : List(Model.Mutant(state, event)) -> {}
validate_mutant_names = |mutants| {
	var $seen = Set.empty()
	for mutant in mutants {
		if mutant.name.is_empty() or mutant.name == "baseline" {
			crash "Model.mutants_target: mutant names must be non-empty and cannot be \"baseline\""
		}
		if $seen.contains(mutant.name) {
			crash "Model.mutants_target: duplicate mutant name \"${mutant.name}\""
		}
		$seen = $seen.insert(mutant.name)
	}
}

# -- Crash snapshot encoding (`MSNP`, telemetry tag 28) -----------------------

msnp_state_cap : U64
msnp_state_cap = 8192

msnp_event_cap : U64
msnp_event_cap = 1024

msnp_trace_cap : U64
msnp_trace_cap = 53248

cap_utf8_bytes : Str, U64 -> List(U8)
cap_utf8_bytes = |text, limit| {
	bytes = text.to_utf8()
	if bytes.len() <= limit {
		return bytes
	}
	if limit == 0 {
		return []
	}
	var $end = limit
	if (bytes.get($end) ?? 0).bitwise_and(0xC0) == 0x80 {
		while $end > 0 {
			$end = $end - 1
			if (bytes.get($end) ?? 0).bitwise_and(0xC0) != 0x80 {
				break
			}
		}
	}
	bytes.take_first($end)
}

write_le_u32 : U64 -> List(U8)
write_le_u32 = |value| {
	n = U64.min(value, 4_294_967_295).to_u32_wrap()
	[
		n.bitwise_and(0xFF).to_u8_wrap(),
		n.shr_wrap(8).bitwise_and(0xFF).to_u8_wrap(),
		n.shr_wrap(16).bitwise_and(0xFF).to_u8_wrap(),
		n.shr_wrap(24).bitwise_and(0xFF).to_u8_wrap(),
	]
}

append_trace_line : Str, Str, U64 -> Str
append_trace_line = |existing, next_event, cap| {
	if Str.count_utf8_bytes(existing) >= cap {
		return existing
	}
	if existing.is_empty() {
		next_event
	} else {
		"${existing}\n${next_event}"
	}
}

join_trace_lines : List(event), (event -> Str), U64 -> Str
join_trace_lines = |trace, show_event, cap| {
	var $out = ""
	for ev in trace {
		$out = append_trace_line($out, show_event(ev), cap)
		if Str.count_utf8_bytes($out) >= cap {
			break
		}
	}
	$out
}

msnp_bytes : U8, U64, Str, Str, Str -> List(U8)
msnp_bytes = |phase, depth, state_text, event_text, trace_text| {
	state_slice = cap_utf8_bytes(state_text, msnp_state_cap)
	event_slice = cap_utf8_bytes(event_text, msnp_event_cap)
	trace_slice = cap_utf8_bytes(trace_text, msnp_trace_cap)
	[77, 83, 78, 80, phase]
		.concat(write_le_u32(depth))
		.concat(write_le_u32(state_slice.len()))
		.concat(write_le_u32(event_slice.len()))
		.concat(write_le_u32(trace_slice.len()))
		.concat(state_slice)
		.concat(event_slice)
		.concat(trace_slice)
}

emit_msnp! : U8, U64, Str, Str, Str => {}
emit_msnp! = |phase, depth, state_text, event_text, trace_text| {
	Telemetry.emit!(28, msnp_bytes(phase, depth, state_text, event_text, trace_text))
}

## Execute `walk_target` either on the allocation-free hot loop (`diagnostic == Bool.False`)
## or emitting tag-28 `"MSNP"` (`phase = 4`) pre-step snapshots (`diagnostic == Bool.True`).
walk_run_with_diagnostic! : Model.Machine(state, event), List(U8), Bool => Model.Run(state, event)
	where [state.is_eq : state, state -> Bool]
walk_run_with_diagnostic! = |machine, bytes, diagnostic| {
	if !diagnostic {
		return Model.walk(machine, bytes)
	}
	rules = sorted(machine.rules)
	var $state = machine.init
	var $trace = []
	var $trace_str = ""
	emit_msnp!(4, 0, Str.inspect($state), "", $trace_str)
	var $reached = reached(rules.goals, $state, [])
	match first_broken(rules.always, $state) {
		Broken(rule) => {
			return { trace: $trace, state: $state, reached: $reached, verdict: Violated({ rule: rule }) }
		}
		Fine => {}
	}
	for byte in bytes {
		state_str = Str.inspect($state)
		depth = $trace.len()
		emit_msnp!(4, depth, state_str, "", $trace_str)
		options = (machine.enabled)($state)
		count = options.len()
		if count == 0 {
			break
		}
		event = match options.get(byte.to_u64() % count) {
			Ok(ev) => ev
			Err(_) => {
				break
			}
		}
		ev_str = Str.inspect(event)
		emit_msnp!(4, depth, state_str, ev_str, $trace_str)
		after = (machine.step)($state, event)
		step = { before: $state, event, after }
		emit_msnp!(4, depth, Str.inspect(after), ev_str, $trace_str)
		$state = after
		$trace = $trace.append(event)
		$trace_str = append_trace_line($trace_str, ev_str, msnp_trace_cap)
		either_broken = match first_broken(rules.always, $state) {
			Fine => first_broken(rules.step_always, step)
			Broken(rule) => Broken(rule)
		}
		match either_broken {
			Broken(rule) => {
				return { trace: $trace, state: $state, reached: $reached, verdict: Violated({ rule: rule }) }
			}
			Fine => {}
		}
		$reached = reached(rules.step_goals, step, reached(rules.goals, $state, $reached))
	}
	if !rules.rest.is_empty() {
		state_str = Str.inspect($state)
		depth = $trace.len()
		emit_msnp!(4, depth, state_str, "", $trace_str)
		options = (machine.enabled)($state)
		var $moved = Bool.False
		for ev in options {
			ev_str = Str.inspect(ev)
			emit_msnp!(4, depth, state_str, ev_str, $trace_str)
			if (machine.step)($state, ev) != $state {
				$moved = Bool.True
				break
			}
		}
		if !$moved {
			emit_msnp!(4, depth, state_str, "", $trace_str)
			match first_broken(rules.rest, $state) {
				Broken(rule) => {
					return { trace: $trace, state: $state, reached: $reached, verdict: Deadlock({ rule: rule }) }
				}
				Fine => {}
			}
		}
	}
	{ trace: $trace, state: $state, reached: $reached, verdict: Completed }
}

# -- Symbolic target orchestration & telemetry -------------------------------

lower_machine : Model.SymbolicMachine(state, event) -> SymbolicModel.Machine(state, event)
lower_machine = |machine| {
	vars: machine.vars,
	init: machine.init,
	same: machine.same,
	choose: machine.choose,
	share: machine.share,
	actions: machine.actions,
	rules: Model.sort_rules(machine.rules),
}

run_prove_inductive_target! : Model.ProveInductiveTarget(state, event) => U8
run_prove_inductive_target! = |config| {
	lowered = lower_machine(config.machine)
	match SymbolicModel.prove_inductive_with_metrics(lowered, config.budget) {
		Err(problem) => report_symbolic_problem!(config, "symbolic_inductive", "null", "null", lowered.actions.len(), problem)
		Ok(res) => {
			(cx_rule, cx_states, cx_trace) = match res.counterexample {
				Counterexample(cx) => (cx.rule, cx.states, cx.trace)
				NoCounterexample => ("", [], [])
			}
			(verdict, status, extent, bounded_reason, max_depth, actions_checked, rule_verdict, blamed_rule) = match res.verdict {
				Proved(r) => ("Proved", 0, Telemetry.string("Proved"), "null", "1", r.actions_checked, "held", None)
				BaseViolated(v) => ("BaseViolated", 2, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				BaseCrashes(v) => ("BaseCrashes", 2, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				BaseDeadlock(v) => ("BaseDeadlock", 2, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				NotInductive(v) => ("NotInductive", 1, "null", "null", "1", lowered.actions.len(), "unchecked", Some(v.rule))
				StepCrashes(v) => (
					"StepCrashes",
					2,
					"null",
					"null",
					"1",
					lowered.actions.len(),
					"unchecked",
					match v.origin {
						Rule(name) => Some(name)
						Guard | Step => None
					},
				)
				Stuck(v) => ("Stuck", 2, "null", "null", "0", lowered.actions.len(), "unchecked", Some(v.rule))
				WeakProgressWitness(_) => ("WeakProgressWitness", 1, "null", "null", "0", lowered.actions.len(), "unchecked", None)
				GaveUp(_) => ("GaveUp", 1, "null", Telemetry.string("budget"), "null", lowered.actions.len(), "unchecked", None)
			}
			report_symbolic_run!({
				mode: "symbolic_inductive",
				verdict,
				status,
				extent,
				bounded_reason,
				depth_limit: "null",
				max_depth_reached: max_depth,
				k_bound: "1",
				actions_checked,
				paired_target_name: config.paired_target_name,
				rule_verdict,
				blamed_rule,
				cx_rule,
				cx_states,
				cx_trace,
				rules: config.machine.rules,
				claims: res.claims,
				same: config.machine.same,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
			})
		}
	}
}

run_bmc_target! : Model.BmcTarget(state, event) => U8
run_bmc_target! = |config| {
	lowered = lower_machine(config.machine)
	depth_limit = Telemetry.unsigned(config.depth)
	match SymbolicModel.bmc_with_metrics(lowered, config.depth, config.budget) {
		Err(problem) => report_symbolic_problem!(config, "symbolic_bmc", depth_limit, "null", lowered.actions.len(), problem)
		Ok(res) => {
			(verdict, status, extent, bounded_reason, max_depth, rule_verdict, blamed_rule, cx_rule, cx_states, cx_trace) = match res.verdict {
				Holds(r) => ("Holds", 4, Telemetry.string("Bounded"), Telemetry.string("max_steps"), r.depth.to_str(), "bounded", None, "", [], [])
				Violated(v) => ("Violated", 2, "null", "null", v.depth.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Deadlock(v) => ("Deadlock", 2, "null", "null", v.depth.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Crashes(v) => ("Crashes", 2, "null", "null", v.depth.to_str(), "unchecked", None, "crash", v.states, v.trace)
				WeakProgressWitness(v) => ("WeakProgressWitness", 1, "null", "null", v.depth.to_str(), "unchecked", None, "progress_witness", v.states, v.trace)
				GaveUp(v) => ("GaveUp", 1, "null", Telemetry.string("budget"), v.depth.to_str(), "unchecked", None, "", [], [])
			}
			report_symbolic_run!({
				mode: "symbolic_bmc",
				verdict,
				status,
				extent,
				bounded_reason,
				depth_limit,
				max_depth_reached: max_depth,
				k_bound: "null",
				actions_checked: lowered.actions.len(),
				paired_target_name: config.paired_target_name,
				rule_verdict,
				blamed_rule,
				cx_rule,
				cx_states,
				cx_trace,
				rules: config.machine.rules,
				claims: res.claims,
				same: config.machine.same,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
			})
		}
	}
}

run_prove_k_inductive_target! : Model.ProveKInductiveTarget(state, event) => U8
run_prove_k_inductive_target! = |config| {
	lowered = lower_machine(config.machine)
	depth_limit = Telemetry.unsigned(config.max_k)
	match SymbolicModel.prove_k_inductive_with_metrics(lowered, config.max_k, config.budget) {
		Err(problem) => report_symbolic_problem!(config, "symbolic_k_inductive", depth_limit, depth_limit, lowered.actions.len(), problem)
		Ok(res) => {
			(verdict, status, extent, bounded_reason, max_depth, k_bound, rule_verdict, blamed_rule, cx_rule, cx_states, cx_trace) = match res.verdict {
				Proved(r) => ("Proved", 0, Telemetry.string("Proved"), "null", r.k.to_str(), r.k.to_str(), "held", None, "", [], [])
				Violated(v) => ("Violated", 2, "null", "null", v.depth.to_str(), (v.depth + 1).to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Deadlock(v) => ("Deadlock", 2, "null", "null", v.depth.to_str(), (v.depth + 1).to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				Crashes(v) => ("Crashes", 2, "null", "null", v.depth.to_str(), (v.depth + 1).to_str(), "unchecked", None, "crash", v.states, v.trace)
				NotInductive(v) => ("NotInductive", 1, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				InductiveCrashes(v) => ("InductiveCrashes", 2, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", None, "crash", v.states, v.trace)
				Stuck(v) => ("Stuck", 2, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", Some(v.rule), v.rule, v.states, v.trace)
				WeakProgressWitness(v) => ("WeakProgressWitness", 1, "null", "null", v.k.to_str(), v.k.to_str(), "unchecked", None, "progress_witness", v.states, v.trace)
				GaveUp(v) => ("GaveUp", 1, "null", Telemetry.string("budget"), v.k.to_str(), v.k.to_str(), "unchecked", None, "", [], [])
			}
			report_symbolic_run!({
				mode: "symbolic_k_inductive",
				verdict,
				status,
				extent,
				bounded_reason,
				depth_limit,
				max_depth_reached: max_depth,
				k_bound,
				actions_checked: lowered.actions.len(),
				paired_target_name: config.paired_target_name,
				rule_verdict,
				blamed_rule,
				cx_rule,
				cx_states,
				cx_trace,
				rules: config.machine.rules,
				claims: res.claims,
				same: config.machine.same,
				show_state: config.show_state,
				show_event: config.show_event,
				state_fields: config.state_fields,
			})
		}
	}
}

report_symbolic_problem! : { name : Str, machine : Model.SymbolicMachine(state, event), show_state : state -> Str, show_event : event -> Str, state_fields : state -> List(Field), budget : U64, paired_target_name : Str, .. }, Str, Str, Str, U64, SymbolicModel.Problem => U8
report_symbolic_problem! = |config, mode, depth_limit, k_bound, actions_checked, problem| {
	Telemetry.row!(11, [("claim_index", "0")])
	Telemetry.row!(
		7,
		[
			("claim_index", "0"),
			("name", Telemetry.string("validate_machine")),
			("query_kind", Telemetry.string(mode)),
			("verdict", Telemetry.string("Problem")),
			("conflict_budget", Telemetry.unsigned(config.budget)),
			("error_message", Telemetry.string(Str.inspect(problem))),
		],
	)
	report_symbolic_run!({
		mode,
		verdict: "Error",
		status: 3,
		extent: "null",
		bounded_reason: "null",
		depth_limit,
		max_depth_reached: "null",
		k_bound,
		actions_checked,
		paired_target_name: config.paired_target_name,
		rule_verdict: "unchecked",
		blamed_rule: None,
		cx_rule: "",
		cx_states: [],
		cx_trace: [],
		rules: config.machine.rules,
		claims: [],
		same: config.machine.same,
		show_state: config.show_state,
		show_event: config.show_event,
		state_fields: config.state_fields,
	})
}

report_symbolic_run! : {
	mode : Str,
	verdict : Str,
	status : U8,
	extent : Str,
	bounded_reason : Str,
	depth_limit : Str,
	max_depth_reached : Str,
	k_bound : Str,
	actions_checked : U64,
	paired_target_name : Str,
	rule_verdict : Str,
	blamed_rule : [None, Some(Str)],
	cx_rule : Str,
	cx_states : List(state),
	cx_trace : List(event),
	rules : List(Model.Rule(state, event, Solve.Claim)),
	claims : List(SymbolicModel.ClaimMetric),
	same : state, state -> Solve.Claim,
	show_state : state -> Str,
	show_event : event -> Str,
	state_fields : state -> List(Field),
} => U8
report_symbolic_run! = |info| {
	var $claim_idx = 0.U64
	for claim in info.claims {
		Telemetry.row!(11, [("claim_index", $claim_idx.to_str())])
		Telemetry.row!(
			7,
			[
				("claim_index", $claim_idx.to_str()),
				("name", Telemetry.string(claim.name)),
				("query_kind", Telemetry.string(claim.query_kind)),
				("verdict", Telemetry.string(claim.verdict)),
				("conflict_budget", Telemetry.unsigned(claim.budget)),
				("input_bits", claim.bits.to_str()),
				("solver_variables", claim.vars.to_str()),
				("clauses", claim.clauses.to_str()),
				("conflicts", claim.effort.conflicts.to_str()),
				("decisions", claim.effort.decisions.to_str()),
				("propagations", claim.effort.propagations.to_str()),
				("restarts", claim.effort.restarts.to_str()),
			],
		)
		$claim_idx = $claim_idx + 1
	}
	Telemetry.row!(
		1,
		[
			("mode", Telemetry.string(info.mode)),
			("verdict", Telemetry.string(info.verdict)),
			("extent", info.extent),
			("bounded_reason", info.bounded_reason),
			("depth_limit", info.depth_limit),
			("max_depth_reached", info.max_depth_reached),
			("k_bound", info.k_bound),
			("actions_checked", info.actions_checked.to_str()),
			("paired_target_name", Telemetry.string(info.paired_target_name)),
		],
	)
	has_trace = !info.cx_states.is_empty()
	if has_trace {
		safe_show = |st| match (info.same)(st, st).eval() {
			Ok(_) => (info.show_state)(st)
			Err(_) => "<crashed>"
		}
		safe_fields = |st| match (info.same)(st, st).eval() {
			Ok(_) => (info.state_fields)(st)
			Err(_) => []
		}
		s0 = info.cx_states.get(0) ?? crash "non-empty cx_states"
		sum0 = safe_show(s0)
		f0 = safe_fields(s0)
		triggers0 = if info.cx_trace.is_empty() {
			[info.cx_rule]
		} else {
			[]
		}
		emit_trace_step_row!(1, "counterexample", info.cx_rule, 0, "null", sum0, f0, sum0, f0, [], [], triggers0)
		var $prev_sum = sum0
		var $prev_fields = f0
		var $step_idx = 0
		while $step_idx < info.cx_trace.len() {
			ev = info.cx_trace.get($step_idx) ?? crash "valid cx_trace index"
			next_state = info.cx_states.get($step_idx + 1) ?? s0
			next_sum = safe_show(next_state)
			next_fields = safe_fields(next_state)
			hits = if $step_idx + 1 == info.cx_trace.len() {
				[info.cx_rule]
			} else {
				[]
			}
			emit_trace_step_row!(1, "counterexample", info.cx_rule, $step_idx + 1, Telemetry.string((info.show_event)(ev)), $prev_sum, $prev_fields, next_sum, next_fields, [], [], hits)
			$prev_sum = next_sum
			$prev_fields = next_fields
			$step_idx = $step_idx + 1
		}
	}
	for rule in info.rules {
		(kind, name, role) = rule_meta(rule)
		is_blamed = match info.blamed_rule {
			Some(target) => target == name
			None => Bool.False
		}
		(verdict, hit_count, trace_id) = match role {
			Assumption => ("assumption", "null", "null")
			Goal => ("unchecked", "null", "null")
			Check => if is_blamed {
				(
					"violated",
					"1",
					if has_trace {
						"1"
					} else {
						"null"
					},
				)
			} else {
				(info.rule_verdict, "null", "null")
			}
		}
		emit_rule_row!(name, kind, verdict, hit_count, is_blamed, trace_id)
	}
	info.status
}

# -- Crash-snapshot (`MSNP`) & step_target attribution unit tests ------------

expect cap_utf8_bytes("A€B", 4) == "A€".to_utf8()
expect cap_utf8_bytes("A€", 3) == "A".to_utf8()
expect cap_utf8_bytes("A€", 2) == "A".to_utf8()
expect cap_utf8_bytes("A€", 1) == "A".to_utf8()
expect cap_utf8_bytes("€A", 2) == []

expect {
	encoded = msnp_bytes(2, 0x01020304, "st", "ev", "e0\ne1")
	expected = [
		77,
		83,
		78,
		80,
		2,
		0x04,
		0x03,
		0x02,
		0x01,
		2,
		0,
		0,
		0,
		2,
		0,
		0,
		0,
		5,
		0,
		0,
		0,
		115,
		116,
		101,
		118,
		101,
		48,
		10,
		101,
		49,
	]
	encoded == expected
}

expect {
	over_state = Str.repeat("x", 9000)
	over_event = Str.repeat("y", 1500)
	over_trace = Str.repeat("z", 55000)
	encoded = msnp_bytes(4, 7, over_state, over_event, over_trace)
	encoded.len() == 21 + msnp_state_cap + msnp_event_cap + msnp_trace_cap
}

expect {
	two_rules : Model.Machine(U64, [Up])
	two_rules = {
		init: 0,
		enabled: |_| [Up],
		step: |n, _| n + 1,
		rules: [
			Model.sometimes("g", |n| n == 1),
			Model.always("first", |n| n < 10),
			Model.always("second", |n| n % 2 == 0),
			Model.at_rest("no stall", |n| n == 0),
		],
	}
	r0 = step_report(two_rules, 11)
	r1 = step_report(two_rules, 3)
	r_broken = step_report(two_rules, 8)
	stall_machine : Model.Machine(U64, [Up])
	stall_machine = {
		init: 0,
		enabled: |_| [],
		step: |n, _| n,
		rules: [Model.always("first", |n| n < 10), Model.at_rest("no stall", |n| n == 0)],
	}
	r_stuck = step_report(stall_machine, 4)
	r0.outside_index == 0
		and r1.outside_index == 1
		and r_broken.verdict == Broken({ rule: "second", event: Up })
		and r_broken.after == Some(9)
		and r_stuck.verdict == Stuck({ rule: "no stall" })
		and r_stuck.after == None
}
