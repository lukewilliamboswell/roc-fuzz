app [target] { star: platform "../../platform/main.roc" }

# The reader of nestedDepth.roc with a declared stack budget: no kept input
# may use more than 64 KiB of stack. Exploration fails with a
# `performance_budget` finding and saves the input, like a crash.
#
#     roc build --fuzz examples/perf/stackBudget.roc --output=stack-budget
#     ./stack-budget explore --time=60
#     ./stack-budget minimize FAILURE minimal.bin

import star.Fuzz

open : U8
open = 91

close : U8
close = 93

## The depth of the bracket group at the start of `bytes`, and what follows it.
group : List(U8) -> { depth : U64, rest : List(U8) }
group = |bytes| match bytes {
	[first, .. as rest] if first == open => {
		inner = group(rest)
		match inner.rest {
			[next, .. as after] if next == close => { depth: inner.depth + 1, rest: after }
			_ => { depth: inner.depth + 1, rest: inner.rest }
		}
	}
	_ => { depth: 0, rest: bytes }
}

## The deepest group over the whole input.
deepest : List(U8), U64 -> U64
deepest = |bytes, best| match bytes {
	[] => best
	[_, .. as rest] => {
		found = group(bytes)
		deepest(if (found.depth == 0) rest else found.rest, if (found.depth > best) found.depth else best)
	}
}

test : List(U8) -> U8
test = |input| if (deepest(input, 0) > input.len()) crash "deeper than the input is long" else 0

target = Fuzz.from_bytes({
	name: "stack-budget",
	examples: [Fuzz.example({ name: "pair", revision: "1", make: || [91, 91, 93, 93] })],
	test,
}).with_budget([MaxStackBytes(65_536)])
