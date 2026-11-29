app [target] { star: platform "../../platform/main.roc" }

# A workload whose `run` reads one field of a large nested input. Releasing
# that input is not the operation being measured: the runner keeps the input
# alive until the measurement ends, so `title` costs the same at every size.
#
#     roc build --debug examples/bench/teardown.roc --output=teardown-bench
#     ./teardown-bench bench

import star.Bench
import star.Star

Doc : { title : Str, rows : List(List(Str)) }

doc : U64 -> Doc
doc = |n| {
	var $rows = []
	var $i = 0
	while $i < n {
		$rows = $rows.append(["row ${$i.to_str()} of a document that is long enough to allocate", "${$i.to_str()}"])
		$i = $i + 1
	}
	{ title: "report", rows: $rows }
}

title : Doc -> U64
title = |d| d.title.count_utf8_bytes()

## Set every element of a list that `setup` filled.
bump : List(U64) -> List(U64)
bump = |list| {
	var $out = list
	var $i = 0
	while $i < $out.len() {
		$out = $out.set($i, $i) ?? []
		$i = $i + 1
	}
	$out
}

target = Star.suite([
	Bench.workload({
		name: "read the title",
		cases: [250, 500, 1000, 2000, 4000],
		setup: |n| doc(n),
		run: |d| title(d),
	}),
	# `run` shares its input with the runner, so the first `set` copies the
	# list: one allocation of the whole list per run.
	Bench.workload({
		name: "bump a shared list",
		cases: [1000, 2000, 4000, 8000, 16000],
		setup: |n| List.repeat(1, n),
		run: |list| bump(list),
	}),
	# `update` owns its input, so every `set` is in place: no allocation.
	Bench.in_place({
		name: "bump an owned list",
		cases: [1000, 2000, 4000, 8000, 16000],
		setup: |n| List.repeat(1, n),
		update: |list| bump(list),
	}),
])
