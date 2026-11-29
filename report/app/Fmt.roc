## Number formatting for the report: fixed decimals, grouped thousands,
## percentages, and units (bytes, nanoseconds, samples).
Fmt := [].{

	## `n` with commas every three digits.
	grouped : U64 -> Str
	grouped = |n| {
		ds = n.to_str().to_utf8()
		len = ds.len()
		var $out = []
		var $i = 0
		for d in ds {
			if $i > 0 and (len - $i) % 3 == 0 {
				$out = $out.append(',')
			}
			$out = $out.append(d)
			$i = $i + 1
		}
		Str.from_utf8_lossy($out)
	}

	## `x` with `places` decimals (0 to 3), rounded half away from zero.
	fixed : F64, U64 -> Str
	fixed = |x, places| {
		if !x.is_finite() {
			return "–"
		}
		scale = if (places == 0) 1.0 else if (places == 1) 10.0 else if (places == 2) 100.0 else 1000.0
		neg = x < 0
		mag = if (neg) -x else x
		n = (mag * scale).round_to_u64_try() ?? 0
		whole = n // (scale.round_to_u64_try() ?? 1)
		frac = n % (scale.round_to_u64_try() ?? 1)
		sign = if (neg and n > 0) "-" else ""
		if places == 0 {
			"${sign}${Fmt.grouped(whole)}"
		} else {
			f = frac.to_str()
			pad = Str.repeat("0", places - Fmt.digits(frac))
			"${sign}${Fmt.grouped(whole)}.${pad}${f}"
		}
	}

	digits : U64 -> U64
	digits = |n| if (n < 10) 1 else 1 + Fmt.digits(n // 10)

	## `part` as a percentage of `whole`, one decimal.
	pct : U64, U64 -> Str
	pct = |part, whole| if (whole == 0) "–" else "${Fmt.fixed(part.to_f64() * 100 / whole.to_f64(), 1)}%"

	## A value in a unit: bytes as KiB/MiB, nanoseconds as µs/ms/s, others
	## grouped.
	unit : F64, Str -> Str
	unit = |x, u|
		if u == "bytes" or u.ends_with("bytes") {
			if x >= 1048576 {
				"${Fmt.fixed(x / 1048576, 1)} MiB"
			} else if x >= 1024 {
				"${Fmt.fixed(x / 1024, 1)} KiB"
			} else {
				"${Fmt.fixed(x, 0)} B"
			}
		} else if u == "ns" {
			if x >= 1000000000 {
				"${Fmt.fixed(x / 1000000000, 2)} s"
			} else if x >= 1000000 {
				"${Fmt.fixed(x / 1000000, 2)} ms"
			} else if x >= 1000 {
				"${Fmt.fixed(x / 1000, 1)} µs"
			} else {
				"${Fmt.fixed(x, 0)} ns"
			}
		} else {
			Fmt.fixed(x, if (Fmt.is_whole(x) or x.abs() >= 100) 0 else 2)
		}

	is_whole : F64 -> Bool
	is_whole = |x| match x.round_to_i64_try() {
		Ok(i) => i.to_f64() == x
		Err(_) => True
	}

	## A count in three significant digits with a k/M/G/T suffix: `296M`,
	## `35.5k`, `7.84k`; below a thousand as is.
	compact : F64 -> Str
	compact = |x| {
		a = x.abs()
		scaled = |v, s| "${Fmt.fixed(v, if (v.abs() < 9.995) 2 else if (v.abs() < 99.95) 1 else 0)}${s}"
		if !x.is_finite() {
			"–"
		} else if a >= 999500000000 {
			scaled(x / 1000000000000, "T")
		} else if a >= 999500000 {
			scaled(x / 1000000000, "G")
		} else if a >= 999500 {
			scaled(x / 1000000, "M")
		} else if a >= 999.5 {
			scaled(x / 1000, "k")
		} else {
			Fmt.fixed(x, if (Fmt.is_whole(x) or a >= 100) 0 else if (a < 10) 2 else 1)
		}
	}

	## A bench metric's value as a headline shows it: time in its unit,
	## bytes in KiB/MiB, counts compact.
	metric_value : F64, Str -> Str
	metric_value = |x, key| {
		u = Fmt.field_unit(key)
		if (u.is_empty()) Fmt.compact(x) else Fmt.unit(x, u)
	}

	## A fraction (0..1) as a percentage, one decimal.
	share : F64 -> Str
	share = |f| if (f.is_finite()) "${Fmt.fixed(f * 100, 1)}%" else "–"

	## The unit a per-input field is measured in, from its name.
	field_unit : Str -> Str
	field_unit = |key|
		if key == "ns" or key.ends_with("_ns") {
			"ns"
		} else if key.ends_with("bytes") or key == "size" {
			"bytes"
		} else {
			""
		}

	## Escape text for XML (SVG) content and attributes.
	xml : Str -> Str
	xml = |s| s.replace_each("&", "&amp;").replace_each("<", "&lt;").replace_each(">", "&gt;").replace_each("\"", "&quot;")

	## An input name as tables show it: its last two path segments
	## (`corpus_x/3a9dd3…`), since inputs of one corpus share the rest.
	short_name : Str -> Str
	short_name = |s| {
		parts = s.split_on("/")
		n = parts.len()
		if n <= 2 s else Str.join_with(parts.drop_first(n - 2), "/")
	}

	## At most `n` bytes of `s`, cut at a character boundary, with an
	## ellipsis when cut.
	clip : Str, U64 -> Str
	clip = |s, n| {
		bytes = s.to_utf8()
		if bytes.len() <= n {
			s
		} else if n < 2 {
			""
		} else {
			var $end = n - 1
			# Back off continuation bytes so the cut is on a boundary.
			while $end > 0 and ((bytes.get($end) ?? 0) >= 0x80 and (bytes.get($end) ?? 0) < 0xC0) {
				$end = $end - 1
			}
			"${Str.from_utf8_lossy(bytes.take_first($end))}…"
		}
	}
}

expect Fmt.grouped(1234567) == "1,234,567"
expect Fmt.grouped(12) == "12"
expect Fmt.fixed(3.14159, 2) == "3.14"
expect Fmt.fixed(0.05, 1) == "0.1"
expect Fmt.fixed(-2.0, 1) == "-2.0"
expect Fmt.fixed(1234.5, 0) == "1,235"
expect Fmt.fixed(1.005, 3) == "1.005"
expect Fmt.pct(1, 3) == "33.3%"
expect Fmt.unit(2048, "bytes") == "2.0 KiB"
expect Fmt.unit(1500000, "ns") == "1.50 ms"
expect [Fmt.compact(295902485), Fmt.compact(35533.5), Fmt.compact(7838), Fmt.compact(942), Fmt.compact(0.25), Fmt.compact(999999)] == ["296M", "35.5k", "7.84k", "942", "0.25", "1.00M"]
expect Fmt.metric_value(35533574, "ns") == "35.53 ms"
expect Fmt.share(0.9978) == "99.8%"
expect Fmt.clip("abcdef", 4) == "abc…"
expect Fmt.clip("abc", 4) == "abc"
expect Fmt.short_name("../host/corpus_q/3a9d") == "corpus_q/3a9d"
expect Fmt.short_name("example/empty") == "example/empty"
expect Fmt.xml("a<b&\"c\"") == "a&lt;b&amp;&quot;c&quot;"
