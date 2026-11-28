app [target] { fuzz: platform "../../platform/main.roc" }

# Planted performance bug: a quicksort that takes the first element as its
# pivot and puts equal elements on one side. Random bytes sort in about
# n log n steps; already sorted input, or a long run of one byte value, takes
# n^2 / 2 steps and n levels of recursion.
#
#     roc build --fuzz examples/perf/naiveSort.roc --output=naive-sort
#     ./naive-sort explore --maximize=instructions --per-byte --time=30

import fuzz.Fuzz

sort : List(U8) -> List(U8)
sort = |items| match items {
	[] => []
	[pivot, .. as rest] => {
		smaller = rest.keep_if(|x| x < pivot)
		larger = rest.keep_if(|x| x >= pivot)
		sort(smaller).append(pivot).concat(sort(larger))
	}
}

test : List(U8) -> U8
test = |input| {
	out = sort(input)
	if out.len() != input.len() {
		crash "sorting changed the length"
	} else if out.first().ok_or(0) != input.fold(255, |least, x| if (x < least) x else least) and !input.is_empty() {
		crash "the first element is not the smallest"
	} else {
		0
	}
}

target = Fuzz.from_bytes({
	name: "naive-sort",
	examples: [Fuzz.example({ name: "short", revision: "1", make: || [3, 1, 2] })],
	test,
})
