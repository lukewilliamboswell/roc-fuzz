## End-to-end tests for the `Solve` compile-time checked expression DSL
## (`from_quote` / `from_interpolation` on `Solve.Claim` and `Solve.Uint`).
import star.Solve

DslTests := [].{}

naive_midpoint = |lo, hi| (lo + hi) // 2

careful_midpoint = |lo, hi| lo + (hi - lo) // 2

# -- 1. Midpoint with polymorphic Roc helper interpolated into DSL ------------

expect Solve.prove(
	{ lo: Solve.u32, hi: Solve.u32 }.Solve,
	|v|
		\\let lo = ${v.lo}
		\\let hi = ${v.hi}
		\\let mid = ${naive_midpoint(v.lo, v.hi)}
		\\lo <= hi => lo <= mid <= hi
) == Ok(Crashes({ lo: 1, hi: 4_294_967_295 }))

expect Solve.prove(
	{ lo: Solve.u32, hi: Solve.u32 }.Solve,
	|v|
		\\let lo = ${v.lo}
		\\let hi = ${v.hi}
		\\let mid = ${careful_midpoint(v.lo, v.hi)}
		\\lo <= hi => lo <= mid <= hi
) == Ok(Proved)

# -- 2. Midpoint widening equivalence (`to_width`) ----------------------------

