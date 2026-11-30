app [target] { star: platform "../../../platform/main.roc" }

import star.Bench
import star.Fuzz
import star.Model
import star.Solve
import star.Star

counter : Model.Machine(U8, [Up, Down, Wait])
counter = {
	init: 0,
	enabled: |n| if n == 0 {
		[Up, Wait]
	} else if n == 3 {
		[Down, Wait]
	} else {
		[Up, Down, Wait]
	},
	step: |n, event| match event {
		Up => n + 1
		Down => n - 1
		Wait => n
	},
	rules: [
		Model.always("counter never exceeds three", |n| n <= 3),
		Model.sometimes("counter reaches three", |n| n == 3),
	],
}

model = Model.explore_target({
	name: "counter-model",
	machine: counter,
	options: { depth: 8, key: |n| n },
	show_state: |n| n.to_str(),
	show_event: |event| Str.inspect(event),
	state_fields: |n| [{ key: "count", value: n.to_str() }],
	events: [Up, Down, Wait],
	paired_target_name: "counter-walk",
})

proof = Solve.prove_target({
	name: "wrapping-add",
	vars: Solve.u8,
	claim: |x| (x.plus_wrap(1).minus_wrap(1)).eq(x),
	variable_names: ["x"],
})

queries = Solve.group(
	"counter-queries",
	[
		Solve.find_spec({
			name: "near-two",
			vars: Solve.u8,
			claim: |count| count.lt(4),
			variable_names: ["count"],
			proposed: [2],
		}),
		Solve.enumerate_spec({
			name: "all-counts",
			vars: Solve.u8,
			claim: |count| count.lt(4),
			variable_names: ["count"],
			limit: 5,
		}),
		Solve.ask_spec({
			name: "three-by-assumption",
			vars: Solve.u8,
			claim: |count| count.lt(4),
			extras: |count| [count.eq(3)],
			query: { near: [0], assuming: [0], within: Solve.default_budget },
			variable_names: ["count"],
		}),
	],
)

walk = Model.walk_target({
	name: "counter-walk",
	machine: counter,
	examples: [Fuzz.example({ name: "up-three", revision: "1", make: || [0.U8, 0, 0] })],
})

workload = Bench.workload({
	name: "scan-list",
	cases: [16.U64, 64, 256],
	setup: |size| List.repeat(1.U64, size),
	run: |values| values.fold(0.U64, |sum, value| sum + value),
})

target = Star.suite([workload, model, walk, proof, queries])
