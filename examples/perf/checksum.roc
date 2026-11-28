app [target] { star: platform "../../platform/main.roc" }

# Control: no planted performance bug. One pass over the input, no
# allocation beyond the input itself; every input costs the same per byte.
# A worst-case search should report linear growth and a worst input that is
# simply the longest.
#
#     roc build --fuzz examples/perf/checksum.roc --output=checksum
#     ./checksum explore --maximize=instructions --per-byte --time=30

import star.Fuzz

## Fletcher-16 over the input.
fletcher : List(U8) -> U64
fletcher = |bytes| {
	sums = bytes.fold(
		{ a: 0, b: 0 },
		|s, byte| {
			a = (s.a + byte.to_u64()) % 255
			{ a, b: (s.b + a) % 255 }
		},
	)
	sums.b * 256 + sums.a
}

test : List(U8) -> U8
test = |input| if (fletcher(input) > 65535) crash "a Fletcher-16 sum exceeds 16 bits" else 0

target = Fuzz.from_bytes({
	name: "checksum",
	examples: [Fuzz.example({ name: "abc", revision: "1", make: || [97, 98, 99] })],
	test,
}).with_budget([MaxInstructionsPerByte(2_000), MaxAllocs(16)])
