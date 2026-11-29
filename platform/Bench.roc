import Star
import Target

## Benchmark workloads: code run on purpose-built inputs to measure what it
## costs, not to search for failures.
##
## A workload is a value of the same `Target` type as a fuzz target, so it
## lives in the same app file and joins the same `Star.suite`:
##
## ```roc
## target = Star.suite([
## 	parse_round_trip,
## 	Bench.workload({
## 		name: "scan escapes",
## 		sizes: [256, 1024, 4096, 16384],
## 		setup: |n| escapes(n),
## 		run: |doc| scan(doc),
## 	}),
## 	Bench.scenario({ name: "parse config", setup: || sample_config, run: |text| parse(text) }),
## ])
## ```
##
## `TARGET bench` runs every workload of the executable (or the ones named on
## the command line). For each case it calls `setup` and then `run` many
## times, measuring only `run`: time, allocations, and retired instructions
## and cycles when hardware counters are available. It then records CPU and
## allocation profiles for the same case. A sized workload reports how each cost and
## each function grows with the size. Build without `--fuzz` (`roc build
## --debug`) for undistorted numbers. `check`, `explore` and the other
## correctness commands skip workloads.
##
## `setup` is not measured and builds a fresh input for every run. The
## runner keeps that input alive until the measurement of `run` ends, so
## releasing it is not counted, and `run` shares it: a `run` that updates its
## input in place copies it first: use [`in_place`](#Bench.in_place) when
## updating the input is the operation.
## `run`'s result is handed to the runner and released after the
## measurement, so the work that produces it cannot be optimised away.
Bench := [].{

	## A workload measured at each of `sizes`. `setup` builds the input for
	## one size; `run` is the code being measured. Sizes are the numbers the
	## growth fits use, so pick them to span at least a factor of four, ideally
	## doubling, e.g. `[1024, 2048, 4096, 8192, 16384]`.
	workload : { name : Str, sizes : List(U64), setup : U64 -> a, run : a -> b } -> Target
	workload = |config| {
		setup = config.setup
		run = config.run
		Bench.workload!({ name: config.name, sizes: config.sizes, setup!: |n| setup(n), run!: |input| run(input) })
	}

	## Effectful sibling of [`workload`](#Bench.workload).
	workload! : { name : Str, sizes : List(U64), setup! : U64 => a, run! : a => b } -> Target
	workload! = |config| {
		setup! = config.setup!
		run! = config.run!
		sized(config.name, config.sizes, |n| measured!(setup!(n), run!))
	}

	## A workload whose point is updating its input in place, such as
	## inserting into a prefilled structure. `update` owns its input, so an
	## update in place does not copy it, and returns the updated value, which
	## is released after the measurement like any result. Use
	## [`workload`](#Bench.workload) for anything else: there the input stays
	## shared with the runner, so updating it copies it first.
	in_place : { name : Str, sizes : List(U64), setup : U64 -> a, update : a -> a } -> Target
	in_place = |config| {
		setup = config.setup
		update = config.update
		Bench.in_place!({ name: config.name, sizes: config.sizes, setup!: |n| setup(n), update!: |input| update(input) })
	}

	## Effectful sibling of [`in_place`](#Bench.in_place).
	in_place! : { name : Str, sizes : List(U64), setup! : U64 => a, update! : a => a } -> Target
	in_place! = |config| {
		setup! = config.setup!
		update! = config.update!
		sized(config.name, config.sizes, |n| owned!(setup!(n), update!))
	}

	## One fixed case with no size axis, such as a realistic document.
	scenario : { name : Str, setup : () -> a, run : a -> b } -> Target
	scenario = |config| {
		setup = config.setup
		run = config.run
		Bench.scenario!({ name: config.name, setup!: || setup(), run!: |input| run(input) })
	}

	## Effectful sibling of [`scenario`](#Bench.scenario).
	scenario! : { name : Str, setup! : () => a, run! : a => b } -> Target
	scenario! = |config| {
		setup! = config.setup!
		run! = config.run!
		Target.new({
			name: config.name,
			example_count: || 1,
			example: |_| { name: "scenario", revision: "1", bytes: [] },
			run!: |_| measured!(setup!(), run!),
			show: |_| "scenario",
		}).with_goals([scenario_kind])
	}
}

# The kind travels in the goal inventory under a reserved prefix, and the
# measured region is a `Star.measure!` region with a reserved label: the
# runner measures only between its start and the moment the result is handed
# over. Both are stand-ins for real fields of the platform interface.
workload_kind : Str
workload_kind = "roc-star-bench:workload"

scenario_kind : Str
scenario_kind = "roc-star-bench:scenario"

sized : Str, List(U64), (U64 => U8) -> Target
sized = |name, sizes, case!| Target.new({
	name,
	example_count: || sizes.len(),
	example: |index| match sizes.get(index) {
		Ok(n) => { name: "size ${n.to_str()}", revision: "1", bytes: Str.to_utf8(n.to_str()) }
		Err(_) => crash "bench case index is outside the declared sizes"
	},
	run!: |encoded| case!(U64.from_str(Str.from_utf8(encoded) ?? "0") ?? 0),
	show: |encoded| "size ${Str.from_utf8_lossy(encoded)}",
}).with_goals([workload_kind])

# `update!` owns its input; what it returns is released after the region.
owned! : a, (a => a) => U8
owned! = |input, update!| {
	_ = Star.measure!("roc-star-bench:run", || update!(input))
	0
}

# The region returns the input next to the result, so the input is still
# alive when the measurement stops: releasing it after `run` is the runner's
# work, not the operation's. Holding it also means `run` shares it, so an
# update in place copies it first.
measured! : a, (a => b) => U8
measured! = |input, run!| {
	_ = Star.measure!("roc-star-bench:run", || { result: run!(input), input })
	0
}
