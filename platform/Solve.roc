## Proofs and counterexamples about fixed-width integers. Declare some free
## variables, numbers not yet chosen, state a claim about them, and ask either
## for values that make the claim true or for a proof that it holds for every
## value.
##
## ```roc
## import star.Solve
##
## ## The usual midpoint. Is it always between its bounds?
## expect Solve.prove(
##     { lo: Solve.u8, hi: Solve.u8 }.Solve,
##     |v| {
##         mid = (v.lo + v.hi) // 2
##         v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
##     },
## ) == Ok(Crashes({ lo: 1, hi: 255 }))
## ```
##
## The answer covers all 65,536 pairs of bytes, and it says the addition
## overflows on `lo = 1, hi = 255`. Written as `v.lo + (v.hi - v.lo) // 2` the
## same claim is `Proved`.
##
## ## Free variables, terms and claims
##
## `{ lo: Solve.u8, hi: Solve.u8 }.Solve` declares two free variables. Inside
## the claim each one is a `Uint`: a term standing for a number not yet
## chosen. A claim is a `Claim`: a statement about such numbers for the solver.
##
## `+ - * // %` and number literals work on a `Uint` as they do on a `U8`.
## Comparisons are methods (`eq`, `neq`, `lt`, `lte`, `gt`, `gte`) because
## Roc's `<` must return a `Bool`, and `Solve.all`, `Solve.any`, `implies` and
## `Solve.if_else` stand in for `and`, `or` and `if`. A function written
## without a type annotation, like `|lo, hi| lo + (hi - lo) // 2`, runs on
## `U32`s and builds a term on `Uint`s, so the code you test and the term you
## prove can be one definition.
##
## ## What a term means
##
## A term means what the same expression means in Roc.
##
## - Every `Uint` has a width in bits, from 1 to 64. Both sides of an
##   operator must have the same width. A literal takes the width of what it
##   meets and must fit in it.
## - `+`, `-` and `*` crash on overflow, and `//` and `%` crash on a zero
##   divisor, exactly as Roc's unsigned integers do. The `_wrap` forms wrap
##   around instead, and the `_overflows` forms ask whether the crash would
##   happen. This follows Roc: in hardware and embedded C an overflow wraps
##   or truncates silently, so model such code with the `_wrap` forms.
## - A `Uint` is a row of bits, and the forms above read it as an unsigned
##   number. The `_signed` forms (`lt_signed`, `plus_signed`,
##   `plus_overflows_signed`, `to_width_signed`, ...) read the same bits as a
##   two's complement integer, which is what `I8` to `I64` are, and crash
##   where those crash. There is no signed division or remainder.
## - `Solve.all`, `Solve.any`, `implies` and `Solve.if_else` evaluate left to
##   right and stop early like `and`, `or` and `if`. A guard written first
##   protects what follows: `b.neq(0).implies((a // b).lte(a))` never divides
##   by zero.
##
## A claim holds on some values when it evaluates to true without crashing.
## `find` looks for values where it holds. `prove` shows it holds everywhere,
## or returns values where it is false (`Refuted`) or where it crashes
## (`Crashes`), so a proof is also a proof that nothing overflowed.
##
## ## Sharing
##
## A Roc name is not a name inside a term. After `m = a + b`, every use of
## `m` puts the whole of `a + b` into the term again. That is usually
## harmless, but a value worked out step by step from the step before, like a
## running maximum, then doubles at every step: twenty steps make a term of a
## million parts. `x.shared()` is the fix. It means exactly what `x` means,
## guards and crashes included, and is worked out once wherever it appears.
##
## ```roc
## $highest = Solve.if_else(item.gt($highest), item, $highest).shared()
## ```
##
## Shared terms are told apart by a 64-bit fingerprint of their structure. Two
## different shared terms with the same fingerprint would be taken for one,
## silently. Nothing checks for it, because checking would mean walking the
## terms that sharing exists to avoid walking. With a thousand shared terms
## the chance is about one in 10^13.
##
## ## How long a question takes
##
## Every question has a budget, counted in conflicts: the dead ends the solver
## meets and learns from. Conflicts are the solver's own unit of work. They
## do not depend on the machine or the build, so a question that fits a
## budget once fits it every time, and a budget is not a timeout.
##
## - `find_within`, `find_near_within`, `prove_within` and `enumerate_within`
##   take the budget and answer `GaveUp(effort)` when it runs out. That says
##   nothing about the claim, only what was spent.
## - `find`, `find_near`, `prove` and `enumerate` use `default_budget`, a
##   million conflicts, and report running out as `Err(GaveUp(effort))`.
## - A question the solver settles inside its budget is settled the same way
##   whatever the budget was, so a larger budget never changes an answer.
##
## Multiplication is where questions get hard: proving `a * b == b * a` takes
## about a thousand conflicts at 5 bits, about 900,000 at 10 bits, and more
## than the default budget at 16. Comparisons, addition, subtraction,
## division by a constant power of two and the bitwise forms stay cheap at 64
## bits.
##
## `roc test` runs on the default backend, which runs the solver thirty to a
## hundred and fifty times slower than `--opt=speed`. Claims that need a few
## thousand conflicts are comfortable there. For anything larger use
## `--opt=speed`, or give the test a small budget of its own: a million
## conflicts on the default backend is tens of minutes.
##
## ## What to trust
##
## Every set of values this module returns has been run through a plain
## evaluator of terms before it is returned, so `Found`, `Refuted` and
## `Crashes` never depend on the solver being right. `Proved` and `None` do:
## they say the solver found nothing. `GaveUp` claims nothing. roc-star's own
## tests compare the solver with brute-force enumeration at small widths: the
## answers, the order `find_near` promises, the answers under a budget, and
## shared terms against the same terms written out.
import Term
import Engine
import Fuzz
import Star
import Target
import Telemetry
import SolveDsl

