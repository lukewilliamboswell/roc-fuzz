## Terms to circuits. Internal.
##
## Every term becomes two things: its value (a word or a wire) and a wire
## `defined` that is true exactly when `Term.eval` would return `Ok` rather than
## crash. When `defined` is false the value wires may hold anything, so nothing
## may be concluded from a value without its `defined`. A whole claim holds when
## it is both defined and true: see `holds`.
import Term
import Circuit

Blast := [].{
	Out : [Word(List(I32)), Bit(I32)]

	## What a term is built from: the wires of each declared free variable, by
	## position, and the value and `defined` wire of each definition of the
	## `Given` the term is inside.
	Scope : { inputs : List(List(I32)), frame : List((Out, I32)) }

	## A claim as one wire: true exactly when `Term.holds` is `Ok(True)`.
	## `inputs` gives the wires of each declared free variable, by position.
	holds : Circuit.Net, List(List(I32)), Term -> Try((Circuit.Net, I32), Term.Fault)
	holds = |net, inputs, term| {
		(net1, value, defined) = bit(net, { inputs, frame: [] }, term)?
		(net2, wire) = Circuit.and_gate(net1, defined, value)
		Ok((net2, wire))
	}

	blast : Circuit.Net, Scope, Term -> Try((Circuit.Net, Out, I32), Term.Fault)
	blast = |net, scope, term| {
		before_count = net.count
		before_attributed = match net.profile {
			Tracked(profile) => profile.attributed
			Untracked => 0
		}
		(next, value, defined) = build_term(net, scope, term)?
		match next.profile {
			Tracked(after) => {
				# Children assigned their own clauses while building this term.
				# A cached gate contributes zero when a later operator reuses it.
				clauses = next.count - before_count - (after.attributed - before_attributed)
				op = Term.operation(term)
				if op.args.is_empty() {
					Ok((next, value, defined))
				} else {
					ref_width = |index| match scope.frame.get(index) {
						Ok((Word(wires), _)) => wires.len().to_u8_wrap()
						_ => 1
					}
					width = match value {
						Word(wires) => wires.len().to_u8_wrap()
						Bit(_) => match op.args.first() {
							Ok(first) => Term.report_width(first, ref_width)
							Err(_) => 1
						}
					}
					key = (op.name, width)
					cost = after.ops.get(key) ?? { count: 0, clauses: 0 }
					ops = after.ops.insert(key, { count: cost.count + 1, clauses: cost.clauses + clauses })
					profile = Tracked({ attributed: after.attributed + clauses, ops })
					Ok(({ ..next, profile }, value, defined))
				}
			}
			Untracked => Ok((next, value, defined))
		}
	}

	build_term : Circuit.Net, Scope, Term -> Try((Circuit.Net, Out, I32), Term.Fault)
	build_term = |net, scope, term| match term {
		Lit(_) => Err(Malformed)
		Const(value, width) => Ok((net, Word(Circuit.constant(value, width.to_u64())), Circuit.yes))
		Var(id, width) => match scope.inputs.get(id) {
			Ok(wires) => if wires.len() == width.to_u64() {
				Ok((net, Word(wires), Circuit.yes))
			} else {
				Err(Malformed)
			}
			Err(_) => Err(Unbound(id))
		}
		Flag(id) => match scope.inputs.get(id) {
			Ok([wire]) => Ok((net, Bit(wire), Circuit.yes))
			Ok(_) => Err(Malformed)
			Err(_) => Err(Unbound(id))
		}
		Truth(value) => Ok((
			net,
			Bit(
				if value {
					Circuit.yes
				} else {
					Circuit.no
				},
			),
			Circuit.yes,
		))
		Arith(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			match op {
				Plus => {
					(net2, sum, carry) = Circuit.add(net1, xs, ys, Circuit.no)
					(net3, defined) = Circuit.and_gate(net2, both, -carry)
					Ok((net3, Word(sum), defined))
				}
				PlusWrap => {
					(net2, sum, _) = Circuit.add(net1, xs, ys, Circuit.no)
					Ok((net2, Word(sum), both))
				}
				Minus => {
					(net2, difference, enough) = Circuit.subtract(net1, xs, ys)
					(net3, defined) = Circuit.and_gate(net2, both, enough)
					Ok((net3, Word(difference), defined))
				}
				MinusWrap => {
					(net2, difference, _) = Circuit.subtract(net1, xs, ys)
					Ok((net2, Word(difference), both))
				}
				Times => {
					(net2, product, spill) = Circuit.multiply(net1, xs, ys)
					(net3, defined) = Circuit.and_gate(net2, both, -spill)
					Ok((net3, Word(product), defined))
				}
				TimesWrap => {
					(net2, product, _) = Circuit.multiply(net1, xs, ys)
					Ok((net2, Word(product), both))
				}
				Div => {
					(net2, quotient, _, nonzero) = Circuit.divide(net1, xs, ys)
					(net3, defined) = Circuit.and_gate(net2, both, nonzero)
					Ok((net3, Word(quotient), defined))
				}
				Rem => {
					(net2, _, remainder, nonzero) = Circuit.divide(net1, xs, ys)
					(net3, defined) = Circuit.and_gate(net2, both, nonzero)
					Ok((net3, Word(remainder), defined))
				}
				BitAnd => {
					(net2, out) = Circuit.bitwise(net1, BitAnd, xs, ys)
					Ok((net2, Word(out), both))
				}
				BitOr => {
					(net2, out) = Circuit.bitwise(net1, BitOr, xs, ys)
					Ok((net2, Word(out), both))
				}
				BitXor => {
					(net2, out) = Circuit.bitwise(net1, BitXor, xs, ys)
					Ok((net2, Word(out), both))
				}
			}
		}
		BitNot(a) => {
			(net1, xs, defined) = word(net, scope, a)?
			Ok((net1, Word(Circuit.invert(xs)), defined))
		}
		Shift(direction, a, count) => {
			(net1, xs, defined) = word(net, scope, a)?
			by = count.to_u64() % xs.len()
			match direction {
				Left => Ok((net1, Word(Circuit.shift_left(xs, by)), defined))
				Right => Ok((net1, Word(Circuit.shift_right(xs, by)), defined))
			}
		}
		Resize(mode, a, to) => {
			(net1, xs, inner) = word(net, scope, a)?
			(net2, out, fits) = Circuit.resize(net1, xs, to.to_u64())
			match mode {
				Checked => {
					(net3, defined) = Circuit.and_gate(net2, inner, fits)
					Ok((net3, Word(out), defined))
				}
				Wrap => Ok((net2, Word(out), inner))
			}
		}
		Overflows(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			match op {
				Plus => {
					(net2, _, carry) = Circuit.add(net1, xs, ys, Circuit.no)
					Ok((net2, Bit(carry), both))
				}
				Minus => {
					(net2, _, enough) = Circuit.subtract(net1, xs, ys)
					Ok((net2, Bit(-enough), both))
				}
				Times => {
					(net2, _, spill) = Circuit.multiply(net1, xs, ys)
					Ok((net2, Bit(spill), both))
				}
			}
		}
		Compare(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			match op {
				Eq => {
					(net2, same) = Circuit.equal(net1, xs, ys)
					Ok((net2, Bit(same), both))
				}
				Lt => {
					(net2, below) = Circuit.less(net1, xs, ys)
					Ok((net2, Bit(below), both))
				}
				Lte => {
					(net2, above) = Circuit.less(net1, ys, xs)
					Ok((net2, Bit(-above), both))
				}
			}
		}
		Signed(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			(net2, out, overflow) = signed(net1, op, xs, ys)
			(net3, defined) = Circuit.and_gate(net2, both, -overflow)
			Ok((net3, Word(out), defined))
		}
		SignedOverflows(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			(net2, _, overflow) = signed(net1, op, xs, ys)
			Ok((net2, Bit(overflow), both))
		}
		SignedCompare(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			match op {
				Lt => {
					(net2, below) = Circuit.less_signed(net1, xs, ys)
					Ok((net2, Bit(below), both))
				}
				Lte => {
					(net2, above) = Circuit.less_signed(net1, ys, xs)
					Ok((net2, Bit(-above), both))
				}
			}
		}
		SignedResize(a, to) => {
			(net1, xs, inner) = word(net, scope, a)?
			(net2, out, fits) = Circuit.resize_signed(net1, xs, to.to_u64())
			(net3, defined) = Circuit.and_gate(net2, inner, fits)
			Ok((net3, Word(out), defined))
		}
		Not(a) => {
			(net1, value, defined) = bit(net, scope, a)?
			Ok((net1, Bit(-value), defined))
		}
		All(items) => {
			# In `a and b and c`, `b` runs only when `a` is true. So the whole
			# is defined when `a` is, and either `a` is false or the rest is.
			(net1, values, defineds) = bits(net, scope, items)?
			(net2, value) = Circuit.and_all(net1, values)
			var $net = net2
			var $rest = Circuit.yes
			var $i = values.len()
			while $i > 0 {
				$i = $i - 1
				(net3, onward) = Circuit.or_gate($net, -(values.get($i) ?? Circuit.no), $rest)
				(net4, here) = Circuit.and_gate(net3, defineds.get($i) ?? Circuit.no, onward)
				$net = net4
				$rest = here
			}
			Ok(($net, Bit(value), $rest))
		}
		Any(items) => {
			(net1, values, defineds) = bits(net, scope, items)?
			(net2, value) = Circuit.or_all(net1, values)
			var $net = net2
			var $rest = Circuit.yes
			var $i = values.len()
			while $i > 0 {
				$i = $i - 1
				(net3, onward) = Circuit.or_gate($net, values.get($i) ?? Circuit.no, $rest)
				(net4, here) = Circuit.and_gate(net3, defineds.get($i) ?? Circuit.no, onward)
				$net = net4
				$rest = here
			}
			Ok(($net, Bit(value), $rest))
		}
		Implies(a, b) => {
			(net1, premise, premise_defined) = bit(net, scope, a)?
			(net2, conclusion, conclusion_defined) = bit(net1, scope, b)?
			(net3, value) = Circuit.or_gate(net2, -premise, conclusion)
			(net4, onward) = Circuit.or_gate(net3, -premise, conclusion_defined)
			(net5, defined) = Circuit.and_gate(net4, premise_defined, onward)
			Ok((net5, Bit(value), defined))
		}
		Same(a, b) => {
			(net1, left, left_defined) = bit(net, scope, a)?
			(net2, right, right_defined) = bit(net1, scope, b)?
			(net3, differ) = Circuit.xor_gate(net2, left, right)
			(net4, defined) = Circuit.and_gate(net3, left_defined, right_defined)
			Ok((net4, Bit(-differ), defined))
		}
		Choose(c, a, b) => {
			(net1, pick, pick_defined) = bit(net, scope, c)?
			(net2, then, then_defined) = blast(net1, scope, a)?
			(net3, else_, else_defined) = blast(net2, scope, b)?
			(net4, branch_defined) = Circuit.mux(net3, pick, then_defined, else_defined)
			(net5, defined) = Circuit.and_gate(net4, pick_defined, branch_defined)
			match (then, else_) {
				(Word(xs), Word(ys)) => if xs.len() == ys.len() {
					(net6, out) = Circuit.choose(net5, pick, xs, ys)
					Ok((net6, Word(out), defined))
				} else {
					Err(Malformed)
				}
				(Bit(x), Bit(y)) => {
					(net6, out) = Circuit.mux(net5, pick, x, y)
					Ok((net6, Bit(out), defined))
				}
				_ => Err(Malformed)
			}
		}
		Shared(_, inner) => blast(net, scope, inner)
		Given(defs, body) => {
			# Each definition is built once, whether or not anything reads
			# it. Its `defined` wire travels with it, and only counts where a
			# `Ref` is evaluated.
			var $net = net
			var $frame = List.with_capacity(defs.len())
			for def in defs {
				(next, out, defined) = blast($net, { inputs: scope.inputs, frame: $frame }, def)?
				$net = next
				$frame = $frame.append((out, defined))
			}
			blast($net, { inputs: scope.inputs, frame: $frame }, body)
		}
		Ref(index) => match scope.frame.get(index) {
			Ok((out, defined)) => Ok((net, out, defined))
			Err(_) => Err(Malformed)
		}
		Select(items, idx) => if items.is_empty() {
			Err(Malformed)
		} else {
			(net1, idx_wires, idx_def) = word(net, scope, idx)?
			(net2, item_pairs, _) = uniform_words(net1, scope, items)?
			(net3, in_b) = Circuit.in_bounds(net2, idx_wires, items.len())
			(net4, picked_word, picked_def) = Circuit.mux_table(net3, idx_wires, item_pairs)
			(net5, d1) = Circuit.and_gate(net4, in_b, picked_def)
			(net6, defined) = Circuit.and_gate(net5, idx_def, d1)
			Ok((net6, Word(picked_word), defined))
		}
		SelectOr(items, idx, fallback) => {
			(net1, idx_wires, idx_def) = word(net, scope, idx)?
			(net2, fb_wires, fb_def) = word(net1, scope, fallback)?
			if items.is_empty() {
				(net3, defined) = Circuit.and_gate(net2, idx_def, fb_def)
				Ok((net3, Word(fb_wires), defined))
			} else {
				(net3, item_pairs, item_width) = uniform_words(net2, scope, items)?
				fb_width = fb_wires.len().to_u8_wrap()
				if item_width != fb_width {
					Err(WidthMismatch({ left: item_width, right: fb_width }))
				} else {
					(net4, in_b) = Circuit.in_bounds(net3, idx_wires, items.len())
					(net5, picked_word, picked_def) = Circuit.mux_table(net4, idx_wires, item_pairs)
					(net6, out_word) = Circuit.choose(net5, in_b, picked_word, fb_wires)
					(net7, branch_def) = Circuit.mux(net6, in_b, picked_def, fb_def)
					(net8, defined) = Circuit.and_gate(net7, idx_def, branch_def)
					Ok((net8, Word(out_word), defined))
				}
			}
		}
		Update(items, idx, val, slot) => if items.is_empty() or slot >= items.len() {
			Err(Malformed)
		} else {
			(net1, idx_wires, idx_def) = word(net, scope, idx)?
			(net2, val_wires, val_def) = word(net1, scope, val)?
			item_term = items.get(slot) ?? Lit(0)
			(net3, item_wires, item_def) = word(net2, scope, item_term)?
			if item_wires.len() != val_wires.len() {
				Err(WidthMismatch({ left: item_wires.len().to_u8_wrap(), right: val_wires.len().to_u8_wrap() }))
			} else {
				(net4, in_b) = Circuit.in_bounds(net3, idx_wires, items.len())
				(net5, eq_slot) = if idx_wires.len() < 64 and slot >= (1.U64).shl_wrap(idx_wires.len().to_u8_wrap()) {
					(net4, Circuit.no)
				} else if items.len() == 1 {
					(net4, in_b)
				} else {
					k = U64.min(idx_wires.len(), Circuit.bits_needed(items.len() - 1))
					(net_eq, low_eq) = Circuit.equal(net4, idx_wires.take_first(k), Circuit.constant(slot, k))
					Circuit.and_gate(net_eq, in_b, low_eq)
				}
				(net6, out_wires) = Circuit.choose(net5, eq_slot, val_wires, item_wires)
				(net7, val_ok) = Circuit.or_gate(net6, -in_b, val_def)
				(net8, slot_ok) = Circuit.or_gate(net7, eq_slot, item_def)
				(net9, defined) = Circuit.and_all(net8, [idx_def, val_ok, slot_ok])
				Ok((net9, Word(out_wires), defined))
			}
		}
		ShiftBy(dir, a, count) => {
			(net1, xs, x_def) = word(net, scope, a)?
			(net2, cs, c_def) = word(net1, scope, count)?
			(net3, out) = Circuit.shift_by(net2, xs, dir, cs)
			(net4, defined) = Circuit.and_gate(net3, x_def, c_def)
			Ok((net4, Word(out), defined))
		}
		Bits(a, lo, hi) => if lo >= hi {
			Err(BadWidth(0))
		} else {
			(net1, xs, defined) = word(net, scope, a)?
			if hi.to_u64() > xs.len() {
				Err(BadWidth(hi))
			} else {
				Ok((net1, Word(xs.drop_first(lo.to_u64()).take_first((hi - lo).to_u64())), defined))
			}
		}
		Concat(hi, lo) => {
			(net1, hi_wires, hi_def) = word(net, scope, hi)?
			(net2, lo_wires, lo_def) = word(net1, scope, lo)?
			total = hi_wires.len() + lo_wires.len()
			if total > 64 {
				Err(BadWidth(total.to_u8_wrap()))
			} else {
				(net3, both) = Circuit.and_gate(net2, hi_def, lo_def)
				Ok((net3, Word(lo_wires.concat(hi_wires)), both))
			}
		}
		BitCount(op, a) => {
			(net1, xs, defined) = word(net, scope, a)?
			(net2, out) = match op {
				Clz => Circuit.clz(net1, xs)
				Ctz => Circuit.ctz(net1, xs)
				Popcount => Circuit.popcount(net1, xs)
			}
			Ok((net2, Word(out), defined))
		}
		SignedDiv(op, a, b) => {
			(net1, xs, ys, both) = words(net, scope, a, b)?
			(net2, q, r, valid) = Circuit.divide_signed(net1, xs, ys)
			(net3, defined) = Circuit.and_gate(net2, both, valid)
			out = match op {
				Div => q
				Rem => r
			}
			Ok((net3, Word(out), defined))
		}
	}

	## Expose the SAT literal for a `Flag(id)` variable from blasted `inputs`.
	flag_wire : List(List(I32)), U64 -> Try(I32, Term.Fault)
	flag_wire = |inputs, id| match inputs.get(id) {
		Ok([wire]) => Ok(wire)
		Ok(_) => Err(Malformed)
		Err(_) => Err(Unbound(id))
	}

	uniform_words : Circuit.Net, Scope, List(Term) -> Try((Circuit.Net, List((Circuit.Word, I32)), U8), Term.Fault)
	uniform_words = |net, scope, items| {
		var $net = net
		var $out = List.with_capacity(items.len())
		var $has_width = Bool.False
		var $width = 0.U8
		for item in items {
			(next, wires, defined) = word($net, scope, item)?
			$net = next
			w = wires.len().to_u8_wrap()
			if !$has_width {
				$has_width = Bool.True
				$width = w
			} else if w != $width {
				return Err(WidthMismatch({ left: $width, right: w }))
			}
			$out = $out.append((wires, defined))
		}
		Ok(($net, $out, $width))
	}

	## The wrapped result of a signed operation, and whether the true result
	## leaves the width.
	signed : Circuit.Net, [Plus, Minus, Times], List(I32), List(I32) -> (Circuit.Net, List(I32), I32)
	signed = |net, op, xs, ys| match op {
		Plus => {
			(net1, sum, _) = Circuit.add(net, xs, ys, Circuit.no)
			(net2, overflow) = Circuit.add_overflows_signed(net1, xs, ys, sum)
			(net2, sum, overflow)
		}
		Minus => {
			(net1, difference, _) = Circuit.subtract(net, xs, ys)
			(net2, overflow) = Circuit.subtract_overflows_signed(net1, xs, ys, difference)
			(net2, difference, overflow)
		}
		Times => Circuit.multiply_signed(net, xs, ys)
	}

	word : Circuit.Net, Scope, Term -> Try((Circuit.Net, List(I32), I32), Term.Fault)
	word = |net, scope, term| {
		(net1, out, defined) = blast(net, scope, term)?
		match out {
			Word(wires) => Ok((net1, wires, defined))
			Bit(_) => Err(Malformed)
		}
	}

	## Two numbers of the same width, and whether both are defined.
	words : Circuit.Net, Scope, Term, Term -> Try((Circuit.Net, List(I32), List(I32), I32), Term.Fault)
	words = |net, scope, a, b| {
		(net1, xs, left) = word(net, scope, a)?
		(net2, ys, right) = word(net1, scope, b)?
		if xs.len() == ys.len() {
			(net3, both) = Circuit.and_gate(net2, left, right)
			Ok((net3, xs, ys, both))
		} else {
			Err(WidthMismatch({ left: xs.len().to_u8_wrap(), right: ys.len().to_u8_wrap() }))
		}
	}

	bit : Circuit.Net, Scope, Term -> Try((Circuit.Net, I32, I32), Term.Fault)
	bit = |net, scope, term| {
		(net1, out, defined) = blast(net, scope, term)?
		match out {
			Bit(wire) => Ok((net1, wire, defined))
			Word(_) => Err(Malformed)
		}
	}

	bits : Circuit.Net, Scope, List(Term) -> Try((Circuit.Net, List(I32), List(I32)), Term.Fault)
	bits = |net, scope, items| {
		var $net = net
		var $values = List.with_capacity(items.len())
		var $defineds = List.with_capacity(items.len())
		for item in items {
			(next, value, defined) = bit($net, scope, item)?
			$net = next
			$values = $values.append(value)
			$defineds = $defineds.append(defined)
		}
		Ok(($net, $values, $defineds))
	}
}

