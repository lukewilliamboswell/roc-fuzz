app [target] { fuzz: platform "../../platform/main.roc" }

# Planted performance bug: a recursive-descent reader of nested brackets
# with no depth limit. Its stack grows with the nesting depth of the input,
# which random bytes keep shallow; `[[[[...` drives it as deep as the input
# is long.
#
#     roc build --fuzz examples/perf/nestedDepth.roc --output=nested-depth
#     ./nested-depth explore --maximize=stack-bytes --time=30

import fuzz.Fuzz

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
	name: "nested-depth",
	examples: [Fuzz.example({ name: "pair", revision: "1", make: || [91, 91, 93, 93] })],
	test,
})