Solve := [].{

	## A number not yet chosen, or a term built from such numbers: a row of
	## bits of a fixed width, read as an unsigned number except by the
	## `_signed` forms. Free variables come from declarations like
	## `Solve.u32`, and known numbers from literals and the `from_` functions.
	##
	## ```roc
	## Solve.find(Solve.map(Solve.u8, |x| { x: x }), |v| (v.x * 3).eq(51)) == Ok(Found({ x: 17 }))
	## ```
	Uint :: Term.{

		## Compile-time checked DSL literal for a `Uint`.
		from_quote : Str -> Try(Uint, [BadQuotedBytes(Str)])
		from_quote = |src| match SolveDsl.compile_uint([src]) {
			Ok(ast) => Ok(Uint.(SolveDsl.eval_uint(ast, [])))
			Err(msg) => Err(BadQuotedBytes(msg))
		}

		## Compile-time checked interpolated DSL literal for a `Uint`.
		from_interpolation : List(Str) -> Try((Iter(Uint) -> Uint), [InvalidInterpolation(Str)])
		from_interpolation = |parts| match SolveDsl.compile_uint(parts) {
			Ok(ast) => Ok(|iter| Uint.(SolveDsl.eval_uint(ast, List.from_iter(iter).map(|Uint.(t)| t))))
			Err(msg) => Err(InvalidInterpolation(msg))
		}

		## Lets a number literal stand for a `Uint`, as in `v.x + 1`. The
		## literal takes the width of the term it meets.
		from_numeral : Numeral -> Try(Uint, [InvalidNumeral(Str)])
		from_numeral = |numeral| match U64.from_numeral(numeral) {
			Ok(number) => Ok(Uint.(Lit(number)))
			Err(problem) => Err(problem)
		}

		## A `U8` as a term 8 bits wide: `Solve.Uint.from_u8(250) + 6`
		## crashes, as `250.U8 + 6` does.
		from_u8 : U8 -> Uint
		from_u8 = |number| Uint.(Const(number.to_u64(), 8))

		## A `U16` as a term 16 bits wide.
		from_u16 : U16 -> Uint
		from_u16 = |number| Uint.(Const(number.to_u64(), 16))

		## A `U32` as a term 32 bits wide.
		from_u32 : U32 -> Uint
		from_u32 = |number| Uint.(Const(number.to_u64(), 32))

		## A `U64` as a term 64 bits wide.
		from_u64 : U64 -> Uint
		from_u64 = |number| Uint.(Const(number, 64))

		## A number as a term of the given width in bits, for widths Roc has
		## no type for: `Solve.Uint.of_width(5, 4)` is 5 in four bits.
		of_width : U64, U8 -> Uint
		of_width = |number, width| Uint.(Const(number, width))

		## An `I8` as its 8 bits: `Solve.Uint.from_i8(-56).value() == 200`.
		from_i8 : I8 -> Uint
		from_i8 = |number| Uint.(Const(number.to_u8_wrap().to_u64(), 8))

		## An `I16` as its 16 bits.
		from_i16 : I16 -> Uint
		from_i16 = |number| Uint.(Const(number.to_u16_wrap().to_u64(), 16))

		## An `I32` as its 32 bits.
		from_i32 : I32 -> Uint
		from_i32 = |number| Uint.(Const(number.to_u32_wrap().to_u64(), 32))

		## An `I64` as its 64 bits.
		from_i64 : I64 -> Uint
		from_i64 = |number| Uint.(Const(number.to_u64_wrap(), 64))

		## `a + b`. Crashes when the sum does not fit the width.
		plus : Uint, Uint -> Uint
		plus = |Uint.(a), Uint.(b)| Uint.(Arith(Plus, a, b))

		## `a - b`. Crashes when `b` is larger than `a`.
		minus : Uint, Uint -> Uint
		minus = |Uint.(a), Uint.(b)| Uint.(Arith(Minus, a, b))

		## `a * b`. Crashes when the product does not fit the width. A product
		## of two free variables is the costly part of most questions: see "How
		## long a question takes" at the top of this module.
		times : Uint, Uint -> Uint
		times = |Uint.(a), Uint.(b)| Uint.(Arith(Times, a, b))

		## `a // b`. Crashes when `b` is zero. A divisor that is a constant
		## power of two costs nothing; any other divisor costs a multiplier.
		div_trunc_by : Uint, Uint -> Uint
		div_trunc_by = |Uint.(a), Uint.(b)| Uint.(Arith(Div, a, b))

		## `a % b`. Crashes when `b` is zero.
		rem_by : Uint, Uint -> Uint
		rem_by = |Uint.(a), Uint.(b)| Uint.(Arith(Rem, a, b))

		## `a + b` wrapping around, as `U8.plus_wrap` does: never crashes.
		plus_wrap : Uint, Uint -> Uint
		plus_wrap = |Uint.(a), Uint.(b)| Uint.(Arith(PlusWrap, a, b))

		## `a - b` wrapping around below zero: never crashes.
		minus_wrap : Uint, Uint -> Uint
		minus_wrap = |Uint.(a), Uint.(b)| Uint.(Arith(MinusWrap, a, b))

		## `a * b` keeping the low bits of the product: never crashes.
		times_wrap : Uint, Uint -> Uint
		times_wrap = |Uint.(a), Uint.(b)| Uint.(Arith(TimesWrap, a, b))

		## Would `a + b` crash? `a.plus_overflows(b).not().implies(...)` is a
		## claim about the sum that only looks at sums that fit.
		plus_overflows : Uint, Uint -> Claim
		plus_overflows = |Uint.(a), Uint.(b)| Claim.(Overflows(Plus, a, b))

		## Would `a - b` crash? True exactly when `b` is larger than `a`.
		minus_overflows : Uint, Uint -> Claim
		minus_overflows = |Uint.(a), Uint.(b)| Claim.(Overflows(Minus, a, b))

		## Would `a * b` crash?
		times_overflows : Uint, Uint -> Claim
		times_overflows = |Uint.(a), Uint.(b)| Claim.(Overflows(Times, a, b))

		## The bits set in both, as `U32.bitwise_and` does.
		bitwise_and : Uint, Uint -> Uint
		bitwise_and = |Uint.(a), Uint.(b)| Uint.(Arith(BitAnd, a, b))

		## The bits set in either.
		bitwise_or : Uint, Uint -> Uint
		bitwise_or = |Uint.(a), Uint.(b)| Uint.(Arith(BitOr, a, b))

		## The bits set in exactly one.
		bitwise_xor : Uint, Uint -> Uint
		bitwise_xor = |Uint.(a), Uint.(b)| Uint.(Arith(BitXor, a, b))

		## Every bit flipped.
		bitwise_not : Uint -> Uint
		bitwise_not = |Uint.(a)| Uint.(BitNot(a))

		## Shift left by a fixed count, taken modulo the width as in Roc:
		## `x.shl_wrap(3)` is `x * 8` keeping the low bits.
		shl_wrap : Uint, U8 -> Uint
		shl_wrap = |Uint.(a), count| Uint.(Shift(Left, a, count))

		## Shift right by a fixed count, taken modulo the width as in Roc:
		## `x.shr_wrap(1)` is `x // 2`.
		shr_wrap : Uint, U8 -> Uint
		shr_wrap = |Uint.(a), count| Uint.(Shift(Right, a, count))

		## The same number at another width. Crashes when it does not fit.
		## Widening first is how to compute with a bit to spare:
		## `(a.to_width(33) + b.to_width(33)) // 2` never overflows.
		to_width : Uint, U8 -> Uint
		to_width = |Uint.(a), width| Uint.(Resize(Checked, a, width))

		## The low bits of the number at another width, as `U32.to_u8_wrap`
		## does.
		to_width_wrap : Uint, U8 -> Uint
		to_width_wrap = |Uint.(a), width| Uint.(Resize(Wrap, a, width))

		## The same number, to be worked out once however often it is used.
		## See "Sharing" at the top of this module.
		shared : Uint -> Uint
		shared = |Uint.(a)| Uint.(Term.shared(a))

		## `a + b` on signed integers. Crashes when the sum does not fit the
		## width as a signed number, as `I32`'s `+` does.
		plus_signed : Uint, Uint -> Uint
		plus_signed = |Uint.(a), Uint.(b)| Uint.(Signed(Plus, a, b))

		## `a - b` on signed integers. Crashes when the difference does not
		## fit: `Solve.num(0).minus_signed(x)` is `-x`, and crashes at the
		## lowest number of the width.
		minus_signed : Uint, Uint -> Uint
		minus_signed = |Uint.(a), Uint.(b)| Uint.(Signed(Minus, a, b))

		## `a * b` on signed integers. Crashes when the product does not fit.
		## Built from a multiplier of twice the width, so it costs several
		## times what `times` costs.
		times_signed : Uint, Uint -> Uint
		times_signed = |Uint.(a), Uint.(b)| Uint.(Signed(Times, a, b))

		## Would `a + b` on signed integers crash?
		plus_overflows_signed : Uint, Uint -> Claim
		plus_overflows_signed = |Uint.(a), Uint.(b)| Claim.(SignedOverflows(Plus, a, b))

		## Would `a - b` on signed integers crash?
		minus_overflows_signed : Uint, Uint -> Claim
		minus_overflows_signed = |Uint.(a), Uint.(b)| Claim.(SignedOverflows(Minus, a, b))

		## Would `a * b` on signed integers crash?
		times_overflows_signed : Uint, Uint -> Claim
		times_overflows_signed = |Uint.(a), Uint.(b)| Claim.(SignedOverflows(Times, a, b))

		## The same signed number at another width. Widening copies the sign
		## bit, as `I32.to_i64` does. Narrowing crashes when it does not fit;
		## `to_width_wrap` keeps the low bits instead, as `to_i8_wrap` does.
		to_width_signed : Uint, U8 -> Uint
		to_width_signed = |Uint.(a), width| Uint.(SignedResize(a, width))

		## `a < b` on signed integers: 200 in 8 bits is -56, so it is less
		## than 3 here and greater than 3 under `lt`.
		lt_signed : Uint, Uint -> Claim
		lt_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lt, a, b))

		## `a <= b` on signed integers.
		lte_signed : Uint, Uint -> Claim
		lte_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lte, a, b))

		## `a > b` on signed integers.
		gt_signed : Uint, Uint -> Claim
		gt_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lt, b, a))

		## `a >= b` on signed integers.
		gte_signed : Uint, Uint -> Claim
		gte_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lte, b, a))

		## `a == b`, as a claim: `(v.x + v.y).eq(44)`.
		eq : Uint, Uint -> Claim
		eq = |Uint.(a), Uint.(b)| Claim.(Compare(Eq, a, b))

		## `a != b`, as a claim.
		neq : Uint, Uint -> Claim
		neq = |Uint.(a), Uint.(b)| Claim.(Not(Compare(Eq, a, b)))

		## `a < b`, as a claim.
		lt : Uint, Uint -> Claim
		lt = |Uint.(a), Uint.(b)| Claim.(Compare(Lt, a, b))

		## `a <= b`, as a claim.
		lte : Uint, Uint -> Claim
		lte = |Uint.(a), Uint.(b)| Claim.(Compare(Lte, a, b))

		## `a > b`, as a claim.
		gt : Uint, Uint -> Claim
		gt = |Uint.(a), Uint.(b)| Claim.(Compare(Lt, b, a))

		## `a >= b`, as a claim.
		gte : Uint, Uint -> Claim
		gte = |Uint.(a), Uint.(b)| Claim.(Compare(Lte, b, a))

		## Run a term that has no free variables left in it:
		## `(Solve.Uint.from_u8(250) + 6).eval() == Err(Overflow)`.
		eval : Uint -> Try(U64, Problem)
		eval = |Uint.(raw)| {
			term = Term.elaborate(raw)?
			match Term.eval(term, [])? {
				Word(number, _) => Ok(number)
				Bit(_) => Err(Malformed)
			}
		}

		## The number a solved free variable stands for. The records inside
		## `Found`, `Refuted` and `Crashes` hold nothing but such numbers, so
		## `v.x.value()` is how to take them out as `U64`s.
		##
		## Crashes on a term that still has free variables in it or that
		## overflows; use `eval` when that can happen.
		value : Uint -> U64
		value = |Uint.(term)| match term {
			Const(number, _) => number
			Lit(number) => number
			_ => match eval(Uint.(term)) {
				Ok(number) => number
				Err(_) => {
					crash "Solve.Uint.value: the term has no value; use Uint.eval"
				}
			}
		}

		## `eval`, with the number read as a signed integer of its width.
		eval_signed : Uint -> Try(I64, Problem)
		eval_signed = |Uint.(raw)| {
			term = Term.elaborate(raw)?
			match Term.eval(term, [])? {
				Word(number, width) => match Term.signed_resized(number, width, 64) {
					Ok(wide) => Ok(wide.to_i64_wrap())
					Err(Overflow) => Err(Overflow)
				}
				Bit(_) => Err(Malformed)
			}
		}

		## `value`, with the number read as a signed integer of its width: a
		## solved 8-bit free variable holding 255 is -1. Crashes like `value`.
		value_signed : Uint -> I64
		value_signed = |number| match eval_signed(number) {
			Ok(signed) => signed
			Err(_) => {
				crash "Solve.Uint.value_signed: the term has no value or no width; use Uint.eval_signed"
			}
		}

		## Two terms are equal when they are the same term. A solved number
		## equals a literal of the same value, so an expected answer can be
		## written `Ok(Refuted({ awaited: 65_536, frame: 0 }))`.
		is_eq : Uint, Uint -> Bool
		is_eq = |Uint.(a), Uint.(b)| match (a, b) {
			(Const(x, _), Lit(y)) => x == y
			(Lit(x), Const(y, _)) => x == y
			_ => a == b
		}

		## How `Str.inspect` and a failing `expect` show a term: a solved
		## number as its digits.
		to_inspect : Uint -> Str
		to_inspect = |Uint.(term)| match term {
			Const(number, _) => number.to_str()
			Lit(number) => number.to_str()
			_ => Str.inspect(term)
		}

		## Logical left shift by a symbolic `count` (taken modulo the width of
		## `a`, matching Roc `shl_wrap`). `count` may have any width `1..=64`.
		shl_by : Uint, Uint -> Uint
		shl_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(Left, a, count))

		## Logical right shift by a symbolic `count` (taken modulo the width of
		## `a`, matching Roc `shr_wrap`). `count` may have any width `1..=64`.
		shr_by : Uint, Uint -> Uint
		shr_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(Right, a, count))

		## Bit rotation left by `count % width(a)`. `count` may have any width
		## `1..=64`.
		rotl_by : Uint, Uint -> Uint
		rotl_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(RotateLeft, a, count))

		## Bit rotation right by `count % width(a)`. `count` may have any width
		## `1..=64`.
		rotr_by : Uint, Uint -> Uint
		rotr_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(RotateRight, a, count))

		## Slice bits `[lo, hi)` (zero-indexed, inclusive-exclusive), yielding
		## width `hi - lo`. Fails elaboration with `Err(BadWidth)` when
		## `lo >= hi` or `hi > width(a)`. Zero SAT clauses.
		bits : Uint, U8, U8 -> Uint
		bits = |Uint.(a), lo, hi| Uint.(Bits(a, lo, hi))

		## Concatenate two sized `Uint` values (`hi` in high bits, `lo` in low
		## bits). Fails elaboration with `Err(BadWidth)` if combined width
		## exceeds 64, or `Err(Malformed)` on unsized literals. Zero SAT clauses.
		concat : Uint, Uint -> Uint
		concat = |Uint.(hi), Uint.(lo)| Uint.(Concat(hi, lo))

		## Count leading zero bits, returning the same width as `a`.
		clz : Uint -> Uint
		clz = |Uint.(a)| Uint.(BitCount(Clz, a))

		## Count trailing zero bits, returning the same width as `a`.
		ctz : Uint -> Uint
		ctz = |Uint.(a)| Uint.(BitCount(Ctz, a))

		## Population count (number of 1 bits), returning the same width as `a`.
		popcount : Uint -> Uint
		popcount = |Uint.(a)| Uint.(BitCount(Popcount, a))

		## Signed truncating division (matching Roc `I8`..`I64`). Crashes on
		## zero divisor (`DivByZero`) and `I_MIN // -1` (`Overflow`).
		div_signed : Uint, Uint -> Uint
		div_signed = |Uint.(a), Uint.(b)| Uint.(SignedDiv(Div, a, b))

		## Signed remainder (matching Roc `I8`..`I64`). Crashes on zero divisor
		## (`DivByZero`) and `I_MIN % -1` (`Overflow`).
		rem_signed : Uint, Uint -> Uint
		rem_signed = |Uint.(a), Uint.(b)| Uint.(SignedDiv(Rem, a, b))
	}

	## A statement for the solver about free variables, built from comparisons
	## such as `v.lo.lte(v.hi)` and combined with `implies`, `Solve.all` and
	## the rest. A claim is what `find` and `prove` take, and a free variable
	## declared with `Solve.bool` is one too.
	Claim :: Term.{

		## Compile-time checked DSL literal for a `Claim`.
		from_quote : Str -> Try(Claim, [BadQuotedBytes(Str)])
		from_quote = |src| match SolveDsl.compile_claim([src]) {
			Ok(ast) => Ok(Claim.(SolveDsl.eval_claim(ast, [])))
			Err(msg) => Err(BadQuotedBytes(msg))
		}

		## Compile-time checked interpolated DSL literal for a `Claim`.
		from_interpolation : List(Str) -> Try((Iter(Uint) -> Claim), [InvalidInterpolation(Str)])
		from_interpolation = |parts| match SolveDsl.compile_claim(parts) {
			Ok(ast) => Ok(|iter| Claim.(SolveDsl.eval_claim(ast, List.from_iter(iter).map(|Uint.(t)| t))))
			Err(msg) => Err(InvalidInterpolation(msg))
		}

		## Two claims are equal when they are the same term. A solved truth
		## value equals `Solve.truth` of the same `Bool`.
		is_eq : Claim, Claim -> Bool
		is_eq = |Claim.(a), Claim.(b)| a == b

		## `!a`.
		not : Claim -> Claim
		not = |Claim.(a)| Claim.(Not(a))

		## `!a or b`: whenever `a` is true, `b` is too. `b` is only evaluated
		## when `a` is true, so `v.y.neq(0).implies((v.x // v.y).lte(v.x))`
		## never divides by zero.
		implies : Claim, Claim -> Claim
		implies = |Claim.(a), Claim.(b)| Claim.(Implies(a, b))

		## Both are true or both are false: `trick(x).iff(definition(x))`
		## says two ways of stating a rule agree.
		iff : Claim, Claim -> Claim
		iff = |Claim.(a), Claim.(b)| Claim.(Same(a, b))

		## `a and b`. `Solve.all` takes any number of claims.
		both : Claim, Claim -> Claim
		both = |Claim.(a), Claim.(b)| Claim.(All([a, b]))

		## `a or b`. `Solve.any` takes any number of claims.
		either : Claim, Claim -> Claim
		either = |Claim.(a), Claim.(b)| Claim.(Any([a, b]))

		## The same claim, to be worked out once however often it is used.
		## See "Sharing" at the top of this module.
		shared : Claim -> Claim
		shared = |Claim.(a)| Claim.(Term.shared(a))

		## Run a claim that has no free variables left in it:
		## `Solve.Uint.from_u8(3).lt(4).eval() == Ok(Bool.True)`.
		eval : Claim -> Try(Bool, Problem)
		eval = |Claim.(raw)| {
			term = Term.elaborate(raw)?
			Term.holds(term, [])
		}

		## The answer a solved truth value stands for: `v.urgent.value()` on
		## a `Found` record. Crashes like `Uint.value`.
		value : Claim -> Bool
		value = |Claim.(term)| match term {
			Truth(answer) => answer
			_ => match eval(Claim.(term)) {
				Ok(answer) => answer
				Err(_) => {
					crash "Solve.Claim.value: the term has no value; use Claim.eval"
				}
			}
		}

		## How `Str.inspect` and a failing `expect` show a claim: a solved
		## truth value as `True` or `False`.
		to_inspect : Claim -> Str
		to_inspect = |Claim.(term)| match term {
			Truth(answer) => if answer {
				"True"
			} else {
				"False"
			}
			_ => Str.inspect(term)
		}
	}

	## Why a question could not be answered.
	##
	## - `GaveUp` means a question without a budget of its own spent
	##   `default_budget` and stopped: the claim is neither proved nor
	##   refuted, and the record says what was spent.
	## - `Overflow` and `DivByZero` come only from running a term on values
	##   (`evaluate`, `eval`): Roc would crash there.
	## - `WidthMismatch`, `LiteralTooLarge`, `BadWidth`, `BadRange`,
	##   `Unbound` and `Malformed` say the terms themselves are ill-formed,
	##   whatever the values: `v.x.lt(v.y)` with an 8-bit `x` and a 16-bit `y`
	##   is `WidthMismatch({ left: 8, right: 16 })`.
	## - `NoSuchExtra` means an `ask` assumed an extra claim the prepared
	##   claim does not have.
	## - `OutOfBounds` means `Solve.select` indexed at or past the list length.
	## - `InvalidProof` means DRUP proof verification failed on a certified UNSAT verdict.
	## - `Solver` and `Disagreement` are bugs in roc-star, not in the claim.
	Problem : [
		Overflow,
		DivByZero,
		OutOfBounds,
		WidthMismatch({ left : U8, right : U8 }),
		LiteralTooLarge({ literal : U64, width : U8 }),
		BadWidth(U8),
		BadRange({ lo : U64, hi : U64, width : U8 }),
		Unbound(U64),
		NoSuchExtra(U64),
		Malformed,
		GaveUp(Effort),
		Solver([ZeroLiteral, LiteralOutOfRange(I32), UnknownVariable(I32), VariableLimit]),
		InvalidProof(U64),
		Disagreement,
	]

	# -- Building terms ------------------------------------------------------

	## A number known only when the program runs, as a literal: it takes the
	## width of what it meets, like `1` in `x + 1`. `v.x.lt(Solve.num(limit))`
	## compares with a `U64` variable.
	num : U64 -> Uint
	num = |value| Uint.(Lit(value))

	## A `Bool` as a claim: `Solve.truth(strict).implies(...)` switches part
	## of a claim on with an ordinary value.
	truth : Bool -> Claim
	truth = |value| Claim.(Truth(value))

	## Every claim is true. Later claims are only evaluated while the earlier
	## ones are true, as with `and`: `Solve.all([v.y.neq(0), (v.x // v.y).eq(3)])`.
	all : List(Claim) -> Claim
	all = |claims| Claim.(All(claims.map(|Claim.(term)| term)))

	## At least one claim is true. Later claims are only evaluated while the
	## earlier ones are false, as with `or`: `Solve.any([v.x.eq(7), v.x.eq(12)])`.
	any : List(Claim) -> Claim
	any = |claims| Claim.(Any(claims.map(|Claim.(term)| term)))

	## `if condition { then } else { otherwise }` on numbers. Only the chosen
	## side is evaluated: `Solve.if_else(v.a.gt(v.b), v.a, v.b)` is the larger.
	if_else : Claim, Uint, Uint -> Uint
	if_else = |Claim.(condition), Uint.(then), Uint.(otherwise)| Uint.(Choose(condition, then, otherwise))

	## `if condition { then } else { otherwise }` on claims.
	if_else_claim : Claim, Claim, Claim -> Claim
	if_else_claim = |Claim.(condition), Claim.(then), Claim.(otherwise)| Claim.(Choose(condition, then, otherwise))

	## Symbolic table lookup. Crashes (`OutOfBounds`) when `idx >= items.len()`.
	## Fails elaboration with `Err(Malformed)` when `items == []`.
	select : List(Uint), Uint -> Uint
	select = |items, Uint.(idx)| Uint.(Select(items.map(|Uint.(t)| t), idx))

	## Symbolic table lookup returning `fallback` when `idx >= items.len()`
	## or when `items == []`. Untaken elements cannot fault.
	select_or : List(Uint), Uint, Uint -> Uint
	select_or = |items, Uint.(idx), Uint.(fallback)| Uint.(SelectOr(items.map(|Uint.(t)| t), idx, fallback))

	## Return a new fixed-length list with element `idx` replaced by `value`
	## (unchanged if `idx >= items.len()`). `items == []` fails elaboration with
	## `Err(Malformed)`.
	update : List(Uint), Uint, Uint -> List(Uint)
	update = |items, Uint.(idx), Uint.(val)| Term.update(items.map(|Uint.(t)| t), idx, val).map(|t| Uint.(t))

	# -- Declaring free variables --------------------------------------------

	## A description of the free variables of a question, giving a value of
	## type `v` to state claims about. Combine several with the record builder:
	##
	## ```roc
	## { start: Solve.u16, count: Solve.u16_in(1, 512), urgent: Solve.bool }.Solve
	## ```
	##
	## The same description hands the claim a record of free variables, and
	## hands back the same record with numbers filled in inside `Found`,
	## `Refuted` and `Crashes`. Free variables are numbered in the order the
	## fields are written, which is the order `find_near` and `evaluate` take
	## values in.
	Vars(v) :: (Source -> { value : v, source : Source })

	## Declare zero free variables and yield a fixed value. Useful for unit
	## tags in symbolic state machines and constant builders.
	pure : v -> Vars(v)
	pure = |value| Vars.(|source| { value, source })

	## Return `Bool.True` if any declared variable in `vars` has a tighter
	## range than its full bit-width (`lo > 0` or `hi < Term.mask(width)`).
	has_bounded_decls : Vars(v) -> Bool
	has_bounded_decls = |Vars.(vars)| {
		declared = vars(symbolic)
		declared.source.decls.any(
			|decl| match decl.sort {
				Number(width) => decl.lo > 0 or decl.hi < Term.mask(width)
				Flag => decl.lo > 0 or decl.hi < 1
			},
		)
	}

	## What the record builder `{ ... }.Solve` calls to combine two fields.
	## It is rarely called by name.
	map2 : Vars(a), Vars(b), (a, b -> c) -> Vars(c)
	map2 = |Vars.(first), Vars.(second), combine| Vars.(
		|source| {
			left = first(source)
			right = second(left.source)
			{ value: combine(left.value, right.value), source: right.source }
		},
	)

	## Change the value a description gives, for example to a tuple or to a
	## nominal type. A single free variable needs it to become a record:
	## `Solve.map(Solve.u8, |x| { x: x })`.
	map : Vars(a), (a -> b) -> Vars(b)
	map = |Vars.(vars), change| Vars.(
		|source| {
			made = vars(source)
			{ value: change(made.value), source: made.source }
		},
	)

	## A free variable of `width` bits, anywhere from `lo` to `hi` inclusive.
	##
	## A narrow range in a wide type is cheap: `Solve.uint_in(64, 0, 999)`
	## behaves like a `U64` in arithmetic but gives the solver only ten bits to
	## choose.
	uint_in : U8, U64, U64 -> Vars(Uint)
	uint_in = |width, lo, hi| Vars.(
		|source| {
			id = source.decls.len()
			value = if source.concrete {
				Uint.(Const(source.solved.get(id) ?? 0, width))
			} else {
				Uint.(Var(id, width))
			}
			{ value, source: { ..source, decls: source.decls.append({ sort: Number(width), lo, hi }) } }
		},
	)

	## A free variable of `width` bits, for widths Roc has no type for:
	## `Solve.uint(4)` is a number from 0 to 15.
	uint : U8 -> Vars(Uint)
	uint = |width| uint_in(width, 0, Term.mask(width))

	## A free variable that behaves like a `U8`:
	## `{ lo: Solve.u8, hi: Solve.u8 }.Solve`.
	u8 : Vars(Uint)
	u8 = uint(8)

	## A free variable that behaves like a `U16`.
	u16 : Vars(Uint)
	u16 = uint(16)

	## A free variable that behaves like a `U32`.
	u32 : Vars(Uint)
	u32 = uint(32)

	## A free variable that behaves like a `U64`.
	u64 : Vars(Uint)
	u64 = uint(64)

	## An 8-bit free variable from `lo` to `hi` inclusive: `Solve.u8_in(1, 100)`.
	u8_in : U64, U64 -> Vars(Uint)
	u8_in = |lo, hi| uint_in(8, lo, hi)

	## A 16-bit free variable from `lo` to `hi` inclusive.
	u16_in : U64, U64 -> Vars(Uint)
	u16_in = |lo, hi| uint_in(16, lo, hi)

	## A 32-bit free variable from `lo` to `hi` inclusive.
	u32_in : U64, U64 -> Vars(Uint)
	u32_in = |lo, hi| uint_in(32, lo, hi)

	## A 64-bit free variable from `lo` to `hi` inclusive:
	## `Solve.u64_in(0, 999_999)` is a counter that stays below a million and costs the solver 20 bits.
	u64_in : U64, U64 -> Vars(Uint)
	u64_in = |lo, hi| uint_in(64, lo, hi)

	## `count` free variables of the same kind, declared one after another, as
	## a list: `Solve.several(Solve.u8, 8)` is eight bytes.
	several : Vars(item), U64 -> Vars(List(item))
	several = |Vars.(one), count| Vars.(
		|source| {
			var $source = source
			var $items = List.with_capacity(count)
			var $made = 0
			while $made < count {
				next = one($source)
				$items = $items.append(next.value)
				$source = next.source
				$made = $made + 1
			}
			{ value: $items, source: $source }
		},
	)

	## A free variable that is a truth value, a `Claim`: `{ urgent: Solve.bool }.Solve`.
	bool : Vars(Claim)
	bool = Vars.(
		|source| {
			id = source.decls.len()
			value = if source.concrete {
				Claim.(Truth((source.solved.get(id) ?? 0) != 0))
			} else {
				Claim.(Flag(id))
			}
			{ value, source: { ..source, decls: source.decls.append({ sort: Flag, lo: 0, hi: 1 }) } }
		},
	)

	# -- Asking questions ----------------------------------------------------

	## What answering a question cost, in the solver's own counters. The counters depend
	## only on the question, never on the machine or the build, so a budget
	## that is enough once is enough every time. `conflicts` is what a budget
	## counts.
	Effort : { conflicts : U64, decisions : U64, propagations : U64, restarts : U64 }

	## The budget of the questions that do not take one: a million conflicts,
	## which an optimised build spends in about a minute. When the number was
	## chosen, the hardest proof in roc-star's own tests needed 22,562.
	default_budget : U64
	default_budget = 1_000_000

	## A budget that never runs out, for `prove_within` and the other
	## `_within` forms: the answer comes when the solver's does, which for a
	## hard question may be never.
	no_limit : U64
	no_limit = Engine.no_limit

	## Values that make the claim hold, or `None` when there are none. Which
	## values, when there are several, is the solver's choice: the same every
	## time, but nothing more is promised. `find_near` promises more.
	##
	## ```roc
	## Solve.find({ x: Solve.u8, y: Solve.u8 }.Solve, |v| Solve.all([v.x.lt(v.y), v.y.lt(v.x)])) == Ok(None)
	## ```
	##
	## Gives up after `default_budget` conflicts with `Err(GaveUp(effort))`.
	find : Vars(v), (v -> Claim) -> Try([Found(v), None], Problem)
	find = |vars, claim| find_near(vars, claim, [])

	## `find` within a budget of conflicts. `GaveUp` means the budget ran out
	## before the solver found values or showed there are none.
	find_within : Vars(v), (v -> Claim), U64 -> Try([Found(v), None, GaveUp(Effort)], Problem)
	find_within = |vars, claim, budget| find_near_within(vars, claim, [], budget)

	## Like `find`, steered towards the proposed values: one per free
	## variable, in the order the free variables were declared. A fuzzer's
	## bytes can propose and the solver repairs what does not fit.
	##
	## ```roc
	## Solve.find_near({ x: Solve.u16, y: Solve.u16 }.Solve, |v| v.x.lt(v.y), [1000, 2000]) == Ok(Found({ x: 1000, y: 2000 }))
	## ```
	##
	## The answer is fixed by the claim and the proposals, by this rule. Of
	## all the values that make the claim hold:
	##
	## - Earlier free variables win. The first free variable gets the value
	##   nearest its proposal that any solution has. The second gets the nearest value it
	##   can have beside that one, and so on through the proposals.
	## - Within a number, high bits win. The nearest value is the one whose
	##   highest bit that differs from the proposal is as low as possible;
	##   among those, the one whose next differing bit is as low as possible;
	##   and so on. In one line: `value xor proposal`, read as a number, is as
	##   small as it can be.
	##
	## What follows from the rule:
	##
	## - Proposals that already make the claim hold come back unchanged, and
	##   so does any leading part of them that some solution agrees with.
	## - For a free variable whose range starts at 0, proposing 0 gives the
	##   smallest value there is: all zeros give the smallest first free
	##   variable, then the smallest second free variable beside it, and so on.
	##   For a free variable that uses its whole width, proposing its largest number gives the largest.
	##   Neither holds for other ranges: there the bits of the end of the
	##   range decide.
	## - Each answer keeps the longest run of leading bits of its proposal
	##   that it can. In numbers: it lies in the smallest aligned power-of-two
	##   block around the proposal that holds a value the free variable can still
	##   take.
	## - It is not the solution at the smallest distance. With only 7 and 12
	##   possible, a proposal of 8 gives 12, which shares its top bit, though
	##   7 is one away.
	##
	## A proposal outside a free variable's range is first moved to the
	## nearest end of the range. A truth value is proposed as 0 or anything
	## else. Free variables past the end of the proposals are the solver's choice, as in `find`.
	##
	## The solver has to settle the proposed bits in this order, so a steered
	## question can take many times longer than `find`, or less. Gives up after
	## `default_budget` conflicts with `Err(GaveUp(effort))`.
	find_near : Vars(v), (v -> Claim), List(U64) -> Try([Found(v), None], Problem)
	find_near = |vars, claim, proposed| match find_near_within(vars, claim, proposed, default_budget)? {
		Found(values) => Ok(Found(values))
		None => Ok(None)
		GaveUp(spent) => Err(GaveUp(spent))
	}

	## `find_near` within a budget of conflicts.
	find_near_within : Vars(v), (v -> Claim), List(U64), U64 -> Try([Found(v), None, GaveUp(Effort)], Problem)
	find_near_within = |vars, claim, proposed, budget| {
		compiled = compile(vars, claim, |_| [])?
		match Engine.one_within(compiled, Holding, proposed, budget)? {
			Values(values) => Ok(Found(fill(vars, values)))
			Nothing => Ok(None)
			GaveUp(spent) => Ok(GaveUp(spent))
		}
	}

	## Does the claim hold for every value of its free variables?
	##
	## `Proved` means it does. `Refuted` carries values that make it false,
	## and `Crashes` values on which evaluating it overflows or divides by
	## zero. The example at the top of this module is a `Crashes`.
	##
	## Gives up after `default_budget` conflicts with `Err(GaveUp(effort))`:
	## the claim is then neither proved nor refuted.
	prove : Vars(v), (v -> Claim) -> Try([Proved, Refuted(v), Crashes(v)], Problem)
	prove = |vars, claim| match prove_within(vars, claim, default_budget)? {
		Proved => Ok(Proved)
		Refuted(values) => Ok(Refuted(values))
		Crashes(values) => Ok(Crashes(values))
		GaveUp(spent) => Err(GaveUp(spent))
	}

	## `prove` within a budget of conflicts. `GaveUp` means the budget ran out
	## first: nothing is known about the claim, and `effort` says what was
	## spent. The budget is exact: the solver stops at the conflict that uses
	## it up, so `effort.conflicts` is the budget.
	##
	## ```roc
	## Solve.prove_within({ a: Solve.uint(10), b: Solve.uint(10) }.Solve, |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)), 1_000)
	## ```
	##
	## gives `Ok(GaveUp({ conflicts: 1000, .. }))` quickly. The whole proof
	## takes 913,801 conflicts, about forty seconds of an optimised build.
	prove_within : Vars(v), (v -> Claim), U64 -> Try([Proved, Refuted(v), Crashes(v), GaveUp(Effort)], Problem)
	prove_within = |vars, claim, budget| {
		compiled = compile(vars, claim, |_| [])?
		match Engine.one_within(compiled, Failing, [], budget)? {
			Nothing => Ok(Proved)
			GaveUp(spent) => Ok(GaveUp(spent))
			Values(values) => match Term.holds(compiled.term, values) {
				Ok(_) => Ok(Refuted(fill(vars, values)))
				Err(_) => Ok(Crashes(fill(vars, values)))
			}
		}
	}

	## Like `prove_within`, also returning circuit bit, variable, clause, and
	## shared-definition counts alongside the effort spent.
	prove_detailed : Vars(v), (v -> Claim), U64 -> Try({ outcome : [Proved, Refuted(v), Crashes(v), GaveUp(Effort)], effort : Effort, bits : U64, vars : U64, clauses : U64, definitions : U64 }, Problem)
	prove_detailed = |vars, claim, budget| {
		compiled = compile(vars, claim, |_| [])?
		stats = compiled_stats(compiled)
		(answer, spent) = Engine.fresh_detail(compiled, Failing, [], [], budget)?
		outcome = match answer {
			Nothing => Proved
			GaveUp(gave_up_effort) => GaveUp(gave_up_effort)
			Values(values) => match Term.holds(compiled.term, values) {
				Ok(_) => Refuted(fill(vars, values))
				Err(_) => Crashes(fill(vars, values))
			}
		}
		Ok({ outcome, effort: spent, bits: stats.bits, vars: stats.vars, clauses: stats.clauses, definitions: stats.definitions })
	}

	## Like `find_within`, also returning circuit bit, variable, clause, and
	## shared-definition counts alongside the effort spent.
	find_detailed : Vars(v), (v -> Claim), U64 -> Try({ outcome : [Found(v), None, GaveUp(Effort)], effort : Effort, bits : U64, vars : U64, clauses : U64, definitions : U64 }, Problem)
	find_detailed = |vars, claim, budget| {
		compiled = compile(vars, claim, |_| [])?
		stats = compiled_stats(compiled)
		(answer, spent) = Engine.fresh_detail(compiled, Holding, [], [], budget)?
		outcome = match answer {
			Nothing => None
			GaveUp(gave_up_effort) => GaveUp(gave_up_effort)
			Values(values) => Found(fill(vars, values))
		}
		Ok({ outcome, effort: spent, bits: stats.bits, vars: stats.vars, clauses: stats.clauses, definitions: stats.definitions })
	}

	## Options for [`prove_certified`](#Solve.prove_certified).
	ProveCertifiedSpec(v) := {
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
	}

	## Prove `claim` with DRUP proof logging and independent proof verification.
	## On `Refuted`, `Crashes`, or `GaveUp`, returns without proof checking.
	## On DRUP verification failure, returns `Err(InvalidProof(step_index))`.
	prove_certified : ProveCertifiedSpec(v) -> Try([Proved({ proof_steps : U64 }), Refuted(v), Crashes(v), GaveUp(Effort)], Problem)
	prove_certified = |{ vars, claim, budget }| {
		compiled = compile(vars, claim, |_| [])?
		(answer, _, proof_steps) = Engine.check_certified(compiled, Failing, [], budget)?
		match answer {
			Nothing => Ok(Proved({ proof_steps: proof_steps }))
			GaveUp(spent) => Ok(GaveUp(spent))
			Values(values) => match Term.holds(compiled.term, values) {
				Ok(_) => Ok(Refuted(fill(vars, values)))
				Err(_) => Ok(Crashes(fill(vars, values)))
			}
		}
	}

	## Options for [`prove_when`](#Solve.prove_when).
	ProveWhenSpec(v) := {
		vars : Vars(v),
		given : v -> Claim,
		claim : v -> Claim,
		budget : U64 ?? default_budget,
	}

	## Prove that `claim` holds whenever `given` holds, and verify that `given`
	## itself is satisfiable so the proof cannot succeed vacuously.
	prove_when : ProveWhenSpec(v) -> Try([Proved({ witness : v, effort : Effort }), Vacuous({ effort : Effort }), Refuted(v), Crashes(v), GaveUp(Effort)], Problem)
	prove_when = |{ vars, given, claim, budget }| {
		compiled_impl = compile(vars, |v| given(v).implies(claim(v)), |_| [])?
		(proof_answer, proof_effort) = Engine.fresh_detail(compiled_impl, Failing, [], [], budget)?
		match proof_answer {
			GaveUp(spent) => Ok(GaveUp(spent))
			Values(values) => match Term.holds(compiled_impl.term, values) {
				Ok(_) => Ok(Refuted(fill(vars, values)))
				Err(_) => Ok(Crashes(fill(vars, values)))
			}
			Nothing => {
				remaining = remaining_conflict_budget(budget, proof_effort)
				if budget != no_limit and remaining == 0 {
					Ok(GaveUp(proof_effort))
				} else {
					compiled_given = compile(vars, given, |_| [])?
					(witness_answer, witness_effort) = Engine.fresh_detail(compiled_given, Holding, [], [], remaining)?
					total = add_effort(proof_effort, witness_effort)
					match witness_answer {
						Nothing => Ok(Vacuous({ effort: total }))
						GaveUp(_) => Ok(GaveUp(total))
						Values(values) => match Term.holds(compiled_impl.term, values) {
							Ok(Bool.True) => Ok(Proved({ witness: fill(vars, values), effort: total }))
							_ => Err(Disagreement)
						}
					}
				}
			}
		}
	}

	## A named constraint or hypothesis used by [`find_or_core`](#Solve.find_or_core),
	## [`audit_hypotheses`](#Solve.audit_hypotheses), and [`prepare_named`](#Solve.prepare_named).
	NamedRule(v) : { name : Str, rule : v -> Claim }

	## Result of [`find_or_core`](#Solve.find_or_core).
	UnsatDiagnosis(v) : [
		Satisfiable(v),
		UnsatCore({ core : List(Str), core_indices : List(U64), calls : U64, effort : Effort }),
		GaveUp({ calls : U64, effort : Effort }),
	]

	## Options for [`find_or_core`](#Solve.find_or_core).
	FindOrCoreSpec(v) := {
		vars : Vars(v),
		base : v -> Claim,
		rules : List(NamedRule(v)),
		budget : U64 ?? default_budget,
	}

	## Find values satisfying `base` together with all `rules`, or extract a
	## minimal unsatisfiable subset (MUS) via QuickXplain threading `sat1`
	## across calls within a single total conflict `budget`.
	find_or_core : FindOrCoreSpec(v) -> Try(UnsatDiagnosis(v), Problem)
	find_or_core = |{ vars, base, rules, budget }| {
		names = rules.map(|r| r.name)
		compiled = compile(vars, base, |v| rules.map(|r| (r.rule)(v)))?
		sess0 = Engine.start_session(compiled, Holding, names)?
		all_indices = range_u64(0, rules.len())
		(sess1, first_ans, _) = Engine.run_session(sess0, { proposed: [], assumed: all_indices, flags: [], budget })?
		match first_ans {
			Values(values) => Ok(Satisfiable(fill(vars, values)))
			GaveUp(_) => Ok(GaveUp({ calls: 1, effort: sess1.spent }))
			Nothing => if rules.is_empty() {
				Ok(UnsatCore({ core: [], core_indices: [], calls: 1, effort: sess1.spent }))
			} else {
				rem2 = remaining_conflict_budget(budget, sess1.spent)
				if budget != no_limit and rem2 == 0 {
					Ok(GaveUp({ calls: 1, effort: sess1.spent }))
				} else {
					(sess2, base_ans, _) = Engine.run_session(sess1, { proposed: [], assumed: [], flags: [], budget: rem2 })?
					match base_ans {
						Nothing => Ok(UnsatCore({ core: [], core_indices: [], calls: 2, effort: sess2.spent }))
						GaveUp(_) => Ok(GaveUp({ calls: 2, effort: sess2.spent }))
						Values(_) => match qx_session(sess2, |sub| { assumed: sub, flags: [] }, [], [], all_indices, budget, 2)? {
							QxAborted({ session, calls }) => Ok(GaveUp({ calls, effort: session.spent }))
							QxCore({ session, indices, calls }) => Ok(
								UnsatCore({
									core: names_at(names, indices),
									core_indices: indices,
									calls,
									effort: session.spent,
								}),
							)
						}
					}
				}
			}
		}
	}

	## Result of [`audit_hypotheses`](#Solve.audit_hypotheses).
	HypothesisAudit(v) : [
		Proved({ witness : v, used : List(Str), unused : List(Str), calls : U64, effort : Effort }),
		Vacuous({ conflicting : List(Str), conflicting_indices : List(U64), calls : U64, effort : Effort }),
		Refuted({ witness : v, effort : Effort }),
		Crashes({ witness : v, effort : Effort }),
		GaveUp({ calls : U64, effort : Effort }),
	]

	## Options for [`audit_hypotheses`](#Solve.audit_hypotheses).
	AuditHypothesesSpec(v) := {
		vars : Vars(v),
		hypotheses : List(NamedRule(v)),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
	}

	## Prove `All(hypotheses).implies(claim)` and audit the hypotheses with
	## crash-sound short-circuiting selector wires:
	## - `Refuted` / `Crashes`: returned immediately on counterexample.
	## - `Vacuous`: extracts a minimal conflicting hypothesis core.
	## - `Proved`: returns a concrete witness and minimal `used` subset preserving
	##   the crash-free proof, listing the remainder as `unused`.
	audit_hypotheses : AuditHypothesesSpec(v) -> Try(HypothesisAudit(v), Problem)
	audit_hypotheses = |{ vars, hypotheses, claim, budget }| {
		Vars.(declare_vars) = vars
		declared = declare_vars(symbolic)
		user_decls = declared.source.decls
		names = hypotheses.map(|h| h.name)
		hyp_terms = hypotheses.map(
			|h| {
				Claim.(t) = (h.rule)(declared.value)
				t
			},
		)
		Claim.(claim_term) = claim(declared.value)
		all_indices = range_u64(0, hypotheses.len())

		q_proof = Engine.compile_selector_query(user_decls, hyp_terms, |premise| Implies(premise, claim_term))?
		sess_p0 = Engine.start_session(q_proof.compiled, Failing, [])?
		all_on = selector_flags(q_proof.selector_ids, all_indices)
		(sess_p1, ans1, _) = Engine.run_session(sess_p0, { proposed: [], assumed: [], flags: all_on, budget })?
		match ans1 {
			GaveUp(_) => Ok(GaveUp({ calls: 1, effort: sess_p1.spent }))
			Values(vals) => {
				witness = fill(vars, vals.take_first(user_decls.len()))
				match Term.holds(q_proof.compiled.term, vals) {
					Ok(_) => Ok(Refuted({ witness, effort: sess_p1.spent }))
					Err(_) => Ok(Crashes({ witness, effort: sess_p1.spent }))
				}
			}
			Nothing => {
				rem2 = remaining_conflict_budget(budget, sess_p1.spent)
				if budget != no_limit and rem2 == 0 {
					return Ok(GaveUp({ calls: 1, effort: sess_p1.spent }))
				}
				q_vac = Engine.compile_selector_query(user_decls, hyp_terms, |premise| Not(premise))?
				sess_v0 = Engine.start_session(q_vac.compiled, Failing, [])?
				vac_all_on = selector_flags(q_vac.selector_ids, all_indices)
				(sess_v1, ans2, _) = Engine.run_session({ ..sess_v0, spent: sess_p1.spent }, { proposed: [], assumed: [], flags: vac_all_on, budget: rem2 })?
				match ans2 {
					GaveUp(_) => Ok(GaveUp({ calls: 2, effort: sess_v1.spent }))
					Nothing => {
						# Vacuous hypotheses: extract minimal conflicting core using Failing(Not(premise(sel))).
						vac_qx = if hypotheses.is_empty() {
							QxCore({ session: sess_v1, indices: [], calls: 2 })
						} else {
							qx_session(sess_v1, |sub| { assumed: [], flags: selector_flags(q_vac.selector_ids, sub) }, [], [], all_indices, budget, 2)?
						}
						match vac_qx {
							QxAborted({ session, calls }) => Ok(GaveUp({ calls, effort: session.spent }))
							QxCore({ session: sess_vend, indices: core_idx, calls: c_vac }) => {
								rem_sanity = remaining_conflict_budget(budget, sess_vend.spent)
								if budget != no_limit and rem_sanity == 0 {
									return Ok(GaveUp({ calls: c_vac, effort: sess_vend.spent }))
								}
								picked = pick_indices(hypotheses, core_idx)
								sanity_comp = compile(vars, |v| all(picked.map(|h| (h.rule)(v))).not(), |_| [])?
								(sanity_ans, sanity_eff) = Engine.fresh_detail(sanity_comp, Failing, [], [], rem_sanity)?
								tot_eff = add_effort(sess_vend.spent, sanity_eff)
								match sanity_ans {
									Nothing => Ok(
										Vacuous({
											conflicting: names_at(names, core_idx),
											conflicting_indices: core_idx,
											calls: c_vac + 1,
											effort: tot_eff,
										}),
									)
									GaveUp(_) => Ok(GaveUp({ calls: c_vac + 1, effort: tot_eff }))
									Values(_) => Err(Disagreement)
								}
							}
						}
					}
					Values(vals2) => {
						witness = fill(vars, vals2.take_first(user_decls.len()))
						if hypotheses.is_empty() {
							return Ok(Proved({ witness, used: [], unused: [], calls: 2, effort: sess_v1.spent }))
						}
						rem3 = remaining_conflict_budget(budget, sess_v1.spent)
						if budget != no_limit and rem3 == 0 {
							return Ok(GaveUp({ calls: 2, effort: sess_v1.spent }))
						}
						all_off = selector_flags(q_proof.selector_ids, [])
						(sess_p2, ans3, _) = Engine.run_session({ ..sess_p1, spent: sess_v1.spent }, { proposed: [], assumed: [], flags: all_off, budget: rem3 })?
						match ans3 {
							GaveUp(_) => Ok(GaveUp({ calls: 3, effort: sess_p2.spent }))
							Nothing => Ok(Proved({ witness, used: [], unused: names, calls: 3, effort: sess_p2.spent }))
							Values(_) => match qx_session(sess_p2, |sub| { assumed: [], flags: selector_flags(q_proof.selector_ids, sub) }, [], [], all_indices, budget, 3)? {
								QxAborted({ session, calls }) => Ok(GaveUp({ calls, effort: session.spent }))
								QxCore({ session: sess_pend, indices: used_idx, calls: c_used }) => {
									rem_sanity = remaining_conflict_budget(budget, sess_pend.spent)
									if budget != no_limit and rem_sanity == 0 {
										return Ok(GaveUp({ calls: c_used, effort: sess_pend.spent }))
									}
									picked = pick_indices(hypotheses, used_idx)
									sanity_comp = compile(vars, |v| all(picked.map(|h| (h.rule)(v))).implies(claim(v)), |_| [])?
									(sanity_ans, sanity_eff) = Engine.fresh_detail(sanity_comp, Failing, [], [], rem_sanity)?
									tot_eff = add_effort(sess_pend.spent, sanity_eff)
									match sanity_ans {
										Nothing => Ok(
											Proved({
												witness,
												used: names_at(names, used_idx),
												unused: names_not_at(names, used_idx),
												calls: c_used + 1,
												effort: tot_eff,
											}),
										)
										GaveUp(_) => Ok(GaveUp({ calls: c_used + 1, effort: tot_eff }))
										Values(_) => Err(Disagreement)
									}
								}
							}
						}
					}
				}
			}
		}
	}

	## Differential outcome comparing a symbolic expression against compiled Roc code.
	CrossCheckOutcome(input, out) : [
		Agreed({ checked : U64, rejected : U64 }),
		Disagreed({ input : input, symbolic : out, concrete : out }),
		SymbolicCrashed({ input : input, problem : Problem }),
		GivenCrashed({ input : input, problem : Problem }),
		AllRejected({ rejected : U64 }),
	]

	## Differentially check a symbolic `Uint` expression against compiled `U64` code.
	cross_check : { given : v -> Claim, symbolic : v -> Uint, lift : input -> v, concrete : input -> U64, inputs : List(input) } -> CrossCheckOutcome(input, U64)
	cross_check = |{ given, symbolic: sym, lift, concrete, inputs }| cross_check_with(
		given,
		|v| sym(v).eval(),
		lift,
		concrete,
		inputs,
	)

	## Differentially check a symbolic `Uint` expression against compiled `I64` code.
	cross_check_signed : { given : v -> Claim, symbolic : v -> Uint, lift : input -> v, concrete : input -> I64, inputs : List(input) } -> CrossCheckOutcome(input, I64)
	cross_check_signed = |{ given, symbolic: sym, lift, concrete, inputs }| cross_check_with(
		given,
		|v| sym(v).eval_signed(),
		lift,
		concrete,
		inputs,
	)

	## Differentially check a symbolic `Claim` against a compiled `Bool` predicate.
	cross_check_claim : { given : v -> Claim, symbolic : v -> Claim, lift : input -> v, concrete : input -> Bool, inputs : List(input) } -> CrossCheckOutcome(input, Bool)
	cross_check_claim = |{ given, symbolic: sym, lift, concrete, inputs }| cross_check_with(
		given,
		|v| sym(v).eval(),
		lift,
		concrete,
		inputs,
	)

	## Per-operator clause attribution from [`diagnose_gave_up`](#Solve.diagnose_gave_up).
	BlastHotspot : {
		op_name : Str,
		width_bits : U8,
		op_count : U64,
		clauses_added : U64,
		share_pct : U64,
	}

	## Structured diagnosis explaining why a question exhausted its SAT conflict budget.
	GaveUpDiagnosis : {
		kind : [NonlinearArithmetic, UnsharedDag, SearchBudget],
		summary : Str,
		free_variables : U64,
		bits : U64,
		solver_variables : U64,
		total_clauses : U64,
		nonlinear_clauses : U64,
		nonlinear_share_pct : U64,
		hotspots : List(BlastHotspot),
		suggestions : List(Str),
	}

	## Re-elaborate a claim with operator-level clause tracking on the cold path
	## to diagnose why a `Find` or `Prove` query hit `GaveUp`.
	diagnose_gave_up : Vars(v), (v -> Claim), [Find, Prove] -> Try(GaveUpDiagnosis, Problem)
	diagnose_gave_up = |Vars.(vars), claim, question| {
		declared = vars(symbolic)
		Claim.(raw) = claim(declared.value)
		compiled = Engine.compile_report(declared.source.decls, raw, [])?
		Ok(diagnose_compiled(compiled, question))
	}

	## Up to `limit` different sets of values that make the claim hold. Fewer
	## than `limit` means these are all there are.
	##
	## ```roc
	## Solve.enumerate({ x: Solve.uint(4), y: Solve.uint(4) }.Solve, |v| (v.x * v.y).eq(12), 100)
	## ```
	##
	## lists the six ways to make 12 from two 4-bit numbers. Gives up after
	## `default_budget` conflicts in all with `Err(GaveUp(effort))`.
	enumerate : Vars(v), (v -> Claim), U64 -> Try(List(v), Problem)
	enumerate = |vars, claim, limit| match enumerate_within(vars, claim, limit, default_budget)? {
		Listed(found) => Ok(found)
		GaveUp(_, spent) => Err(GaveUp(spent))
	}

	## `enumerate` within a budget of conflicts for the whole list. `GaveUp`
	## carries the sets found before the budget ran out, which may not be all.
	enumerate_within : Vars(v), (v -> Claim), U64, U64 -> Try([Listed(List(v)), GaveUp(List(v), Effort)], Problem)
	enumerate_within = |vars, claim, limit, budget| {
		compiled = compile(vars, claim, |_| [])?
		listed = Engine.many_within(compiled, Holding, limit, budget)?
		found = listed.found.map(|values| fill(vars, values))
		match listed.stopped {
			Finished => Ok(Listed(found))
			GaveUp(spent) => Ok(GaveUp(found, spent))
		}
	}

	# -- Suite verification --------------------------------------------------

	## Expected satisfiability outcome for [`FindTarget`](#Solve.FindTarget)
	## and [`AskTarget`](#Solve.AskTarget).
	ExpectMode : [Satisfiable, Unsatisfiable, Either]

	## One named query. Combine queries over different variable sets with
	## `group`. Each query has its own conflict budget and result.
	ClaimSpec :: (U64 => U8)

	## Type-erased stage or cross-stage connector for [`lemmas_target`](#Solve.lemmas_target).
	LemmaStep :: (U64 => U8)

	## Named claim, variable declarations and conflict budget for a suite proof.
	ProofTarget(v) := {
		name : Str,
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Bool ?? Bool.False,
		vacuity : [Check, Ignore] ?? Check,
	}

	## Named conditional suite proof verifying `given => claim` and
	## checking that `given` is satisfiable (non-vacuous).
	ProofWhenTarget(v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Bool ?? Bool.False,
		check_necessity : Bool ?? Bool.False,
	}

	## Named search for one satisfying assignment, optionally near proposed values.
	FindTarget(v) := {
		name : Str,
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		proposed : List(U64) ?? [],
		expect_mode : ExpectMode ?? Either,
		extra_names : List(Str) ?? [],
		certify : Bool ?? Bool.False,
	}

	## Named search for up to `limit` satisfying assignments.
	EnumerateTarget(v) := { name : Str, vars : Vars(v), claim : v -> Claim, limit : U64, budget : U64 ?? default_budget, variable_names : List(Str) ?? [] }

	## Named query with extra claims, selected assumptions and a proposed assignment.
	AskTarget(v) := {
		name : Str,
		vars : Vars(v),
		claim : v -> Claim,
		extras : v -> List(Claim),
		query : Query,
		variable_names : List(Str) ?? [],
		expect_mode : ExpectMode ?? Either,
		extra_names : List(Str) ?? [],
		certify : Bool ?? Bool.False,
	}

	## Configuration for [`lemma`](#Solve.lemma).
	LemmaSpec(v) := {
		name : Str,
		vars : Vars(v),
		assumes : v -> Claim,
		proves : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
	}

	## Configuration for [`connector`](#Solve.connector).
	ConnectorSpec(v) := {
		name : Str,
		vars : Vars(v),
		from : v -> Claim,
		to : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
	}

	## Prove `assumes(v).implies(proves(v))` for one stage of a composite proof.
	lemma : LemmaSpec(v) -> LemmaStep
	lemma = |spec| {
		ClaimSpec.(run!) = prove_spec({
			name: spec.name,
			vars: spec.vars,
			claim: |v| (spec.assumes)(v).implies((spec.proves)(v)),
			budget: spec.budget,
			variable_names: spec.variable_names,
		})
		LemmaStep.(run!)
	}

	## Prove that Stage A's postcondition (`from`) implies Stage B's precondition (`to`).
	connector : ConnectorSpec(v) -> LemmaStep
	connector = |spec| {
		ClaimSpec.(run!) = prove_spec({
			name: spec.name,
			vars: spec.vars,
			claim: |v| (spec.from)(v).implies((spec.to)(v)),
			budget: spec.budget,
			variable_names: spec.variable_names,
		})
		LemmaStep.(run!)
	}

	## Suite target proving all stages and connectors in order, reporting any
	## failing stage or a composite `Proved` verdict.
	lemmas_target : Str, List(LemmaStep) -> Target
	lemmas_target = |name, steps| group(name, steps.map(|LemmaStep.(run!)| ClaimSpec.(run!)))

	## Ask for an assignment under selected assumptions. The `query` uses
	## the same proposals, extra-claim indices and budget as `ask`.
	ask_target : AskTarget(v) -> Target
	ask_target = |spec| group(spec.name, [ask_spec(spec)])

	## Add a query with assumptions to a group.
	ask_spec : AskTarget(v) -> ClaimSpec
	ask_spec = |spec| ClaimSpec.(
		|index| run_claim!({
			index,
			name: spec.name,
			vars: spec.vars,
			claim: spec.claim,
			extras: spec.extras,
			budget: spec.query.within,
			variable_names: spec.variable_names,
			query: Ask(spec.query.near, spec.query.assuming),
			certify: spec.certify,
			expect_mode: Expect(spec.expect_mode),
			vacuity: Ignore,
			extra_names: spec.extra_names,
			check_necessity: Bool.False,
			given_pair: None,
		}),
	)

	## Prove a claim when the suite runs. Refutations, crashes, and vacuous
	## non-literal implications are findings.
	prove_target : ProofTarget(v) -> Target
	prove_target = |spec| group(spec.name, [prove_spec(spec)])

	## Prove `given => claim` when the suite runs and check non-vacuity of `given`.
	prove_when_target : ProofWhenTarget(v) -> Target
	prove_when_target = |spec| group(spec.name, [prove_when_spec(spec)])

	## Add a conditional non-vacuity proof to a group.
	prove_when_spec : ProofWhenTarget(v) -> ClaimSpec
	prove_when_spec = |spec| ClaimSpec.(
		|index| run_claim!({
			index,
			name: spec.name,
			vars: spec.vars,
			claim: |v| (spec.given)(v).implies((spec.claim)(v)),
			extras: |_| [],
			budget: spec.budget,
			variable_names: spec.variable_names,
			query: ProveWhen,
			certify: spec.certify,
			expect_mode: None,
			vacuity: Check,
			extra_names: [],
			check_necessity: spec.check_necessity,
			given_pair: Pair(spec.given, spec.claim),
		}),
	)

	## Look for a satisfying assignment when the suite runs.
	find_target : FindTarget(v) -> Target
	find_target = |spec| group(spec.name, [find_spec(spec)])

	## List up to `limit` satisfying assignments when the suite runs.
	enumerate_target : EnumerateTarget(v) -> Target
	enumerate_target = |spec| group(spec.name, [enumerate_spec(spec)])

	## Add a proof to a group. `variable_names` are in declaration order.
	prove_spec : ProofTarget(v) -> ClaimSpec
	prove_spec = |spec| ClaimSpec.(
		|index| run_claim!({
			index,
			name: spec.name,
			vars: spec.vars,
			claim: spec.claim,
			extras: |_| [],
			budget: spec.budget,
			variable_names: spec.variable_names,
			query: Prove,
			certify: spec.certify,
			expect_mode: None,
			vacuity: spec.vacuity,
			extra_names: [],
			check_necessity: Bool.False,
			given_pair: None,
		}),
	)

	## Add a search to a group. Passing proposals chooses the closest
	## satisfying assignment using the same ordering as `find_near`.
	find_spec : FindTarget(v) -> ClaimSpec
	find_spec = |spec| ClaimSpec.(
		|index| run_claim!({
			index,
			name: spec.name,
			vars: spec.vars,
			claim: spec.claim,
			extras: |_| [],
			budget: spec.budget,
			variable_names: spec.variable_names,
			query: Find(spec.proposed),
			certify: spec.certify,
			expect_mode: Expect(spec.expect_mode),
			vacuity: Ignore,
			extra_names: spec.extra_names,
			check_necessity: Bool.False,
			given_pair: None,
		}),
	)

	## Add an enumeration query to a group.
	enumerate_spec : EnumerateTarget(v) -> ClaimSpec
	enumerate_spec = |spec| ClaimSpec.(
		|index| run_claim!({
			index,
			name: spec.name,
			vars: spec.vars,
			claim: spec.claim,
			extras: |_| [],
			budget: spec.budget,
			variable_names: spec.variable_names,
			query: Enumerate(spec.limit),
			certify: Bool.False,
			expect_mode: None,
			vacuity: Ignore,
			extra_names: [],
			check_necessity: Bool.False,
			given_pair: None,
		}),
	)

	## Run related queries in order and report them under one suite target.
	group : Str, List(ClaimSpec) -> Target
	group = |name, claims| Target.new_verification({
		name,
		kind: Solve,
		run!: || {
			var $index = 0
			var $status = 0
			for ClaimSpec.(run!) in claims {
				$status = U8.max($status, run!($index))
				$index = $index + 1
			}
			$status
		},
	})

	## Construct one suite target from a named collection of queries.
	suite_target : { name : Str, claims : List(ClaimSpec) } -> Target
	suite_target = |{ name, claims }| group(name, claims)

	## Configuration for [`cross_check_target`](#Solve.cross_check_target).
	CrossCheckTarget(input, v) := {
		name : Str,
		given : v -> Claim,
		symbolic : v -> Uint,
		generator : Fuzz.Generator(input),
		lift : input -> v,
		concrete : input -> U64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`cross_check_signed_target`](#Solve.cross_check_signed_target).
	CrossCheckSignedTarget(input, v) := {
		name : Str,
		given : v -> Claim,
		symbolic : v -> Uint,
		generator : Fuzz.Generator(input),
		lift : input -> v,
		concrete : input -> I64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`cross_check_claim_target`](#Solve.cross_check_claim_target).
	CrossCheckClaimTarget(input, v) := {
		name : Str,
		given : v -> Claim,
		symbolic : v -> Claim,
		generator : Fuzz.Generator(input),
		lift : input -> v,
		concrete : input -> Bool,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		paired_target_name : Str ?? "",
	}

	## Build a differential `Fuzz` target checking a symbolic `Uint` against
	## compiled `U64` code under a shared `given` precondition.
	cross_check_target : CrossCheckTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	cross_check_target = |config| {
		sym = config.symbolic
		cross_check_target_with({
			name: config.name,
			given: config.given,
			eval_sym: |v| sym(v).eval(),
			show_out: U64.to_str,
			generator: config.generator,
			lift: config.lift,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			paired_target_name: config.paired_target_name,
		})
	}

	## Build a differential `Fuzz` target checking a symbolic `Uint` against
	## compiled `I64` code under a shared `given` precondition.
	cross_check_signed_target : CrossCheckSignedTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	cross_check_signed_target = |config| {
		sym = config.symbolic
		cross_check_target_with({
			name: config.name,
			given: config.given,
			eval_sym: |v| sym(v).eval_signed(),
			show_out: I64.to_str,
			generator: config.generator,
			lift: config.lift,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			paired_target_name: config.paired_target_name,
		})
	}

	## Build a differential `Fuzz` target checking a symbolic `Claim` against a
	## compiled `Bool` predicate under a shared `given` precondition.
	cross_check_claim_target : CrossCheckClaimTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	cross_check_claim_target = |config| {
		sym = config.symbolic
		cross_check_target_with({
			name: config.name,
			given: config.given,
			eval_sym: |v| sym(v).eval(),
			show_out: |b| if b {
				"True"
			} else {
				"False"
			},
			generator: config.generator,
			lift: config.lift,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			paired_target_name: config.paired_target_name,
		})
	}

	## Configuration for [`prove_and_check`](#Solve.prove_and_check).
	ProveAndCheckTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		claim : v -> Claim,
		symbolic : v -> Uint,
		generator : Fuzz.Generator(input),
		lift : input -> v,
		concrete : input -> U64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		seed : [Unseeded, Seeded(v -> input)] ?? Unseeded,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Bool ?? Bool.False,
	}

	## Construct a paired conditional proof and differential fuzz cross-check
	## target linked via `solve_to_fuzz`. When `seed` is `Seeded(lower)`,
	## lazily mints a starting `Fuzz.Example` witness from `given` and `claim`.
	prove_and_check : ProveAndCheckTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	prove_and_check = |config| {
		proof_name = "${config.name}-proof"
		check_name = "${config.name}-check"
		proof_target = prove_when_target({
			name: proof_name,
			vars: config.vars,
			given: config.given,
			claim: config.claim,
			budget: config.budget,
			variable_names: config.variable_names,
			certify: config.certify,
		})
		examples = match config.seed {
			Unseeded => config.examples
			Seeded(lower) => {
				vars = config.vars
				given = config.given
				claim = config.claim
				budget = config.budget
				label = config.name
				seeded = Fuzz.example({
					name: "${label}-witness",
					revision: "1",
					make: || match find_within(vars, |v| given(v).both(claim(v)), budget) {
						Ok(Found(witness)) => lower(witness)
						Ok(None) => crash "Solve.prove_and_check: no witness satisfies given and claim for \"${label}\""
						Ok(GaveUp(eff)) => crash "Solve.prove_and_check: witness search gave up after ${eff.conflicts.to_str()} conflicts for \"${label}\""
						Err(prob) => crash "Solve.prove_and_check: witness search failed (${Str.inspect(prob)}) for \"${label}\""
					},
				})
				config.examples.append(seeded)
			}
		}
		check_target = cross_check_target({
			name: check_name,
			given: config.given,
			symbolic: config.symbolic,
			generator: config.generator,
			lift: config.lift,
			concrete: config.concrete,
			examples,
			show: config.show,
			paired_target_name: proof_name,
		})
		Target.new_suite([proof_target, check_target])
	}

	# -- Asking the same claim many times ------------------------------------

	## A claim built once, to be asked any number of times with `ask`.
	## Building the formula and loading it into a solver is most of the cost
	## of a `find_near`, so a generator that is called again and again should
	## hold one of these, in a top-level constant: the compiler works it out
	## once, when the program is built.
	Prepared(v) :: { vars : Vars(v), ready : Engine.Ready }

	## Build the claim's formula and load it into a solver. Every answer `ask`
	## gives from it makes the claim hold.
	##
	## ```roc
	## ordered = Solve.prepare({ x: Solve.u8, y: Solve.u8 }.Solve, |v| v.x.lt(v.y))
	## ```
	prepare : Vars(v), (v -> Claim) -> Try(Prepared(v), Problem)
	prepare = |vars, claim| prepare_with(vars, claim, |_| [])

	## `prepare`, with further claims over the same free variables that each
	## `ask` may switch on by their positions in the list. They are built into
	## the formula once and cost an `ask` nothing until it assumes them.
	##
	## ```roc
	## Solve.prepare_with({ x: Solve.u8, y: Solve.u8 }.Solve, |v| v.x.lt(v.y), |v| [(v.x + v.y).eq(100)])
	## ```
	prepare_with : Vars(v), (v -> Claim), (v -> List(Claim)) -> Try(Prepared(v), Problem)
	prepare_with = |vars, claim, extras| {
		compiled = compile(vars, claim, extras)?
		ready = Engine.prepare(compiled, Holding)?
		Ok(Prepared.({ vars, ready }))
	}

	## Like [`prepare_with`](#Solve.prepare_with), retaining constraint names
	## in `Engine.Asked.extra_names` so [`mint_examples`](#Solve.mint_examples)
	## can emit human-readable UNSAT cores on impossible goal combinations.
	prepare_named : Vars(v), (v -> Claim), List(NamedRule(v)) -> Try(Prepared(v), Problem)
	prepare_named = |vars, claim, rules| {
		names = rules.map(|r| r.name)
		compiled = compile(vars, claim, |v| rules.map(|r| (r.rule)(v)))?
		ready = Engine.prepare_named(compiled, Holding, names)?
		Ok(Prepared.({ vars, ready }))
	}

	## Specification of one solver-minted `Fuzz.Example` goal seed.
	GoalSeedSpec(v, a) := {
		name : Str,
		revision : Str,
		assuming : List(U64),
		near : List(U64) ?? [],
		within : U64 ?? default_budget,
		extract : v -> a,
	}

	## Turn a prepared formula and goal seed specifications into lazy
	## `Fuzz.Example(a)` values. Solving (and QuickXplain UNSAT core diagnosis on
	## `None`) runs strictly lazily inside each example's `make` thunk.
	mint_examples : Try(Prepared(v), Problem), List(GoalSeedSpec(v, a)) -> List(Fuzz.Example(a))
	mint_examples = |ready_try, specs| specs.map(
		|spec| Fuzz.example({
			name: spec.name,
			revision: spec.revision,
			make: || match ready_try {
				Err(problem) => crash "Solve.mint_examples: goal seed \"${spec.name}\" failed to prepare formula: ${Str.inspect(problem)}"
				Ok(Prepared.(prepared)) => match ask(Prepared.(prepared), { near: spec.near, assuming: spec.assuming, within: spec.within }) {
					Ok(Found(solved)) => (spec.extract)(solved)
					Ok(GaveUp(spent)) => crash "Solve.mint_examples: goal seed \"${spec.name}\" gave up after ${spent.conflicts.to_str()} conflicts"
					Err(problem) => crash "Solve.mint_examples: goal seed \"${spec.name}\" solver error: ${Str.inspect(problem)}"
					Ok(None) => {
						sess0 = { sat: prepared.ready.sat, asked: prepared.ready.asked, spent: zero_effort }
						match extract_session_core(sess0, spec.assuming, U64.min(spec.within, 50_000)) {
							Ok(SessionCore(indices)) => {
								core_labels = extra_labels(prepared.ready.asked.extra_names, indices)
								crash "Solve.mint_examples: goal seed \"${spec.name}\" is unreachable (UNSAT); conflicting constraints: ${Str.inspect(core_labels)}"
							}
							_ => crash "Solve.mint_examples: goal seed \"${spec.name}\" is unreachable (UNSAT) under assumptions ${Str.inspect(spec.assuming)}"
						}
					}
				}
			},
		}),
	)

	## One question to a prepared claim, as `ask` takes it: proposals to steer towards as in
	## `find_near`, the extra claims that must hold as well, by their
	## positions in the list given to `prepare_with`, and a budget of
	## conflicts.
	Query : { near : List(U64), assuming : List(U64), within : U64 }

	## Values that make a prepared claim hold, and every assumed extra claim
	## with it. The promises of `find_near` hold among the values that do.
	## `None` means no values satisfy the claim together with these extras.
	##
	## ```roc
	## Solve.ask(prepared, { near: [60, 60], assuming: [0], within: 1000 }) == Ok(Found({ x: 48, y: 52 }))
	## ```
	##
	## Every `ask` starts from the claim as it was prepared: no `ask` sees
	## what another one did, so the same `Query` always gives the same answer.
	ask : Prepared(v), Query -> Try([Found(v), None, GaveUp(Effort)], Problem)
	ask = |Prepared.(prepared), query| {
		match Engine.respond(prepared.ready, query.near, query.assuming, query.within)? {
			Values(values) => Ok(Found(fill(prepared.vars, values)))
			Nothing => Ok(None)
			GaveUp(spent) => Ok(GaveUp(spent))
		}
	}

	# -- Looking at a claim without solving it -------------------------------

	## Run the claim on ordinary values, one per free variable in declaration
	## order (0 or 1 for a truth value). This is the plain evaluator: no solver is
	## involved, so it is the way to test a term against real Roc code.
	##
	## ```roc
	## Solve.evaluate({ x: Solve.u8, y: Solve.u8 }.Solve, |v| (v.x + v.y).eq(44), [200, 100]) == Err(Overflow)
	## ```
	##
	## `Err(Overflow)` and `Err(DivByZero)` mean the claim crashes on these
	## values. Declared ranges are not enforced here.
	evaluate : Vars(v), (v -> Claim), List(U64) -> Try(Bool, Problem)
	evaluate = |Vars.(vars), claim, values| {
		declared = vars(symbolic)
		Claim.(raw) = claim(declared.value)
		term = Term.elaborate(raw)?
		Term.holds(term, values)
	}

	## How large the question handed to the solver is: the free variables
	## declared, the bits the solver is free to choose, and the solver
	## variables and clauses of the formula. A formula of a few thousand
	## clauses loads in milliseconds; the number of clauses says little about
	## how long the solver takes.
	size : Vars(v), (v -> Claim) -> Try({ free_variables : U64, bits : U64, solver_variables : U64, clauses : U64 }, Problem)
	size = |vars, claim| {
		compiled = compile(vars, claim, |_| [])?
		Ok(Engine.size(compiled))
	}

	## What answering the question once costs, for choosing a budget: `Find`
	## asks what `find` asks and `Prove` what `prove` asks. Gives up after
	## `default_budget` conflicts like those do.
	##
	## ```roc
	## Solve.effort({ a: Solve.uint(5), b: Solve.uint(5) }.Solve, |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)), Prove)
	## ```
	effort : Vars(v), (v -> Claim), [Find, Prove] -> Try(Effort, Problem)
	effort = |vars, claim, question| {
		compiled = compile(vars, claim, |_| [])?
		wanted = match question {
			Find => Holding
			Prove => Failing
		}
		Engine.spend(compiled, wanted, default_budget)
	}
}

