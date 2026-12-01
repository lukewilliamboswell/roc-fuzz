import Target

## Utilities shared by every kind of target: fuzz targets, `Model` targets and
## `Bench` workloads.
##
## [`suite`](#Star.suite) combines several targets into one executable.
## [`measure!`](#Star.measure) records the allocations of a named region, the
## allocation counters and [`expect_allocs_at_most!`](#Star.expect_allocs_at_most)
## assert allocation bounds, and [`mark!`](#Star.mark) and
## [`trace_rules!`](#Star.trace_rules) record and constrain the events of a run.
##
## ```roc
## target = Star.suite([
## 	Fuzz.target({ name: "decode", examples: [], test: decodes, show: Str.inspect }),
## 	Fuzz.target_with!({
## 		name: "push in place",
## 		examples: [],
## 		generator: Fuzz.list(Fuzz.u8, 64),
## 		test!: |items| {
## 			_ = Star.expect_allocs_at_most!(1, || List.append(items, 0))
## 			Fuzz.keep
## 		},
## 		show: Str.inspect,
## 	}),
## ])
## ```
Star := [].{

	## Compile several named targets into one executable. Select one with
	## `--target=NAME`; `--list-targets` lists the inventory. Members may be fuzz
	## targets, `Model` searches and fuzz targets, `Solve` queries, and `Bench`
	## workloads or scenarios. Run `TARGET suite` to execute the members in
	## series and save their evidence in a SQLite report.
	suite : List(Target) -> Target
	suite = |properties| {
		combined = Target.new_suite(properties)
		if combined.count() == 0 {
			crash "a suite needs at least one target"
		}
		var $names = Set.empty()
		for index in (0.U64).until(combined.count()) {
			member = combined.get(index) ?? crash "invalid suite inventory"
			name = member.name()
			if name.is_empty() {
				crash "suite target ${index.to_str()} has an empty name; every target in a suite needs a name"
			}
			if $names.contains(name) {
				crash "two suite targets are named \"${name}\"; target names in a suite must be unique"
			}
			$names = $names.insert(name)
		}
		combined
	}

	## Total application allocations the platform has served this process so far.
	## Private measurement ownership containers are excluded from all counters.
	##
	## Read it before and after a region of code and subtract to count that
	## region's allocations. Counts every `roc_alloc` and `roc_realloc`; a
	## reallocation counts as one allocation.
	##
	## The absolute value is meaningless across runs -- the counter is
	## process-wide and the fuzzer reuses the process for millions of inputs --
	## so always assert on a difference, never on the raw number.
	alloc_count! : () => U64

	## Allocations served but not yet freed.
	##
	## A region that frees everything it allocates leaves this unchanged. Use
	## it to assert that a property does not leak; see
	## [`expect_no_leaks!`](#Star.expect_no_leaks).
	live_alloc_count! : () => U64

	## `roc_realloc` calls the platform has served this process so far.
	##
	## Like [`alloc_count!`](#Star.alloc_count), it is process-wide and never
	## reset, so only a difference across a region is meaningful.
	realloc_count! : () => U64

	## `roc_dealloc` calls the platform has served this process so far.
	##
	## A reallocation frees the block it replaces without counting a
	## deallocation. Only a difference across a region is meaningful.
	dealloc_count! : () => U64

	## Bytes requested from the platform's allocator this process so far.
	##
	## An allocation adds its requested length and a reallocation adds the full
	## new length it asks for, whether it grows or shrinks the block. A
	## deallocation adds nothing, and a zero-length request adds zero. This is
	## allocator traffic: it is not the heap still in use, the process's
	## resident memory, or the bytes a reallocation copies. A request the
	## allocator cannot serve ends the process, so every request a completed
	## region made is counted. Arithmetic overflow fails explicitly rather than
	## wrapping or saturating. Only a difference across a region is meaningful.
	requested_bytes! : () => U64

	## Inclusive allocator observations for one named region. Only Roc allocator
	## hooks count; private measurement containers and host bookkeeping are
	## excluded. Peaks include
	## entry-live memory and the actual old/new overlap during reallocations.
	Stats : { allocs : U64, reallocs : U64, deallocs : U64, requested_bytes : U64, entry_live_allocs : U64, entry_live_bytes : U64, exit_live_allocs : U64, exit_live_bytes : U64, peak_live_bytes : U64 }

	## Native scope engine entry point. Prefer start_measure! or measure!.
	scope_start! : Str => U64

	## Native scope engine completion. Invalid or out-of-order scopes fail.
	scope_finish! : U64 => Stats

	## Internal ownership fence preparation. The following return container is
	## platform bookkeeping and is excluded from every allocation observation.
	prepare_return_box! : () => {}

	## Complete a region while the opaque return container owns every returned
	## value. Transfers that container back unchanged; applications use measure!.
	scope_finish_return! : U64, Box(a) => { value : Box(a), stats : Stats }

	## An open named measurement and logical trace region. Finish exactly once.
	Measurement := { id : U64 }.{

		## Complete this measurement, retaining values alive at this boundary.
		finish! : Measurement => Stats
		finish! = |measurement| Star.scope_finish!(measurement.id)
	}

	## Start a manual window using the same engine as measure!.
	start_measure! : Str => Measurement
	start_measure! = |label| Measurement.{ id: Star.scope_start!(label) }

	## Run body! once and automatically record its named allocation statistics.
	## Nested windows are inclusive; the returned value is alive at the boundary.
	measure! : Str, (() => a) => { value : a, stats : Stats }
	measure! = |label, body!| {
		measurement = Star.start_measure!(label)
		value = body!()
		# Opaque host ownership keeps every part of the return alive through
		# finish, including fields the caller discards. The container is marked
		# bookkeeping in every enclosing scope and in the allocator counters.
		Star.prepare_return_box!()
		finished = Star.scope_finish_return!(measurement.id, Box.box(value))
		{ value: Box.unbox(finished.value), stats: finished.stats }
	}

	## Record a direct event in the current logical trace region. An event
	## named after a goal the target declares with `with_goals` also reaches
	## that goal for this input; see [`Target.with_goals`](#Target.with_goals).
	mark! : Str => {}

	## Require both named events and every first occurrence before every second.
	## Register before any direct event or completed child region occurs.
	before! : Str, Str => {}

	## Require exactly count occurrences in the current region. Register first.
	count! : Str, U64 => {}

	## Forbid an event in the current region. Register before events begin.
	forbidden! : Str => {}

	## A source-declared rule over direct marks and completed child regions.
	TraceRule := [Before(Str, Str), Count(Str, U64), Forbidden(Str)]

	## Register all rules before emitting events. Validation is independent of
	## the bounded diagnostic trace, so truncation cannot hide a violation.
	trace_rules! : List(TraceRule) => {}
	trace_rules! = |rules| {
		for rule in rules {
			match rule {
				Before(first, second) => Star.before!(first, second)
				Count(event, count) => Star.count!(event, count)
				Forbidden(event) => Star.forbidden!(event)
			}
		}
	}

	## Crash unless `body!` performs at most `limit` allocations.
	##
	## This is the allocation analogue of a property assertion: it turns a
	## silent performance regression, such as a builtin that stops mutating a
	## uniquely owned value in place, into a target failure.
	expect_allocs_at_most! : U64, (() => a) => a
	expect_allocs_at_most! = |limit, body!| {
		before = Star.alloc_count!()
		value = body!()
		allocations = Star.alloc_count!() - before
		if allocations > limit {
			crash "expected at most ${limit.to_str()} allocations, but ${allocations.to_str()} were performed"
		}
		value
	}

	## Crash unless `body!` performs at least `limit` allocations.
	##
	## This is useful for copy-on-write invariants: an operation on shared
	## storage must allocate rather than mutate an alias in place.
	expect_allocs_at_least! : U64, (() => a) => a
	expect_allocs_at_least! = |limit, body!| {
		before = Star.alloc_count!()
		value = body!()
		allocations = Star.alloc_count!() - before
		if allocations < limit {
			crash "expected at least ${limit.to_str()} allocations, but ${allocations.to_str()} were performed"
		}
		value
	}

	## Crash unless `body!` frees everything it allocated.
	##
	## The result is dropped before the balance is read, so a value that is
	## still alive does not read as a leak.
	expect_no_leaks! : (() => a) => {}
	expect_no_leaks! = |body!| {
		before = Star.live_alloc_count!()
		_ = body!()
		after = Star.live_alloc_count!()
		if after > before {
			crash "expected no leaked allocations, but ${(after - before).to_str()} were still outstanding"
		}
		{}
	}
}
