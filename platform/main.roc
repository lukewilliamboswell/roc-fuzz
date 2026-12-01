## roc-star, correctness and performance tooling for pure Roc code: typed,
## coverage-guided fuzz targets with a self-contained libFuzzer runner, state
## machines searched and fuzzed with `Model`, proofs about fixed-width integer
## arithmetic with `Solve`, and benchmark workloads that `TARGET bench`
## measures with `Bench`. Start with the `Fuzz` module for fuzz targets. `Star`
## is the utility module every kind of target shares: suites, measured regions,
## allocation counters and assertions, and trace events and rules. `Target` is
## the value a target expression makes, and its `with_goals` declares what a
## campaign must reach. `Arbitrary` is an advanced interface for custom
## generators.
platform "roc-star"
	requires {
		target : Target
	}
	exposes [Arbitrary, Bench, Fuzz, Health, Model, Solve, Star, Target]
	packages { sat: "https://github.com/lukewilliamboswell/rocsat/releases/download/0.0.2/3vAUWAXKSUvBxELd63BG4FjmGjgrJoHscu2GVFQTHhu.tar.zst" }
	provides {
		"roc_star_bench_floor": bench_floor_for_host!,
		"roc_star_budgets": budgets_for_host,
		"roc_star_build": build_for_host,
		"roc_star_example": example_for_host,
		"roc_star_example_count": example_count_for_host,
		"roc_star_goals": goals_for_host,
		"roc_star_kind": kind_for_host,
		"roc_star_mutant_count": mutant_count_for_host,
		"roc_star_mutant_name": mutant_name_for_host,
		"roc_star_mutant_seconds": mutant_seconds_for_host,
		"roc_star_mutant_target": mutant_target_for_host,
		"roc_star_name": name_for_host,
		"roc_star_paired_target": paired_target_for_host,
		"roc_star_plan": plan_for_host,
		"roc_star_run": run_for_host!,
		"roc_star_show": show_for_host,
		"roc_star_target_count": target_count_for_host,
	}
	hosted {
		"roc_star_alloc_count": Star.alloc_count!,
		"roc_star_before": Star.before!,
		"roc_star_bench_done": Bench.done!,
		"roc_star_bench_input": Bench.input!,
		"roc_star_bench_size": Bench.size!,
		"roc_star_bench_start": Bench.start!,
		"roc_star_bench_stop": Bench.stop!,
		"roc_star_bench_wants_size": Bench.wants_size!,
		"roc_star_count": Star.count!,
		"roc_star_dealloc_count": Star.dealloc_count!,
		"roc_star_diagnostic_mode": Telemetry.diagnostic_mode!,
		"roc_star_forbidden": Star.forbidden!,
		"roc_star_live_alloc_count": Star.live_alloc_count!,
		"roc_star_mark": Star.mark!,
		"roc_star_prepare_return_box": Star.prepare_return_box!,
		"roc_star_realloc_count": Star.realloc_count!,
		"roc_star_requested_bytes": Star.requested_bytes!,
		"roc_star_scope_finish": Star.scope_finish!,
		"roc_star_scope_finish_return": Star.scope_finish_return!,
		"roc_star_scope_start": Star.scope_start!,
		"roc_star_telemetry_emit": Telemetry.emit!,
	}
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libfuzzer.a", "libc++.a", "libc++abi.a", "libunwind.a", "libc.a", "libzigc.a", "libcompiler_rt.a", "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64mac: { inputs: ["libhost.a", app, "libfuzzer.a", "libc++abi.a", "libc++.a", "libcompiler_rt.a"] },
	}

import Arbitrary
import Bench
import Fuzz
import Health
import Model
import Solve
import Star
import Target
import Telemetry

# `target` holds functions, so it is not a constant: every function that names
# it evaluates it again. Only `build_for_host` does. The host calls it once in
# a process, holds the box, and passes it back to each of the others.
build_for_host : () -> Box(Target)
build_for_host = || Box.box(target)

target_count_for_host : Box(Target) -> U64
target_count_for_host = |built| Box.unbox(built).count()

selected : Box(Target), U64 -> Target
selected = |built, index| Box.unbox(built).get(index) ?? crash "target index is outside the suite inventory"

name_for_host : Box(Target), U64 -> Str
name_for_host = |built, index| selected(built, index).name()

example_count_for_host : Box(Target), U64 -> U64
example_count_for_host = |built, index| selected(built, index).example_count()

example_for_host : Box(Target), U64, U64 -> { name : Str, revision : Str, bytes : List(U8), shown_sha256 : Str }
example_for_host = |built, member, index| selected(built, member).example(index)

goals_for_host : Box(Target), U64 -> List(Str)
goals_for_host = |built, index| selected(built, index).goals()

run_for_host! : Box(Target), U64, List(U8) => U8
run_for_host! = |built, index, input| selected(built, index).run!(input)

show_for_host : Box(Target), U64, List(U8) -> Str
show_for_host = |built, index, input| selected(built, index).show(input)

kind_for_host : Box(Target), U64 -> Target.Kind
kind_for_host = |built, index| selected(built, index).kind()

mutant_count_for_host : Box(Target), U64 -> U64
mutant_count_for_host = |built, index| selected(built, index).mutant_count()

mutant_name_for_host : Box(Target), U64, U64 -> Str
mutant_name_for_host = |built, index, slot| selected(built, index).mutant_name(slot)

mutant_target_for_host : Box(Target), U64, U64 -> Box(Target)
mutant_target_for_host = |built, index, slot| Box.box(selected(built, index).mutant_target(slot))

mutant_seconds_for_host : Box(Target), U64 -> U64
mutant_seconds_for_host = |built, index| selected(built, index).mutant_seconds()

paired_target_for_host : Box(Target), U64 -> Str
paired_target_for_host = |built, index| selected(built, index).paired_target()

budgets_for_host : Box(Target), U64 -> List(Target.Budget)
budgets_for_host = |built, index| selected(built, index).budgets()

plan_for_host : Box(Target), U64 -> Target.Plan
plan_for_host = |built, index| selected(built, index).plan()

bench_floor_for_host! : () => U8
bench_floor_for_host! = || Bench.empty_run!()