# -- Internals -------------------------------------------------------------

## What a description of free variables reads and extends: the free
## variables declared so far, and, when `concrete` is true, a solution to fill in instead.
Source : { decls : List(Engine.Decl), solved : List(U64), concrete : Bool }

symbolic : Source
symbolic = { decls: [], solved: [], concrete: Bool.False }

## The record of free variables with a solution written into it.
fill : Solve.Vars(v), List(U64) -> v
fill = |Solve.Vars.(vars), values| vars({ decls: [], solved: values, concrete: Bool.True }).value

compile : Solve.Vars(v), (v -> Solve.Claim), (v -> List(Solve.Claim)) -> Try(Engine.Compiled, Solve.Problem)
compile = |Solve.Vars.(vars), claim, extras| {
	declared = vars(symbolic)
	Solve.Claim.(raw) = claim(declared.value)
	raw_extras = extras(declared.value).map(|Solve.Claim.(term)| term)
	Engine.compile_with(declared.source.decls, raw, raw_extras)
}

compiled_stats : Engine.Compiled -> { bits : U64, vars : U64, clauses : U64, definitions : U64 }
compiled_stats = |compiled| {
	size = Engine.size(compiled)
	bits = compiled.decls.fold(
		0,
		|acc, decl| acc + match decl.sort {
			Number(width) => width.to_u64()
			Flag => 1
		},
	)
	definitions = match compiled.term {
		Given(defs, _) => defs.len()
		_ => 0
	}
	{ bits, vars: size.solver_variables, clauses: size.clauses, definitions }
}

