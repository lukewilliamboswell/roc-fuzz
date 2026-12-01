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

	## One named query. Combine queries over different variable sets with
	## `group`. Each query has its own conflict budget and result.
	ClaimSpec :: (U64 => U8)

	## Named claim, variable declarations and conflict budget for a suite proof.
	ProofTarget(v) := { name : Str, vars : Vars(v), claim : v -> Claim, budget : U64 ?? default_budget, variable_names : List(Str) ?? [] }

	## Named search for one satisfying assignment, optionally near proposed values.
	FindTarget(v) := { name : Str, vars : Vars(v), claim : v -> Claim, budget : U64 ?? default_budget, variable_names : List(Str) ?? [], proposed : List(U64) ?? [] }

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
	}

	## Ask for an assignment under selected assumptions. The `query` uses
	## the same proposals, extra-claim indices and budget as `ask`.
	ask_target : AskTarget(v) -> Target
	ask_target = |spec| group(spec.name, [ask_spec(spec)])

	## Add a query with assumptions to a group.
	ask_spec : AskTarget(v) -> ClaimSpec
	ask_spec = |spec| ClaimSpec.(|index| run_claim!(index, spec.name, spec.vars, spec.claim, spec.extras, spec.query.within, spec.variable_names, Ask(spec.query.near, spec.query.assuming)))

	## Prove a claim when the suite runs. Refutations and crashes are findings.
	prove_target : ProofTarget(v) -> Target
	prove_target = |spec| group(spec.name, [prove_spec(spec)])

	## Look for a satisfying assignment when the suite runs. An empty result
	## means the claim is unsatisfiable within the declared variable ranges.
	find_target : FindTarget(v) -> Target
	find_target = |spec| group(spec.name, [find_spec(spec)])

	## List up to `limit` satisfying assignments when the suite runs.
	enumerate_target : EnumerateTarget(v) -> Target
	enumerate_target = |spec| group(spec.name, [enumerate_spec(spec)])

	## Add a proof to a group. `variable_names` are in declaration order.
	prove_spec : ProofTarget(v) -> ClaimSpec
	prove_spec = |spec| ClaimSpec.(|index| run_claim!(index, spec.name, spec.vars, spec.claim, |_| [], spec.budget, spec.variable_names, Prove))

	## Add a search to a group. Passing proposals chooses the closest
	## satisfying assignment using the same ordering as `find_near`.
	find_spec : FindTarget(v) -> ClaimSpec
	find_spec = |spec| ClaimSpec.(|index| run_claim!(index, spec.name, spec.vars, spec.claim, |_| [], spec.budget, spec.variable_names, Find(spec.proposed)))

	## Add an enumeration query to a group.
	enumerate_spec : EnumerateTarget(v) -> ClaimSpec
	enumerate_spec = |spec| ClaimSpec.(|index| run_claim!(index, spec.name, spec.vars, spec.claim, |_| [], spec.budget, spec.variable_names, Enumerate(spec.limit)))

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

SuiteQuery : [Prove, Find(List(U64)), Enumerate(U64), Ask(List(U64), List(U64))]

run_claim! : U64, Str, Solve.Vars(v), (v -> Solve.Claim), (v -> List(Solve.Claim)), U64, List(Str), SuiteQuery => U8
run_claim! = |index, name, vars, claim, extras, budget, variable_names, query| {
	Telemetry.row!(11, [("claim_index", index.to_str())])
	kind = match query {
		Prove => "prove"
		Find(values) => if values.is_empty() {
			"find"
		} else {
			"find_near"
		}
		Enumerate(_) => "enumerate"
		Ask(_, _) => "ask"
	}
	assumptions = match query {
		Ask(_, selected) => Telemetry.string(Telemetry.array(selected.map(Telemetry.unsigned)))
		_ => "null"
	}
	base = [
		("claim_index", index.to_str()),
		("name", Telemetry.string(name)),
		("query_kind", Telemetry.string(kind)),
		("assumptions_json", assumptions),
		("conflict_budget", Telemetry.unsigned(budget)),
	]
	Solve.Vars.(declare) = vars
	declared = declare(symbolic)
	Solve.Claim.(raw) = claim(declared.value)
	raw_extras = extras(declared.value).map(|Solve.Claim.(term)| term)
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
			proposed = match query {
				Find(values) => values
				Ask(values, _) => values
				_ => []
			}
			match claim_answer(compiled, query, budget) {
				Err(problem) => {
					status = claim_problem!(fields, problem)
					report_blast!(index, compiled)
					status
				}
				Ok(result) => {
					Telemetry.row!(
						7,
						fields.concat([
							("verdict", Telemetry.string(result.verdict)),
							("conflicts", result.effort.conflicts.to_str()),
							("decisions", result.effort.decisions.to_str()),
							("propagations", result.effort.propagations.to_str()),
							("restarts", result.effort.restarts.to_str()),
						]),
					)
					report_blast!(index, compiled)
					var $solution_index = 0
					for values in result.solutions {
						report_solution!(index, $solution_index, compiled, values, variable_names, proposed)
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
		_ => "Problem"
	}
	Telemetry.row!(7, fields.concat([("verdict", Telemetry.string(verdict)), ("error_message", Telemetry.string(Str.inspect(problem)))]))
	3
}

ClaimAnswer : { verdict : Str, status : U8, effort : Engine.Effort, solutions : List(List(U64)) }

claim_answer : Engine.Compiled, SuiteQuery, U64 -> Try(ClaimAnswer, Solve.Problem)
claim_answer = |compiled, query, budget| match query {
	Prove => {
		(answer, effort) = Engine.fresh_detail(compiled, Failing, [], [], budget)?
		Ok(
			match answer {
				Nothing => { verdict: "Proved", status: 0, effort, solutions: [] }
				GaveUp(_) => { verdict: "GaveUp", status: 1, effort, solutions: [] }
				Values(values) => {
					verdict = match Term.holds(compiled.term, values) {
						Ok(_) => "Refuted"
						Err(_) => "Crashes"
					}
					{ verdict, status: 2, effort, solutions: [values] }
				}
			},
		)
	}
	Find(proposed) => claim_find(compiled, proposed, [], budget)
	Ask(proposed, assumed) => claim_find(compiled, proposed, assumed, budget)
	Enumerate(limit) => {
		result = Engine.many_within(compiled, Holding, limit, budget)?
		Ok(
			match result.stopped {
				Finished => { verdict: "Listed", status: 0, effort: result.spent, solutions: result.found }
				GaveUp(_) => { verdict: "GaveUp", status: 1, effort: result.spent, solutions: result.found }
			},
		)
	}
}

claim_find : Engine.Compiled, List(U64), List(U64), U64 -> Try(ClaimAnswer, Solve.Problem)
claim_find = |compiled, proposed, assumed, budget| {
	(answer, effort) = Engine.fresh_detail(compiled, Holding, proposed, assumed, budget)?
	Ok(
		match answer {
			Nothing => { verdict: "None", status: 0, effort, solutions: [] }
			GaveUp(_) => { verdict: "GaveUp", status: 1, effort, solutions: [] }
			Values(values) => { verdict: "Found", status: 0, effort, solutions: [values] }
		},
	)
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
