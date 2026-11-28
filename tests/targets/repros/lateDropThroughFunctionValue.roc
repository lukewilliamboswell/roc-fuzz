app [target] { pf: platform "../../../platform/main.roc" }

import pf.Fuzz
import pf.Star

# A value discarded with `_ =` should be released right away. Here it is
# released late when it is the result of a function that uses `?` and is
# called through a function value: the allocation is still live when the next
# effect runs, and is freed only when the enclosing function ends. The same
# call made directly (`make(data)`), or through the function value to an
# equivalent function written with `if` instead of `?`, releases it before
# the second count. Nothing leaks in the end, so the runner's per-input leak
# check passes, but `Star.expect_no_leaks!` reports a leak, since it reads the
# balance after dropping its body's result.
#
# Found while porting the wide-UTF targets: `Str.from_utf16_bom` and the
# other `_bom` decoders use `?`, so calling them through a record field and
# discarding the result inside `Star.expect_no_leaks!` reported one leaked
# allocation whenever the output was longer than 23 bytes (a heap string).
# Reproduces on nightly-2026-10-23-18478ff (exit 77). Fixed by roc#12652
# (eca4b94008f364406ae18c10910d5af46d0de81c), present in
# nightly-2026-10-27-de79a0f (exit 0). Keep the lifetime assertion as a
# passing regression: https://github.com/roc-lang/roc/pull/12652
check : U64 -> Try({}, [Empty])
check = |n| if (n == 0) Err(Empty) else Ok({})

make : List(U8) -> Try(List(U8), [Empty])
make = |bytes| {
	_ = check(bytes.len() + 1)?
	Ok(List.with_capacity(40).concat(bytes))
}

apply : (List(U8) -> Try(List(U8), e)), List(U8) -> Try(List(U8), e)
apply = |f, x| f(x)

# Read backing storage after the second sample. The content-dependent hosted
# effect prevents this from becoming a metadata-only use of the list, while
# neither contains nor the counter read allocates. Keeping the original input
# alive gives both samples the same ownership boundary, so an extra allocation
# from apply's discarded result still changes the balance by one.
keep_input_alive! : List(U8) => {}
keep_input_alive! = |bytes| {
	if bytes.contains(42) {
		_ = Star.live_alloc_count!()
	}
}

main! : List(U8) => U8
main! = |data| {
	before = Star.live_alloc_count!()
	_ = apply(make, data)
	after = Star.live_alloc_count!()
	keep_input_alive!(data)
	if after != before {
		crash "apply(make, data) changed live allocations from ${before.to_str()} to ${after.to_str()} after its result was discarded"
	}
	0
}

target = Fuzz.from_bytes!({
	examples: [],
	name: "lateDropThroughFunctionValue",
	test!: main!,
})