zero_effort : Solve.Effort
zero_effort = { conflicts: 0, decisions: 0, propagations: 0, restarts: 0 }

add_effort : Solve.Effort, Solve.Effort -> Solve.Effort
add_effort = |first, second| {
	conflicts: first.conflicts + second.conflicts,
	decisions: first.decisions + second.decisions,
	propagations: first.propagations + second.propagations,
	restarts: first.restarts + second.restarts,
}

remaining_conflict_budget : U64, Solve.Effort -> U64
remaining_conflict_budget = |budget, spent| if budget == Engine.no_limit {
	Engine.no_limit
} else if budget > spent.conflicts {
	budget - spent.conflicts
} else {
	0
}

range_u64 : U64, U64 -> List(U64)
range_u64 = |start, end| {
	count = if end > start {
		end - start
	} else {
		0
	}
	var $out = List.with_capacity(count)
	var $i = start
	while $i < end {
		$out = $out.append($i)
		$i = $i + 1
	}
	$out
}

selector_flags : List(U64), List(U64) -> List(Engine.FlagAssumption)
selector_flags = |selector_ids, active| {
	var $flags = List.with_capacity(selector_ids.len())
	var $idx = 0
	for sid in selector_ids {
		$flags = $flags.append({ id: sid, polarity: active.contains($idx) })
		$idx = $idx + 1
	}
	$flags
}

