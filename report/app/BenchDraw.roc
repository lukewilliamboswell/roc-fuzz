import Draw
import Fmt
import Stats

## SVG markup for the bench report's pictures, built as text like `Draw`'s:
## a log-log sparkline, the cost-against-size chart, the histogram of a
## case's runs and a function's share of each case. Colours come from CSS
## classes, so the pictures follow the page's light and dark themes.
BenchDraw := [].{

	px : F64 -> Str
	px = |x| Draw.px(x)

	svg : U64, U64, Str, Str -> Str
	svg = |w, h, cls, body| "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"${w.to_str()}\" height=\"${h.to_str()}\" viewBox=\"0 0 ${w.to_str()} ${h.to_str()}\" class=\"${cls}\">${body}</svg>"

	## A log-log line through (size, cost) points, `cls` naming its tone.
	## Both axes share one scale (an exponent of 2.5 fills the height over
	## the size range), so the slope reads as the exponent; faint guides
	## mark n and n² from the first point.
	spark : List({ x : F64, y : F64 }), Str, U64, U64 -> Str
	spark = |points, cls, width, height| {
		pts = points.keep_if(|p| p.x > 0 and p.y > 0)
		if pts.len() < 2 {
			return BenchDraw.svg(width, height, "spark ${cls}", "<line class=\"base\" x1=\"2\" y1=\"${(height // 2).to_str()}\" x2=\"${(width - 2).to_str()}\" y2=\"${(height // 2).to_str()}\"/>")
		}
		lx = pts.map(|p| Stats.ln(p.x))
		ly = pts.map(|p| Stats.ln(p.y))
		x0 = Stats.min(lx)
		x1 = Stats.max(lx)
		y0 = ly.first() ?? 0
		w = width.to_f64() - 6
		h = height.to_f64() - 6
		span = if (x1 > x0) x1 - x0 else 1
		sx = |l| 3 + (l - x0) / span * w
		sy = |l| (3 + h - (l - y0) / (2.5 * span) * h).max(1).min(height.to_f64() - 1)
		guide = |k| "<line class=\"guide\" x1=\"${BenchDraw.px(sx(x0))}\" y1=\"${BenchDraw.px(sy(y0))}\" x2=\"${BenchDraw.px(sx(x1))}\" y2=\"${BenchDraw.px(sy(y0 + k * span))}\"/>"
		coords = List.map2(lx, ly, |a, b| "${BenchDraw.px(sx(a))},${BenchDraw.px(sy(b))}")
		last_x = sx(lx.last() ?? 0)
		last_y = sy(ly.last() ?? 0)
		BenchDraw.svg(width, height, "spark ${cls}", "<title>log-log: the faint lines are n and n²</title>${guide(1)}${guide(2)}<polyline points=\"${Str.join_with(coords, " ")}\"/><circle cx=\"${BenchDraw.px(last_x)}\" cy=\"${BenchDraw.px(last_y)}\" r=\"2.5\"/>")
	}

	Point : { x : F64, y : F64, lo : F64, hi : F64, label : Str }

	Series : { name : Str, ys : List(F64), cls : Str }

	## `Model` is the host's `fixed + scale * g(n)`, drawn as a curve with
	## its fixed part; `Fitted(k)` a log-log line of slope k.
	Chart : { uid : Str, points : List(BenchDraw.Point), exponent : [NoFit, Fitted(F64), Model({ fixed : F64, scale : F64, shape : Str, power : F64 })], lines : List(BenchDraw.Series), metric : Str, width : U64, height : U64 }

	## g(n) of a named shape (`power` when it has no name).
	shape_at : Str, F64, F64 -> F64
	shape_at = |shape, power, n|
		if shape == "constant" {
			0
		} else if shape == "log n" {
			Stats.ln(n)
		} else if shape == "linear" {
			n
		} else if shape == "n log n" {
			n * Stats.ln(n)
		} else if shape == "quadratic" {
			n * n
		} else if shape == "cubic" {
			n * n * n
		} else {
			Stats.exp(power * Stats.ln(n))
		}

	## Cost against size on log-log axes: a dot per case at its median with
	## a whisker from its fastest to slowest run, the fitted power law
	## dashed, faint n and n² slopes through the smallest case to read the
	## growth against, and optional per-function cost lines.
	cost : BenchDraw.Chart -> Str
	cost = |c| {
		pts = c.points.keep_if(|p| p.x > 0 and p.y > 0)
		if pts.is_empty() {
			return "<p class=\"muted\">No case has a positive size and ${Fmt.xml(c.metric)}.</p>"
		}
		lx = pts.map(|p| Stats.ln(p.x))
		ly = pts.map(|p| Stats.ln(p.y))
		extra = c.lines.fold([], |acc, s| acc.concat(s.ys.keep_if(|y| y > 0).map(Stats.ln)))
		spread = pts.fold([], |acc, p| acc.concat([p.lo, p.hi].keep_if(|v| v > 0).map(Stats.ln)))
		all_y = ly.concat(extra).concat(spread)
		xa = Stats.min(lx)
		xb = Stats.max(lx)
		ya = Stats.min(all_y)
		yb = Stats.max(all_y)
		xpad = if (xb > xa) (xb - xa) * 0.06 else 1.0
		ypad = if (yb > ya) (yb - ya) * 0.08 else 1.0
		x0 = xa - xpad
		x1 = xb + xpad
		y0 = ya - ypad
		y1 = yb + ypad
		ml = 64.0
		mb = 36.0
		mt = 10.0
		mr = 16.0
		pw = c.width.to_f64() - ml - mr
		ph = c.height.to_f64() - mt - mb
		sx = |l| ml + (l - x0) / (x1 - x0) * pw
		sy = |l| mt + ph - (l - y0) / (y1 - y0) * ph
		seg = |cls, xl, yl, xr, yr| "<line class=\"${cls}\" x1=\"${BenchDraw.px(sx(xl))}\" y1=\"${BenchDraw.px(sy(yl))}\" x2=\"${BenchDraw.px(sx(xr))}\" y2=\"${BenchDraw.px(sy(yr))}\"/>"
		first_x = lx.first() ?? 0
		first_y = ly.first() ?? 0
		refs =
			if lx.len() >= 2 {
				ref = |k, name| {
					# The slope through the smallest case, labelled where it leaves the plot.
					end_x = if (first_y + k * (x1 - first_x) > y1) first_x + (y1 - first_y) / k else x1
					end_y = first_y + k * (end_x - first_x)
					"${seg("ref", first_x, first_y, end_x, end_y)}<text class=\"ref-label\" x=\"${BenchDraw.px(sx(end_x) - 4)}\" y=\"${BenchDraw.px(sy(end_y) + 12)}\" text-anchor=\"end\">${name}</text>"
				}
				"${ref(1, "n")}${ref(2, "n²")}"
			} else {
				""
			}
		fit_line = match c.exponent {
			Fitted(k) =>
				if lx.len() >= 2 {
					n = lx.len().to_f64()
					ic = ly.fold(0, |a, v| a + v) / n - k * lx.fold(0, |a, v| a + v) / n
					seg("fit", x0, ic + k * x0, x1, ic + k * x1)
				} else {
					""
				}
			Model(f) => {
				# The curve at 48 sizes across the plot, and the fixed part.
				steps = List.repeat(0.U64, 49).map_with_index(|_, i| i)
				at = |i| x0 + (x1 - x0) * i.to_f64() / 48
				coords = steps.keep_oks(
					|i| {
						v = f.fixed + f.scale * BenchDraw.shape_at(f.shape, f.power, Stats.exp(at(i)))
						if (v > 0) Ok("${BenchDraw.px(sx(at(i)))},${BenchDraw.px(sy(Stats.ln(v)))}") else Err(Missing)
					},
				)
				fixed =
					if f.fixed > 0 {
						fy = Stats.ln(f.fixed)
						"${seg("fixed", x0, fy, x1, fy)}<text class=\"ref-label\" x=\"${BenchDraw.px(ml + 4)}\" y=\"${BenchDraw.px(sy(fy) - 4)}\">fixed</text>"
					} else {
						""
					}
				"<polyline class=\"fit\" points=\"${Str.join_with(coords, " ")}\"/>${fixed}"
			}
			NoFit => ""
		}
		lines = c.lines.map(
			|s| {
				coords = List.map2(lx, s.ys, |a, y| if (y > 0) "${BenchDraw.px(sx(a))},${BenchDraw.px(sy(Stats.ln(y)))}" else "").keep_if(|t| !t.is_empty())
				dots = List.map2(lx, s.ys, |a, y| if (y > 0) "<circle cx=\"${BenchDraw.px(sx(a))}\" cy=\"${BenchDraw.px(sy(Stats.ln(y)))}\" r=\"2.5\"/>" else "")
				"<g class=\"fnline ${s.cls}\"><title>${Fmt.xml(s.name)}</title><polyline points=\"${Str.join_with(coords, " ")}\"/>${Str.join_with(dots, "")}</g>"
			},
		)
		marks = List.map2(
			pts,
			List.map2(lx, ly, |a, b| { a, b }),
			|p, l| {
				lo = if (p.lo > 0) Stats.ln(p.lo) else l.b
				hi = if (p.hi > 0) Stats.ln(p.hi) else l.b
				tip = "${p.label}: median ${Fmt.metric_value(p.y, c.metric)} (fastest ${Fmt.metric_value(p.lo, c.metric)}, slowest ${Fmt.metric_value(p.hi, c.metric)})"
				"<g class=\"case\"><title>${Fmt.xml(tip)}</title>${seg("whisker", l.a, lo, l.a, hi)}<circle cx=\"${BenchDraw.px(sx(l.a))}\" cy=\"${BenchDraw.px(sy(l.b))}\" r=\"4\"/></g>"
			},
		)
		# Size ticks at the cases, dropping labels that would collide.
		xt =
			lx
			.map_with_index(|l, i| { l, label: Fmt.compact((pts.get(i) ?? { x: 0, y: 0, lo: 0, hi: 0, label: "" }).x) })
			.fold(
				{ out: "", last: -1000.0 },
				|acc, t| {
					x = sx(t.l)
					if x - acc.last < 34 {
						acc
					} else {
						{ out: "${acc.out}<text x=\"${BenchDraw.px(x)}\" y=\"${BenchDraw.px(mt + ph + 16)}\" text-anchor=\"middle\">${t.label}</text><line class=\"grid\" x1=\"${BenchDraw.px(x)}\" y1=\"${BenchDraw.px(mt)}\" x2=\"${BenchDraw.px(x)}\" y2=\"${BenchDraw.px(mt + ph)}\"/>", last: x }
					}
				},
			)
		yt = BenchDraw.y_ticks(y0, y1).map(|l| "<text x=\"${BenchDraw.px(ml - 6)}\" y=\"${BenchDraw.px(sy(l) + 4)}\" text-anchor=\"end\">${Fmt.metric_value(Stats.exp(l) * 1.000001, c.metric)}</text><line class=\"grid\" x1=\"${BenchDraw.px(ml)}\" y1=\"${BenchDraw.px(sy(l))}\" x2=\"${BenchDraw.px(ml + pw)}\" y2=\"${BenchDraw.px(sy(l))}\"/>")
		frame = "<rect class=\"frame\" x=\"${BenchDraw.px(ml)}\" y=\"${BenchDraw.px(mt)}\" width=\"${BenchDraw.px(pw)}\" height=\"${BenchDraw.px(ph)}\"/>"
		clip_id = "plot-${Fmt.xml(c.uid)}"
		clip = "<clipPath id=\"${clip_id}\"><rect x=\"${BenchDraw.px(ml)}\" y=\"${BenchDraw.px(mt)}\" width=\"${BenchDraw.px(pw)}\" height=\"${BenchDraw.px(ph)}\"/></clipPath>"
		labels = "<text x=\"${BenchDraw.px(ml + pw / 2)}\" y=\"${BenchDraw.px(c.height.to_f64() - 4)}\" text-anchor=\"middle\" class=\"axis\">size (log)</text>"
		BenchDraw.svg(c.width, c.height, "cost-svg", "${clip}${xt.out}${Str.join_with(yt, "")}${frame}<g clip-path=\"url(#${clip_id})\">${refs}${fit_line}${Str.join_with(lines, "")}</g>${Str.join_with(marks, "")}${labels}")
	}

	## Tick logs for a log axis: decades, or 1-2-5 steps when the range
	## spans less than two decades.
	y_ticks : F64, F64 -> List(F64)
	y_ticks = |lo, hi| {
		decades = Stats.decades(lo, hi)
		if decades.len() >= 3 {
			decades
		} else {
			ten = Stats.ln(10)
			var $out = []
			var $d = -2.0
			while $d < 13 {
				for m in [1.0, 2.0, 5.0] {
					l = $d * ten + Stats.ln(m)
					if l >= lo and l <= hi {
						$out = $out.append(l)
					}
				}
				$d = $d + 1
			}
			$out
		}
	}

	## A histogram of a case's runs from the fastest up to the upper Tukey
	## fence (1.5 IQR above the third quartile), the median marked; runs
	## beyond the fence are piled in a last, shaded bar, so one slow run
	## does not squash the rest into a single bin. With no spread between
	## the quartiles the range ends at the 99th percentile instead.
	histogram : List(F64), F64, F64, U64, U64 -> Str
	histogram = |values, median, mad, width, height| {
		if values.is_empty() {
			return ""
		}
		_ = mad
		sorted = values.sort_with(|a, b| if (a < b) Before else if (a > b) After else Same)
		count = sorted.len()
		lo = sorted.first() ?? 0
		top_v = sorted.last() ?? 0
		q1 = sorted.get(count // 4) ?? lo
		q3 = sorted.get((3 * count) // 4) ?? top_v
		p99 = sorted.get((99 * count) // 100) ?? top_v
		fence = if (q3 > q1) q3 + 1.5 * (q3 - q1) else p99
		hi = fence.min(top_v)
		over = sorted.keep_if(|v| v > hi).len()
		bins = 24
		main_bins = if (over > 0) bins - 2 else bins
		w = width.to_f64()
		h = height.to_f64() - 2
		bin_of = |v| if (hi > lo) (((v - lo) / (hi - lo) * main_bins.to_f64()).floor_to_u64_try() ?? 0).min(main_bins - 1) else main_bins // 2
		counts = sorted.keep_if(|v| v <= hi).fold(List.repeat(0.U64, main_bins), |cs, v| cs.update(bin_of(v), |c| c + 1) ?? cs)
		top = counts.append(over).fold(1, |m, c| if (c > m) c else m).to_f64()
		bw = w / bins.to_f64()
		bar = |cls, i, c| {
			bh = (c.to_f64() / top * h).max(1.5)
			"<rect class=\"${cls}\" x=\"${BenchDraw.px(i.to_f64() * bw + 0.5)}\" y=\"${BenchDraw.px(h - bh + 1)}\" width=\"${BenchDraw.px((bw - 1).max(1))}\" height=\"${BenchDraw.px(bh)}\"/>"
		}
		bars = counts.map_with_index(|c, i| if (c == 0) "" else bar("bin", i, c))
		tail = if (over > 0) "<g><title>${over.to_str()} run${if (over == 1) "" else "s"} beyond the upper fence, up to ${Fmt.compact(top_v)}</title>${bar("bin out", bins - 1, over)}</g>" else ""
		mx = if (hi > lo) (median - lo) / (hi - lo) * (main_bins.to_f64() * bw) else w / 2
		BenchDraw.svg(width, height, "hist-svg", "${Str.join_with(bars, "")}${tail}<line class=\"median\" x1=\"${BenchDraw.px(mx)}\" y1=\"0\" x2=\"${BenchDraw.px(mx)}\" y2=\"${BenchDraw.px(h + 1)}\"/>")
	}

	## A function's share of each case as a strip of bars, smallest size
	## first; the largest case is drawn in the accent.
	shares : List(F64), List(Str), U64, U64 -> Str
	shares = |per_case, labels, width, height| {
		n = per_case.len()
		if n == 0 {
			return ""
		}
		bw = width.to_f64() / n.to_f64()
		h = height.to_f64()
		bars = per_case.map_with_index(
			|s, i| {
				f = if (s.is_finite()) s.max(0).min(1) else 0
				bh = (f * h).max(1)
				cls = if (i + 1 == n) "share last" else "share"
				label = labels.get(i) ?? ""
				"<g><title>${Fmt.xml(label)}: ${Fmt.share(f)}</title><rect class=\"track\" x=\"${BenchDraw.px(i.to_f64() * bw)}\" y=\"0\" width=\"${BenchDraw.px((bw - 2).max(1))}\" height=\"${BenchDraw.px(h)}\"/><rect class=\"${cls}\" x=\"${BenchDraw.px(i.to_f64() * bw)}\" y=\"${BenchDraw.px(h - bh)}\" width=\"${BenchDraw.px((bw - 2).max(1))}\" height=\"${BenchDraw.px(bh)}\"/></g>"
			},
		)
		BenchDraw.svg(width, height, "share-svg", Str.join_with(bars, ""))
	}
}

expect {
	s = BenchDraw.spark([{ x: 1, y: 1 }, { x: 10, y: 100 }], "bad", 100, 20)
	s.contains("polyline") and s.contains("spark bad")
}

expect {
	h = BenchDraw.histogram([1, 1, 1, 1, 2, 2, 2, 10], 1.5, 0.5, 48, 20)
	h.contains("bin out") and h.contains("median")
}

expect BenchDraw.histogram([], 0, 0, 48, 20) == ""

expect {
	c = BenchDraw.cost({ uid: "test", points: [{ x: 64, y: 100, lo: 90, hi: 120, label: "a" }, { x: 256, y: 1600, lo: 1500, hi: 1700, label: "b" }], exponent: Fitted(2), lines: [], metric: "instructions", width: 600, height: 300 })
	c.contains("class=\"fit\"") and c.contains("n²") and c.contains("a: median 100") and c.contains("url(#plot-test)")
}

expect BenchDraw.shares([0.5, 1], ["a", "b"], 20, 10).contains("share last")

## The host's model is a curve with its fixed part marked.
expect {
	c = BenchDraw.cost({ uid: "test", points: [{ x: 64, y: 164, lo: 160, hi: 170, label: "a" }, { x: 256, y: 356, lo: 350, hi: 360, label: "b" }], exponent: Model({ fixed: 100, scale: 1, shape: "linear", power: 1 }), lines: [], metric: "instructions", width: 600, height: 300 })
	c.contains("<polyline class=\"fit\"") and c.contains("class=\"fixed\"") and c.contains(">fixed</text>")
}

expect BenchDraw.shape_at("quadratic", 0, 3) == 9 and BenchDraw.shape_at("linear", 0, 3) == 3
