app [target] { fuzz: platform "../../platform/main.roc" }

# Prototype of an authored workload: the input is a size, the examples are the
# sizes to run, and the body builds a stressful document of that size.
#
#     roc build --debug examples/perf/escapeWorkload.roc --output=escape-workload
#     ./escape-workload profile

import fuzz.Fuzz
import fuzz.Star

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

sizes : List(U64)
sizes = [64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384]

target = Fuzz.target_with!({
	name: "scan escapes",
	examples: sizes.map(|n| Fuzz.example({ name: "size ${n.to_str()}", revision: "1", make: || n })),
	generator: Fuzz.u64_in(0, 16384),
	test!: |pairs| {
		input = escapes(pairs)
		_ = Star.measure!("scan", || scan(input))
		Fuzz.keep
	},
	show: |n| n.to_str(),
})
