app [target] { star: platform "../../platform/main.roc" }

# Workloads over the code the string-split and dict-iteration examples test,
# beside the string-split correctness target.
#
#     roc build --debug examples/bench/textBench.roc --output=text-bench
#     ./text-bench bench

import star.Bench
import star.Fuzz
import star.Star

Input := { delimiter : Str, value : Str }.{
	parser_for : _
	encoder_for : _

	generator_for : Fuzz.FuzzEncoding -> Fuzz.Generator(Input)
	generator_for = |_| {
		{
			value: Fuzz.str,
			delimiter: Fuzz.str,
		}.Fuzz
	}
}

split_round_trip! : Input => Fuzz.Outcome
split_round_trip! = |input| {
	parts = input.value.split_on(input.delimiter)
	if Str.join_with(parts, input.delimiter) == input.value {
		Fuzz.keep
	} else {
		crash "split parts did not rejoin to the original string"
	}
}

## `n` comma-separated fields of varying length.
fields : U64 -> Str
fields = |n| {
	var $parts = List.with_capacity(n)
	var $i = 0
	while $i < n {
		$parts = $parts.append($i.to_str())
		$i = $i + 1
	}
	Str.join_with($parts, ",")
}

## `n` entries with distinct keys.
entries : U64 -> List((U64, U64))
entries = |n| {
	var $out = List.with_capacity(n)
	var $i = 0
	while $i < n {
		$out = $out.append(((($i * 2654435761) % 1000000007), $i))
		$i = $i + 1
	}
	$out
}

target = Star.suite([
	Fuzz.target_with!({
		name: "string-split-round-trip",
		examples: [Fuzz.example({ name: "representative", revision: "1", make: || Input.{ delimiter: ",", value: "one,two,,three" } })],
		generator: Input.generator_for(Default),
		test!: split_round_trip!,
		show: |input| Str.inspect(input),
	}),
	Bench.workload({
		name: "split and join fields",
		cases: [256, 1024, 4096, 16384],
		setup: |n| fields(n),
		run: |text| Str.join_with(text.split_on(","), ","),
	}),
	Bench.workload({
		name: "dict from list then iterate",
		cases: [256, 1024, 4096, 16384],
		setup: |n| entries(n),
		run: |pairs| Dict.from_iter(Dict.iter(Dict.from_list(pairs))),
	}),
	# Four instances of every size, each with keys in another order: the
	# figure of a size is its median instance, reported with their spread.
	Bench.workload({
		name: "dict from shuffled keys",
		cases: Bench.seeded([256, 1024, 4096, 16384], 4),
		setup: |c| shuffled(c.size, c.seed),
		run: |pairs| Dict.from_list(pairs).len(),
	}),
])

## `n` entries with distinct keys in an order that depends on `seed`.
shuffled : U64, U64 -> List((U64, U64))
shuffled = |n, seed| {
	var $out = List.with_capacity(n)
	var $i = 0
	while $i < n {
		$out = $out.append((($i * 2654435761 + seed * 40503) % 1000000007, $i))
		$i = $i + 1
	}
	$out
}
