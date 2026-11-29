app [target] { star: platform "../../platform/main.roc" }

# A suite that keeps a correctness target and the workloads that measure the
# same code side by side.
#
#     roc build --debug examples/bench/jsonBench.roc --output=json-bench
#     ./json-bench bench                         # every workload
#     ./json-bench bench "encode and parse numbers"
#     ./json-bench --target=json-round-trip check

import star.Bench
import star.Fuzz
import star.Star

round_trip! : U64 => Fuzz.Outcome
round_trip! = |input| {
	decoded : Try(U64, _)
	decoded = Json.parse(Json.to_str(input))
	match decoded {
		Ok(value) if value == input => Fuzz.keep
		_ => crash "JSON round trip changed the value"
	}
}

## `n` deterministic numbers of 1 to 13 digits, so their text lengths vary.
numbers : U64 -> List(U64)
numbers = |n| {
	var $out = List.with_capacity(n)
	var $i = 0
	while $i < n {
		$out = $out.append((($i * 2654435761) % 1000000007) * ($i % 10000))
		$i = $i + 1
	}
	$out
}

encode_and_parse : List(U64) -> Try(List(U64), _)
encode_and_parse = |values| Json.parse(Json.to_str(values))

## A fixed, realistic-looking document: what a config parse costs.
config_text : Str
config_text = Json.to_str(numbers(500))

target = Star.suite([
	Fuzz.target_with!({
		name: "json-round-trip",
		examples: [Fuzz.example({ name: "zero", revision: "1", make: || 0 }), Fuzz.example({ name: "highest", revision: "1", make: || U64.highest })],
		generator: Fuzz.u64,
		test!: round_trip!,
		show: |input| Str.inspect(input),
	}),
	Bench.workload({
		name: "encode and parse numbers",
		cases: [100, 200, 400, 800, 1600, 3200, 6400],
		setup: |n| numbers(n),
		run: |values| encode_and_parse(values),
		# A ceiling for CI: `bench` exits with 1 if this ever grows faster.
		max_growth: Linear,
	}),
	# The numbers' texts get longer with n, so the cost of parsing is fitted
	# against the bytes of the document rather than the count of numbers.
	Bench.workload({
		name: "parse numbers by bytes",
		cases: [100, 200, 400, 800, 1600, 3200, 6400],
		setup: |n| Json.to_str(numbers(n)),
		run: |text| {
			parsed : Try(List(U64), _)
			parsed = Json.parse(text)
			parsed
		},
		measure: Bench.input(|text| { bytes: text.count_utf8_bytes() }),
		max_growth: Linear,
	}),
	Bench.workload({
		name: "encode numbers",
		cases: [100, 400, 1600, 6400],
		setup: |n| numbers(n),
		run: |values| Json.to_str(values),
	}),
	Bench.scenario({
		name: "parse a 500-number document",
		setup: || config_text,
		run: |text| {
			parsed : Try(List(U64), _)
			parsed = Json.parse(text)
			parsed
		},
	}),
])