# Zero-clause `Bits` and `Concat`.
expect {
	net0 = Circuit.new({})
	(net1, x) = Circuit.input(net0, 8)
	(net2, y) = Circuit.input(net1, 16)
	before = net2.count
	slice = Blast.blast(net2, { inputs: [x, y], frame: [] }, Bits(Var(1, 16), 4, 12))
	joined = Blast.blast(net2, { inputs: [x, y], frame: [] }, Concat(Var(0, 8), Var(1, 16)))
	match (slice, joined) {
		(Ok((ns, Word(sw), ds)), Ok((nj, Word(jw), dj))) =>
			ns.count == before and sw == y.drop_first(4).take_first(8) and ds == Circuit.yes
				and nj.count == before and jw == y.concat(x) and dj == Circuit.yes
		_ => Bool.False
	}
}

# Narrow index `uint(2)` on a 4-element table is unconditionally in bounds,
# and unselected crashing elements do not fault.
expect {
	net0 = Circuit.new({})
	(net1, idx2) = Circuit.input(net0, 2)
	crash_div = Arith(Div, Const(1, 8), Const(0, 8))
	sel_ok = Blast.blast(net1, { inputs: [idx2], frame: [] }, Select([Const(10, 8), Const(20, 8), Const(30, 8), Const(40, 8)], Var(0, 2)))
	sel_const = Blast.blast(net1, { inputs: [idx2], frame: [] }, Select([Const(10, 8), crash_div], Const(0, 2)))
	sel_oob = Blast.blast(net1, { inputs: [idx2], frame: [] }, Select([Const(10, 8), Const(20, 8)], Const(2, 2)))
	match (sel_ok, sel_const, sel_oob) {
		(Ok((_, _, def_ok)), Ok((_, Word(w_c), def_c)), Ok((_, _, def_oob))) =>
			def_ok == Circuit.yes and Circuit.known(w_c) == Ok(10) and def_c == Circuit.yes and def_oob == Circuit.no
		_ => Bool.False
	}
}

# `flag_wire` returns the exact wire of a `Flag` input.
expect {
	net0 = Circuit.new({})
	(_net1, f) = Circuit.fresh(net0)
	Blast.flag_wire([[f]], 0) == Ok(f) and Blast.flag_wire([[f]], 1) == Err(Unbound(1))
}