names_at : List(Str), List(U64) -> List(Str)
names_at = |names, indices| indices.map(|i| names.get(i) ?? "constraint #${i.to_str()}")

names_not_at : List(Str), List(U64) -> List(Str)
names_not_at = |names, chosen| {
	var $unused = []
	var $i = 0
	for name in names {
		if !chosen.contains($i) {
			$unused = $unused.append(name)
		}
		$i = $i + 1
	}
	$unused
}

pick_indices : List(a), List(U64) -> List(a)
pick_indices = |items, indices| {
	var $picked = List.with_capacity(indices.len())
	for idx in indices {
		match items.get(idx) {
			Ok(item) => {
				$picked = $picked.append(item)
			}
			Err(_) => {}
		}
	}
	$picked
}

extra_labels : List(Str), List(U64) -> List(Str)
extra_labels = |extra_names, indices| indices.map(|i| extra_names.get(i) ?? "constraint #${i.to_str()}")

dedup_u64 : List(U64) -> List(U64)
dedup_u64 = |items| {
	var $out = List.with_capacity(items.len())
	for item in items {
		if !$out.contains(item) {
			$out = $out.append(item)
		}
	}
	$out
}

QxSessionResult : [
	QxCore({ session : Engine.Session, indices : List(U64), calls : U64 }),
	QxAborted({ session : Engine.Session, calls : U64 }),
]

