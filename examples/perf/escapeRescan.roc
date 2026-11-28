app [target] { star: platform "../../platform/main.roc" }

# Planted performance bug: a scanner that, at every `\u` escape, re-reads
# everything before it to check that it is not inside a comment. Most inputs
# have no `\u` pair and are scanned once; an input made of `\u` pairs costs
# n^2 / 4 byte reads. Random bytes almost never contain many of them.
#
#     roc build --fuzz examples/perf/escapeRescan.roc --output=escape-rescan
#     ./escape-rescan explore --maximize=instructions --per-byte --time=30

import star.Fuzz

backslash : U8
backslash = 92

letter_u : U8
letter_u = 117

hash : U8
hash = 35

## Comment markers before `end`: the planted rescan.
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

test : List(U8) -> U8
test = |input| if (scan(input) > input.len()) crash "more escapes than bytes" else 0

target = Fuzz.from_bytes({
	name: "escape-rescan",
	examples: [Fuzz.example({ name: "one escape", revision: "1", make: || [97, 92, 117, 98] })],
	test,
})
