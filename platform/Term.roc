## The term language behind `Solve.Uint` and `Solve.Claim`, with its concrete
## evaluator. Internal: users build terms through the two typed wrappers in
## `Solve`, which keep numbers and truth values apart in the type checker.
##
## A term means what the same expression means in Roc. A number has a width in
## bits and is unsigned. `Plus`, `Minus`, `Times`, `Div` and `Rem` crash when
## Roc would: on overflow, on going below zero, on dividing by zero. `All`,
## `Any`, `Implies` and `Choose` evaluate left to right and stop early exactly
## like `and`, `or` and `if`, so a guard written first protects what follows.
##
## The `Signed` forms read the same bits as a two's complement integer of the
## same width, which is what Roc's `I8` to `I64` are.
##
## `eval` is the reference meaning. `Blast` must agree with it on every input,
## and the tests in `Validate` check that it does.
Term := [
	## A number literal that has no width yet. It takes the width of whatever
	## it is combined with, and must fit in it.
	Lit(U64),

	## A number of a known width: value, then width in bits.
	Const(U64, U8),

	## A free variable that is a number: its position among the declared free variables, then width.
	Var(U64, U8),

	## A free variable that is a truth value: its position among the declared free variables.
	Flag(U64),
	Truth(Bool),
	Arith([Plus, Minus, Times, Div, Rem, PlusWrap, MinusWrap, TimesWrap, BitAnd, BitOr, BitXor], Term, Term),
	BitNot(Term),

	## Shift by a fixed count. Like Roc, the count is taken modulo the width.
	Shift([Left, Right], Term, U8),

	## Change width. Widening adds zero bits. Narrowing either crashes when the
	## value does not fit (`Checked`) or drops the high bits (`Wrap`).
	Resize([Checked, Wrap], Term, U8),

	## Would the checked operation crash? Never crashes itself.
	Overflows([Plus, Minus, Times], Term, Term),
	Compare([Eq, Lt, Lte], Term, Term),

	## Arithmetic on the bits as signed integers. Crashes when the true result
	## does not fit the width as a signed number, as Roc's `I32` does.
	Signed([Plus, Minus, Times], Term, Term),

	## Would the signed operation crash? Never crashes itself.
	SignedOverflows([Plus, Minus, Times], Term, Term),

	## Order on the bits as signed integers.
	SignedCompare([Lt, Lte], Term, Term),

	## The same signed number at another width. Widening copies the sign bit.
	## Narrowing crashes when the number does not fit.
	SignedResize(Term, U8),
	Not(Term),
	All(List(Term)),
	Any(List(Term)),
	Implies(Term, Term),
	Same(Term, Term),

	## `if` on either sort: condition, then, else.
	Choose(Term, Term, Term),

	## Total table indexing: elements (must be non-empty, uniform width), then
	## index (any width 1..=64). Faults with `OutOfBounds` when `index >= len`.
	Select(List(Term), Term),

	## Table indexing with fallback: returns `fallback` when `index >= len` or
	## when the list is empty. Untaken elements never fault.
	SelectOr(List(Term), Term, Term),

	## Slot `slot` of updating `items` at `index` with `value` (unchanged when
	## `index >= len`). `items` must be non-empty; `value` is checked when in bounds.
	Update(List(Term), Term, Term, U64),

	## Variable-amount shift or bit rotation by `count % width(a)`. `count` may
	## have any width 1..=64 independent of `a`.
	ShiftBy([Left, Right, RotateLeft, RotateRight], Term, Term),

	## Zero-clause bit slice `[lo, hi)` (`0 <= lo < hi <= width(a)`), yielding
	## width `hi - lo`.
	Bits(Term, U8, U8),

	## Zero-clause bit concatenation `(hi_word, lo_word)`. Combined width `<= 64`;
	## operands must have known widths (bare `Lit` fails with `Malformed`).
	Concat(Term, Term),

	## Bit counting (`clz`, `ctz`, `popcount`), returning the same width as `a`.
	BitCount([Clz, Ctz, Popcount], Term),

	## Signed truncating division and remainder (matching Roc `I8`..`I64`).
	## Faults on zero divisor (`DivByZero`) and `I_MIN / -1` (`Overflow`).
	SignedDiv([Div, Rem], Term, Term),

	## A term to work out once however often it appears: its 128-bit fingerprint,
	## then the term. It means exactly what the term means. Only in terms that
	## have not been elaborated.
	Shared((U64, U64), Term),

	## What elaboration turns shared terms into: definitions, then a body. A
	## definition may refer to the ones before it, and the body to all of them.
	Given(List(Term), Term),

	## Definition number `n` of the nearest enclosing `Given`. It crashes where
	## it is used if its definition crashes, and nowhere else.
	Ref(U64),
].{
	is_eq : _

	## Everything that can go wrong. `Overflow`, `DivByZero`, and `OutOfBounds`
	## are what the term does on particular values (Roc would crash). `GaveUp`
	## means the solver spent its whole budget without an answer, and carries
	## what it spent: the question is still open. `NoSuchExtra` means a question
	## assumed an extra claim at a position the prepared claim has none at.
	## `Solver`, `InvalidProof`, and `Disagreement` are bugs, not user errors.
	## The rest mean the term itself is ill-formed, whatever the values.
	Fault : [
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
		GaveUp({ conflicts : U64, decisions : U64, propagations : U64, restarts : U64 }),
		Solver([ZeroLiteral, LiteralOutOfRange(I32), UnknownVariable(I32), VariableLimit]),
		InvalidProof(U64),
		Disagreement,
	]

	## What a term evaluates to.
	Value : [Word(U64, U8), Bit(Bool)]

	Width : [Known(U8), Flex, Truth]

	## The largest number of the given width.
	mask : U8 -> U64
	mask = |width| if width >= 64 {
		U64.highest
	} else {
		U64.shl_wrap(1, width) - 1
	}

	good_width : U8 -> Try({}, Fault)
	good_width = |width| if width >= 1 and width <= 64 {
		Ok({})
	} else {
		Err(BadWidth(width))
	}

	# -- Sharing -------------------------------------------------------------

	## Stir one more number into a fingerprint (lane 0).
	mix : U64, U64 -> U64
	mix = |seed, value| {
		a = seed.bitwise_xor(value).times_wrap(0x9E3779B97F4A7C15)
		b = a.bitwise_xor(a.shr_wrap(29)).times_wrap(0xBF58476D1CE4E5B9)
		b.bitwise_xor(b.shr_wrap(32))
	}

	## Independent second mixing function (lane 1) for 128-bit fingerprints.
	mix2 : U64, U64 -> U64
	mix2 = |seed, value| {
		a = seed.plus_wrap(0x9E3779B97F4A7C15).bitwise_xor(value.times_wrap(0xBF58476D1CE4E5B9))
		b = a.bitwise_xor(a.shr_wrap(30)).times_wrap(0x94D049BB133111EB)
		c = b.bitwise_xor(b.shr_wrap(27)).times_wrap(0xD6E8FEB86659FD93)
		c.bitwise_xor(c.shr_wrap(31))
	}

	mix128 : (U64, U64), U64, U64 -> (U64, U64)
	mix128 = |(s0, s1), v0, v1| (mix(s0, v0), mix2(s1, v1))

	## A 128-bit summary of a term's structure, for telling shared terms apart.
	## Equal terms have equal fingerprints. A `Shared` term carries its own, so
	## this never walks into one: marking each step of a long computation as
	## shared keeps the walk short.
	fingerprint128 : Term -> (U64, U64)
	fingerprint128 = |term| match term {
		Lit(value) => (mix(1, value), mix2(0x101, value))
		Const(value, width) => (mix(mix(2, value), width.to_u64()), mix2(mix2(0x102, value), width.to_u64()))
		Var(id, width) => (mix(mix(3, id), width.to_u64()), mix2(mix2(0x103, id), width.to_u64()))
		Flag(id) => (mix(4, id), mix2(0x104, id))
		Truth(value) => {
			v = if value {
				1
			} else {
				0
			}
			(mix(5, v), mix2(0x105, v))
		}
		Arith(op, a, b) => {
			code = match op {
				Plus => 0
				Minus => 1
				Times => 2
				Div => 3
				Rem => 4
				PlusWrap => 5
				MinusWrap => 6
				TimesWrap => 7
				BitAnd => 8
				BitOr => 9
				BitXor => 10
			}
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(mix(6, code), a0), b0), mix2(mix2(mix2(0x106, code), a1), b1))
		}
		BitNot(a) => {
			(a0, a1) = fingerprint128(a)
			(mix(7, a0), mix2(0x107, a1))
		}
		Shift(direction, a, count) => {
			code = match direction {
				Left => 0
				Right => 1
			}
			(a0, a1) = fingerprint128(a)
			(mix(mix(mix(8, code), a0), count.to_u64()), mix2(mix2(mix2(0x108, code), a1), count.to_u64()))
		}
		Resize(mode, a, to) => {
			code = match mode {
				Checked => 0
				Wrap => 1
			}
			(a0, a1) = fingerprint128(a)
			(mix(mix(mix(9, code), a0), to.to_u64()), mix2(mix2(mix2(0x109, code), a1), to.to_u64()))
		}
		Overflows(op, a, b) => {
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			c = three(op)
			(mix(mix(mix(10, c), a0), b0), mix2(mix2(mix2(0x10A, c), a1), b1))
		}
		Compare(op, a, b) => {
			code = match op {
				Eq => 0
				Lt => 1
				Lte => 2
			}
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(mix(11, code), a0), b0), mix2(mix2(mix2(0x10B, code), a1), b1))
		}
		Signed(op, a, b) => {
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			c = three(op)
			(mix(mix(mix(12, c), a0), b0), mix2(mix2(mix2(0x10C, c), a1), b1))
		}
		SignedOverflows(op, a, b) => {
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			c = three(op)
			(mix(mix(mix(13, c), a0), b0), mix2(mix2(mix2(0x10D, c), a1), b1))
		}
		SignedCompare(op, a, b) => {
			code = match op {
				Lt => 0
				Lte => 1
			}
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(mix(14, code), a0), b0), mix2(mix2(mix2(0x10E, code), a1), b1))
		}
		SignedResize(a, to) => {
			(a0, a1) = fingerprint128(a)
			(mix(mix(15, a0), to.to_u64()), mix2(mix2(0x10F, a1), to.to_u64()))
		}
		Not(a) => {
			(a0, a1) = fingerprint128(a)
			(mix(16, a0), mix2(0x110, a1))
		}
		All(items) => fingerprints128((mix(17, items.len()), mix2(0x111, items.len())), items)
		Any(items) => fingerprints128((mix(18, items.len()), mix2(0x112, items.len())), items)
		Implies(a, b) => {
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(19, a0), b0), mix2(mix2(0x113, a1), b1))
		}
		Same(a, b) => {
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(20, a0), b0), mix2(mix2(0x114, a1), b1))
		}
		Choose(c, a, b) => {
			(c0, c1) = fingerprint128(c)
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(mix(21, c0), a0), b0), mix2(mix2(mix2(0x115, c1), a1), b1))
		}
		Shared(key, _) => key
		Given(defs, body) => {
			(d0, d1) = fingerprints128((mix(22, defs.len()), mix2(0x116, defs.len())), defs)
			(b0, b1) = fingerprint128(body)
			(mix(d0, b0), mix2(d1, b1))
		}
		Ref(index) => (mix(23, index), mix2(0x117, index))
		Select(items, idx) => {
			(s0, s1) = fingerprints128((mix(24, items.len()), mix2(0x118, items.len())), items)
			(i0, i1) = fingerprint128(idx)
			mix128((s0, s1), i0, i1)
		}
		SelectOr(items, idx, fallback) => {
			(s0, s1) = fingerprints128((mix(25, items.len()), mix2(0x119, items.len())), items)
			(i0, i1) = fingerprint128(idx)
			(f0, f1) = fingerprint128(fallback)
			mix128(mix128((s0, s1), i0, i1), f0, f1)
		}
		Update(items, idx, val, slot) => {
			(s0, s1) = fingerprints128((mix(26, items.len()), mix2(0x11A, items.len())), items)
			(i0, i1) = fingerprint128(idx)
			(v0, v1) = fingerprint128(val)
			mix128(mix128(mix128((s0, s1), i0, i1), v0, v1), slot, slot)
		}
		ShiftBy(dir, a, count) => {
			code = match dir {
				Left => 0
				Right => 1
				RotateLeft => 2
				RotateRight => 3
			}
			(a0, a1) = fingerprint128(a)
			(c0, c1) = fingerprint128(count)
			(mix(mix(mix(27, code), a0), c0), mix2(mix2(mix2(0x11B, code), a1), c1))
		}
		Bits(a, lo, hi) => {
			(a0, a1) = fingerprint128(a)
			(mix(mix(mix(28, a0), lo.to_u64()), hi.to_u64()), mix2(mix2(mix2(0x11C, a1), lo.to_u64()), hi.to_u64()))
		}
		Concat(hi, lo) => {
			(h0, h1) = fingerprint128(hi)
			(l0, l1) = fingerprint128(lo)
			(mix(mix(29, h0), l0), mix2(mix2(0x11D, h1), l1))
		}
		BitCount(op, a) => {
			code = match op {
				Clz => 0
				Ctz => 1
				Popcount => 2
			}
			(a0, a1) = fingerprint128(a)
			(mix(mix(30, code), a0), mix2(mix2(0x11E, code), a1))
		}
		SignedDiv(op, a, b) => {
			code = match op {
				Div => 0
				Rem => 1
			}
			(a0, a1) = fingerprint128(a)
			(b0, b1) = fingerprint128(b)
			(mix(mix(mix(31, code), a0), b0), mix2(mix2(mix2(0x11F, code), a1), b1))
		}
	}

	## Lane 0 of the 128-bit fingerprint.
	fingerprint : Term -> U64
	fingerprint = |term| {
		(lo, _) = fingerprint128(term)
		lo
	}

	three : [Plus, Minus, Times] -> U64
	three = |op| match op {
		Plus => 0
		Minus => 1
		Times => 2
	}

	fingerprints128 : (U64, U64), List(Term) -> (U64, U64)
	fingerprints128 = |(seed0, seed1), items| {
		var $o0 = seed0
		var $o1 = seed1
		for item in items {
			(i0, i1) = fingerprint128(item)
			$o0 = mix($o0, i0)
			$o1 = mix2($o1, i1)
		}
		($o0, $o1)
	}

	## Mark a term to be worked out once. See `Shared`.
	shared : Term -> Term
	shared = |term| match term {
		Shared(_, _) => term
		_ => Shared(fingerprint128(term), term)
	}

	## Build per-slot update terms with `items`, `idx`, and `val` shared once.
	update : List(Term), Term, Term -> List(Term)
	update = |items, idx, val| {
		if items.is_empty() {
			[Update([], idx, val, 0)]
		} else {
			shared_items = items.map(shared)
			shared_idx = shared(idx)
			shared_val = shared(val)
			var $out = List.with_capacity(items.len())
			var $slot = 0
			while $slot < items.len() {
				$out = $out.append(Update(shared_items, shared_idx, shared_val, $slot))
				$slot = $slot + 1
			}
			$out
		}
	}

	## The shared terms met so far, keyed by `(scope_id, fingerprint128)`, and
	## their definitions in single-scope topological order.
	Lifting : {
		seen : Dict((U64, (U64, U64)), U64),
		defs : List(Term),
		def_scope : List(U64),
		scope_id : U64,
		next_scope : U64,
		local_to_flat : List(U64),
	}

	## Does an elaborated/lifted subterm reference any definition bound in `scope_id`?
	uses_scope : Term, List(U64), U64 -> Bool
	uses_scope = |term, def_scope, scope_id| match term {
		Lit(_) | Const(_, _) | Var(_, _) | Flag(_) | Truth(_) => Bool.False
		Ref(index) => def_scope.get(index) == Ok(scope_id)
		Given(_, _) => Bool.False
		Shared(_, inner) => uses_scope(inner, def_scope, scope_id)
		BitNot(a) | Shift(_, a, _) | Resize(_, a, _) | SignedResize(a, _) | Not(a) | Bits(a, _, _) | BitCount(_, a) =>
			uses_scope(a, def_scope, scope_id)
		Arith(_, a, b) | Overflows(_, a, b) | Compare(_, a, b) | Signed(_, a, b) | SignedOverflows(_, a, b) | SignedCompare(_, a, b) | Implies(a, b) | Same(a, b) | ShiftBy(_, a, b) | Concat(a, b) | SignedDiv(_, a, b) =>
			uses_scope(a, def_scope, scope_id) or uses_scope(b, def_scope, scope_id)
		Choose(c, a, b) =>
			uses_scope(c, def_scope, scope_id) or uses_scope(a, def_scope, scope_id) or uses_scope(b, def_scope, scope_id)
		All(items) | Any(items) => items.any(|item| uses_scope(item, def_scope, scope_id))
		Select(items, idx) =>
			uses_scope(idx, def_scope, scope_id) or items.any(|item| uses_scope(item, def_scope, scope_id))
		SelectOr(items, idx, fallback) =>
			uses_scope(idx, def_scope, scope_id) or uses_scope(fallback, def_scope, scope_id) or items.any(|item| uses_scope(item, def_scope, scope_id))
		Update(items, idx, val, _) =>
			uses_scope(idx, def_scope, scope_id) or uses_scope(val, def_scope, scope_id) or items.any(|item| uses_scope(item, def_scope, scope_id))
	}

	## Does a term contain any free `Ref` (not bound by an inner `Given`)?
	contains_ref : Term -> Bool
	contains_ref = |term| match term {
		Lit(_) | Const(_, _) | Var(_, _) | Flag(_) | Truth(_) => Bool.False
		Ref(_) => Bool.True
		Given(_, _) => Bool.False
		Shared(_, inner) => contains_ref(inner)
		BitNot(a) | Shift(_, a, _) | Resize(_, a, _) | SignedResize(a, _) | Not(a) | Bits(a, _, _) | BitCount(_, a) =>
			contains_ref(a)
		Arith(_, a, b) | Overflows(_, a, b) | Compare(_, a, b) | Signed(_, a, b) | SignedOverflows(_, a, b) | SignedCompare(_, a, b) | Implies(a, b) | Same(a, b) | ShiftBy(_, a, b) | Concat(a, b) | SignedDiv(_, a, b) =>
			contains_ref(a) or contains_ref(b)
		Choose(c, a, b) =>
			contains_ref(c) or contains_ref(a) or contains_ref(b)
		All(items) | Any(items) => items.any(contains_ref)
		Select(items, idx) => contains_ref(idx) or items.any(contains_ref)
		SelectOr(items, idx, fallback) => contains_ref(idx) or contains_ref(fallback) or items.any(contains_ref)
		Update(items, idx, val, _) => contains_ref(idx) or contains_ref(val) or items.any(contains_ref)
	}

	## Replace every `Shared` term by a `Ref` to one definition of it, and
	## flatten all nested and sibling `Given` scopes into one single topological
	## `defs` list. A shared term seen before in the same scope (or globally when
	## closed) is not walked again.
	##
	## A shared term made only of literals has no width of its own, so it is
	## left in place: it is settled where it is used, like any literal.
	lift : Term, Lifting -> (Term, Lifting)
	lift = |term, state| match term {
		Lit(_) => (term, state)
		Const(_, _) => (term, state)
		Var(_, _) => (term, state)
		Flag(_) => (term, state)
		Truth(_) => (term, state)
		Arith(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(Arith(op, a1, b1), after)
		}
		BitNot(a) => {
			(a1, after) = lift(a, state)
			(BitNot(a1), after)
		}
		Shift(direction, a, count) => {
			(a1, after) = lift(a, state)
			(Shift(direction, a1, count), after)
		}
		Resize(mode, a, to) => {
			(a1, after) = lift(a, state)
			(Resize(mode, a1, to), after)
		}
		Overflows(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(Overflows(op, a1, b1), after)
		}
		Compare(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(Compare(op, a1, b1), after)
		}
		Signed(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(Signed(op, a1, b1), after)
		}
		SignedOverflows(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(SignedOverflows(op, a1, b1), after)
		}
		SignedCompare(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(SignedCompare(op, a1, b1), after)
		}
		SignedResize(a, to) => {
			(a1, after) = lift(a, state)
			(SignedResize(a1, to), after)
		}
		Not(a) => {
			(a1, after) = lift(a, state)
			(Not(a1), after)
		}
		All(items) => {
			(out, after) = lift_all(items, state)
			(All(out), after)
		}
		Any(items) => {
			(out, after) = lift_all(items, state)
			(Any(out), after)
		}
		Implies(a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(Implies(a1, b1), after)
		}
		Same(a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(Same(a1, b1), after)
		}
		Choose(c, a, b) => {
			(c1, state1) = lift(c, state)
			(a1, b1, after) = lift2(a, b, state1)
			(Choose(c1, a1, b1), after)
		}
		Select(items, idx) => {
			(items1, state1) = lift_all(items, state)
			(idx1, after) = lift(idx, state1)
			(Select(items1, idx1), after)
		}
		SelectOr(items, idx, fallback) => {
			(items1, state1) = lift_all(items, state)
			(idx1, fb1, after) = lift2(idx, fallback, state1)
			(SelectOr(items1, idx1, fb1), after)
		}
		Update(items, idx, val, slot) => {
			(items1, state1) = lift_all(items, state)
			(idx1, val1, after) = lift2(idx, val, state1)
			(Update(items1, idx1, val1, slot), after)
		}
		ShiftBy(dir, a, count) => {
			(a1, count1, after) = lift2(a, count, state)
			(ShiftBy(dir, a1, count1), after)
		}
		Bits(a, lo, hi) => {
			(a1, after) = lift(a, state)
			(Bits(a1, lo, hi), after)
		}
		Concat(hi, lo) => {
			(hi1, lo1, after) = lift2(hi, lo, state)
			(Concat(hi1, lo1), after)
		}
		BitCount(op, a) => {
			(a1, after) = lift(a, state)
			(BitCount(op, a1), after)
		}
		SignedDiv(op, a, b) => {
			(a1, b1, after) = lift2(a, b, state)
			(SignedDiv(op, a1, b1), after)
		}
		Shared(key, inner) => match state.seen.get((state.scope_id, key)) {
			Ok(index) => (Ref(index), state)
			Err(_) => {
				if state.scope_id != 0 {
					match state.seen.get((0, key)) {
						Ok(index) => return (Ref(index), state)
						Err(_) => {}
					}
				}
				(inner1, after) = lift(inner, state)
				if literal_only(inner1) {
					(inner1, after)
				} else {
					entry_scope = if after.scope_id != 0 and uses_scope(inner1, after.def_scope, after.scope_id) {
						after.scope_id
					} else {
						0
					}
					index = after.defs.len()
					next_state = {
						..after,
						seen: after.seen.insert((entry_scope, key), index),
						defs: after.defs.append(inner1),
						def_scope: after.def_scope.append(entry_scope),
					}
					(Ref(index), next_state)
				}
			}
		}
		Given(local_defs, local_body) => {
			saved_scope = state.scope_id
			saved_map = state.local_to_flat
			my_scope = state.next_scope
			var $cur = { ..state, scope_id: my_scope, next_scope: my_scope + 1, local_to_flat: [] }
			for def in local_defs {
				(def1, after_def) = lift(def, $cur)
				flat_idx = after_def.defs.len()
				$cur = {
					..after_def,
					defs: after_def.defs.append(def1),
					def_scope: after_def.def_scope.append(my_scope),
					local_to_flat: after_def.local_to_flat.append(flat_idx),
				}
			}
			(body1, after_body) = lift(local_body, $cur)
			(body1, { ..after_body, scope_id: saved_scope, local_to_flat: saved_map })
		}
		Ref(index) => match state.local_to_flat.get(index) {
			Ok(flat_idx) => (Ref(flat_idx), state)
			Err(_) => (Ref(U64.highest), state)
		}
	}

	lift2 : Term, Term, Lifting -> (Term, Term, Lifting)
	lift2 = |a, b, state| {
		(a1, state1) = lift(a, state)
		(b1, state2) = lift(b, state1)
		(a1, b1, state2)
	}

	lift_all : List(Term), Lifting -> (List(Term), Lifting)
	lift_all = |items, state| {
		var $state = state
		var $out = List.with_capacity(items.len())
		for item in items {
			(item1, next) = lift(item, $state)
			$state = next
			$out = $out.append(item1)
		}
		($out, $state)
	}

	## Is this a number that has no width until it meets one? Exactly the
	## terms `infer` calls `Flex`.
	literal_only : Term -> Bool
	literal_only = |term| match term {
		Lit(_) => Bool.True
		Arith(_, a, b) => literal_only(a) and literal_only(b)
		BitNot(a) => literal_only(a)
		Shift(_, a, _) => literal_only(a)
		Signed(_, a, b) => literal_only(a) and literal_only(b)
		Choose(_, a, b) => literal_only(a) and literal_only(b)
		Select(items, _) => !items.is_empty() and items.all(literal_only)
		SelectOr(items, _, fallback) => items.all(literal_only) and literal_only(fallback)
		Update(items, _, val, _) => !items.is_empty() and items.all(literal_only) and literal_only(val)
		ShiftBy(_, a, _) => literal_only(a)
		BitCount(_, a) => literal_only(a)
		SignedDiv(_, a, b) => literal_only(a) and literal_only(b)
		_ => Bool.False
	}

	# -- Elaboration ---------------------------------------------------------

	## Check a term and give every literal a width. The result has no `Lit`
	## and no `Shared` left in it; `eval` and `Blast` only accept elaborated
	## terms.
	##
	## A literal takes the width of the number it meets (`x + 1`), and must fit.
	## An expression made only of literals is 64 bits wide. Shared terms and
	## nested `Given` scopes become the definitions of one top-level `Given`
	## around the whole term; a term without any comes back without one.
	elaborate : Term -> Try(Term, Fault)
	elaborate = |term| {
		(lifted, state) = lift(term, { seen: Dict.empty(), defs: [], def_scope: [], scope_id: 0, next_scope: 1, local_to_flat: [] })
		if state.defs.is_empty() {
			(out, width) = infer(lifted, [])?
			match width {
				Flex => settle(out, 64)
				_ => Ok(out)
			}
		} else {
			(defs, widths) = infer_defs(state.defs)?
			body = settled_in(lifted, widths)?
			Ok(Given(defs, body))
		}
	}

	## Elaborate definitions in order. Each sees the widths of those before it.
	infer_defs : List(Term) -> Try((List(Term), List(Width)), Fault)
	infer_defs = |defs| {
		var $out = List.with_capacity(defs.len())
		var $widths = List.with_capacity(defs.len())
		for def in defs {
			(out, width) = infer(def, $widths)?
			match width {
				Flex => {
					fixed = settle(out, 64)?
					$out = $out.append(fixed)
					$widths = $widths.append(Known(64))
				}
				_ => {
					$out = $out.append(out)
					$widths = $widths.append(width)
				}
			}
		}
		Ok(($out, $widths))
	}

	## Either sort, with its literals settled at 64 bits if nothing said otherwise.
	settled_in : Term, List(Width) -> Try(Term, Fault)
	settled_in = |term, given| {
		(out, width) = infer(term, given)?
		match width {
			Flex => settle(out, 64)
			_ => Ok(out)
		}
	}

	## `given` holds the width of each definition a `Ref` here may name.
	infer : Term, List(Width) -> Try((Term, Width), Fault)
	infer = |term, given| match term {
		Lit(_) => Ok((term, Flex))
		Const(value, width) => {
			good_width(width)?
			if value > mask(width) {
				Err(LiteralTooLarge({ literal: value, width }))
			} else {
				Ok((term, Known(width)))
			}
		}
		Var(_, width) => {
			good_width(width)?
			Ok((term, Known(width)))
		}
		Flag(_) => Ok((term, Truth))
		Truth(_) => Ok((term, Truth))
		Arith(op, a, b) => {
			(a1, b1, width) = pair(a, b, given)?
			Ok((Arith(op, a1, b1), width))
		}
		BitNot(a) => {
			(a1, width) = number(a, given)?
			Ok((BitNot(a1), width))
		}
		Shift(direction, a, count) => {
			(a1, width) = number(a, given)?
			Ok((Shift(direction, a1, count), width))
		}
		Resize(mode, a, to) => {
			good_width(to)?
			a1 = settled(a, given)?
			Ok((Resize(mode, a1, to), Known(to)))
		}
		Overflows(op, a, b) => {
			(a1, b1) = settled_pair(a, b, given)?
			Ok((Overflows(op, a1, b1), Truth))
		}
		Compare(op, a, b) => {
			(a1, b1) = settled_pair(a, b, given)?
			Ok((Compare(op, a1, b1), Truth))
		}
		Signed(op, a, b) => {
			(a1, b1, width) = pair(a, b, given)?
			Ok((Signed(op, a1, b1), width))
		}
		SignedOverflows(op, a, b) => {
			(a1, b1) = settled_pair(a, b, given)?
			Ok((SignedOverflows(op, a1, b1), Truth))
		}
		SignedCompare(op, a, b) => {
			(a1, b1) = settled_pair(a, b, given)?
			Ok((SignedCompare(op, a1, b1), Truth))
		}
		SignedResize(a, to) => {
			good_width(to)?
			a1 = settled(a, given)?
			Ok((SignedResize(a1, to), Known(to)))
		}
		Not(a) => {
			a1 = truth(a, given)?
			Ok((Not(a1), Truth))
		}
		All(items) => {
			out = truths(items, given)?
			Ok((All(out), Truth))
		}
		Any(items) => {
			out = truths(items, given)?
			Ok((Any(out), Truth))
		}
		Implies(a, b) => {
			a1 = truth(a, given)?
			b1 = truth(b, given)?
			Ok((Implies(a1, b1), Truth))
		}
		Same(a, b) => {
			a1 = truth(a, given)?
			b1 = truth(b, given)?
			Ok((Same(a1, b1), Truth))
		}
		Choose(c, a, b) => {
			c1 = truth(c, given)?
			(a0, wa) = infer(a, given)?
			(b0, wb) = infer(b, given)?
			match (wa, wb) {
				(Truth, Truth) => Ok((Choose(c1, a0, b0), Truth))
				(Truth, _) => Err(Malformed)
				(_, Truth) => Err(Malformed)
				_ => {
					(a1, b1, width) = unify(a0, wa, b0, wb)?
					Ok((Choose(c1, a1, b1), width))
				}
			}
		}
		Select(items, idx) => if items.is_empty() {
			Err(Malformed)
		} else {
			idx1 = settled(idx, given)?
			(items1, width) = unify_many(items, given)?
			Ok((Select(items1, idx1), width))
		}
		SelectOr(items, idx, fallback) => {
			idx1 = settled(idx, given)?
			if items.is_empty() {
				(fb1, width) = number(fallback, given)?
				Ok((SelectOr([], idx1, fb1), width))
			} else {
				(all1, width) = unify_many(items.append(fallback), given)?
				items1 = all1.take_first(items.len())
				fb1 = all1.last() ?? fallback
				Ok((SelectOr(items1, idx1, fb1), width))
			}
		}
		Update(items, idx, val, slot) => if items.is_empty() or slot >= items.len() {
			Err(Malformed)
		} else {
			idx1 = settled(idx, given)?
			(all1, width) = unify_many(items.append(val), given)?
			items1 = all1.take_first(items.len())
			val1 = all1.last() ?? val
			Ok((Update(items1, idx1, val1, slot), width))
		}
		ShiftBy(dir, a, count) => {
			(a1, width) = number(a, given)?
			count1 = settled(count, given)?
			Ok((ShiftBy(dir, a1, count1), width))
		}
		Bits(a, lo, hi) => if lo >= hi {
			Err(BadWidth(0))
		} else {
			(a0, wa) = number(a, given)?
			(a1, aw) = match wa {
				Flex => (settle(a0, 64)?, 64)
				Known(w) => (a0, w)
				Truth => return Err(Malformed)
			}
			if hi > aw {
				Err(BadWidth(hi))
			} else {
				Ok((Bits(a1, lo, hi), Known(hi - lo)))
			}
		}
		Concat(hi, lo) => {
			(hi1, whi) = number(hi, given)?
			(lo1, wlo) = number(lo, given)?
			match (whi, wlo) {
				(Known(wh), Known(wl)) => if wh.to_u16() + wl.to_u16() > 64 {
					Err(BadWidth(wh.plus_wrap(wl)))
				} else {
					Ok((Concat(hi1, lo1), Known(wh + wl)))
				}
				_ => Err(Malformed)
			}
		}
		BitCount(op, a) => {
			(a1, width) = number(a, given)?
			Ok((BitCount(op, a1), width))
		}
		SignedDiv(op, a, b) => {
			(a1, b1, width) = pair(a, b, given)?
			Ok((SignedDiv(op, a1, b1), width))
		}
		# Only met inside a `Given` written by hand: `lift` removed the rest.
		Shared(_, inner) => infer(inner, given)
		Given(defs, body) => {
			(defs1, widths) = infer_defs(defs)?
			(body0, width) = infer(body, widths)?
			match width {
				Flex => {
					body1 = settle(body0, 64)?
					Ok((Given(defs1, body1), Known(64)))
				}
				_ => Ok((Given(defs1, body0), width))
			}
		}
		Ref(index) => match given.get(index) {
			Ok(width) => Ok((term, width))
			Err(_) => Err(Malformed)
		}
	}

	unify_many : List(Term), List(Width) -> Try((List(Term), Width), Fault)
	unify_many = |items, given| {
		var $inferred = List.with_capacity(items.len())
		var $has_known = Bool.False
		var $known_width = 0.U8
		for item in items {
			(out, w) = number(item, given)?
			match w {
				Known(width) => if !$has_known {
					$has_known = Bool.True
					$known_width = width
				} else if width != $known_width {
					return Err(WidthMismatch({ left: $known_width, right: width }))
				}
				_ => {}
			}
			$inferred = $inferred.append((out, w))
		}
		if !$has_known {
			Ok(($inferred.map(|(out, _)| out), Flex))
		} else {
			var $settled = List.with_capacity(items.len())
			for (out, w) in $inferred {
				match w {
					Flex => {
						fixed = settle(out, $known_width)?
						$settled = $settled.append(fixed)
					}
					_ => {
						$settled = $settled.append(out)
					}
				}
			}
			Ok(($settled, Known($known_width)))
		}
	}

	truth : Term, List(Width) -> Try(Term, Fault)
	truth = |term, given| {
		(out, width) = infer(term, given)?
		match width {
			Truth => Ok(out)
			_ => Err(Malformed)
		}
	}

	truths : List(Term), List(Width) -> Try(List(Term), Fault)
	truths = |items, given| {
		var $out = List.with_capacity(items.len())
		for item in items {
			checked = truth(item, given)?
			$out = $out.append(checked)
		}
		Ok($out)
	}

	number : Term, List(Width) -> Try((Term, Width), Fault)
	number = |term, given| {
		(out, width) = infer(term, given)?
		match width {
			Truth => Err(Malformed)
			_ => Ok((out, width))
		}
	}

	## A number whose literals all have widths, 64 bits if nothing said otherwise.
	settled : Term, List(Width) -> Try(Term, Fault)
	settled = |term, given| {
		(out, width) = number(term, given)?
		match width {
			Flex => settle(out, 64)
			_ => Ok(out)
		}
	}

	pair : Term, Term, List(Width) -> Try((Term, Term, Width), Fault)
	pair = |a, b, given| {
		(a0, wa) = number(a, given)?
		(b0, wb) = number(b, given)?
		unify(a0, wa, b0, wb)
	}

	settled_pair : Term, Term, List(Width) -> Try((Term, Term), Fault)
	settled_pair = |a, b, given| {
		(a1, b1, width) = pair(a, b, given)?
		match width {
			Flex => {
				a2 = settle(a1, 64)?
				b2 = settle(b1, 64)?
				Ok((a2, b2))
			}
			_ => Ok((a1, b1))
		}
	}

	unify : Term, Width, Term, Width -> Try((Term, Term, Width), Fault)
	unify = |a, wa, b, wb| match (wa, wb) {
		(Known(x), Known(y)) => if x == y {
			Ok((a, b, Known(x)))
		} else {
			Err(WidthMismatch({ left: x, right: y }))
		}
		(Known(x), Flex) => {
			b1 = settle(b, x)?
			Ok((a, b1, Known(x)))
		}
		(Flex, Known(y)) => {
			a1 = settle(a, y)?
			Ok((a1, b, Known(y)))
		}
		(Flex, Flex) => Ok((a, b, Flex))
		_ => Err(Malformed)
	}

	## Give a width to every literal of a number that had none. Only called on
	## subterms `infer` reported as `Flex`, whose number parts are all `Flex`.
	settle : Term, U8 -> Try(Term, Fault)
	settle = |term, width| match term {
		Lit(value) => if value > mask(width) {
			Err(LiteralTooLarge({ literal: value, width }))
		} else {
			Ok(Const(value, width))
		}
		Arith(op, a, b) => {
			a1 = settle(a, width)?
			b1 = settle(b, width)?
			Ok(Arith(op, a1, b1))
		}
		Signed(op, a, b) => {
			a1 = settle(a, width)?
			b1 = settle(b, width)?
			Ok(Signed(op, a1, b1))
		}
		BitNot(a) => {
			a1 = settle(a, width)?
			Ok(BitNot(a1))
		}
		Shift(direction, a, count) => {
			a1 = settle(a, width)?
			Ok(Shift(direction, a1, count))
		}
		Choose(c, a, b) => {
			a1 = settle(a, width)?
			b1 = settle(b, width)?
			Ok(Choose(c, a1, b1))
		}
		Select(items, idx) => {
			items1 = settle_all(items, width)?
			Ok(Select(items1, idx))
		}
		SelectOr(items, idx, fallback) => {
			items1 = settle_all(items, width)?
			fb1 = settle(fallback, width)?
			Ok(SelectOr(items1, idx, fb1))
		}
		Update(items, idx, val, slot) => {
			items1 = settle_all(items, width)?
			val1 = settle(val, width)?
			Ok(Update(items1, idx, val1, slot))
		}
		ShiftBy(dir, a, count) => {
			a1 = settle(a, width)?
			Ok(ShiftBy(dir, a1, count))
		}
		BitCount(op, a) => {
			a1 = settle(a, width)?
			Ok(BitCount(op, a1))
		}
		SignedDiv(op, a, b) => {
			a1 = settle(a, width)?
			b1 = settle(b, width)?
			Ok(SignedDiv(op, a1, b1))
		}
		_ => Ok(term)
	}

	settle_all : List(Term), U8 -> Try(List(Term), Fault)
	settle_all = |items, width| {
		var $out = List.with_capacity(items.len())
		for item in items {
			settled_item = settle(item, width)?
			$out = $out.append(settled_item)
		}
		Ok($out)
	}

	# -- Signed numbers ------------------------------------------------------

	## The bit that says a number of this width is negative.
	sign_bit : U8 -> U64
	sign_bit = |width| U64.shl_wrap(1, width - 1)

	is_negative : U64, U8 -> Bool
	is_negative = |value, width| value.bitwise_and(sign_bit(width)) != 0

	## How far a signed number is from zero.
	magnitude : U64, U8 -> U64
	magnitude = |value, width| if is_negative(value, width) {
		U64.minus_wrap(0, value).bitwise_and(mask(width))
	} else {
		value
	}

	## Does the signed operation leave the range of the width?
	signed_overflows : [Plus, Minus, Times], U64, U64, U8 -> Bool
	signed_overflows = |op, x, y, width| {
		top = mask(width)
		sign = sign_bit(width)
		match op {
			# Same signs in, a different sign out.
			Plus => {
				sum = x.plus_wrap(y).bitwise_and(top)
				x.bitwise_xor(sum).bitwise_and(y.bitwise_xor(sum)).bitwise_and(sign) != 0
			}
			# Different signs in, and the result's differs from the first.
			Minus => {
				difference = x.minus_wrap(y).bitwise_and(top)
				x.bitwise_xor(y).bitwise_and(x.bitwise_xor(difference)).bitwise_and(sign) != 0
			}
			# The product of the magnitudes must not pass the largest number of
			# its sign: 2^(width-1) below zero, one less above.
			Times => {
				a = magnitude(x, width)
				b = magnitude(y, width)
				negative = is_negative(x, width) != is_negative(y, width)
				limit = if negative {
					sign
				} else {
					sign - 1
				}
				a.times_overflows(b) or a.times_wrap(b) > limit
			}
		}
	}

	## The low bits of the signed operation.
	signed_wrapped : [Plus, Minus, Times], U64, U64, U8 -> U64
	signed_wrapped = |op, x, y, width| match op {
		Plus => x.plus_wrap(y).bitwise_and(mask(width))
		Minus => x.minus_wrap(y).bitwise_and(mask(width))
		Times => x.times_wrap(y).bitwise_and(mask(width))
	}

	## A signed number of width `from` at width `to`, or nothing if it does
	## not fit.
	signed_resized : U64, U8, U8 -> Try(U64, [Overflow])
	signed_resized = |value, from, to| {
		if to >= from {
			if is_negative(value, from) {
				Ok(value.bitwise_or(mask(to).bitwise_xor(mask(from))))
			} else {
				Ok(value)
			}
		} else {
			kept = value.bitwise_and(mask(to))
			back = if is_negative(kept, to) {
				kept.bitwise_or(mask(from).bitwise_xor(mask(to)))
			} else {
				kept
			}
			if back == value {
				Ok(kept)
			} else {
				Err(Overflow)
			}
		}
	}

	# -- Evaluation ----------------------------------------------------------

	## Run an elaborated term on ordinary values: `env` holds one value per
	## declared free variable, in declaration order (0 or 1 for a truth value).
	eval : Term, List(U64) -> Try(Value, Fault)
	eval = |term, env| run(term, env, [])

	## `eval` inside a `Given`: `frame` holds what each of its definitions came
	## to. A definition is worked out once, and a crash in it is kept and only
	## raised where a `Ref` to it is evaluated, so sharing a term never changes
	## what a guard protects.
	run : Term, List(U64), List(Try(Value, Fault)) -> Try(Value, Fault)
	run = |term, env, frame| match term {
		Lit(_) => Err(Malformed)
		Const(value, width) => Ok(Word(value, width))
		Var(id, width) => match env.get(id) {
			Ok(value) => Ok(Word(value.bitwise_and(mask(width)), width))
			Err(_) => Err(Unbound(id))
		}
		Flag(id) => match env.get(id) {
			Ok(value) => Ok(Bit(value != 0))
			Err(_) => Err(Unbound(id))
		}
		Truth(value) => Ok(Bit(value))
		Arith(op, a, b) => {
			(x, y, width) = words(a, b, env, frame)?
			top = mask(width)
			match op {
				Plus => if x.plus_overflows(y) or x.plus_wrap(y) > top {
					Err(Overflow)
				} else {
					Ok(Word(x + y, width))
				}
				Minus => if x < y {
					Err(Overflow)
				} else {
					Ok(Word(x - y, width))
				}
				Times => if x.times_overflows(y) or x.times_wrap(y) > top {
					Err(Overflow)
				} else {
					Ok(Word(x * y, width))
				}
				Div => if y == 0 {
					Err(DivByZero)
				} else {
					Ok(Word(x // y, width))
				}
				Rem => if y == 0 {
					Err(DivByZero)
				} else {
					Ok(Word(x % y, width))
				}
				PlusWrap => Ok(Word(x.plus_wrap(y).bitwise_and(top), width))
				MinusWrap => Ok(Word(x.minus_wrap(y).bitwise_and(top), width))
				TimesWrap => Ok(Word(x.times_wrap(y).bitwise_and(top), width))
				BitAnd => Ok(Word(x.bitwise_and(y), width))
				BitOr => Ok(Word(x.bitwise_or(y), width))
				BitXor => Ok(Word(x.bitwise_xor(y), width))
			}
		}
		BitNot(a) => {
			(x, width) = word(a, env, frame)?
			Ok(Word(x.bitwise_xor(mask(width)), width))
		}
		Shift(direction, a, count) => {
			(x, width) = word(a, env, frame)?
			by = count % width
			match direction {
				Left => Ok(Word(x.shl_wrap(by).bitwise_and(mask(width)), width))
				Right => Ok(Word(x.shr_wrap(by), width))
			}
		}
		Resize(mode, a, to) => {
			(x, _) = word(a, env, frame)?
			match mode {
				Checked => if x > mask(to) {
					Err(Overflow)
				} else {
					Ok(Word(x, to))
				}
				Wrap => Ok(Word(x.bitwise_and(mask(to)), to))
			}
		}
		Overflows(op, a, b) => {
			(x, y, width) = words(a, b, env, frame)?
			top = mask(width)
			match op {
				Plus => Ok(Bit(x.plus_overflows(y) or x.plus_wrap(y) > top))
				Minus => Ok(Bit(x < y))
				Times => Ok(Bit(x.times_overflows(y) or x.times_wrap(y) > top))
			}
		}
		Compare(op, a, b) => {
			(x, y, _) = words(a, b, env, frame)?
			match op {
				Eq => Ok(Bit(x == y))
				Lt => Ok(Bit(x < y))
				Lte => Ok(Bit(x <= y))
			}
		}
		Signed(op, a, b) => {
			(x, y, width) = words(a, b, env, frame)?
			if signed_overflows(op, x, y, width) {
				Err(Overflow)
			} else {
				Ok(Word(signed_wrapped(op, x, y, width), width))
			}
		}
		SignedOverflows(op, a, b) => {
			(x, y, width) = words(a, b, env, frame)?
			Ok(Bit(signed_overflows(op, x, y, width)))
		}
		SignedCompare(op, a, b) => {
			(x, y, width) = words(a, b, env, frame)?
			# Flipping the sign bit puts the negative numbers below the rest.
			sign = sign_bit(width)
			match op {
				Lt => Ok(Bit(x.bitwise_xor(sign) < y.bitwise_xor(sign)))
				Lte => Ok(Bit(x.bitwise_xor(sign) <= y.bitwise_xor(sign)))
			}
		}
		SignedResize(a, to) => {
			(x, from) = word(a, env, frame)?
			match signed_resized(x, from, to) {
				Ok(value) => Ok(Word(value, to))
				Err(Overflow) => Err(Overflow)
			}
		}
		Not(a) => {
			x = bit(a, env, frame)?
			Ok(Bit(!x))
		}
		All(items) => {
			var $answer = Bool.True
			for item in items {
				if $answer {
					$answer = bit(item, env, frame)?
				}
			}
			Ok(Bit($answer))
		}
		Any(items) => {
			var $answer = Bool.False
			for item in items {
				if !$answer {
					$answer = bit(item, env, frame)?
				}
			}
			Ok(Bit($answer))
		}
		Implies(a, b) => {
			x = bit(a, env, frame)?
			if x {
				y = bit(b, env, frame)?
				Ok(Bit(y))
			} else {
				Ok(Bit(Bool.True))
			}
		}
		Same(a, b) => {
			x = bit(a, env, frame)?
			y = bit(b, env, frame)?
			Ok(Bit(x == y))
		}
		Choose(c, a, b) => {
			x = bit(c, env, frame)?
			if x {
				run(a, env, frame)
			} else {
				run(b, env, frame)
			}
		}
		Select(items, idx) => if items.is_empty() {
			Err(Malformed)
		} else {
			(i, _) = word(idx, env, frame)?
			match items.get(i) {
				Ok(item) => run(item, env, frame)
				Err(_) => Err(OutOfBounds)
			}
		}
		SelectOr(items, idx, fallback) => {
			(i, _) = word(idx, env, frame)?
			match items.get(i) {
				Ok(item) => run(item, env, frame)
				Err(_) => run(fallback, env, frame)
			}
		}
		Update(items, idx, val, slot) => if items.is_empty() or slot >= items.len() {
			Err(Malformed)
		} else {
			(i, _) = word(idx, env, frame)?
			if i < items.len() {
				if i == slot {
					run(val, env, frame)
				} else {
					_ = word(val, env, frame)?
					target = items.get(slot) ?? Lit(0)
					run(target, env, frame)
				}
			} else {
				target = items.get(slot) ?? Lit(0)
				run(target, env, frame)
			}
		}
		ShiftBy(dir, a, count) => {
			(x, width) = word(a, env, frame)?
			(c, _) = word(count, env, frame)?
			by = (c % width.to_u64()).to_u8_wrap()
			top = mask(width)
			out = match dir {
				Left => x.shl_wrap(by).bitwise_and(top)
				Right => x.shr_wrap(by)
				RotateLeft => if by == 0 {
					x
				} else {
					x.shl_wrap(by).bitwise_or(x.shr_wrap(width - by)).bitwise_and(top)
				}
				RotateRight => if by == 0 {
					x
				} else {
					x.shr_wrap(by).bitwise_or(x.shl_wrap(width - by)).bitwise_and(top)
				}
			}
			Ok(Word(out, width))
		}
		Bits(a, lo, hi) => {
			(x, width) = word(a, env, frame)?
			if lo >= hi {
				Err(BadWidth(0))
			} else if hi > width {
				Err(BadWidth(hi))
			} else {
				out_w = hi - lo
				Ok(Word(x.shr_wrap(lo).bitwise_and(mask(out_w)), out_w))
			}
		}
		Concat(hi, lo) => {
			(h, wh) = word(hi, env, frame)?
			(l, wl) = word(lo, env, frame)?
			if wh.to_u16() + wl.to_u16() > 64 {
				Err(BadWidth(wh.plus_wrap(wl)))
			} else {
				Ok(Word(l.bitwise_or(h.shl_wrap(wl)), wh + wl))
			}
		}
		BitCount(op, a) => {
			(x, width) = word(a, env, frame)?
			count = match op {
				Clz => x.count_leading_zero_bits().to_u64() - (64 - width.to_u64())
				Ctz => if x == 0 {
					width.to_u64()
				} else {
					x.count_trailing_zero_bits().to_u64()
				}
				Popcount => x.count_one_bits().to_u64()
			}
			Ok(Word(count, width))
		}
		SignedDiv(op, a, b) => {
			(x, y, width) = words(a, b, env, frame)?
			if y == 0 {
				Err(DivByZero)
			} else if x == sign_bit(width) and y == mask(width) {
				Err(Overflow)
			} else {
				ax = magnitude(x, width)
				ay = magnitude(y, width)
				neg_x = is_negative(x, width)
				neg_y = is_negative(y, width)
				top = mask(width)
				match op {
					Div => {
						uq = ax // ay
						val = if neg_x != neg_y {
							U64.minus_wrap(0, uq).bitwise_and(top)
						} else {
							uq
						}
						Ok(Word(val, width))
					}
					Rem => {
						ur = ax % ay
						val = if neg_x {
							U64.minus_wrap(0, ur).bitwise_and(top)
						} else {
							ur
						}
						Ok(Word(val, width))
					}
				}
			}
		}
		Shared(_, inner) => run(inner, env, frame)
		Given(defs, body) => {
			var $frame = List.with_capacity(defs.len())
			for def in defs {
				$frame = $frame.append(run(def, env, $frame))
			}
			run(body, env, $frame)
		}
		Ref(index) => match frame.get(index) {
			Ok(result) => result
			Err(_) => Err(Malformed)
		}
	}

	## One operator label and its operands. Used by the circuit and concrete
	## evaluation reports so they use the same vocabulary.
	operation : Term -> { name : Str, args : List(Term) }
	operation = |term| match term {
		Lit(_) => { name: "literal", args: [] }
		Const(_, _) => { name: "literal", args: [] }
		Var(_, _) => { name: "variable", args: [] }
		Flag(_) => { name: "flag", args: [] }
		Truth(_) => { name: "truth", args: [] }
		Arith(op, a, b) => { name: arith_name(op), args: [a, b] }
		BitNot(a) => { name: "bit_not", args: [a] }
		Shift(Left, a, _) => { name: "shift_left", args: [a] }
		Shift(Right, a, _) => { name: "shift_right", args: [a] }
		Resize(Checked, a, _) => { name: "resize_checked", args: [a] }
		Resize(Wrap, a, _) => { name: "resize_wrap", args: [a] }
		Overflows(op, a, b) => { name: "${basic_arith_name(op)}_overflows", args: [a, b] }
		Compare(op, a, b) => { name: comparison_name(op), args: [a, b] }
		Signed(op, a, b) => { name: "signed_${basic_arith_name(op)}_checked", args: [a, b] }
		SignedOverflows(op, a, b) => { name: "signed_${basic_arith_name(op)}_overflows", args: [a, b] }
		SignedCompare(Lt, a, b) => { name: "signed_less", args: [a, b] }
		SignedCompare(Lte, a, b) => { name: "signed_less_or_equal", args: [a, b] }
		SignedResize(a, _) => { name: "signed_resize", args: [a] }
		Not(a) => { name: "not", args: [a] }
		All(items) => { name: "all", args: items }
		Any(items) => { name: "any", args: items }
		Implies(a, b) => { name: "implies", args: [a, b] }
		Same(a, b) => { name: "iff", args: [a, b] }
		Choose(c, a, b) => { name: "if", args: [c, a, b] }
		Select(items, idx) => { name: "select", args: [idx].concat(items) }
		SelectOr(items, idx, fallback) => { name: "select_or", args: [idx, fallback].concat(items) }
		Update(items, idx, val, _) => { name: "update", args: [idx, val].concat(items) }
		ShiftBy(Left, a, count) => { name: "shift_left_by", args: [a, count] }
		ShiftBy(Right, a, count) => { name: "shift_right_by", args: [a, count] }
		ShiftBy(RotateLeft, a, count) => { name: "rotate_left_by", args: [a, count] }
		ShiftBy(RotateRight, a, count) => { name: "rotate_right_by", args: [a, count] }
		Bits(a, _, _) => { name: "bits", args: [a] }
		Concat(hi, lo) => { name: "concat", args: [hi, lo] }
		BitCount(Clz, a) => { name: "clz", args: [a] }
		BitCount(Ctz, a) => { name: "ctz", args: [a] }
		BitCount(Popcount, a) => { name: "popcount", args: [a] }
		SignedDiv(Div, a, b) => { name: "signed_divide", args: [a, b] }
		SignedDiv(Rem, a, b) => { name: "signed_remainder", args: [a, b] }
		Shared(_, inner) => { name: "shared", args: [inner] }
		Given(_, body) => { name: "given", args: [body] }
		Ref(_) => { name: "reference", args: [] }
	}

	arith_name = |op| match op {
		Plus => "add"
		Minus => "subtract"
		Times => "multiply"
		Div => "divide"
		Rem => "remainder"
		PlusWrap => "add_wrap"
		MinusWrap => "subtract_wrap"
		TimesWrap => "multiply_wrap"
		BitAnd => "bit_and"
		BitOr => "bit_or"
		BitXor => "bit_xor"
	}

	basic_arith_name : [Plus, Minus, Times] -> Str
	basic_arith_name = |op| match op {
		Plus => "add"
		Minus => "subtract"
		Times => "multiply"
	}

	comparison_name = |op| match op {
		Eq => "equal"
		Lt => "less"
		Lte => "less_or_equal"
	}

	## Width of an elaborated numeric expression, or one for truth values.
	## The caller resolves references using its own concrete or wire frame.
	report_width : Term, (U64 -> U8) -> U8
	report_width = |term, ref_width| match term {
		Const(_, width) => width
		Var(_, width) => width
		Resize(_, _, width) => width
		SignedResize(_, width) => width
		Arith(_, a, _) => report_width(a, ref_width)
		Signed(_, a, _) => report_width(a, ref_width)
		SignedDiv(_, a, _) => report_width(a, ref_width)
		BitNot(a) => report_width(a, ref_width)
		Shift(_, a, _) => report_width(a, ref_width)
		ShiftBy(_, a, _) => report_width(a, ref_width)
		Bits(_, lo, hi) => if hi > lo {
			hi - lo
		} else {
			1
		}
		Concat(hi, lo) => report_width(hi, ref_width) + report_width(lo, ref_width)
		BitCount(_, a) => report_width(a, ref_width)
		Choose(_, a, _) => report_width(a, ref_width)
		Select(items, _) => match items.first() {
			Ok(first) => report_width(first, ref_width)
			Err(_) => 1
		}
		SelectOr(_, _, fallback) => report_width(fallback, ref_width)
		Update(items, _, val, _) => match items.first() {
			Ok(first) => report_width(first, ref_width)
			Err(_) => report_width(val, ref_width)
		}
		Shared(_, inner) => report_width(inner, ref_width)
		Given(defs, body) => {
			var $widths = List.with_capacity(defs.len())
			for def in defs {
				w = report_width(def, |i| $widths.get(i) ?? 0)
				$widths = $widths.append(w)
			}
			report_width(body, |i| $widths.get(i) ?? 0)
		}
		Ref(id) => ref_width(id)
		_ => 1
	}

	EvalNode : {
		id : U64,
		parent : Try(U64, [Root]),
		op_name : Str,
		label : Str,
		width : U8,
		result : Try(Value, Fault),
		fault_origin : Bool,
	}

	## Inspect the concrete evaluation in operand order. An unchosen branch
	## contributes no nodes, even if its arithmetic would fault.
	evaluation : Term, List(U64), List(Str) -> List(EvalNode)
	evaluation = |term, values, names| {
		trace = trace_value(term, values, names, { id: 0, bindings: [] }, Err(Root), { nodes: [], expanded: Set.empty() })
		trace.nodes
	}

	EvalFrame : { id : U64, bindings : List({ term : Term, result : Try(Value, Fault), width : U8 }) }
	EvalTrace : { nodes : List(EvalNode), expanded : Set((U64, U64)) }

	trace_value : Term, List(U64), List(Str), EvalFrame, Try(U64, [Root]), EvalTrace -> EvalTrace
	trace_value = |term, values, names, scope, parent, trace| {
		frame = scope.bindings.map(|binding| binding.result)
		result = run(term, values, frame)
		op = operation(term)
		id = trace.nodes.len()
		label = match term {
			Var(var_id, _) => names.get(var_id) ?? "variable ${(var_id + 1).to_str()}"
			Flag(var_id) => names.get(var_id) ?? "variable ${(var_id + 1).to_str()}"
			Lit(value) => value.to_str()
			Const(value, _) => value.to_str()
			Truth(value) => if value {
				"true"
			} else {
				"false"
			}
			Ref(index) => "definition ${index.to_str()}"
			_ => Str.replace_each(op.name, "_", " ")
		}
		ref_width = |index| match scope.bindings.get(index) {
			Ok(binding) => binding.width
			Err(_) => 0
		}
		width = match result {
			Ok(Word(_, bits)) => bits
			Ok(Bit(_)) => 1
			Err(_) => report_width(term, ref_width)
		}
		row = { id, parent, op_name: op.name, label, width, result, fault_origin: Bool.False }
		started = { ..trace, nodes: trace.nodes.append(row) }
		further = match term {
			Given(defs, body) => {
				var $locals = List.with_capacity(defs.len())
				for def in defs {
					prior = $locals.map(|binding| binding.result)
					bits = report_width(def, |index| ($locals.get(index).map_ok(|binding| binding.width) ?? 0))
					$locals = $locals.append({ term: def, result: run(def, values, prior), width: bits })
				}
				trace_value(body, values, names, { id, bindings: $locals }, Ok(id), started)
			}
			Ref(index) => {
				ref = (scope.id, index)
				if started.expanded.contains(ref) {
					started
				} else {
					match scope.bindings.get(index) {
						Ok(binding) => trace_value(
							binding.term,
							values,
							names,
							{ ..scope, bindings: scope.bindings.take_first(index) },
							Ok(id),
							{ ..started, expanded: started.expanded.insert(ref) },
						)
						Err(_) => started
					}
				}
			}
			Select(items, idx) => if items.is_empty() {
				started
			} else {
				idx_id = started.nodes.len()
				after_idx = trace_value(idx, values, names, scope, Ok(id), started)
				match after_idx.nodes.get(idx_id).map_ok(|node| node.result) {
					Ok(Ok(Word(i, _))) => match items.get(i) {
						Ok(item) => trace_value(item, values, names, scope, Ok(id), after_idx)
						Err(_) => after_idx
					}
					_ => after_idx
				}
			}
			SelectOr(items, idx, fallback) => {
				idx_id = started.nodes.len()
				after_idx = trace_value(idx, values, names, scope, Ok(id), started)
				match after_idx.nodes.get(idx_id).map_ok(|node| node.result) {
					Ok(Ok(Word(i, _))) => match items.get(i) {
						Ok(item) => trace_value(item, values, names, scope, Ok(id), after_idx)
						Err(_) => trace_value(fallback, values, names, scope, Ok(id), after_idx)
					}
					_ => after_idx
				}
			}
			Update(items, idx, val, slot) => if items.is_empty() or slot >= items.len() {
				started
			} else {
				idx_id = started.nodes.len()
				after_idx = trace_value(idx, values, names, scope, Ok(id), started)
				match after_idx.nodes.get(idx_id).map_ok(|node| node.result) {
					Ok(Ok(Word(i, _))) => if i < items.len() {
						val_id = after_idx.nodes.len()
						after_val = trace_value(val, values, names, scope, Ok(id), after_idx)
						match after_val.nodes.get(val_id).map_ok(|node| node.result) {
							Ok(Ok(_)) => if i == slot {
								after_val
							} else {
								match items.get(slot) {
									Ok(item) => trace_value(item, values, names, scope, Ok(id), after_val)
									Err(_) => after_val
								}
							}
							_ => after_val
						}
					} else {
						match items.get(slot) {
							Ok(item) => trace_value(item, values, names, scope, Ok(id), after_idx)
							Err(_) => after_idx
						}
					}
					_ => after_idx
				}
			}
			_ => trace_operands(op.args, term, values, names, scope, id, started)
		}
		match result {
			Ok(_) => further
			Err(fault) => {
				local_fault = match fault {
					Overflow => Bool.True
					DivByZero => Bool.True
					OutOfBounds => Bool.True
					_ => Bool.False
				}
				more = further.nodes.drop_first(id + 1)
				if local_fault and !more.any(|node| node.fault_origin) {
					updated = further.nodes.set(id, { ..row, fault_origin: Bool.True, label: "${label} (${Str.inspect(fault)})" }) ?? further.nodes
					{ ..further, nodes: updated }
				} else {
					further
				}
			}
		}
	}

	trace_operands : List(Term), Term, List(U64), List(Str), EvalFrame, U64, EvalTrace -> EvalTrace
	trace_operands = |operands, term, values, names, scope, parent, trace| {
		# The first operand is the test of an `if` or an implication.
		# `if` has exactly one evaluated branch after the condition.
		var $rest = operands
		var $trace = trace
		while !$rest.is_empty() {
			child = $rest.first() ?? Truth(Bool.False)
			child_id = $trace.nodes.len()
			$trace = trace_value(child, values, names, scope, Ok(parent), $trace)
			$rest = $rest.drop_first(1)
			match $trace.nodes.get(child_id).map_ok(|row| row.result) {
				Ok(Ok(Bit(value))) => {
					match term {
						All(_) => {
							if !value {
								$rest = []
							}
						}
						Any(_) => {
							if value {
								$rest = []
							}
						}
						Implies(_, _) => {
							if !value {
								$rest = []
							}
						}
						Choose(_, _, _) => {
							if $rest.len() == 2 {
								branch = $rest.get(
									if value {
										0
									} else {
										1
									},
								) ?? Truth(Bool.False)
								$rest = [branch]
							}
						}
						_ => {}
					}
				}
				Ok(Err(_)) => {
					$rest = []
				}
				_ => {}
			}
		}
		$trace
	}

	word : Term, List(U64), List(Try(Value, Fault)) -> Try((U64, U8), Fault)
	word = |term, env, frame| match run(term, env, frame)? {
		Word(value, width) => Ok((value, width))
		Bit(_) => Err(Malformed)
	}

	words : Term, Term, List(U64), List(Try(Value, Fault)) -> Try((U64, U64, U8), Fault)
	words = |a, b, env, frame| {
		(x, wx) = word(a, env, frame)?
		(y, wy) = word(b, env, frame)?
		if wx == wy {
			Ok((x, y, wx))
		} else {
			Err(WidthMismatch({ left: wx, right: wy }))
		}
	}

	bit : Term, List(U64), List(Try(Value, Fault)) -> Try(Bool, Fault)
	bit = |term, env, frame| match run(term, env, frame)? {
		Bit(value) => Ok(value)
		Word(_, _) => Err(Malformed)
	}

	## Does the claim hold on these values? `Err(Overflow)` and `Err(DivByZero)`
	## mean the equivalent Roc expression would have crashed.
	holds : Term, List(U64) -> Try(Bool, Fault)
	holds = |term, env| bit(term, env, [])
}

# A literal takes the width of the number it meets.
expect Term.elaborate(Arith(Plus, Var(0, 8), Lit(1))) == Ok(Arith(Plus, Var(0, 8), Const(1, 8)))
expect Term.elaborate(Compare(Lt, Arith(Plus, Lit(1), Lit(2)), Var(0, 16))) == Ok(Compare(Lt, Arith(Plus, Const(1, 16), Const(2, 16)), Var(0, 16)))
expect Term.elaborate(Compare(Lt, Lit(1), Lit(2))) == Ok(Compare(Lt, Const(1, 64), Const(2, 64)))
expect Term.elaborate(Choose(Flag(0), Lit(3), Var(1, 4))) == Ok(Choose(Flag(0), Const(3, 4), Var(1, 4)))

# Ill-formed terms are reported, not guessed at.
expect Term.elaborate(Arith(Plus, Var(0, 8), Lit(256))) == Err(LiteralTooLarge({ literal: 256, width: 8 }))
expect Term.elaborate(Arith(Plus, Var(0, 8), Var(1, 16))) == Err(WidthMismatch({ left: 8, right: 16 }))
expect Term.elaborate(Var(0, 65)) == Err(BadWidth(65))
expect Term.elaborate(Not(Var(0, 8))) == Err(Malformed)

# Checked arithmetic crashes where Roc does; the `Wrap` forms do not.
expect Term.eval(Arith(Plus, Const(250, 8), Const(10, 8)), []) == Err(Overflow)
expect Term.eval(Arith(PlusWrap, Const(250, 8), Const(10, 8)), []) == Ok(Word(4, 8))
expect Term.eval(Arith(Minus, Const(3, 8), Const(4, 8)), []) == Err(Overflow)
expect Term.eval(Arith(MinusWrap, Const(3, 8), Const(4, 8)), []) == Ok(Word(255, 8))
expect Term.eval(Arith(Times, Const(16, 8), Const(16, 8)), []) == Err(Overflow)
expect Term.eval(Arith(TimesWrap, Const(17, 8), Const(16, 8)), []) == Ok(Word(16, 8))
expect Term.eval(Arith(Div, Const(7, 8), Const(0, 8)), []) == Err(DivByZero)
expect Term.eval(Arith(Plus, Const(U64.highest, 64), Const(1, 64)), []) == Err(Overflow)
expect Term.eval(Arith(Times, Const(U64.highest, 64), Const(2, 64)), []) == Err(Overflow)

# Guards stop evaluation, as `and`, `or` and `if` do.
expect Term.holds(Implies(Truth(Bool.False), Compare(Eq, Arith(Div, Const(1, 8), Const(0, 8)), Const(0, 8))), []) == Ok(Bool.True)
expect Term.holds(All([Truth(Bool.False), Compare(Eq, Arith(Minus, Const(0, 8), Const(1, 8)), Const(0, 8))]), []) == Ok(Bool.False)
expect Term.holds(All([Compare(Eq, Arith(Minus, Const(0, 8), Const(1, 8)), Const(0, 8)), Truth(Bool.False)]), []) == Err(Overflow)
expect Term.holds(Any([Truth(Bool.True), Compare(Eq, Arith(Minus, Const(0, 8), Const(1, 8)), Const(0, 8))]), []) == Ok(Bool.True)
expect Term.eval(Choose(Truth(Bool.True), Const(1, 8), Arith(Div, Const(1, 8), Const(0, 8))), []) == Ok(Word(1, 8))

expect {
	division = Arith(Div, Const(1, 8), Const(0, 8))
	guarded = Implies(Truth(Bool.False), Compare(Eq, division, Const(0, 8)))
	rows = Term.evaluation(guarded, [], [])
	rows.map(|row| row.op_name) == ["implies", "truth"] and rows.all(|row| !row.fault_origin)
}

expect {
	division = Arith(Div, Const(1, 8), Const(0, 8))
	claim = Given([division], Compare(Eq, Ref(0), Const(0, 8)))
	rows = Term.evaluation(claim, [], [])
	origins = rows.keep_if(|row| row.fault_origin)
	origins.map(|row| row.op_name) == ["divide"] and (rows.first().map_ok(|row| row.result) == Ok(Err(DivByZero)))
}

expect {
	sum = Arith(Plus, Var(0, 8), Const(1, 8))
	owned = Given([sum], Compare(Eq, Ref(0), Ref(0)))
	rows = Term.evaluation(owned, [5], ["x"])
	rows.keep_if(|row| row.op_name == "add").len() == 1 and rows.keep_if(|row| row.op_name == "reference").len() == 2
}

# 128-bit fingerprint distinguishes distinct terms and keeps lane 0 aligned.
expect {
	a = Arith(Plus, Var(0, 8), Const(1, 8))
	b = Arith(Plus, Var(0, 8), Const(2, 8))
	(a0, _) = Term.fingerprint128(a)
	Term.fingerprint128(a) != Term.fingerprint128(b) and a0 == Term.fingerprint(a)
}

# Sibling `Given` scopes with identically structured `Ref(0)` subtrees never falsely alias,
# while closed `Shared` subtrees deduplicate globally across scopes.
expect {
	shared_closed = Term.shared(Arith(PlusWrap, Var(0, 8), Var(1, 8)))
	s1 = Given([Arith(PlusWrap, Var(0, 8), Const(1, 8))], Arith(PlusWrap, Term.shared(Arith(PlusWrap, Ref(0), Const(10, 8))), shared_closed))
	s2 = Given([Arith(PlusWrap, Var(1, 8), Const(2, 8))], Arith(PlusWrap, Term.shared(Arith(PlusWrap, Ref(0), Const(10, 8))), shared_closed))
	combined = Compare(Eq, s1, s2)
	match Term.elaborate(combined) {
		Ok(Given(defs, Compare(Eq, Arith(PlusWrap, Ref(a), Ref(c1)), Arith(PlusWrap, Ref(b), Ref(c2))))) =>
			defs.len() == 5 and a != b and c1 == c2 and Term.holds(Given(defs, Compare(Eq, Ref(a), Ref(b))), [10, 20]) == Ok(Bool.False)
		_ => Bool.False
	}
}

# Nested `Given` inside `Given` and `Given` inside `Shared` flatten into a single topological `Given`.
expect {
	inner = Given([Arith(PlusWrap, Var(0, 8), Const(3, 8))], Arith(TimesWrap, Ref(0), Const(2, 8)))
	shared_given = Term.shared(inner)
	outer = Given([shared_given], Arith(PlusWrap, Ref(0), Given([Arith(PlusWrap, Var(1, 8), Const(5, 8))], Ref(0))))
	match Term.elaborate(outer) {
		Ok(Given(defs, body)) => {
			nested = defs.any(
				|d| match d {
					Given(_, _) => Bool.True
					_ => Bool.False
				},
			)
			!nested and Term.eval(Given(defs, body), [4, 7]) == Ok(Word((4 + 3) * 2 + (7 + 5), 8))
		}
		_ => Bool.False
	}
}

# `report_width` handles `Given` and new operators cleanly.
expect {
	g = Given([Const(1, 16)], Arith(PlusWrap, Ref(0), Const(2, 16)))
	Term.report_width(g, |_| 1) == 16
		and Term.report_width(Bits(Var(0, 32), 4, 12), |_| 1) == 8
		and Term.report_width(Concat(Var(0, 8), Var(1, 16)), |_| 1) == 24
}

# `Select`, `SelectOr`, `Update`, `ShiftBy`, `Bits`, `Concat`, `BitCount`, and `SignedDiv` evaluation & elaboration.
expect {
	crash_div = Arith(Div, Const(1, 8), Const(0, 8))
	sel = Select([Const(10, 8), crash_div], Const(0, 2))
	sel_oob = Select([Const(10, 8), Const(20, 8)], Const(2, 8))
	sel_or = SelectOr([crash_div, Const(20, 8)], Const(5, 8), Const(99, 8))
	sel_or_empty_crash = SelectOr([], crash_div, Const(99, 8))
	upd = Term.update([Const(10, 8), Const(20, 8)], Const(5, 8), crash_div)
	upd_in = Term.update([Const(10, 8), Const(20, 8)], Const(1, 8), crash_div)
	rows_oob = Term.evaluation(sel_oob, [], [])
	Term.eval(sel, []) == Ok(Word(10, 8))
		and Term.eval(sel_oob, []) == Err(OutOfBounds)
		and Term.eval(sel_or, []) == Ok(Word(99, 8))
		and Term.eval(sel_or_empty_crash, []) == Err(DivByZero)
		and Term.eval(upd.get(0) ?? Const(0, 8), []) == Ok(Word(10, 8))
		and Term.eval(upd_in.get(0) ?? Const(0, 8), []) == Err(DivByZero)
		and Term.elaborate(Select([], Const(0, 8))) == Err(Malformed)
		and Term.elaborate(Concat(Lit(1), Const(2, 8))) == Err(Malformed)
		and Term.elaborate(Concat(Const(1, 32), Const(2, 33))) == Err(BadWidth(65))
		and Term.elaborate(Bits(Const(1, 8), 4, 4)) == Err(BadWidth(0))
		and Term.elaborate(Bits(Const(1, 8), 2, 9)) == Err(BadWidth(9))
		and rows_oob.keep_if(|r| r.fault_origin).map(|r| r.op_name) == ["select"]
}

# Unbound `Ref(0)` stays `Malformed` even if sibling `Shared` terms populate `defs`.
expect Term.elaborate(All([Compare(Eq, Ref(0), Const(1, 8)), Compare(Eq, Term.shared(Var(0, 8)), Const(1, 8))])) == Err(Malformed)

expect {
	Term.eval(ShiftBy(Left, Const(0b1011, 4), Const(5, 8)), []) == Ok(Word(0b0110, 4))
		and Term.eval(ShiftBy(Right, Const(0b1011, 4), Const(5, 8)), []) == Ok(Word(0b0101, 4))
		and Term.eval(ShiftBy(RotateLeft, Const(0b1011, 4), Const(1, 8)), []) == Ok(Word(0b0111, 4))
		and Term.eval(ShiftBy(RotateRight, Const(0b1011, 4), Const(1, 8)), []) == Ok(Word(0b1101, 4))
		and Term.eval(Bits(Const(0b1101_0110, 8), 2, 6), []) == Ok(Word(0b0101, 4))
		and Term.eval(Concat(Const(0xAB, 8), Const(0xCD, 8)), []) == Ok(Word(0xABCD, 16))
		and Term.eval(BitCount(Clz, Const(0, 1)), []) == Ok(Word(1, 1))
		and Term.eval(BitCount(Ctz, Const(0, 8)), []) == Ok(Word(8, 8))
		and Term.eval(BitCount(Popcount, Const(0b1011_0100, 8)), []) == Ok(Word(4, 8))
		and Term.eval(SignedDiv(Div, Const(256 - 7, 8), Const(2, 8)), []) == Ok(Word(256 - 3, 8))
		and Term.eval(SignedDiv(Rem, Const(256 - 7, 8), Const(2, 8)), []) == Ok(Word(256 - 1, 8))
		and Term.eval(SignedDiv(Rem, Const(7, 8), Const(256 - 2, 8)), []) == Ok(Word(1, 8))
		and Term.eval(SignedDiv(Div, Const(128, 8), Const(255, 8)), []) == Err(Overflow)
		and Term.eval(SignedDiv(Rem, Const(128, 8), Const(255, 8)), []) == Err(Overflow)
		and Term.eval(SignedDiv(Div, Const(1, 8), Const(0, 8)), []) == Err(DivByZero)
		and Term.eval(SignedDiv(Div, Const(1, 1), Const(1, 1)), []) == Err(Overflow)
}
