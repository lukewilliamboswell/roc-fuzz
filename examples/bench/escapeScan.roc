app [target] { star: platform "../../platform/main.roc" }

# A workload with a planted quadratic bug: `scan` asks `comments_before` how
# many `#` precede every escape, and that rescans the document from the start.
#
#     roc build --debug examples/bench/escapeScan.roc --output=escape-scan
#     ./escape-scan bench

import star.Bench

backslash : U8
backslash = 92

letter_u : U8
letter_u = 117

hash : U8
hash = 35

comments_before : List(U8), U64 -> U64
comments_before = |bytes, end| bytes.take_first(end).fold(0, |n, b| if (b == hash) n + 1 else n)

scan : List(U8) -> U64
scan = |bytes| {
	n = bytes.len()
	var $i = 0
	var $escapes = 0
	while $i + 1 < n {
		if bytes.get($i) == Ok(backslash) and bytes.get($i + 1) == Ok(letter_u) {
			if comments_before(bytes, $i) % 2 == 0 {
				$escapes = $escapes + 1
			}
			$i = $i + 2
		} else {
			$i = $i + 1
		}
	}
	$escapes
}

## A document of `pairs` escapes: the stress case.
escapes : U64 -> List(U8)
escapes = |pairs| {
	var $out = List.with_capacity(pairs * 2)
	var $i = 0
	while $i < pairs {
		$out = $out.append(backslash).append(letter_u)
		$i = $i + 1
	}
	$out
}

target = Bench.workload({
	name: "scan escapes",
	cases: [64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384],
	setup: |pairs| escapes(pairs),
	run: |doc| scan(doc),
	# A scan is one pass over the document. The planted bug makes it
	# quadratic, so `bench` reports it over this ceiling and exits with 1.
	max_growth: Linear,
})
