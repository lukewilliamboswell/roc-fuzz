## A small JSON reader over bytes, for documents too large or too open to
## decode into one fixed record type: the profile model has maps with
## open-ended keys (`profiles`) and records with open-ended numeric fields
## (`inputs`). Each reader takes the source and a position and answers the
## value with the position after it. A container reader folds its items or
## fields into a state the caller chooses, so nothing builds a generic tree.
Scan := [].{

	Problem : [Bad(U64, Str)]

	## The number of bytes of whitespace starting at `at`, skipped.
	ws : List(U8), U64 -> U64
	ws = |src, at| {
		var $i = at
		n = src.len()
		while $i < n {
			b = src.get($i) ?? 0
			if b == ' ' or b == '\n' or b == '\r' or b == '\t' {
				$i = $i + 1
			} else {
				return $i
			}
		}
		$i
	}

	## The next non-space byte, or 0 at the end.
	peek : List(U8), U64 -> U8
	peek = |src, at| src.get(Scan.ws(src, at)) ?? 0

	## Expect `byte` after whitespace and step past it.
	byte : List(U8), U64, U8 -> Try(U64, Problem)
	byte = |src, at, wanted| {
		i = Scan.ws(src, at)
		if wanted == (src.get(i) ?? 0) {
			Ok(i + 1)
		} else {
			Err(Bad(i, "expected '${Str.from_utf8_lossy([wanted])}'"))
		}
	}

	hex : U8 -> U32
	hex = |b|
		if b >= '0' and b <= '9' {
			(b - '0').to_u32()
		} else if b >= 'a' and b <= 'f' {
			(b - 'a' + 10).to_u32()
		} else if b >= 'A' and b <= 'F' {
			(b - 'A' + 10).to_u32()
		} else {
			0
		}

	## Append the UTF-8 encoding of a code point.
	utf8 : List(U8), U32 -> List(U8)
	utf8 = |out, cp|
		if cp < 0x80 {
			out.append(cp.to_u8_wrap())
		} else if cp < 0x800 {
			out.append((0xC0 + (cp // 64)).to_u8_wrap()).append((0x80 + (cp % 64)).to_u8_wrap())
		} else if cp < 0x10000 {
			out.append((0xE0 + (cp // 4096)).to_u8_wrap()).append((0x80 + ((cp // 64) % 64)).to_u8_wrap()).append((0x80 + (cp % 64)).to_u8_wrap())
		} else {
			out.append((0xF0 + (cp // 262144)).to_u8_wrap()).append((0x80 + ((cp // 4096) % 64)).to_u8_wrap()).append((0x80 + ((cp // 64) % 64)).to_u8_wrap()).append((0x80 + (cp % 64)).to_u8_wrap())
		}

	## A string. A string without escapes is one sublist; escapes are
	## decoded, `\u` pairs included.
	str : List(U8), U64 -> Try({ value : Str, at : U64 }, Problem)
	str = |src, at| {
		start = Scan.byte(src, at, '"')?
		n = src.len()
		var $i = start
		var $out = []
		var $plain = True
		while $i < n {
			b = src.get($i) ?? 0
			if b == '"' {
				bytes = if ($plain) src.sublist({ start, len: $i - start }) else $out
				return Ok({ value: Str.from_utf8_lossy(bytes), at: $i + 1 })
			} else if b == '\\' {
				if $plain {
					$out = src.sublist({ start, len: $i - start })
					$plain = False
				}
				e = src.get($i + 1) ?? 0
				if e == 'u' {
					cp = Scan.hex4(src, $i + 2)
					if cp >= 0xD800 and cp < 0xDC00 and (src.get($i + 6) ?? 0) == '\\' and (src.get($i + 7) ?? 0) == 'u' {
						lo = Scan.hex4(src, $i + 8)
						$out = Scan.utf8($out, 0x10000 + (cp - 0xD800) * 1024 + (lo - 0xDC00))
						$i = $i + 12
					} else {
						$out = Scan.utf8($out, cp)
						$i = $i + 6
					}
				} else {
					c = if e == 'n' {
						'\n'
					} else if e == 't' {
						'\t'
					} else if e == 'r' {
						'\r'
					} else if e == 'b' {
						8
					} else if e == 'f' {
						12
					} else {
						e
					}
					$out = $out.append(c)
					$i = $i + 2
				}
			} else {
				if !$plain {
					$out = $out.append(b)
				}
				$i = $i + 1
			}
		}
		Err(Bad(start, "unterminated string"))
	}

	hex4 : List(U8), U64 -> U32
	hex4 = |src, at| ((Scan.hex(src.get(at) ?? 0) * 16 + Scan.hex(src.get(at + 1) ?? 0)) * 16 + Scan.hex(src.get(at + 2) ?? 0)) * 16 + Scan.hex(src.get(at + 3) ?? 0)

	is_num_byte : U8 -> Bool
	is_num_byte = |b| (b >= '0' and b <= '9') or b == '-' or b == '+' or b == '.' or b == 'e' or b == 'E'

	## The extent of a number token: its start and end.
	number_span : List(U8), U64 -> Try({ start : U64, end : U64 }, Problem)
	number_span = |src, at| {
		start = Scan.ws(src, at)
		var $i = start
		n = src.len()
		while $i < n and Scan.is_num_byte(src.get($i) ?? 0) {
			$i = $i + 1
		}
		if $i == start {
			Err(Bad(start, "expected a number"))
		} else {
			Ok({ start, end: $i })
		}
	}

	## A number as F64. Plain integers are read digit by digit; anything
	## with a fraction or exponent goes through `F64.from_str`.
	num : List(U8), U64 -> Try({ value : F64, at : U64 }, Problem)
	num = |src, at| {
		{ start, end } = Scan.number_span(src, at)?
		var $i = start
		var $neg = False
		if (src.get(start) ?? 0) == 45 {
			$neg = True
			$i = $i + 1
		}
		var $acc = 0.U64
		var $simple = True
		while $i < end {
			b = src.get($i) ?? 0
			if b >= '0' and b <= '9' {
				$acc = $acc * 10 + (b - '0').to_u64()
			} else {
				$simple = False
			}
			$i = $i + 1
		}
		if $simple {
			v = $acc.to_f64()
			Ok({ value: if ($neg) -v else v, at: end })
		} else {
			text = Str.from_utf8_lossy(src.sublist({ start, len: end - start }))
			match F64.from_str(text) {
				Ok(v) => Ok({ value: v, at: end })
				Err(_) => Err(Bad(start, "bad number ${text}"))
			}
		}
	}

	## A non-negative integer (stack and frame indices, weights). A
	## fraction is truncated; a sign is refused.
	uint : List(U8), U64 -> Try({ value : U64, at : U64 }, Problem)
	uint = |src, at| {
		start = Scan.ws(src, at)
		n = src.len()
		var $i = start
		var $acc = 0.U64
		while $i < n {
			b = src.get($i) ?? 0
			if b >= '0' and b <= '9' {
				$acc = $acc * 10 + (b - '0').to_u64()
				$i = $i + 1
			} else {
				break
			}
		}
		if $i == start {
			Err(Bad(start, "expected an unsigned integer"))
		} else {
			# A fraction or exponent of a weight is not expected; skip it.
			{ end, .. } = Scan.number_span(src, $i) ?? { start: $i, end: $i }
			Ok({ value: $acc, at: end })
		}
	}

	## `true` or `false`.
	bool : List(U8), U64 -> Try({ value : Bool, at : U64 }, Problem)
	bool = |src, at| {
		i = Scan.ws(src, at)
		if Scan.peek(src, i) == 't' {
			Ok({ value: True, at: i + 4 })
		} else if Scan.peek(src, i) == 'f' {
			Ok({ value: False, at: i + 5 })
		} else {
			Err(Bad(i, "expected a boolean"))
		}
	}

	## The position after any value, which is not decoded.
	skip : List(U8), U64 -> Try(U64, Problem)
	skip = |src, at| {
		i = Scan.ws(src, at)
		b = src.get(i) ?? 0
		if b == '"' {
			Ok(Scan.str(src, i)?.at)
		} else if b == '{' {
			Ok(Scan.object(src, i, {}, |s, _, src2, at2| Ok({ value: s, at: Scan.skip(src2, at2)? }))?.at)
		} else if b == '[' {
			Ok(Scan.array(src, i, {}, |s, src2, at2| Ok({ value: s, at: Scan.skip(src2, at2)? }))?.at)
		} else if b == 't' {
			Ok(i + 4)
		} else if b == 'f' {
			Ok(i + 5)
		} else if b == 'n' {
			Ok(i + 4)
		} else {
			Ok(Scan.number_span(src, i)?.end)
		}
	}

	## The source text of a scalar value: a string's contents, or a
	## number's or literal's spelling. A container is skipped and shown as
	## `…`.
	raw : List(U8), U64 -> Try({ value : Str, at : U64 }, Problem)
	raw = |src, at| {
		i = Scan.ws(src, at)
		b = src.get(i) ?? 0
		if b == '"' {
			Scan.str(src, i)
		} else if b == '{' or b == '[' {
			Ok({ value: "…", at: Scan.skip(src, i)? })
		} else {
			end = Scan.skip(src, i)?
			Ok({ value: Str.from_utf8_lossy(src.sublist({ start: i, len: end - i })), at: end })
		}
	}

	## `null`, if it comes next.
	is_null : List(U8), U64 -> Bool
	is_null = |src, at| Scan.peek(src, at) == 'n'

	## Fold the items of an array into `init`; `item` reads one item.
	array : List(U8), U64, s, (s, List(U8), U64 -> Try({ value : s, at : U64 }, Problem)) -> Try({ value : s, at : U64 }, Problem)
	array = |src, at, init, item| {
		var $i = Scan.byte(src, at, '[')?
		var $state = init
		if Scan.peek(src, $i) == ']' {
			return Ok({ value: $state, at: Scan.ws(src, $i) + 1 })
		}
		while True {
			r = item($state, src, $i)?
			$state = r.value
			j = Scan.ws(src, r.at)
			b = src.get(j) ?? 0
			if b == ',' {
				$i = j + 1
			} else if b == ']' {
				return Ok({ value: $state, at: j + 1 })
			} else {
				return Err(Bad(j, "expected ',' or ']'"))
			}
		}
	}

	## Fold the fields of an object into `init`; `field` reads the value of
	## the named field.
	object : List(U8), U64, s, (s, Str, List(U8), U64 -> Try({ value : s, at : U64 }, Problem)) -> Try({ value : s, at : U64 }, Problem)
	object = |src, at, init, field| {
		var $i = Scan.byte(src, at, '{')?
		var $state = init
		if Scan.peek(src, $i) == '}' {
			return Ok({ value: $state, at: Scan.ws(src, $i) + 1 })
		}
		while True {
			k = Scan.str(src, $i)?
			after_colon = Scan.byte(src, k.at, ':')?
			r = field($state, k.value, src, after_colon)?
			$state = r.value
			j = Scan.ws(src, r.at)
			b = src.get(j) ?? 0
			if b == ',' {
				$i = j + 1
			} else if b == '}' {
				return Ok({ value: $state, at: j + 1 })
			} else {
				return Err(Bad(j, "expected ',' or '}'"))
			}
		}
	}

	## An array of unsigned integers.
	uints : List(U8), U64 -> Try({ value : List(U64), at : U64 }, Problem)
	uints = |src, at| Scan.array(src, at, [], |xs, s, i| Scan.uint(s, i).map_ok(|r| { value: xs.append(r.value), at: r.at }))

	## An array of strings.
	strs : List(U8), U64 -> Try({ value : List(Str), at : U64 }, Problem)
	strs = |src, at| Scan.array(src, at, [], |xs, s, i| Scan.str(s, i).map_ok(|r| { value: xs.append(r.value), at: r.at }))
}

expect Scan.uints("[1, 2 ,30]".to_utf8(), 0) == Ok({ value: [1, 2, 30], at: 10 })

expect Scan.strs("[\"a\\\"b\", \"\\u00e9\", \"\"]".to_utf8(), 0).map_ok(|r| r.value) == Ok(["a\"b", "é", ""])

expect Scan.num(" -12".to_utf8(), 0).map_ok(|r| r.value) == Ok(-12.0)

expect Scan.num("6.5e-1".to_utf8(), 0).map_ok(|r| r.value) == Ok(0.65)

expect Scan.skip("{\"a\": [1, {\"b\": null}], \"c\": true} x".to_utf8(), 0) == Ok(34)

expect {
	sum = Scan.object(
		"{\"x\": 3, \"skip\": [1,2], \"y\": 4}".to_utf8(),
		0,
		0.U64,
		|acc, key, s, i| if (key == "skip") Scan.skip(s, i).map_ok(|at| { value: acc, at }) else Scan.uint(s, i).map_ok(|r| { value: acc + r.value, at: r.at }),
	)
	sum.map_ok(|r| r.value) == Ok(7)
}

expect Scan.uints("[1, 2".to_utf8(), 0).is_err()
