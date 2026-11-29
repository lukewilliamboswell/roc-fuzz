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

target = Star.suite([
	Bench.workload({
		name: "read the title",
		sizes: [250, 500, 1000, 2000, 4000],
		setup: |n| doc(n),
		run: |d| title(d),
	}),
])
