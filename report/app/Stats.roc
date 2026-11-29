import Fmt

## Statistics for the inputs view: natural logarithms (the builtins have
## `pow` but no `log`), a least-squares fit of log(metric) on log(size),
## and the fitted exponent in words.
Stats := [].{

	ln2 : F64
	ln2 = 0.6931471805599453

	## The natural logarithm of a positive finite `x`.
	ln : F64 -> F64
	ln = |x| {
		if !(x > 0) or !x.is_finite() {
			return 0
		}
		var $m = x
		var $e = 0.0
		while $m >= 2 {
			$m = $m / 2
			$e = $e + 1
		}
		while $m < 1 {
			$m = $m * 2
			$e = $e - 1
		}
		if $m > 1.4142135623730951 {
			$m = $m / 2
			$e = $e + 1
		}
		s = ($m - 1) / ($m + 1)
		s2 = s * s
		var $term = s
		var $sum = 0.0
		var $k = 1.0
		while $k < 40 {
			$sum = $sum + $term / $k
			$term = $term * s2
			$k = $k + 2
		}
		$e * Stats.ln2 + 2 * $sum
	}

	exp : F64 -> F64
	exp = |l| F64.pow(F64.e, l)

	min : List(F64) -> F64
	min = |xs| xs.fold(F64.highest, |m, x| if (x < m) x else m)

	max : List(F64) -> F64
	max = |xs| xs.fold(F64.lowest, |m, x| if (x > m) x else m)

	## The logs of the powers of ten between two logs.
	decades : F64, F64 -> List(F64)
	decades = |lo, hi| {
		ten = Stats.ln(10)
		var $out = []
		var $d = -2.0
		while $d < 13 {
			l = $d * ten
			if l >= lo and l <= hi {
				$out = $out.append(l)
			}
			$d = $d + 1
		}
		$out
	}

	Fit : { exponent : F64, intercept : F64, r2 : F64, points : U64 }

	## Fit log(y) = k·log(x) + c over the points where both are positive.
	fit : List({ x : F64, y : F64 }) -> Try(Stats.Fit, [TooFew])
	fit = |points| {
		pts = points.keep_if(|p| p.x > 0 and p.y > 0).map(|p| { x: Stats.ln(p.x), y: Stats.ln(p.y) })
		n = pts.len().to_f64()
		if pts.len() < 3 {
			return Err(TooFew)
		}
		sx = pts.fold(0, |a, p| a + p.x)
		sy = pts.fold(0, |a, p| a + p.y)
		sxx = pts.fold(0, |a, p| a + p.x * p.x)
		sxy = pts.fold(0, |a, p| a + p.x * p.y)
		syy = pts.fold(0, |a, p| a + p.y * p.y)
		vx = sxx - sx * sx / n
		vy = syy - sy * sy / n
		cxy = sxy - sx * sy / n
		if vx <= 0 {
			return Err(TooFew)
		}
		k = cxy / vx
		r2 = if (vy <= 0) 1.0 else cxy * cxy / (vx * vy)
		Ok({ exponent: k, intercept: (sy - k * sx) / n, r2, points: pts.len() })
	}

	## What an exponent says about growth, in words.
	growth : F64 -> Str
	growth = |k|
		if k < -0.15 {
			"shrinks as inputs grow"
		} else if k < 0.15 {
			"roughly constant in input size"
		} else if k < 0.85 {
			"sub-linear in input size"
		} else if k < 1.2 {
			"linear in input size"
		} else if k < 1.6 {
			"super-linear in input size (between n·log n and n²)"
		} else if k < 2.4 {
			"quadratic in input size"
		} else {
			"worse than quadratic in input size"
		}

	## The fit of `metric` as one sentence.
	sentence : Str, F64, F64, U64 -> Str
	sentence = |metric, k, r2, points| {
		strength = if (r2 >= 0.8) "a strong fit" else if (r2 >= 0.5) "a moderate fit" else "a weak fit; size explains little of the variation"
		"${metric} grows like size^${Fmt.fixed(k, 2)}: ${Stats.growth(k)} (R² ${Fmt.fixed(r2, 2)}, ${strength}, ${points.to_str()} inputs)."
	}
}

expect (Stats.ln(Stats.exp(3.5)) - 3.5).abs() < 0.000000001

expect (Stats.ln(1000) - 6.907755278982137).abs() < 0.000000001

expect (Stats.ln(0.001) + 6.907755278982137).abs() < 0.000000001

expect {
	pts = [1.0, 10, 100, 1000].map(|x| { x, y: 5 * x * x })
	match Stats.fit(pts) {
		Ok(f) => (f.exponent - 2).abs() < 0.000001 and f.r2 > 0.999999
		Err(_) => False
	}
}

expect Stats.fit([{ x: 1, y: 1 }]) == Err(TooFew)

expect Stats.sentence("ns", 1.04, 0.93, 300) == "ns grows like size^1.04: linear in input size (R² 0.93, a strong fit, 300 inputs)."