expect Solve.prove(
	{ lo: Solve.u32, hi: Solve.u32 }.Solve,
	|v|
		\\let lo = ${v.lo}
		\\let hi = ${v.hi}
		\\lo <= hi =>
		\\  let wide_mid = (to_width(lo, 33) + to_width(hi, 33)) // 2
		\\  to_width(lo + (hi - lo) // 2, 33) == wide_mid
) == Ok(Proved)

# -- 3. Sliding window with chained comparisons & comments --------------------

expect match Solve.find(
	{ acked: Solve.u64_in(0, 999_999), got: Solve.u64_in(0, 999_999), sent: Solve.u64_in(0, 999_999) }.Solve,
	|v|
		\\# A valid state whose 16-bit wire numbers wrap around 65,536
		\\${v.acked} <= ${v.got} <= ${v.sent} <= ${v.acked} + 8
		\\and (${v.sent} % 65_536) < (${v.acked} % 65_536)
) {
	Ok(Found(s)) =>
		s.acked.value() <= s.got.value()
			and s.got.value() <= s.sent.value()
			and s.sent.value() <= s.acked.value() + 8
			and (s.sent.value() % 65_536) < (s.acked.value() % 65_536)
	_ => Bool.False
}

# -- 4. FontDirectory guard (before fix, wrapping fix, after fix) -------------

font_vars = {
	offset: Solve.u32,
	length: Solve.u32,
	directory_length: Solve.u32_in(28, 1_048_572),
	len: Solve.u32,
}.Solve

expect match Solve.prove(
	font_vars,
	|v|
		\\let o = ${v.offset}
		\\let l = ${v.length}
		\\let d = ${v.directory_length}
		\\let n = ${v.len}
		\\let reached = ((d - 12) % 16 == 0) and d <= n
		\\let rejects = o % 4 != 0 or o < d or l > n - o
		\\reached => not rejects => (o <= n and o + l <= n)
) {
	Ok(Crashes(_)) => Bool.True
	_ => Bool.False
}

expect match Solve.prove(
	font_vars,
	|v|
		\\let o = ${v.offset}
		\\let l = ${v.length}
		\\let d = ${v.directory_length}
		\\let n = ${v.len}
		\\let reached = ((d - 12) % 16 == 0) and d <= n
		\\let rejects = o % 4 != 0 or o < d or l > minus_wrap(n, o)
		\\reached => not rejects => (o <= n and o + l <= n)
) {
	Ok(Refuted(_)) => Bool.True
	_ => Bool.False
}

expect Solve.prove(
	font_vars,
	|v|
		\\let o = ${v.offset}
		\\let l = ${v.length}
		\\let d = ${v.directory_length}
		\\let n = ${v.len}
		\\let reached = ((d - 12) % 16 == 0) and d <= n
		\\let rejects = o % 4 != 0 or o < d or o > n or l > n - o
		\\reached => not rejects => (o <= n and o + l <= n)
) == Ok(Proved)

# -- 5. Automatic `Term.Given` DAG sharing prevents 2^20 blowup --------------

expect Solve.prove(
	Solve.map(Solve.u32, |x| { x: x }),
	|v|
		\\# 20 doubling steps: without sharing, this builds 2^20 = 1,048,576 nodes.
		\\let x0 = ${v.x}
		\\let x1 = plus_wrap(x0, x0)
		\\let x2 = plus_wrap(x1, x1)
		\\let x3 = plus_wrap(x2, x2)
		\\let x4 = plus_wrap(x3, x3)
		\\let x5 = plus_wrap(x4, x4)
		\\let x6 = plus_wrap(x5, x5)
		\\let x7 = plus_wrap(x6, x6)
		\\let x8 = plus_wrap(x7, x7)
		\\let x9 = plus_wrap(x8, x8)
		\\let x10 = plus_wrap(x9, x9)
		\\let x11 = plus_wrap(x10, x10)
		\\let x12 = plus_wrap(x11, x11)
		\\let x13 = plus_wrap(x12, x12)
		\\let x14 = plus_wrap(x13, x13)
		\\let x15 = plus_wrap(x14, x14)
		\\let x16 = plus_wrap(x15, x15)
		\\let x17 = plus_wrap(x16, x16)
		\\let x18 = plus_wrap(x17, x17)
		\\let x19 = plus_wrap(x18, x18)
		\\let x20 = plus_wrap(x19, x19)
		\\x20 == (x0 << 20)
) == Ok(Proved)

# -- 6. `if/then/else`, overflow checks, `Solve.Uint` DSL, and `from_quote` ---

table_bytes_expr : Solve.Uint -> Solve.Uint
table_bytes_expr = |count|
	"if times_overflows(${count}, 12) then 0xffff_ffff_ffff_ffff else ${count} * 12"

expect Solve.prove(
	Solve.map(Solve.u64_in(0, 65_535), |count| { count: count }),
	|v| "${table_bytes_expr(v.count)} == ${v.count} * 12",
) == Ok(Proved)

pure_tautology : Solve.Claim
pure_tautology = "let a = 10 in let b = 20 in a + b == 30 and (a < b <=> b > a)"

expect pure_tautology.eval() == Ok(Bool.True)

pure_uint : Solve.Uint
pure_uint = "let k = 0xff in plus_wrap(k, 1)"

expect ("${pure_uint} == ${Solve.Uint.from_u8(0)}".Solve.Claim).eval() == Ok(Bool.True)

# -- 7. Round-3 precedence, associativity, flex `let`, multiline continuation --

# `not a < b` parses as `not (a < b)` and `not a == b` as `not (a == b)`
expect Solve.prove(
	{ x: Solve.u8, y: Solve.u8 }.Solve,
	|v| "(not ${v.x} < ${v.y}) <=> (${v.x} >= ${v.y}) and (not ${v.x} == ${v.y} <=> ${v.x} != ${v.y})",
) == Ok(Proved)

# `H => A <=> B` parses as `H => (A <=> B)` and `=>` is right-associative
expect ("false => true <=> false".Solve.Claim).eval() == Ok(Bool.True)
expect ("false => false => false".Solve.Claim).eval() == Ok(Bool.True)

# `a < b == true`, `a < b == c < d`, `a == b <= c`, `a <= b == c`
expect Solve.prove(
	{ a: Solve.u8, b: Solve.u8, c: Solve.u8 }.Solve,
	|v|
		\\let a = ${v.a}
		\\let b = ${v.b}
		\\let c = ${v.c}
		\\(a < b == true <=> a < b)
		\\and (a < b == b < c <=> ((a < b and b < c) or (a >= b and b >= c)))
		\\and ((a == b <= c) <=> (a == b and b <= c))
		\\and ((a <= b == c) <=> (a <= b and b == c))
) == Ok(Proved)

# Flex `literal_only` `let` settles to distinct widths (8-bit and 16-bit)
expect Solve.prove(
	{ a: Solve.u8_in(0, 10), b: Solve.u16_in(0, 10) }.Solve,
	|v|
		\\let c = 1 + 2
		\\let m = ~0
		\\${v.a} + c <= 13 and ${v.b} + c <= 13 and (${v.a} & m) == ${v.a} and (${v.b} & m) == ${v.b}
) == Ok(Proved)

# Multiline `let` continuations, blank/comment lines, and unparenthesized `if`/`let`
expect Solve.prove(
	{ a: Solve.u8, b: Solve.u8 }.Solve,
	|v|
		\\let sum = ${v.a} +
		\\  # comment inside continued RHS
		\\  ${v.b}
		\\
		\\# comment before body
		\\not plus_overflows(${v.a}, ${v.b}) =>
		\\  if sum >= ${v.a} then
		\\    let doubled = plus_wrap(sum, sum)
		\\    doubled == (sum << 1)
		\\  else
		\\    false
) == Ok(Proved)

# Composing two DSL expressions with nested `Given` and `Solve.ask`
expect match Solve.prepare_with(
	{ x: Solve.u8, y: Solve.u8 }.Solve,
	|v| "let a = ${v.x} + 1\nlet b = a + a\n${v.x} < ${v.y} and b < 200",
	|v| ["${v.x} + ${v.y} == 100"],
) {
	Ok(prepared) =>
		match Solve.ask(prepared, { near: [40, 60], assuming: [0], within: 1000 }) {
			Ok(Found(sol)) => sol.x.value() == 40 and sol.y.value() == 60
			_ => Bool.False
		}
	Err(_) => Bool.False
}

# -- 8. All `#135` & signed/bitwise DSL builtins via `Solve` ------------------

# Bitwise, shifts (`<<`, `>>`), signed arithmetic/compare, and overflow predicates
expect Solve.prove(
	Solve.map(Solve.u8, |x| { x: x }),
	|v| "let x = ${v.x} in plus_wrap(x, ~x) == 0xff and (lt_signed(x, 0) <=> (x & 0x80) != 0)",
) == Ok(Proved)

expect Solve.prove(
	{ a: Solve.u8, b: Solve.u8 }.Solve,
	|v|
		\\let a = ${v.a}
		\\let b = ${v.b}
		\\let p_ok = not plus_overflows_signed(a, b)
		\\let m_ok = not minus_overflows_signed(a, b)
		\\let t_ok = not times_overflows_signed(a, b)
		\\(p_ok => plus_signed(a, b) == plus_wrap(a, b))
		\\and (m_ok => minus_signed(a, b) == minus_wrap(a, b))
		\\and (t_ok => times_signed(a, b) == times_wrap(a, b))
		\\and (gt_signed(a, b) <=> lt_signed(b, a))
		\\and (gte_signed(a, b) <=> lte_signed(b, a))
) == Ok(Proved)

expect Solve.prove(
	Solve.map(Solve.u8, |x| { x: x }),
	|v|
		\\let x = ${v.x}
		\\let s = to_width_signed(x, 16)
		\\to_width_wrap(s, 8) == x and to_width_signed(s, 8) == x
) == Ok(Proved)

# Variable shifts & bit rotates (`shl_by`, `shr_by`, `rotl_by`, `rotr_by`)
expect Solve.prove(
	{ x: Solve.u32, c: Solve.u8 }.Solve,
	|v|
		\\let x = ${v.x}
		\\let c = ${v.c}
		\\rotl_by(rotr_by(x, c), c) == x
		\\and (c % 32 == 3 => shl_by(x, c) == (x << 3) and shr_by(x, c) == (x >> 3))
) == Ok(Proved)

# `bits` & `concat` roundtrip
expect Solve.prove(
	Solve.map(Solve.u16, |x| { x: x }),
	|v|
		\\let x = ${v.x}
		\\concat(bits(x, 8, 16), bits(x, 0, 8)) == x
		\\and concat(bits(x, 12, 16), concat(bits(x, 4, 12), bits(x, 0, 4))) == x
) == Ok(Proved)

# `clz`, `ctz`, `popcount`
expect Solve.prove(
	Solve.map(Solve.u8, |x| { x: x }),
	|v|
		\\let x = ${v.x}
		\\popcount(x) <= 8
		\\and popcount(x) + popcount(~x) == 8
		\\and (x == 0 <=> clz(x) == 8)
		\\and (x == 0 <=> ctz(x) == 8)
		\\and ((x & 1) != 0 => ctz(x) == 0)
		\\and ((x & 0x80) != 0 => clz(x) == 0)
) == Ok(Proved)

# `div_signed`, `rem_signed` (truncating toward zero; crashes on `/ 0` and `I_MIN / -1`)
expect Solve.prove(
	{ a: Solve.u8, b: Solve.u8 }.Solve,
	|v|
		\\let a = ${v.a}
		\\let b = ${v.b}
		\\let safe = b != 0 and not (a == 0x80 and b == 0xff)
		\\safe => plus_wrap(times_wrap(div_signed(a, b), b), rem_signed(a, b)) == a
) == Ok(Proved)

expect Solve.prove(
	{ a: Solve.u8, b: Solve.u8 }.Solve,
	|v| "div_signed(${v.a}, ${v.b}) == ${v.a}",
) == Ok(Crashes({ a: 0, b: 0 }))

expect Solve.prove(
	Solve.map(Solve.u8, |a| { a: a }),
	|v| "div_signed(${v.a}, 0xff) == minus_wrap(0, ${v.a})",
) == Ok(Crashes({ a: 128 }))

# `select` & `select_or` (including narrow index, OOB crash, empty `select_or`, and short-circuiting)
expect Solve.prove(
	{ a: Solve.u8, b: Solve.u8, idx: Solve.uint(2) }.Solve,
	|v|
		\\let idx = ${v.idx}
		\\let safe_val = select([${v.a}, ${v.b}, ${v.a} // 2, 99], idx)
		\\(idx == 0 => safe_val == ${v.a})
		\\and (idx == 1 => safe_val == ${v.b})
		\\and (idx == 2 => safe_val == ${v.a} // 2)
		\\and (idx == 3 => safe_val == 99)
) == Ok(Proved)

expect Solve.prove(
	Solve.map(Solve.u8, |idx| { idx: idx }),
	|v| "select([10, 20, 30], ${v.idx}) >= 10",
) == Ok(Crashes({ idx: 3 }))

expect Solve.prove(
	{ a: Solve.u8, idx: Solve.u8 }.Solve,
	|v|
		\\let a = ${v.a}
		\\let idx = ${v.idx}
		\\let v_sel = select_or([a, 1 // 0, 77], idx, 42)
		\\(idx != 1 => (idx == 0 => v_sel == a) and (idx == 2 => v_sel == 77) and (idx >= 3 => v_sel == 42))
		\\and select_or([], idx, 55) == 55
) == Ok(Proved)

# -- 9. Negative error-diagnostic tests on `from_quote` / `from_interpolation` --

expect {
	is_bad_quote = |res, needle| match res {
		Err(BadQuotedBytes(msg)) => msg.contains(needle)
		_ => Bool.False
	}
	is_bad_interp = |res, needle| match res {
		Err(InvalidInterpolation(msg)) => msg.contains(needle)
		_ => Bool.False
	}
	is_bad_interp(Solve.Claim.from_interpolation([]), "empty interpolation list")
		and is_bad_interp(Solve.Uint.from_interpolation([]), "empty interpolation list")
		and is_bad_interp(Solve.Claim.from_interpolation(["# dead ", "\ntrue"]), "comment")
		and is_bad_quote(Solve.Claim.from_quote("unbound"), "unbound variable")
		and is_bad_quote(Solve.Claim.from_quote("let unused = 1\ntrue"), "unused binding 'unused'")
		and is_bad_quote(Solve.Claim.from_quote("let a = 1 in let b = 2 in let c = 3 in a != b != c"), "cannot chain '!='")
		and is_bad_quote(Solve.Claim.from_quote("let a = 1 in let b = 2 in let c = 3 in a == b != c"), "cannot chain '!='")
		and is_bad_quote(Solve.Claim.from_quote("true <=> false <=> true"), "cannot chain '<=>'")
		and is_bad_quote(Solve.Claim.from_quote("true == false == true"), "cannot chain '==' on Claim")
		and is_bad_quote(Solve.Claim.from_quote("!true"), "use 'not'")
		and is_bad_quote(Solve.Claim.from_quote("1 +% 2 == 3"), "plus_wrap")
		and is_bad_quote(Solve.Claim.from_quote("1 -% 2 == 0"), "minus_wrap")
		and is_bad_quote(Solve.Claim.from_quote("1 *% 2 == 2"), "times_wrap")
		and is_bad_quote(Solve.Claim.from_quote("4 / 2 == 2"), "use '//'")
		and is_bad_quote(Solve.Uint.from_quote("-1"), "minus_signed")
		and is_bad_quote(Solve.Claim.from_quote("not (1 + 2)"), "expected Claim, got Uint")
		and is_bad_quote(Solve.Claim.from_quote("(1 < 2) + 1 == 2"), "expected Uint, got Claim")
		and is_bad_quote(Solve.Claim.from_quote("if 1 then true else false"), "expected Claim, got Uint")
		and is_bad_quote(Solve.Claim.from_quote("if true then 1 else false"), "same type")
		and is_bad_quote(Solve.Claim.from_quote("1 + 2"), "expected a Claim")
		and is_bad_quote(Solve.Uint.from_quote("1 < 2"), "expected a Uint")
		and is_bad_quote(Solve.Uint.from_quote("to_width(1, 65)"), "between 1 and 64")
		and is_bad_quote(Solve.Uint.from_quote("to_width(1, 0)"), "between 1 and 64")
		and is_bad_quote(Solve.Uint.from_quote("1 << 256"), "0..255")
		and is_bad_quote(Solve.Uint.from_quote("bits(1, 4, 4)"), "lo < hi")
		and is_bad_quote(Solve.Uint.from_quote("bits(1, 0, 65)"), "<= 64")
		and is_bad_quote(Solve.Uint.from_quote("select([], 0)"), "non-empty")
		and is_bad_quote(Solve.Uint.from_quote("[1, 2]"), "list literal")
		and is_bad_quote(Solve.Claim.from_quote("let a = 1 a + 1 == 2"), "expected 'in' or newline")
}
