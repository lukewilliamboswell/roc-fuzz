## Advanced, type-erased bridge between a typed Roc property and the native
## runner.
##
## Applications normally construct this value with `Fuzz.target`, a `Model`
## or `Bench` constructor, or `Star.suite`, and expose it as `target`. The
## methods here define the small byte-oriented ABI consumed by the embedded
## runner.
Target := [Target({ name : Str, run! : List(U8) => U8, show : List(U8) -> Str, example_count : () -> U64, example : U64 -> { name : Str, revision : Str, bytes : List(U8) }, goals : () -> List(Str) }), Targets(List(Target))].{

	## Construct a target from low-level runner callbacks.
	##
	## `run!` returns zero for a kept input and a non-zero status for a rejected
	## input. Failures should use `crash` or `expect` rather than status codes.
	new : { name : Str, run! : List(U8) => U8, show : List(U8) -> Str, example_count : () -> U64, example : U64 -> { name : Str, revision : Str, bytes : List(U8) } } -> Target
	new = |inner| Target({ name: inner.name, run!: inner.run!, show: inner.show, example_count: inner.example_count, example: inner.example, goals: || [] })

	## Declare goals: named events that some kept input of a campaign must
	## reach. An input reaches a goal by recording an event of that name with
	## [`Star.mark!`](#Star.mark) or by completing a measured region of that
	## name. A campaign is the declared examples, the saved corpus and
	## exploration together.
	##
	## ```roc
	## target = Fuzz.target_with!({
	## 	name: "parse",
	## 	examples: [],
	## 	generator: Fuzz.bytes,
	## 	test!: |input| {
	## 		match parse(input) {
	## 			Ok(_) => Star.mark!("parsed a document")
	## 			Err(_) => Star.mark!("refused a document")
	## 		}
	## 		Fuzz.keep
	## 	},
	## 	show: Str.inspect,
	## }).with_goals(["parsed a document", "refused a document"])
	## ```
	##
	## Every other trace rule is judged on each input. A goal is judged once,
	## over the campaign: the report lists the goals reached, each with the
	## first input that reached it, and the goals never reached. A goal no
	## input reached makes the campaign `inconclusive`. Reaching one is never
	## a finding.
	##
	## The inventory is part of the target, so the runner knows every goal
	## before any input runs. It refuses an inventory whose names are not
	## unique, nonempty and at most 128 bytes each, or that has more than 1024.
	## Calling this again adds to the goals already declared.
	with_goals : Target, List(Str) -> Target
	with_goals = |value, names| match value {
		Target(inner) => {
			declared = inner.goals
			Target({ ..inner, goals: || declared().concat(names) })
		}
		Targets(_) => crash "declare goals on each member before combining them with Star.suite"
	}

	## Declare performance budgets: what one kept input may cost. An input
	## over budget is a failure, saved, replayed and minimized like a crash.
	##
	## ```roc
	## target = Fuzz.target_with!({ ... }).with_budget([MaxInstructionsPerByte(2_000), MaxAllocs(100), MaxStackBytes(64_000)])
	## ```
	##
	## Instructions are retired instructions of the call into the property,
	## judged on the minimum of five runs; every other quantity is exact. A
	## per-byte budget divides by the input length, or by 32 for a shorter
	## input. A command-line `--max-...` option for the same quantity replaces
	## the declared one for that run.
	##
	## The budgets travel to the runner in the goal inventory under the
	## reserved prefix `roc-fuzz-budget:`; they are not goals.
	with_budget : Target, List([MaxInstructions(U64), MaxInstructionsPerByte(U64), MaxAllocs(U64), MaxAllocsPerByte(U64), MaxAllocBytes(U64), MaxAllocBytesPerByte(U64), MaxPeakLiveBytes(U64), MaxReallocMovedBytes(U64), MaxStackBytes(U64)]) -> Target
	with_budget = |value, budgets| {
		names = budgets.map(
			|b| {
				spec = match b {
					MaxInstructions(n) => "max-instructions=${n.to_str()}"
					MaxInstructionsPerByte(n) => "max-instructions-per-byte=${n.to_str()}"
					MaxAllocs(n) => "max-allocs=${n.to_str()}"
					MaxAllocsPerByte(n) => "max-allocs-per-byte=${n.to_str()}"
					MaxAllocBytes(n) => "max-alloc-bytes=${n.to_str()}"
					MaxAllocBytesPerByte(n) => "max-alloc-bytes-per-byte=${n.to_str()}"
					MaxPeakLiveBytes(n) => "max-peak-live-bytes=${n.to_str()}"
					MaxReallocMovedBytes(n) => "max-realloc-moved-bytes=${n.to_str()}"
					MaxStackBytes(n) => "max-stack-bytes=${n.to_str()}"
				}
				"roc-fuzz-budget:${spec}"
			},
		)
		match value {
			Target(inner) => {
				declared = inner.goals
				Target({ ..inner, goals: || declared().concat(names) })
			}
			Targets(_) => crash "declare budgets on each member before combining them with Star.suite"
		}
	}

	## The goals this target declares, in declaration order.
	goals : Target -> List(Str)
	goals = |value| match value {
		Target(inner) => (inner.goals)()
		Targets(_) => crash "select a suite member before using its bridge callbacks"
	}

	## Assemble a flat inventory for the native runner. Prefer `Star.suite`.
	new_suite : List(Target) -> Target
	new_suite = |properties| {
		var $members = []
		for member in properties {
			match member {
				Target(_) => {
					$members = $members.append(member)
				}
				Targets(values) => {
					$members = $members.concat(values)
				}
			}
		}
		Targets($members)
	}

	## Number of independently selectable properties.
	count : Target -> U64
	count = |value| match value {
		Target(_) => 1
		Targets(values) => values.len()
	}

	## Select a member without decoding or changing its corpus bytes.
	get : Target, U64 -> Try(Target, [OutOfBounds])
	get = |value, index| match value {
		Target(_) => if index == 0 {
			Ok(value)
		} else {
			Err(OutOfBounds)
		}
		Targets(values) => values.get(index)
	}

	## Return the human-readable target name reported by the executable.
	name : Target -> Str
	name = |value| match value {
		Target(inner) => inner.name
		Targets(_) => crash "select a suite member before using its bridge callbacks"
	}

	## Decode and test one raw input, returning the runner status code.
	##
	## This is effectful so a target may read the platform's allocation
	## counters (see `Star.alloc_count!`). A target whose property needs no
	## effects can still be written as a plain pure function
	## a pure body
	## satisfies this signature unchanged.
	run! : Target, List(U8) => U8
	run! = |value, input| match value {
		Target(inner) => (inner.run!)(input)
		Targets(_) => crash "select a suite member before using its bridge callbacks"
	}

	## Decode one raw input into a human-readable typed value.
	show : Target, List(U8) -> Str
	show = |value, input| match value {
		Target(inner) => (inner.show)(input)
		Targets(_) => crash "select a suite member before using its bridge callbacks"
	}

	## Number of source-declared examples, independent of corpus retention.
	example_count : Target -> U64
	example_count = |value| match value {
		Target(inner) => (inner.example_count)()
		Targets(_) => crash "select a suite member before using its bridge callbacks"
	}

	## Prepare one source example as corpus bytes. The native host copies the
	## returned fields and releases all temporary Roc values before execution.
	example : Target, U64 -> { name : Str, revision : Str, bytes : List(U8) }
	example = |value, index| match value {
		Target(inner) => (inner.example)(index)
		Targets(_) => crash "select a suite member before using its bridge callbacks"
	}
}