qx_session : Engine.Session, (List(U64) -> { assumed : List(U64), flags : List(Engine.FlagAssumption) }), List(U64), List(U64), List(U64), U64, U64 -> Try(QxSessionResult, Solve.Problem)
qx_session = |sess, to_query, background, delta, candidates, total_budget, calls0| {
	var $sess = sess
	var $calls = calls0
	if !delta.is_empty() {
		rem = remaining_conflict_budget(total_budget, $sess.spent)
		if total_budget != Engine.no_limit and rem == 0 {
			return Ok(QxAborted({ session: $sess, calls: $calls }))
		}
		q = to_query(background)
		(next_sess, ans, _) = Engine.run_session($sess, { proposed: [], assumed: q.assumed, flags: q.flags, budget: rem })?
		$sess = next_sess
		$calls = $calls + 1
		match ans {
			Nothing => return Ok(QxCore({ session: $sess, indices: [], calls: $calls }))
			GaveUp(_) => return Ok(QxAborted({ session: $sess, calls: $calls }))
			Values(_) => {}
		}
	}
	if candidates.len() <= 1 {
		return Ok(QxCore({ session: $sess, indices: candidates, calls: $calls }))
	}
	mid = candidates.len() // 2
	left = candidates.take_first(mid)
	right = candidates.drop_first(mid)
	match qx_session($sess, to_query, background.concat(left), left, right, total_budget, $calls)? {
		QxAborted(ab) => Ok(QxAborted(ab))
		QxCore({ session: s1, indices: d2, calls: c1 }) => match qx_session(s1, to_query, background.concat(d2), d2, left, total_budget, c1)? {
			QxAborted(ab) => Ok(QxAborted(ab))
			QxCore({ session: s2, indices: d1, calls: c2 }) => Ok(QxCore({ session: s2, indices: d1.concat(d2), calls: c2 }))
		}
	}
}

SessionCoreOutcome : [SessionCore(List(U64)), SessionCoreGaveUp]

extract_session_core : Engine.Session, List(U64), U64 -> Try(SessionCoreOutcome, Solve.Problem)
extract_session_core = |sess0, assuming, budget| {
	unique = dedup_u64(assuming)
	if unique.is_empty() {
		return Ok(SessionCore([]))
	}
	(sess1, base_ans, _) = Engine.run_session(sess0, { proposed: [], assumed: [], flags: [], budget })?
	match base_ans {
		Nothing => Ok(SessionCore([]))
		GaveUp(_) => Ok(SessionCoreGaveUp)
		Values(_) => match qx_session(sess1, |sub| { assumed: sub, flags: [] }, [], [], unique, budget, 1)? {
			QxAborted(_) => Ok(SessionCoreGaveUp)
			QxCore({ indices, .. }) => Ok(SessionCore(indices))
		}
	}
}

cross_check_with : (v -> Solve.Claim), (v -> Try(out, Solve.Problem)), (input -> v), (input -> out), List(input) -> Solve.CrossCheckOutcome(input, out)
	where [out.is_eq : out, out -> Bool]
cross_check_with = |given, eval_sym, lift, concrete, inputs| {
	var $checked = 0.U64
	var $rejected = 0.U64
	for input in inputs {
		lifted = lift(input)
		match given(lifted).eval() {
			Ok(Bool.False) => {
				$rejected = $rejected + 1
			}
			Err(problem) => return GivenCrashed({ input, problem })
			Ok(Bool.True) => {
				actual = concrete(input)
				match eval_sym(lifted) {
					Ok(expected) => if expected != actual {
						return Disagreed({ input, symbolic: expected, concrete: actual })
					} else {
						$checked = $checked + 1
					}
					Err(problem) => return SymbolicCrashed({ input, problem })
				}
			}
		}
	}
	if $checked == 0 {
		AllRejected({ rejected: $rejected })
	} else {
		Agreed({ checked: $checked, rejected: $rejected })
	}
}

CrossCheckTargetInternal(input, v, out) : {
	name : Str,
	given : v -> Solve.Claim,
	eval_sym : v -> Try(out, Solve.Problem),
	show_out : out -> Str,
	generator : Fuzz.Generator(input),
	lift : input -> v,
	concrete : input -> out,
	examples : List(Fuzz.Example(input)),
	show : input -> Str,
	paired_target_name : Str,
}

cross_check_target_with : CrossCheckTargetInternal(input, v, out) -> Target
	where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs), out.is_eq : out, out -> Bool]
cross_check_target_with = |config| {
	given = config.given
	eval_sym = config.eval_sym
	show_out = config.show_out
	lift = config.lift
	concrete = config.concrete
	show = config.show
	Fuzz.target_with!({
		name: config.name,
		examples: config.examples,
		generator: config.generator,
		test!: |input| {
			lifted = lift(input)
			match given(lifted).eval() {
				Ok(Bool.False) => Fuzz.reject
				Err(problem) => crash "Solve.cross_check_target: precondition crashed (${Str.inspect(problem)}) on ${show(input)}"
				Ok(Bool.True) => {
					Star.mark!("precondition satisfied")
					actual = concrete(input)
					match eval_sym(lifted) {
						Ok(expected) => {
							if expected != actual {
								crash "Solve.cross_check_target: symbolic (${show_out(expected)}) disagreed with compiled code (${show_out(actual)}) on ${show(input)}"
							}
							Star.mark!("symbolic and concrete agreed")
							Fuzz.keep
						}
						Err(problem) => crash "Solve.cross_check_target: symbolic term crashed (${Str.inspect(problem)}) while compiled code returned ${show_out(actual)} on ${show(input)}"
					}
				}
			}
		},
		show,
		paired_target_name: config.paired_target_name,
	}).with_goals(["precondition satisfied", "symbolic and concrete agreed"])
}

is_nonlinear_op : Str -> Bool
is_nonlinear_op = |name| match name {
	"multiply" | "multiply_wrap" | "multiply_overflows" | "divide" | "remainder" | "signed_multiply_checked" | "signed_multiply_overflows" | "signed_divide" | "signed_remainder" => Bool.True
	_ => Bool.False
}

compare_strs : Str, Str -> [Before, Same, After]
compare_strs = |left, right| {
	left_bytes = Str.to_utf8(left)
	right_bytes = Str.to_utf8(right)
	pairs = List.map2(left_bytes, right_bytes, |l, r| (l, r))
	byte_order = List.fold_until(
		pairs,
		Same,
		|_, (l, r)| {
			if l < r {
				Break(Before)
			} else if l > r {
				Break(After)
			} else {
				Continue(Same)
			}
		},
	)
	match byte_order {
		Same => if left_bytes.len() < right_bytes.len() {
			Before
		} else if left_bytes.len() > right_bytes.len() {
			After
		} else {
			Same
		}
		other => other
	}
}

compare_hotspots : Solve.BlastHotspot, Solve.BlastHotspot -> [Before, Same, After]
compare_hotspots = |a, b| if a.clauses_added > b.clauses_added {
	Before
} else if a.clauses_added < b.clauses_added {
	After
} else {
	match compare_strs(a.op_name, b.op_name) {
		Before => Before
		After => After
		Same => if a.width_bits < b.width_bits {
			Before
		} else if a.width_bits > b.width_bits {
			After
		} else {
			Same
		}
	}
}

diagnose_compiled : Engine.Compiled, [Find, Prove] -> Solve.GaveUpDiagnosis
diagnose_compiled = |compiled, question| {
	size = Engine.size(compiled)
	total_clauses = size.clauses
	var $nonlinear_clauses = 0
	var $linear_ops = 0
	var $hotspots = []
	match compiled.net.profile {
		Tracked(profile) => {
			for (op_name, width_bits) in profile.ops.keys() {
				cost = profile.ops.get((op_name, width_bits)) ?? { count: 0, clauses: 0 }
				if is_nonlinear_op(op_name) {
					$nonlinear_clauses = $nonlinear_clauses + cost.clauses
				} else {
					$linear_ops = $linear_ops + cost.count
				}
				share_pct = if total_clauses > 0 {
					(cost.clauses * 100) // total_clauses
				} else {
					0
				}
				$hotspots = $hotspots.append({
					op_name,
					width_bits,
					op_count: cost.count,
					clauses_added: cost.clauses,
					share_pct,
				})
			}
		}
		Untracked => {}
	}
	hotspots = List.sort_with($hotspots, compare_hotspots)
	nonlinear_share_pct = if total_clauses > 0 {
		($nonlinear_clauses * 100) // total_clauses
	} else {
		0
	}
	q_label = match question {
		Find => "Find"
		Prove => "Prove"
	}
	(kind, summary, suggestions) = if nonlinear_share_pct >= 40 {
		(
			NonlinearArithmetic,
			"${q_label} exhausted budget due to nonlinear arithmetic (${nonlinear_share_pct.to_str()}% of ${total_clauses.to_str()} clauses).",
			[
				"Narrow integer bit widths (e.g. u64_in or uint) where possible.",
				"Replace variable multiply/divide/remainder with bit shifts or constants.",
				"Split multi-stage arithmetic proofs with Solve.lemmas_target.",
			],
		)
	} else if total_clauses > 50_000 and $linear_ops > 50 {
		(
			UnsharedDag,
			"${q_label} exhausted budget on a large unshared DAG (${total_clauses.to_str()} clauses across ${$linear_ops.to_str()} ops).",
			[
				"Wrap repeated subterms in .shared() or SolveDsl let-bindings so circuits grow linearly.",
				"Compile and run heavy proofs with roc test --opt=speed.",
			],
		)
	} else {
		(
			SearchBudget,
			"${q_label} exhausted its conflict budget (${total_clauses.to_str()} clauses, ${size.bits.to_str()} free bits).",
			[
				"Increase the conflict budget or run under roc test --opt=speed.",
				"Tighten declared variable ranges using u8_in..u64_in.",
			],
		)
	}
	{
		kind,
		summary,
		free_variables: size.free_variables,
		bits: size.bits,
		solver_variables: size.solver_variables,
		total_clauses,
		nonlinear_clauses: $nonlinear_clauses,
		nonlinear_share_pct,
		hotspots,
		suggestions,
	}
}

