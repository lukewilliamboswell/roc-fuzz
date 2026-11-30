app [target] { star: platform "../../../platform/main.roc" }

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
	],
)

target = Star.suite([model, proof, queries])
