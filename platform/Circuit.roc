## Gates and fixed-width unsigned arithmetic as clauses. Internal.
##
## A wire is a signed DIMACS literal. Variable 1 is fixed true, so `yes` and
## `no` are wires like any other and every gate can be asked of constants.
## Gates fold constants and are remembered by their inputs, so building the same
## gate twice gives the same wire and costs no clauses. A word is a list of
## wires, least significant bit first.
Circuit := [].{

	## Clauses are stored flat, each one ended by a 0.
	Net : {
		clauses : List(I32),
		count : U64,
		next : I32,
		ands : Dict(U64, I32),
		xors : Dict(U64, I32),
		profile : [Untracked, Tracked(Profile)],
	}

	OpCost : { count : U64, clauses : U64 }
	Profile : { attributed : U64, ops : Dict((Str, U8), OpCost) }

	Word : List(I32)

	yes : I32
	yes = 1

	no : I32
	no = -1

	new : {} -> Net
	new = |{}| { clauses: [1, 0], count: 1, next: 2, ands: Dict.empty(), xors: Dict.empty(), profile: Untracked }

	## How many variables the net uses, the constant included.
	variables : Net -> U64
	variables = |net| (net.next - 1).to_u64_wrap()

	fresh : Net -> (Net, I32)
	fresh = |net| {
		{ clauses, count, next, ands, xors, profile } = net
		({ clauses, count, next: next + 1, ands, xors, profile }, next)
	}

	## `width` fresh wires, most significant first in variable order (the
	## solver branches on low variables first, so it settles high bits first),
	## returned as a word.
	input : Net, U64 -> (Net, Word)
	input = |net, width| {
		{ clauses, count, next, ands, xors, profile } = net
		var $bits = List.with_capacity(width)
		var $i = 0
		while $i < width {
			$bits = $bits.append(next + (width - 1 - $i).to_i32_wrap())
			$i = $i + 1
		}
		({ clauses, count, next: next + width.to_i32_wrap(), ands, xors, profile }, $bits)
	}

	## Add a clause as it stands.
	require : Net, List(I32) -> Net
	require = |net, lits| {
		{ clauses, count, next, ands, xors, profile } = net
		{ clauses: clauses.concat(lits).append(0), count: count + 1, next, ands, xors, profile }
	}

	key : I32, I32 -> U64
	key = |a, b| a.to_u32_wrap().to_u64().shl_wrap(32).bitwise_or(b.to_u32_wrap().to_u64())

	and_gate : Net, I32, I32 -> (Net, I32)
	and_gate = |net, a, b| {
		if a == no or b == no or a == -b {
			(net, no)
		} else if a == yes or a == b {
			(net, b)
		} else if b == yes {
			(net, a)
		} else {
			lo = if a < b {
				a
			} else {
				b
			}
			hi = if a < b {
				b
			} else {
				a
			}
			k = key(lo, hi)
			match net.ands.get(k) {
				Ok(out) => (net, out)
				Err(_) => {
					{ clauses, count, next, ands, xors, profile } = net
					added = clauses.append(-lo).append(-hi).append(next).append(0).append(lo).append(-next).append(0).append(hi).append(-next).append(0)
					({ clauses: added, count: count + 3, next: next + 1, ands: ands.insert(k, next), xors, profile }, next)
				}
			}
		}
	}

	or_gate : Net, I32, I32 -> (Net, I32)
	or_gate = |net, a, b| {
		(net1, out) = and_gate(net, -a, -b)
		(net1, -out)
	}

	xor_gate : Net, I32, I32 -> (Net, I32)
	xor_gate = |net, a, b| {
		if a == no {
			(net, b)
		} else if a == yes {
			(net, -b)
		} else if b == no {
			(net, a)
		} else if b == yes {
			(net, -a)
		} else if a == b {
			(net, no)
		} else if a == -b {
			(net, yes)
		} else {
			pa = a.abs()
			pb = b.abs()
			flipped = (a < 0) != (b < 0)
			lo = if pa < pb {
				pa
			} else {
				pb
			}
			hi = if pa < pb {
				pb
			} else {
				pa
			}
			k = key(lo, hi)
			match net.xors.get(k) {
				Ok(out) => (
					net,
					if flipped {
						-out
					} else {
						out
					},
				)
				Err(_) => {
					{ clauses, count, next, ands, xors, profile } = net
					added = clauses.append(-lo).append(-hi).append(-next).append(0).append(lo).append(hi).append(-next).append(0).append(lo).append(-hi).append(next).append(0).append(-lo).append(hi).append(next).append(0)
					(
						{ clauses: added, count: count + 4, next: next + 1, ands, xors: xors.insert(k, next), profile },
						if flipped {
							-next
						} else {
							next
						},
					)
				}
			}
		}
	}

	## `then` when `pick` is true, otherwise `else`.
	mux : Net, I32, I32, I32 -> (Net, I32)
	mux = |net, pick, then, else_| {
		if pick == yes or then == else_ {
			(net, then)
		} else if pick == no {
			(net, else_)
		} else {
			(net1, first) = and_gate(net, pick, then)
			(net2, second) = and_gate(net1, -pick, else_)
			or_gate(net2, first, second)
		}
	}

	and_all : Net, List(I32) -> (Net, I32)
	and_all = |net, wires| {
		var $net = net
		var $out = yes
		for wire in wires {
			(next, out) = and_gate($net, $out, wire)
			$net = next
			$out = out
		}
		($net, $out)
	}

	or_all : Net, List(I32) -> (Net, I32)
	or_all = |net, wires| {
		var $net = net
		var $out = no
		for wire in wires {
			(next, out) = or_gate($net, $out, wire)
			$net = next
			$out = out
		}
		($net, $out)
	}

	# -- Words ---------------------------------------------------------------

	constant : U64, U64 -> Word
	constant = |value, width| {
		var $bits = List.with_capacity(width)
		var $i = 0
		while $i < width {
			set = $i < 64 and value.shr_wrap($i.to_u8_wrap()).bitwise_and(1) == 1
			$bits = $bits.append(
				if set {
					yes
				} else {
					no
				},
			)
			$i = $i + 1
		}
		$bits
	}

	## The value of a word made only of constants.
	known : Word -> Try(U64, [Symbolic])
	known = |word| {
		var $value = 0
		var $weight = 1
		var $fixed = Bool.True
		for wire in word {
			if wire == yes {
				$value = $value.bitwise_or($weight)
			} else if wire != no {
				$fixed = Bool.False
			}
			$weight = $weight.shl_wrap(1)
		}
		if $fixed {
			Ok($value)
		} else {
			Err(Symbolic)
		}
	}

	wire_at : Word, U64 -> I32
	wire_at = |word, index| word.get(index) ?? no

	## Sum of three wires and the carry out of it.
	full_add : Net, I32, I32, I32 -> (Net, I32, I32)
	full_add = |net, a, b, carry| {
		(net1, differ) = xor_gate(net, a, b)
		(net2, sum) = xor_gate(net1, differ, carry)
		(net3, both) = and_gate(net2, a, b)
		(net4, through) = and_gate(net3, differ, carry)
		(net5, out) = or_gate(net4, both, through)
		(net5, sum, out)
	}

	## The low bits of `xs + ys + carry`, and the carry out of the top bit.
	add : Net, Word, Word, I32 -> (Net, Word, I32)
	add = |net, xs, ys, carry_in| {
		var $net = net
		var $carry = carry_in
		var $sum = List.with_capacity(xs.len())
		var $i = 0
		while $i < xs.len() {
			(next, bit, carry) = full_add($net, wire_at(xs, $i), wire_at(ys, $i), $carry)
			$net = next
			$carry = carry
			$sum = $sum.append(bit)
			$i = $i + 1
		}
		($net, $sum, $carry)
	}

	invert : Word -> Word
	invert = |word| word.map(|wire| -wire)

	## The low bits of `xs - ys`, and a wire that is true when `xs >= ys`.
	subtract : Net, Word, Word -> (Net, Word, I32)
	subtract = |net, xs, ys| add(net, xs, invert(ys), yes)

	equal : Net, Word, Word -> (Net, I32)
	equal = |net, xs, ys| {
		var $net = net
		var $same = yes
		var $i = 0
		while $i < xs.len() {
			(net1, differ) = xor_gate($net, wire_at(xs, $i), wire_at(ys, $i))
			(net2, still) = and_gate(net1, $same, -differ)
			$net = net2
			$same = still
			$i = $i + 1
		}
		($net, $same)
	}

	## Unsigned `xs < ys`. From the low bit up: where the bits differ the
	## answer is the bit of `ys`, otherwise it is the answer so far.
	less : Net, Word, Word -> (Net, I32)
	less = |net, xs, ys| {
		var $net = net
		var $lt = no
		var $i = 0
		while $i < xs.len() {
			b = wire_at(ys, $i)
			(net1, differ) = xor_gate($net, wire_at(xs, $i), b)
			(net2, lt) = mux(net1, differ, b, $lt)
			$net = net2
			$lt = lt
			$i = $i + 1
		}
		($net, $lt)
	}

	choose : Net, I32, Word, Word -> (Net, Word)
	choose = |net, pick, xs, ys| {
		var $net = net
		var $out = List.with_capacity(xs.len())
		var $i = 0
		while $i < xs.len() {
			(next, wire) = mux($net, pick, wire_at(xs, $i), wire_at(ys, $i))
			$net = next
			$out = $out.append(wire)
			$i = $i + 1
		}
		($net, $out)
	}

	bitwise : Net, [BitAnd, BitOr, BitXor], Word, Word -> (Net, Word)
	bitwise = |net, op, xs, ys| {
		var $net = net
		var $out = List.with_capacity(xs.len())
		var $i = 0
		while $i < xs.len() {
			a = wire_at(xs, $i)
			b = wire_at(ys, $i)
			(next, wire) = match op {
				BitAnd => and_gate($net, a, b)
				BitOr => or_gate($net, a, b)
				BitXor => xor_gate($net, a, b)
			}
			$net = next
			$out = $out.append(wire)
			$i = $i + 1
		}
		($net, $out)
	}

	## Shift towards the high end, dropping what leaves and filling with zeros.
	shift_left : Word, U64 -> Word
	shift_left = |word, by| List.repeat(no, by).concat(word).take_first(word.len())

	shift_right : Word, U64 -> Word
	shift_right = |word, by| word.drop_first(by).concat(List.repeat(no, U64.min(by, word.len())))

	rotate_left : Word, U64 -> Word
	rotate_left = |word, by| {
		w = word.len()
		if w == 0 {
			word
		} else {
			r = by % w
			if r == 0 {
				word
			} else {
				word.drop_first(w - r).concat(word.take_first(w - r))
			}
		}
	}

	rotate_right : Word, U64 -> Word
	rotate_right = |word, by| {
		w = word.len()
		if w == 0 {
			word
		} else {
			r = by % w
			if r == 0 {
				word
			} else {
				word.drop_first(r).concat(word.take_first(r))
			}
		}
	}

	bits_needed : U64 -> U64
	bits_needed = |n| if n == 0 {
		1
	} else {
		64 - n.count_leading_zero_bits().to_u64()
	}

	## Barrel shifter for variable shift and rotate amounts modulo `xs.len()`.
	shift_by : Net, Word, [Left, Right, RotateLeft, RotateRight], Word -> (Net, Word)
	shift_by = |net, xs, dir, count| {
		width = xs.len()
		if width <= 1 {
			(net, xs)
		} else {
			match known(count) {
				Ok(c) => {
					by = c % width
					shifted = match dir {
						Left => shift_left(xs, by)
						Right => shift_right(xs, by)
						RotateLeft => rotate_left(xs, by)
						RotateRight => rotate_right(xs, by)
					}
					(net, shifted)
				}
				Err(_) => {
					(net1, amt) = if width.bitwise_and(width - 1) == 0 {
						k = width.count_trailing_zero_bits().to_u64()
						var $bits = List.with_capacity(k)
						var $i = 0
						while $i < k {
							$bits = $bits.append(wire_at(count, $i))
							$i = $i + 1
						}
						(net, $bits)
					} else if count.len() < 64 and (1.U64).shl_wrap(count.len().to_u8_wrap()) <= width {
						(net, count)
					} else {
						needed = bits_needed(width)
						w = U64.max(count.len(), needed)
						c_pad = count.concat(List.repeat(no, w - count.len()))
						w_const = constant(width, w)
						(net_d, _, rem, _) = divide(net, c_pad, w_const)
						k = bits_needed(width - 1)
						(net_d, rem.take_first(k))
					}
					var $net = net1
					var $cur = xs
					var $s = 0
					while $s < amt.len() {
						step = (1.U64).shl_wrap($s.to_u8_wrap())
						if step < width {
							shifted = match dir {
								Left => shift_left($cur, step)
								Right => shift_right($cur, step)
								RotateLeft => rotate_left($cur, step)
								RotateRight => rotate_right($cur, step)
							}
							(next, chosen) = choose($net, wire_at(amt, $s), shifted, $cur)
							$net = next
							$cur = chosen
						}
						$s = $s + 1
					}
					($net, $cur)
				}
			}
		}
	}

	reverse_word : Word -> Word
	reverse_word = |word| {
		var $out = List.with_capacity(word.len())
		var $i = word.len()
		while $i > 0 {
			$i = $i - 1
			$out = $out.append(wire_at(word, $i))
		}
		$out
	}

	clz_pow2 : Net, Word, U64 -> (Net, I32, Word)
	clz_pow2 = |net, bits, k| if k == 0 {
		(net, -(wire_at(bits, 0)), [])
	} else {
		half = (1.U64).shl_wrap((k - 1).to_u8_wrap())
		(net1, hi_zero, hi_cnt) = clz_pow2(net, bits.drop_first(half), k - 1)
		(net2, lo_zero, lo_cnt) = clz_pow2(net1, bits.take_first(half), k - 1)
		(net3, all_zero) = and_gate(net2, hi_zero, lo_zero)
		(net4, low_cnt) = choose(net3, hi_zero, lo_cnt, hi_cnt)
		(net4, all_zero, low_cnt.append(hi_zero))
	}

	## Leading zero bits of `xs`, returned at the same width.
	clz : Net, Word -> (Net, Word)
	clz = |net, xs| {
		w = xs.len()
		if w == 0 {
			(net, [])
		} else if w == 1 {
			(net, [-(wire_at(xs, 0))])
		} else {
			var $k = 1.U64
			var $m = 2.U64
			while $m < w {
				$k = $k + 1
				$m = $m * 2
			}
			padded = List.repeat(yes, $m - w).concat(xs)
			(net1, all_zero, cnt) = clz_pow2(net, padded, $k)
			if w == $m {
				var $net = net1
				var $out = List.with_capacity($k)
				for bit in cnt {
					(next, gated) = and_gate($net, -all_zero, bit)
					$net = next
					$out = $out.append(gated)
				}
				($net, $out.append(all_zero).concat(List.repeat(no, w - $k - 1)))
			} else {
				(net1, cnt.concat(List.repeat(no, w - $k)))
			}
		}
	}

	## Trailing zero bits of `xs`, returned at the same width.
	ctz : Net, Word -> (Net, Word)
	ctz = |net, xs| clz(net, reverse_word(xs))

	popcount_tree : Net, Word -> (Net, Word)
	popcount_tree = |net, bits| {
		n = bits.len()
		if n == 0 {
			(net, [])
		} else if n == 1 {
			(net, bits)
		} else if n == 2 {
			(net1, sum) = xor_gate(net, wire_at(bits, 0), wire_at(bits, 1))
			(net2, carry) = and_gate(net1, wire_at(bits, 0), wire_at(bits, 1))
			(net2, [sum, carry])
		} else if n == 3 {
			(net1, sum, carry) = full_add(net, wire_at(bits, 0), wire_at(bits, 1), wire_at(bits, 2))
			(net1, [sum, carry])
		} else {
			mid = n // 2
			(net1, left) = popcount_tree(net, bits.take_first(mid))
			(net2, right) = popcount_tree(net1, bits.drop_first(mid))
			w = U64.max(left.len(), right.len())
			left_pad = left.concat(List.repeat(no, w - left.len()))
			right_pad = right.concat(List.repeat(no, w - right.len()))
			(net3, sum, carry) = add(net2, left_pad, right_pad, no)
			if bits_needed(n) > w {
				(net3, sum.append(carry))
			} else {
				(net3, sum)
			}
		}
	}

	## Number of set bits of `xs`, returned at the same width.
	popcount : Net, Word -> (Net, Word)
	popcount = |net, xs| {
		(net1, cnt) = popcount_tree(net, xs)
		(net1, cnt.concat(List.repeat(no, xs.len() - cnt.len())))
	}

	## Unsigned `idx < len` without truncating either operand when `idx` is
	## narrower or wider than `bits_needed(len)`.
	in_bounds : Net, Word, U64 -> (Net, I32)
	in_bounds = |net, idx, len| if len == 0 {
		(net, no)
	} else if idx.len() < 64 and (1.U64).shl_wrap(idx.len().to_u8_wrap()) <= len {
		(net, yes)
	} else {
		w = U64.max(idx.len(), bits_needed(len))
		idx_pad = idx.concat(List.repeat(no, w - idx.len()))
		less(net, idx_pad, constant(len, w))
	}

	## Binary mux tree over the low bits of `idx`, muxing both value words and
	## defined wires. Assumes `items` is non-empty.
	mux_table : Net, Word, List((Word, I32)) -> (Net, Word, I32)
	mux_table = |net, idx, items| {
		var $net = net
		var $cur = items
		var $bit = 0
		while $cur.len() > 1 {
			sel = wire_at(idx, $bit)
			var $next_level = List.with_capacity(($cur.len() + 1) // 2)
			var $j = 0
			while $j + 1 < $cur.len() {
				(lo_w, lo_d) = $cur.get($j) ?? ([], no)
				(hi_w, hi_d) = $cur.get($j + 1) ?? ([], no)
				(n1, w) = choose($net, sel, hi_w, lo_w)
				(n2, d) = mux(n1, sel, hi_d, lo_d)
				$net = n2
				$next_level = $next_level.append((w, d))
				$j = $j + 2
			}
			if $j < $cur.len() {
				last_item = $cur.get($j) ?? ([], no)
				$next_level = $next_level.append(last_item)
			}
			$cur = $next_level
			$bit = $bit + 1
		}
		(out_w, out_d) = $cur.get(0) ?? ([], no)
		($net, out_w, out_d)
	}

	## The word at a new width, and a wire that is true when no set bit was lost.
	resize : Net, Word, U64 -> (Net, Word, I32)
	resize = |net, word, width| {
		if width >= word.len() {
			(net, word.concat(List.repeat(no, width - word.len())), yes)
		} else {
			(net1, lost) = or_all(net, word.drop_first(width))
			(net1, word.take_first(width), -lost)
		}
	}

	## The low bits of `xs * ys`, and a wire that is true when the product does
	## not fit. Shift and add, putting the operand with fewer active bits on the
	## outer loop and skipping constant-zero multiplier bits.
	multiply : Net, Word, Word -> (Net, Word, I32)
	multiply = |net, xs_in, ys_in| {
		if xs_in.len() != ys_in.len() {
			crash "Circuit.multiply: operand widths differ"
		}
		active_x = xs_in.count_if(|w| w != no)
		active_y = ys_in.count_if(|w| w != no)
		(xs, ys) = if active_x < active_y {
			(ys_in, xs_in)
		} else {
			(xs_in, ys_in)
		}
		width = xs.len()
		# above[k] is true when any of xs[k..] is set.
		var $net = net
		var $above = List.repeat(no, width + 1)
		var $k = width
		while $k > 0 {
			$k = $k - 1
			(next, any) = or_gate($net, wire_at(xs, $k), wire_at($above, $k + 1))
			$net = next
			$above = $above.set($k, any) ?? $above
		}
		var $acc = List.repeat(no, width)
		var $spill = no
		var $i = 0
		while $i < width {
			y = wire_at(ys, $i)
			if y != no {
				var $row = List.with_capacity(width)
				var $j = 0
				while $j < width {
					if $j < $i {
						$row = $row.append(no)
					} else {
						(next, wire) = and_gate($net, wire_at(xs, $j - $i), y)
						$net = next
						$row = $row.append(wire)
					}
					$j = $j + 1
				}
				(net1, sum, carry) = add($net, $acc, $row, no)
				(net2, lost) = and_gate(net1, y, wire_at($above, width - $i))
				(net3, spill1) = or_gate(net2, $spill, carry)
				(net4, spill2) = or_gate(net3, spill1, lost)
				$net = net4
				$acc = sum
				$spill = spill2
			}
			$i = $i + 1
		}
		($net, $acc, $spill)
	}

	# -- Signed words --------------------------------------------------------

	## The wire that says a word is negative as a two's complement number.
	sign : Word -> I32
	sign = |word| if word.is_empty() {
		no
	} else {
		wire_at(word, word.len() - 1)
	}

	## Signed `xs < ys`. Flipping both sign bits puts the negative numbers
	## below the others, and then the order is the unsigned one.
	less_signed : Net, Word, Word -> (Net, I32)
	less_signed = |net, xs, ys| less(net, flip_sign(xs), flip_sign(ys))

	flip_sign : Word -> Word
	flip_sign = |word| if word.is_empty() {
		word
	} else {
		word.take_first(word.len() - 1).append(-sign(word))
	}

	## The signed word at a new width, and a wire that is true when the number
	## still fits. Widening repeats the sign bit. Narrowing fits when every
	## bit dropped equals the sign bit that is left.
	resize_signed : Net, Word, U64 -> (Net, Word, I32)
	resize_signed = |net, word, width| {
		if width >= word.len() {
			(net, word.concat(List.repeat(sign(word), width - word.len())), yes)
		} else {
			kept = word.take_first(width)
			top = sign(kept)
			var $net = net
			var $fits = yes
			for dropped in word.drop_first(width) {
				(net1, differ) = xor_gate($net, dropped, top)
				(net2, still) = and_gate(net1, $fits, -differ)
				$net = net2
				$fits = still
			}
			($net, kept, $fits)
		}
	}

	## Would signed `xs + ys` leave the width? `sum` is their wrapped sum. It
	## does when both have the same sign and the sum has the other one.
	add_overflows_signed : Net, Word, Word, Word -> (Net, I32)
	add_overflows_signed = |net, xs, ys, sum| {
		(net1, x_turned) = xor_gate(net, sign(xs), sign(sum))
		(net2, y_turned) = xor_gate(net1, sign(ys), sign(sum))
		and_gate(net2, x_turned, y_turned)
	}

	## Would signed `xs - ys` leave the width? `difference` is their wrapped
	## difference. It does when the signs differ and the result's is not the
	## sign of `xs`.
	subtract_overflows_signed : Net, Word, Word, Word -> (Net, I32)
	subtract_overflows_signed = |net, xs, ys, difference| {
		(net1, apart) = xor_gate(net, sign(xs), sign(ys))
		(net2, turned) = xor_gate(net1, sign(xs), sign(difference))
		and_gate(net2, apart, turned)
	}

	## The low bits of signed `xs * ys`, and a wire that is true when the
	## product does not fit the width as a signed number. Both are widened to
	## twice the width, where the product is exact, and it fits when every bit
	## from the sign bit of the narrow result upwards is the same.
	multiply_signed : Net, Word, Word -> (Net, Word, I32)
	multiply_signed = |net, xs, ys| {
		width = xs.len()
		(net1, wide_x, _) = resize_signed(net, xs, 2 * width)
		(net2, wide_y, _) = resize_signed(net1, ys, 2 * width)
		(net3, product, _) = multiply(net2, wide_x, wide_y)
		low = product.take_first(width)
		top = sign(low)
		var $net = net3
		var $spill = no
		for above in product.drop_first(width) {
			(net4, differ) = xor_gate($net, above, top)
			(net5, spill) = or_gate(net4, $spill, differ)
			$net = net5
			$spill = spill
		}
		($net, low, $spill)
	}

	## Quotient and remainder of `xs` by `ys`, and a wire that is true when
	## `ys` is not zero. A constant power of two is a shift and a mask. Anything
	## else introduces the quotient and remainder as fresh wires and requires
	## `q * ys + r == xs` and `r < ys` whenever `ys` is not zero; when it is
	## zero they are left free, and the caller must not use them.
	divide : Net, Word, Word -> (Net, Word, Word, I32)
	divide = |net, xs, ys| {
		width = xs.len()
		zero = List.repeat(no, width)
		shift = match known(ys) {
			Ok(0) => Zero
			Ok(d) if d.bitwise_and(d - 1) == 0 => PowerOfTwo(d.count_trailing_zero_bits().to_u64())
			_ => General
		}
		match shift {
			Zero => (net, zero, zero, no)
			PowerOfTwo(by) => (net, shift_right(xs, by), xs.take_first(by).concat(List.repeat(no, width - by)), yes)
			General => {
				(net1, quotient) = input(net, width)
				(net2, remainder) = input(net1, width)
				(net3, product, spill) = multiply(net2, quotient, ys)
				(net4, sum, carry) = add(net3, product, remainder, no)
				(net5, same) = equal(net4, sum, xs)
				(net6, small) = less(net5, remainder, ys)
				(net7, exact) = and_all(net6, [-spill, -carry, same, small])
				(net8, nonzero) = or_all(net7, ys)
				(require(net8, [-nonzero, exact]), quotient, remainder, nonzero)
			}
		}
	}

	## Signed truncating quotient and remainder of `xs` by `ys`, and a wire
	## that is true when `ys != 0` and not `(xs == I_MIN and ys == -1)`.
	divide_signed : Net, Word, Word -> (Net, Word, Word, I32)
	divide_signed = |net, xs, ys| {
		width = xs.len()
		if width == 0 {
			(net, [], [], no)
		} else {
			zero = List.repeat(no, width)
			neg_x = sign(xs)
			neg_y = sign(ys)
			(net1, neg_xs, _) = subtract(net, zero, xs)
			(net2, ax) = choose(net1, neg_x, neg_xs, xs)
			(net3, neg_ys, _) = subtract(net2, zero, ys)
			(net4, ay) = choose(net3, neg_y, neg_ys, ys)
			(net5, uq, ur, nonzero) = divide(net4, ax, ay)
			(net6, neg_q) = xor_gate(net5, neg_x, neg_y)
			(net7, neg_uq, _) = subtract(net6, zero, uq)
			(net8, q) = choose(net7, neg_q, neg_uq, uq)
			(net9, neg_ur, _) = subtract(net8, zero, ur)
			(net10, r) = choose(net9, neg_x, neg_ur, ur)
			i_min = List.repeat(no, width - 1).append(yes)
			neg_one = List.repeat(yes, width)
			(net11, is_min) = equal(net10, xs, i_min)
			(net12, is_neg_one) = equal(net11, ys, neg_one)
			(net13, overflow) = and_gate(net12, is_min, is_neg_one)
			(net14, valid) = and_gate(net13, nonzero, -overflow)
			(net14, q, r, valid)
		}
	}
}

# Constants fold away, and a repeated gate is the same wire.
expect {
	net0 = Circuit.new({})
	(net1, a) = Circuit.fresh(net0)
	(net2, b) = Circuit.fresh(net1)
	(net3, first) = Circuit.and_gate(net2, a, b)
	(net4, second) = Circuit.and_gate(net3, b, a)
	(net5, third) = Circuit.xor_gate(net4, -a, b)
	(net6, fourth) = Circuit.xor_gate(net5, b, a)
	(net7, fifth) = Circuit.and_gate(net6, a, Circuit.yes)
	(net8, sixth) = Circuit.xor_gate(net7, a, Circuit.yes)
	first == second and third == -fourth and fifth == a and sixth == -a and net8.count == 8 and Circuit.variables(net8) == 5
}

# Arithmetic on constant words needs no clauses at all.
expect {
	net0 = Circuit.new({})
	(net1, sum, carry) = Circuit.add(net0, Circuit.constant(200, 8), Circuit.constant(100, 8), Circuit.no)
	(net2, product, spill) = Circuit.multiply(net1, Circuit.constant(13, 8), Circuit.constant(11, 8))
	(net3, wide, lost) = Circuit.multiply(net2, Circuit.constant(16, 8), Circuit.constant(16, 8))
	(net4, quotient, remainder, nonzero) = Circuit.divide(net3, Circuit.constant(77, 8), Circuit.constant(8, 8))
	Circuit.known(sum) == Ok(44) and carry == Circuit.yes
		and Circuit.known(product) == Ok(143) and spill == Circuit.no
		and Circuit.known(wide) == Ok(0) and lost == Circuit.yes
		and Circuit.known(quotient) == Ok(9) and Circuit.known(remainder) == Ok(5) and nonzero == Circuit.yes
		and net4.count == 1
}

expect Circuit.known(Circuit.shift_left(Circuit.constant(0b1011, 4), 1)) == Ok(0b0110)
expect Circuit.known(Circuit.shift_right(Circuit.constant(0b1011, 4), 1)) == Ok(0b0101)
expect Circuit.known(Circuit.shift_right(Circuit.constant(0b1011, 4), 9)) == Ok(0)

# Active-bit operand ordering makes `c * x` and `x * c` generate identical clauses.
expect {
	net0 = Circuit.new({})
	(net1, sym) = Circuit.input(net0, 64)
	c = Circuit.constant(12, 64)
	(n_left, p1, s1) = Circuit.multiply(net1, c, sym)
	(n_right, p2, s2) = Circuit.multiply(net1, sym, c)
	p1 == p2 and s1 == s2 and n_left.count == n_right.count
}

# Bit counting, barrel shifts/rotates, and signed division fold constants cleanly.
expect {
	net0 = Circuit.new({})
	(net1, s1) = Circuit.shift_by(net0, Circuit.constant(0b1011, 4), Left, Circuit.constant(5, 8))
	(net2, s2) = Circuit.shift_by(net1, Circuit.constant(0b1011, 4), RotateLeft, Circuit.constant(1, 8))
	(net3, s3) = Circuit.shift_by(net2, Circuit.constant(0b1011, 4), RotateRight, Circuit.constant(1, 8))
	(net4, c1) = Circuit.clz(net3, Circuit.constant(0b00101, 5))
	(net5, c2) = Circuit.ctz(net4, Circuit.constant(0b01000, 5))
	(net6, c3) = Circuit.popcount(net5, Circuit.constant(0b10110, 5))
	(net7, q, r, v1) = Circuit.divide_signed(net6, Circuit.constant(256 - 7, 8), Circuit.constant(2, 8))
	(net8, _, _, v2) = Circuit.divide_signed(net7, Circuit.constant(128, 8), Circuit.constant(255, 8))
	(net9, ib1) = Circuit.in_bounds(net8, Circuit.constant(3, 2), 4)
	(net10, ib2) = Circuit.in_bounds(net9, Circuit.constant(4, 8), 4)
	Circuit.known(s1) == Ok(0b0110)
		and Circuit.known(s2) == Ok(0b0111)
		and Circuit.known(s3) == Ok(0b1101)
		and Circuit.known(c1) == Ok(2)
		and Circuit.known(c2) == Ok(3)
		and Circuit.known(c3) == Ok(3)
		and Circuit.known(q) == Ok(256 - 3)
		and Circuit.known(r) == Ok(256 - 1)
		and v1 == Circuit.yes
		and v2 == Circuit.no
		and ib1 == Circuit.yes
		and ib2 == Circuit.no
		and net10.count == 1
}