diagnostic_kind_str : [NonlinearArithmetic, UnsharedDag, SearchBudget] -> Str
diagnostic_kind_str = |kind| match kind {
	NonlinearArithmetic => "nonlinear_arithmetic"
	UnsharedDag => "unshared_dag"
	SearchBudget => "search_budget"
}

gave_up_diagnostic_json : Solve.GaveUpDiagnosis -> Str
gave_up_diagnostic_json = |diag| {
	top_hotspots = diag.hotspots.take_first(5).map(
		|h| Telemetry.object([
			("op_name", Telemetry.string(h.op_name)),
			("width_bits", h.width_bits.to_str()),
			("op_count", h.op_count.to_str()),
			("clauses_added", h.clauses_added.to_str()),
			("share_pct", h.share_pct.to_str()),
		]),
	)
	Telemetry.object([
		("kind", Telemetry.string(diagnostic_kind_str(diag.kind))),
		("summary", Telemetry.string(diag.summary)),
		("total_clauses", diag.total_clauses.to_str()),
		("nonlinear_clauses", diag.nonlinear_clauses.to_str()),
		("nonlinear_share_pct", diag.nonlinear_share_pct.to_str()),
		("hotspots", Telemetry.array(top_hotspots)),
		("suggestions", Telemetry.array(diag.suggestions.map(Telemetry.string))),
	])
}

SuiteQuery : [Prove, ProveWhen, Find(List(U64)), Enumerate(U64), Ask(List(U64), List(U64))]

WorkerNotePayload : {
	severity : Str,
	code : Str,
	trust_level : Str,
	message : Str,
}

ClaimOutcome : {
	verdict : Str,
	status : U8,
	effort : Engine.Effort,
	solutions : List(List(U64)),
	certified : Bool,
	vacuous : Bool,
	proof_steps : Try(U64, [None]),
	unsat_core : Try(List(Str), [None]),
	dropped_hypotheses : Try(List(Str), [None]),
	diagnostic_json : Str,
	notes : List(WorkerNotePayload),
}

ClaimRunConfig(v) : {
	index : U64,
	name : Str,
	vars : Solve.Vars(v),
	claim : v -> Solve.Claim,
	extras : v -> List(Solve.Claim),
	budget : U64,
	variable_names : List(Str),
	query : SuiteQuery,
	certify : Bool,
	expect_mode : [None, Expect(Solve.ExpectMode)],
	vacuity : [Check, Ignore],
	extra_names : List(Str),
	check_necessity : Bool,
	given_pair : [None, Pair(v -> Solve.Claim, v -> Solve.Claim)],
}

expect_mode_str : Solve.ExpectMode -> Str
expect_mode_str = |mode| match mode {
	Satisfiable => "Satisfiable"
	Unsatisfiable => "Unsatisfiable"
	Either => "Either"
}

expect_mode_json : [None, Expect(Solve.ExpectMode)] -> Str
expect_mode_json = |opt| match opt {
	None => "null"
	Expect(mode) => Telemetry.string(expect_mode_str(mode))
}

## Unwrap optional top-level `Given(defs, body)` and collect a chain of
## top-level `Implies(p1, Implies(p2, ...))` premises.
unwrap_implies_premises : Term -> { defs : List(Term), premises : List(Term) }
unwrap_implies_premises = |term| {
	(defs, body) = match term {
		Given(d, b) => (d, b)
		other => ([], other)
	}
	{ defs, premises: collect_implies_premises(body) }
}

collect_implies_premises : Term -> List(Term)
collect_implies_premises = |term| {
	var $cur = term
	var $premises = []
	var $more = Bool.True
	while $more {
		match $cur {
			Implies(premise, rest) => {
				$premises = $premises.append(premise)
				$cur = rest
			}
			_ => {
				$more = Bool.False
			}
		}
	}
	$premises
}

is_literal_false : Term, List(Term), U64 -> Bool
is_literal_false = |term, defs, fuel| match term {
	Truth(Bool.False) => Bool.True
	Shared(_, inner) => is_literal_false(inner, defs, fuel)
	Ref(id) => if fuel == 0 {
		Bool.False
	} else {
		match defs.get(id) {
			Ok(def) => is_literal_false(def, defs, fuel - 1)
			Err(_) => Bool.False
		}
	}
	_ => Bool.False
}

run_claim! : ClaimRunConfig(v) => U8
run_claim! = |config| {
	Telemetry.row!(11, [("claim_index", config.index.to_str())])
	kind = match config.query {
		Prove => "prove"
		ProveWhen => "prove_when"
		Find(values) => if values.is_empty() {
			"find"
		} else {
			"find_near"
		}
		Enumerate(_) => "enumerate"
		Ask(_, _) => "ask"
	}
	assumptions = match config.query {
		Ask(_, selected) => Telemetry.string(Telemetry.array(selected.map(Telemetry.unsigned)))
		_ => "null"
	}
	exp_json = expect_mode_json(config.expect_mode)
	base = [
		("claim_index", config.index.to_str()),
		("name", Telemetry.string(config.name)),
		("query_kind", Telemetry.string(kind)),
		("assumptions_json", assumptions),
		("conflict_budget", Telemetry.unsigned(config.budget)),
		("expect_mode", exp_json),
	]
	Solve.Vars.(declare) = config.vars
	declared = declare(symbolic)
	Solve.Claim.(raw) = (config.claim)(declared.value)
	raw_extras = (config.extras)(declared.value).map(|Solve.Claim.(term)| term)
	given_terms = match config.given_pair {
		None => None
		Pair(mk_given, mk_concl) => {
			Solve.Claim.(g) = mk_given(declared.value)
			Solve.Claim.(c) = mk_concl(declared.value)
			Terms(g, c)
		}
	}
	match Engine.compile_report(declared.source.decls, raw, raw_extras) {
		Err(problem) => claim_problem!(base, problem)
		Ok(compiled) => {
			size = Engine.size(compiled)
			fields = base.concat([
				("free_variables", size.free_variables.to_str()),
				("input_bits", size.bits.to_str()),
				("solver_variables", size.solver_variables.to_str()),
				("clauses", size.clauses.to_str()),
			])
			proposed = match config.query {
				Find(values) => values
				Ask(values, _) => values
				_ => []
			}
			match evaluate_claim_plan(compiled, given_terms, config) {
				Err(problem) => {
					status = claim_problem!(fields, problem)
					report_blast!(config.index, compiled)
					status
				}
				Ok(result) => {
					for note in result.notes {
						Telemetry.row!(
							29,
							[
								("severity", Telemetry.string(note.severity)),
								("code", Telemetry.string(note.code)),
								("trust_level", Telemetry.string(note.trust_level)),
								("message", Telemetry.string(note.message)),
							],
						)
					}
					proof_steps_json = match result.proof_steps {
						Ok(steps) => Telemetry.unsigned(steps)
						Err(None) => "null"
					}
					core_json = match result.unsat_core {
						Ok(items) => Telemetry.array(items.map(Telemetry.string))
						Err(None) => "null"
					}
					dropped_json = match result.dropped_hypotheses {
						Ok(items) => Telemetry.array(items.map(Telemetry.string))
						Err(None) => "null"
					}
					Telemetry.row!(
						7,
						fields.concat([
							("verdict", Telemetry.string(result.verdict)),
							("certified", Telemetry.boolean(result.certified)),
							("vacuous", Telemetry.boolean(result.vacuous)),
							("conflicts", result.effort.conflicts.to_str()),
							("decisions", result.effort.decisions.to_str()),
							("propagations", result.effort.propagations.to_str()),
							("restarts", result.effort.restarts.to_str()),
							("proof_steps", proof_steps_json),
							("unsat_core_json", core_json),
							("dropped_hypotheses_json", dropped_json),
							("diagnostic_json", result.diagnostic_json),
						]),
					)
					report_blast!(config.index, compiled)
					var $solution_index = 0
					for values in result.solutions {
						report_solution!(config.index, $solution_index, compiled, values, config.variable_names, proposed)
						$solution_index = $solution_index + 1
					}
					result.status
				}
			}
		}
	}
}

claim_problem! : List((Str, Str)), Solve.Problem => U8
claim_problem! = |fields, problem| {
	verdict = match problem {
		Disagreement => "Disagreement"
		InvalidProof(_) => "InvalidProof"
		_ => "Problem"
	}
	Telemetry.row!(
		7,
		fields.concat([
			("verdict", Telemetry.string(verdict)),
			("certified", "false"),
			("vacuous", "false"),
			("proof_steps", "null"),
			("unsat_core_json", "null"),
			("dropped_hypotheses_json", "null"),
			("diagnostic_json", "null"),
			("error_message", Telemetry.string(Str.inspect(problem))),
		]),
	)
	3
}

evaluate_claim_plan : Engine.Compiled, [None, Terms(Term, Term)], ClaimRunConfig(v) -> Try(ClaimOutcome, Solve.Problem)
evaluate_claim_plan = |compiled, given_terms, config| match config.query {
	Prove => eval_prove(compiled, config.name, config.budget, config.certify, config.vacuity)
	ProveWhen => match given_terms {
		Terms(given_raw, concl_raw) => eval_prove_when(compiled, given_raw, concl_raw, config.name, config.budget, config.certify, config.check_necessity)
		None => Err(Malformed)
	}
	Find(proposed) => {
		exp = match config.expect_mode {
			Expect(m) => m
			None => Either
		}
		eval_find(compiled, config.name, proposed, [], config.budget, config.certify, exp, [])
	}
	Ask(proposed, assumed) => {
		exp = match config.expect_mode {
			Expect(m) => m
			None => Either
		}
		eval_find(compiled, config.name, proposed, assumed, config.budget, config.certify, exp, config.extra_names)
	}
	Enumerate(limit) => {
		result = Engine.many_within(compiled, Holding, limit, config.budget)?
		Ok(
			match result.stopped {
				Finished => {
					verdict: "Listed",
					status: 0,
					effort: result.spent,
					solutions: result.found,
					certified: Bool.False,
					vacuous: Bool.False,
					proof_steps: Err(None),
					unsat_core: Err(None),
					dropped_hypotheses: Err(None),
					diagnostic_json: "null",
					notes: [],
				}
				GaveUp(_) => {
					verdict: "GaveUp",
					status: 1,
					effort: result.spent,
					solutions: result.found,
					certified: Bool.False,
					vacuous: Bool.False,
					proof_steps: Err(None),
					unsat_core: Err(None),
					dropped_hypotheses: Err(None),
					diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Find)),
					notes: [],
				}
			},
		)
	}
}

eval_prove : Engine.Compiled, Str, U64, Bool, [Check, Ignore] -> Try(ClaimOutcome, Solve.Problem)
eval_prove = |compiled, name, budget, certify, vacuity| {
	(answer, effort, steps) = if certify {
		Engine.check_certified(compiled, Failing, [], budget)?
	} else {
		(ans, eff) = Engine.fresh_detail(compiled, Failing, [], [], budget)?
		(ans, eff, 0)
	}
	match answer {
		Values(values) => {
			verdict = match Term.holds(compiled.term, values) {
				Ok(_) => "Refuted"
				Err(_) => "Crashes"
			}
			Ok({
				verdict,
				status: 2,
				effort,
				solutions: [values],
				certified: Bool.False,
				vacuous: Bool.False,
				proof_steps: Err(None),
				unsat_core: Err(None),
				dropped_hypotheses: Err(None),
				diagnostic_json: "null",
				notes: [],
			})
		}
		GaveUp(_) => Ok({
			verdict: "GaveUp",
			status: 1,
			effort,
			solutions: [],
			certified: Bool.False,
			vacuous: Bool.False,
			proof_steps: Err(None),
			unsat_core: Err(None),
			dropped_hypotheses: Err(None),
			diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Prove)),
			notes: [],
		})
		Nothing => {
			proof_steps = if certify {
				Ok(steps)
			} else {
				Err(None)
			}
			proved_outcome = |tot_eff, notes| {
				verdict: "Proved",
				status: 0,
				effort: tot_eff,
				solutions: [],
				certified: certify,
				vacuous: Bool.False,
				proof_steps,
				unsat_core: Err(None),
				dropped_hypotheses: Err(None),
				diagnostic_json: "null",
				notes,
			}
			match vacuity {
				Ignore => Ok(proved_outcome(effort, []))
				Check => {
					{ defs, premises } = unwrap_implies_premises(compiled.term)
					if premises.is_empty() {
						Ok(proved_outcome(effort, []))
					} else if premises.any(|p| is_literal_false(p, defs, defs.len() + 1)) {
						note = {
							severity: "info",
							code: "solve_disabled_by_truth_false",
							trust_level: "full",
							message: "Skipped vacuity check for '${name}' because an implication premise is literal False.",
						}
						Ok(proved_outcome(effort, [note]))
					} else {
						rem = remaining_conflict_budget(budget, effort)
						if budget != Engine.no_limit and rem == 0 {
							return Ok({
								verdict: "GaveUp",
								status: 1,
								effort,
								solutions: [],
								certified: Bool.False,
								vacuous: Bool.False,
								proof_steps: Err(None),
								unsat_core: Err(None),
								dropped_hypotheses: Err(None),
								diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Prove)),
								notes: [],
							})
						}
						premise_term = if defs.is_empty() {
							All(premises)
						} else {
							Given(defs, All(premises))
						}
						compiled_pre = Engine.compile(compiled.decls, premise_term)?
						(pre_ans, pre_eff) = Engine.fresh_detail(compiled_pre, Holding, [], [], rem)?
						tot_eff = add_effort(effort, pre_eff)
						match pre_ans {
							Nothing => Ok({
								verdict: "Vacuous",
								status: 2,
								effort: tot_eff,
								solutions: [],
								certified: Bool.False,
								vacuous: Bool.True,
								proof_steps: Err(None),
								unsat_core: Err(None),
								dropped_hypotheses: Err(None),
								diagnostic_json: Telemetry.object([
									("kind", Telemetry.string("vacuous")),
									("summary", Telemetry.string("Implication premise in '${name}' is unsatisfiable.")),
								]),
								notes: [],
							})
							GaveUp(_) => Ok({
								verdict: "GaveUp",
								status: 1,
								effort: tot_eff,
								solutions: [],
								certified: Bool.False,
								vacuous: Bool.False,
								proof_steps: Err(None),
								unsat_core: Err(None),
								dropped_hypotheses: Err(None),
								diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Prove)),
								notes: [],
							})
							Values(_) => Ok(proved_outcome(tot_eff, []))
						}
					}
				}
			}
		}
	}
}

