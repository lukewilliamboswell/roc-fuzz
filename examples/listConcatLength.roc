app [target] { fuzz: platform "../platform/main.roc" }

import fuzz.Fuzz
import fuzz.Star

## `input` is aliased (passed as both arguments), so `List.concat` must
## allocate a fresh backing buffer rather than reusing either argument's.
##
## Observed: exactly 1 allocation, regardless of `input`'s length.
test! : List(U8) => Fuzz.Outcome
test! = |input| {
	combined = Star.expect_allocs_at_most!(1, || List.concat(input, input))
	if List.len(combined) == List.len(input) * 2 {
		Fuzz.keep
	} else {
		crash "concatenating a list did not double its length"
	}
}

target = Fuzz.target_with!({
	examples: [
		Fuzz.example({ name: "empty-or-zero", revision: "1", make: || [] }),
		Fuzz.example({ name: "representative", revision: "1", make: || [1, 2, 3] }),
	],
	name: "list-concat-length",
	generator: Fuzz.bytes,
	test!,
	show: |input| Str.inspect(input),
})