eval_prove_when : Engine.Compiled, Term, Term, Str, U64, Bool, Bool -> Try(ClaimOutcome, Solve.Problem)
eval_prove_when = |compiled_impl, given_raw, concl_raw, name, budget, certify, check_necessity| {
	(answer, effort, steps) = if certify {
		Engine.check_certified(compiled_impl, Failing, [], budget)?
	} else {
		(ans, eff) = Engine.fresh_detail(compiled_impl, Failing, [], [], budget)?
		(ans, eff, 0)
	}
	match answer {
		Values(values) => {
			verdict = match Term.holds(compiled_impl.term, values) {
				Ok(_) => "Refuted"
				Err(_) => "Crashes"
			}
			Ok({
				verdict,
				status: 2,
				effort,
				solutions: [values],
				certified: Bool.False,
				vacuous: Bool.False,
				proof_steps: Err(None),
				unsat_core: Err(None),
				dropped_hypotheses: Err(None),
				diagnostic_json: "null",
				notes: [],
			})
		}
		GaveUp(_) => Ok({
			verdict: "GaveUp",
			status: 1,
			effort,
			solutions: [],
			certified: Bool.False,
			vacuous: Bool.False,
			proof_steps: Err(None),
			unsat_core: Err(None),
			dropped_hypotheses: Err(None),
			diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled_impl, Prove)),
			notes: [],
		})
		Nothing => {
			rem = remaining_conflict_budget(budget, effort)
			if budget != Engine.no_limit and rem == 0 {
				return Ok({
					verdict: "GaveUp",
					status: 1,
					effort,
					solutions: [],
					certified: Bool.False,
					vacuous: Bool.False,
					proof_steps: Err(None),
					unsat_core: Err(None),
					dropped_hypotheses: Err(None),
					diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled_impl, Prove)),
					notes: [],
				})
			}
			compiled_given = Engine.compile(compiled_impl.decls, given_raw)?
			(wit_ans, wit_eff) = Engine.fresh_detail(compiled_given, Holding, [], [], rem)?
			tot_eff = add_effort(effort, wit_eff)
			match wit_ans {
				Nothing => Ok({
					verdict: "Vacuous",
					status: 2,
					effort: tot_eff,
					solutions: [],
					certified: Bool.False,
					vacuous: Bool.True,
					proof_steps: Err(None),
					unsat_core: Err(None),
					dropped_hypotheses: Err(None),
					diagnostic_json: Telemetry.object([
						("kind", Telemetry.string("vacuous")),
						("summary", Telemetry.string("Precondition `given` in '${name}' is unsatisfiable.")),
					]),
					notes: [],
				})
				GaveUp(_) => Ok({
					verdict: "GaveUp",
					status: 1,
					effort: tot_eff,
					solutions: [],
					certified: Bool.False,
					vacuous: Bool.False,
					proof_steps: Err(None),
					unsat_core: Err(None),
					dropped_hypotheses: Err(None),
					diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled_impl, Prove)),
					notes: [],
				})
				Values(values) => {
					if Term.holds(compiled_impl.term, values) != Ok(Bool.True) {
						return Err(Disagreement)
					}
					var $notes = []
					var $dropped = Err(None)
					if check_necessity {
						rem_nec = remaining_conflict_budget(budget, tot_eff)
						if budget == Engine.no_limit or rem_nec > 0 {
							compiled_concl = Engine.compile(compiled_impl.decls, concl_raw)?
							(nec_ans, _) = Engine.fresh_detail(compiled_concl, Failing, [], [], rem_nec)?
							match nec_ans {
								Nothing => {
									$notes = $notes.append({
										severity: "warning",
										code: "solve_redundant_given",
										trust_level: "full",
										message: "Premise in '${name}' may be redundant: claim holds even without given.",
									})
									$dropped = Ok(["given"])
								}
								_ => {}
							}
						}
					}
					Ok({
						verdict: "Proved",
						status: 0,
						effort: tot_eff,
						solutions: [values],
						certified: certify,
						vacuous: Bool.False,
						proof_steps: if certify {
							Ok(steps)
						} else {
							Err(None)
						},
						unsat_core: Err(None),
						dropped_hypotheses: $dropped,
						diagnostic_json: "null",
						notes: $notes,
					})
				}
			}
		}
	}
}

eval_find : Engine.Compiled, Str, List(U64), List(U64), U64, Bool, Solve.ExpectMode, List(Str) -> Try(ClaimOutcome, Solve.Problem)
eval_find = |compiled, name, proposed, assumed, budget, certify, expect_mode, extra_names| {
	(answer, effort, direct_certified, direct_steps) = if certify and assumed.is_empty() {
		(ans, eff, steps) = Engine.check_certified(compiled, Holding, proposed, budget)?
		(ans, eff, Bool.True, steps)
	} else {
		(ans, eff) = Engine.fresh_detail(compiled, Holding, proposed, assumed, budget)?
		(ans, eff, Bool.False, 0)
	}
	match answer {
		GaveUp(_) => Ok({
			verdict: "GaveUp",
			status: 1,
			effort,
			solutions: [],
			certified: Bool.False,
			vacuous: Bool.False,
			proof_steps: Err(None),
			unsat_core: Err(None),
			dropped_hypotheses: Err(None),
			diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Find)),
			notes: [],
		})
		Values(values) => {
			(status, diag) = match expect_mode {
				Unsatisfiable => (
					2,
					Telemetry.object([
						("kind", Telemetry.string("satisfiable_expected_unsat")),
						("summary", Telemetry.string("Expected '${name}' to be unsatisfiable, but found a satisfying assignment.")),
					]),
				)
				Satisfiable | Either => (0, "null")
			}
			Ok({
				verdict: "Found",
				status,
				effort,
				solutions: [values],
				certified: Bool.False,
				vacuous: Bool.False,
				proof_steps: Err(None),
				unsat_core: Err(None),
				dropped_hypotheses: Err(None),
				diagnostic_json: diag,
				notes: [],
			})
		}
		Nothing => {
			var $notes = []
			(status, diag) = match expect_mode {
				Satisfiable => (
					2,
					Telemetry.object([
						("kind", Telemetry.string("unsatisfiable_expected_sat")),
						("summary", Telemetry.string("Expected '${name}' to be satisfiable, but no assignment satisfies all constraints.")),
					]),
				)
				Unsatisfiable => (0, "null")
				Either => {
					$notes = $notes.append({
						severity: "info",
						code: "solve_unsat",
						trust_level: "full",
						message: "No assignment satisfies '${name}' within the declared variable bounds.",
					})
					(0, "null")
				}
			}
			var $certified = Bool.False
			var $proof_steps = Err(None)
			if certify {
				if direct_certified {
					$certified = Bool.True
					$proof_steps = Ok(direct_steps)
				} else {
					(replay_ans, _, replay_steps) = Engine.check_certified_assuming(compiled, Holding, proposed, assumed, budget)?
					match replay_ans {
						Nothing => {
							$certified = Bool.True
							$proof_steps = Ok(replay_steps)
						}
						Values(_) => return Err(Disagreement)
						GaveUp(_) => {
							$notes = $notes.append({
								severity: "caveat",
								code: "solve_certify_budget_exceeded",
								trust_level: "caveat",
								message: "DRUP certification replay for '${name}' exceeded conflict budget (${budget.to_str()}); UNSAT verdict is uncertified.",
							})
						}
					}
				}
			}
			unsat_core = if assumed.is_empty() {
				Err(None)
			} else {
				sess0 = Engine.start_session(compiled, Holding, extra_names)?
				match extract_session_core(sess0, assumed, U64.min(budget, 50_000)) {
					Ok(SessionCore(indices)) => Ok(extra_labels(extra_names, indices))
					_ => Err(None)
				}
			}
			Ok({
				verdict: "None",
				status,
				effort,
				solutions: [],
				certified: $certified,
				vacuous: Bool.False,
				proof_steps: $proof_steps,
				unsat_core,
				dropped_hypotheses: Err(None),
				diagnostic_json: diag,
				notes: $notes,
			})
		}
	}
}

report_blast! : U64, Engine.Compiled => {}
report_blast! = |claim_index, compiled| {
	match compiled.net.profile {
		Tracked(profile) => {
			for (name, width) in profile.ops.keys() {
				cost = profile.ops.get((name, width)) ?? { count: 0, clauses: 0 }
				Telemetry.row!(
					9,
					[
						("claim_index", claim_index.to_str()),
						("op_name", Telemetry.string(name)),
						("width_bits", width.to_str()),
						("op_count", cost.count.to_str()),
						("clauses_added", cost.clauses.to_str()),
					],
				)
			}
			# The remaining clauses are domain constraints, the constant wire,
			# and the clauses that ask the chosen question.
			total = Engine.size(compiled).clauses
			Telemetry.row!(
				9,
				[
					("claim_index", claim_index.to_str()),
					("op_name", Telemetry.string("query_and_domain")),
					("width_bits", "0"),
					("op_count", "1"),
					("clauses_added", (total - profile.attributed).to_str()),
				],
			)
		}
		Untracked => {}
	}
}

report_solution! : U64, U64, Engine.Compiled, List(U64), List(Str), List(U64) => {}
report_solution! = |claim_index, solution_index, compiled, values, names, proposed| {
	var $var_order = 0
	for decl in compiled.decls {
		(sort, width) = match decl.sort {
			Number(bits) => ("number", bits)
			Flag => ("flag", 1)
		}
		name = names.get($var_order) ?? "variable ${($var_order + 1).to_str()}"
		value = values.get($var_order) ?? 0
		proposal = match proposed.get($var_order) {
			Ok(number) => Telemetry.unsigned(number)
			Err(_) => "null"
		}
		boundary = if sort == "flag" {
			"null"
		} else if value == 0 {
			Telemetry.string("zero")
		} else if value == Term.mask(width) {
			Telemetry.string("unsigned maximum")
		} else if value == (1.U64).shl_wrap(width - 1) {
			Telemetry.string("signed minimum")
		} else if value == decl.lo or value == decl.hi {
			Telemetry.string("range boundary")
		} else {
			"null"
		}
		Telemetry.row!(
			8,
			[
				("claim_index", claim_index.to_str()),
				("solution_index", solution_index.to_str()),
				("var_order", $var_order.to_str()),
				("name", Telemetry.string(name)),
				("sort", Telemetry.string(sort)),
				("width_bits", width.to_str()),
				("range_lo", Telemetry.unsigned(decl.lo)),
				("range_hi", Telemetry.unsigned(decl.hi)),
				("value_u64", Telemetry.unsigned(value)),
				(
					"signed_i64",
					if sort == "flag" {
						"null"
					} else {
						signed_number(value, width).to_str()
					},
				),
				("near_proposal_u64", proposal),
				("boundary_tag", boundary),
			],
		)
		$var_order = $var_order + 1
	}
	for node in Term.evaluation(compiled.term, values, names) {
		parent = match node.parent {
			Ok(id) => id.to_str()
			Err(Root) => "null"
		}
		(value, signed, holds, defined) = match node.result {
			Ok(Word(word, width)) => (Telemetry.unsigned(word), signed_number(word, width).to_str(), "null", "true")
			Ok(Bit(bit)) => ("null", "null", Telemetry.boolean(bit), "true")
			Err(_) => ("null", "null", "null", "false")
		}
		Telemetry.row!(
			10,
			[
				("claim_index", claim_index.to_str()),
				("solution_index", solution_index.to_str()),
				("node_id", node.id.to_str()),
				("parent_node_id", parent),
				("label", Telemetry.string(node.label)),
				("op_name", Telemetry.string(node.op_name)),
				("width_bits", node.width.to_str()),
				("value_u64", value),
				("signed_i64", signed),
				("defined", defined),
				("claim_holds", holds),
				("is_fault_origin", Telemetry.boolean(node.fault_origin)),
			],
		)
	}
}

signed_number : U64, U8 -> I64
signed_number = |value, width| {
	sign = (1.U64).shl_wrap(width - 1)
	value.bitwise_xor(sign).minus_wrap(sign).to_i64_wrap()
}

# The example at the top of this module, and its repair.
expect Solve.prove(
	{ lo: Solve.u8, hi: Solve.u8 }.Solve,
	|v| {
		mid = (v.lo + v.hi) // 2
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
) == Ok(Crashes({ lo: 1, hi: 255 }))

expect Solve.prove(
	{ lo: Solve.u8, hi: Solve.u8 }.Solve,
	|v| {
		mid = v.lo + (v.hi - v.lo) // 2
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
) == Ok(Proved)

# Auto-`Implies` vacuity check unwraps `Given` (`.shared()`), catches non-literal
# vacuous premises, respects `Ignore`, and skips literal `Truth(Bool.False)` with note.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	s = Term.shared(Arith(PlusWrap, x, Const(1, 8)))
	vac_shared = Given([s], Implies(Compare(Lt, s, Const(5, 8)), Implies(Compare(Lt, Const(10, 8), s), Truth(Bool.False))))
	vac_plain = Implies(All([Compare(Lt, x, Const(5, 8)), Compare(Lt, Const(10, 8), x)]), Truth(Bool.False))
	toggle_false = Given([s], Implies(Compare(Lt, Const(0, 8), s), Implies(Truth(Bool.False), Compare(Eq, x, Const(99, 8)))))
	ok_shared = match Engine.compile_report(decls, vac_shared, []) {
		Ok(c) => eval_prove(c, "vac-shared", 10_000, Bool.False, Check)
		Err(e) => Err(e)
	}
	ok_ignored = match Engine.compile_report(decls, vac_plain, []) {
		Ok(c) => eval_prove(c, "vac-ignored", 10_000, Bool.False, Ignore)
		Err(e) => Err(e)
	}
	ok_toggle = match Engine.compile_report(decls, toggle_false, []) {
		Ok(c) => eval_prove(c, "toggle", 10_000, Bool.False, Check)
		Err(e) => Err(e)
	}
	match (ok_shared, ok_ignored, ok_toggle) {
		(Ok(r1), Ok(r2), Ok(r3)) =>
			r1.verdict == "Vacuous" and r1.vacuous and r1.status == 2
				and r2.verdict == "Proved" and !r2.vacuous and r2.status == 0
				and r3.verdict == "Proved" and !r3.vacuous and r3.status == 0 and r3.notes.map(|n| n.code) == ["solve_disabled_by_truth_false"]
		_ => Bool.False
	}
}

# `eval_prove_when`: certified Proved records non-vacuity witness and proof_steps;
# `check_necessity: True` emits `solve_redundant_given` when `given` is not needed.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	given_t = Compare(Lt, x, Const(10, 8))
	concl_t = Compare(Eq, Arith(PlusWrap, x, Const(1, 8)), Arith(PlusWrap, Const(1, 8), x))
	impl_t = Implies(given_t, concl_t)
	match Engine.compile_report(decls, impl_t, []) {
		Ok(c) => match eval_prove_when(c, given_t, concl_t, "pw-cert", 10_000, Bool.True, Bool.True) {
			Ok(r) =>
				r.verdict == "Proved"
					and r.status == 0
					and r.certified
					and !r.vacuous
					and r.solutions.len() == 1
					and (r.proof_steps.map_ok(|s| s > 0) ?? Bool.False)
					and r.notes.map(|n| n.code) == ["solve_redundant_given"]
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
}

# `eval_find` handles `expect_mode` (`Satisfiable`, `Unsatisfiable`, `Either`),
# QuickXplain `unsat_core`, DRUP `certify`, and `GaveUp` `diagnostic_json`.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	base = Compare(Lt, x, Const(100, 8))
	e0 = Compare(Eq, x, Const(5, 8))
	e1 = Compare(Lt, Const(10, 8), x)
	e2 = Compare(Lt, x, Const(50, 8))
	match Engine.compile_report(decls, base, [e0, e1, e2]) {
		Ok(c) => {
			sat_fail = eval_find(c, "exp-unsat", [], [0], 10_000, Bool.False, Unsatisfiable, ["x==5", "x>10", "x<50"])
			unsat_fail = eval_find(c, "exp-sat", [], [0, 1, 2], 10_000, Bool.True, Satisfiable, ["x==5", "x>10", "x<50"])
			either_ok = eval_find(c, "exp-either", [], [0, 1, 2], 10_000, Bool.True, Either, ["x==5", "x>10", "x<50"])
			match (sat_fail, unsat_fail, either_ok) {
				(Ok(r1), Ok(r2), Ok(r3)) =>
					r1.verdict == "Found" and r1.status == 2
						and r2.verdict == "None" and r2.status == 2 and r2.certified and r2.unsat_core == Ok(["x==5", "x>10"])
						and r3.verdict == "None" and r3.status == 0 and r3.certified and r3.notes.map(|n| n.code) == ["solve_unsat"]
				_ => Bool.False
			}
		}
		Err(_) => Bool.False
	}
}

expect {
	# `GaveUp` in `eval_find` populates `diagnostic_json` with structured diagnosis.
	decls = [{ sort: Number(6), lo: 0, hi: 63 }, { sort: Number(6), lo: 0, hi: 63 }]
	a = Var(0, 6)
	b = Var(1, 6)
	hard = Not(Compare(Eq, Arith(TimesWrap, a, b), Arith(TimesWrap, b, a)))
	match Engine.compile_report(decls, hard, []) {
		Ok(c) => match eval_find(c, "gave-up-diag", [], [], 10, Bool.False, Either, []) {
			Ok(r) => r.verdict == "GaveUp" and r.status == 1 and Str.contains(r.diagnostic_json, "nonlinear_arithmetic")
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
}
