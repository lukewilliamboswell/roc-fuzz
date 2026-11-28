import Profile
import Flame
import Fmt
import Stats

## SVG markup for the report's pictures, built as text. The page imports
## each picture whole (`Html.unsafe_html`), so thousands of boxes cost one
## DOM replacement rather than thousands of engine nodes; pointer reports
## on the wrapper's zone are hit-tested in Roc (`Flame.hit`).
Draw := [].{

	row_h : U64
	row_h = 18

	## A stable small number from a name, to vary shades within a kind.
	shade : Str -> U64
	shade = |s| s.to_utf8().fold(7, |h, b| (h * 31 + b.to_u64()) % 1000003) % 18

	color : Flame.Fn -> Str
	color = |f| {
		v = Draw.shade(f.name)
		match f.kind {
			Roc => "hsl(${(18 + v).to_str()},85%,${(58 + v // 2).to_str()}%)"
			Platform => "hsl(${(205 + v).to_str()},60%,${(66 + v // 2).to_str()}%)"
			Builtin => "hsl(${(120 + v).to_str()},45%,${(62 + v // 2).to_str()}%)"
			Runtime => "hsl(${(265 + v).to_str()},45%,${(70 + v // 2).to_str()}%)"
			Host => "hsl(0,0%,${(70 + v // 2).to_str()}%)"
			Instrumentation => "hsl(175,30%,${(80 + v // 3).to_str()}%)"
			Unknown => "hsl(40,25%,${(64 + v // 2).to_str()}%)"
		}
	}

	px : F64 -> Str
	px = |x| Fmt.fixed(x, 1).replace_each(",", "")

	## The flame graph (an icicle: the root at the top) for laid-out boxes,
	## `width` pixels wide.
	flame : Flame.Tree, List(Flame.Rect), U64 -> Str
	flame = |t, rects, width| Draw.flame_focused(t, rects, width, "")

	## The flame graph with one function (by `Flame.key`) picked out: its
	## boxes outlined, every other box faded. An empty `focus` fades none.
	flame_focused : Flame.Tree, List(Flame.Rect), U64, Str -> Str
	flame_focused = |t, rects, width, focus| {
		w = width.to_f64()
		rows = rects.fold(0, |m, r| if (r.depth > m) r.depth else m) + 1
		h = rows * Draw.row_h
		body = rects.fold(
			"",
			|acc, r| {
				f = Flame.fn_of(t, r.node)
				x = r.x * w
				bw = r.w * w
				y = (r.depth * Draw.row_h).to_str()
				cls = if (focus.is_empty() or r.node == 0) "" else if (Flame.fn_key(f) == focus) " class=\"focus\"" else " class=\"dim\""
				box = "<rect${cls} x=\"${Draw.px(x)}\" y=\"${y}\" width=\"${Draw.px(if (bw > 1) bw - 0.5 else 0.5)}\" height=\"${(Draw.row_h - 1).to_str()}\" fill=\"${Draw.color(f)}\"/>"
				label =
					if bw >= 24 {
						chars = ((bw - 6) / 6.6).round_to_u64_try() ?? 0
						"<text${cls} x=\"${Draw.px(x + 3)}\" y=\"${(r.depth * Draw.row_h + 12).to_str()}\">${Fmt.xml(Fmt.clip(f.name, chars))}</text>"
					} else {
						""
					}
				"${acc}${box}${label}"
			},
		)
		"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"${width.to_str()}\" height=\"${h.to_str()}\" viewBox=\"0 0 ${width.to_str()} ${h.to_str()}\" class=\"flame-svg\">${body}</svg>"
	}

	## A log-log scatter of `points` (size, value) with the fitted line
	## `y = c·x^k` through their means, `width`×`height` pixels.
	scatter : List({ x : F64, y : F64, mark : Bool }), [NoFit, Fitted(F64, F64)], U64, U64, Str, Str -> Str
	scatter = |points, fit, width, height, x_label, y_label| {
		pts = points.keep_if(|p| p.x > 0 and p.y > 0)
		if pts.is_empty() {
			return "<p class=\"muted\">No inputs with a positive size and ${Fmt.xml(y_label)}.</p>"
		}
		lx = pts.map(|p| Stats.ln(p.x))
		ly = pts.map(|p| Stats.ln(p.y))
		x0 = Stats.min(lx) - 0.1
		x1 = Stats.max(lx) + 0.1
		y0 = Stats.min(ly) - 0.1
		y1 = Stats.max(ly) + 0.1
		ml = 56.0
		mb = 34.0
		mt = 10.0
		mr = 12.0
		pw = width.to_f64() - ml - mr
		ph = height.to_f64() - mt - mb
		sx = |l| ml + (l - x0) / (x1 - x0) * pw
		sy = |l| mt + ph - (l - y0) / (y1 - y0) * ph
		dots = List.map2(
			lx,
			ly,
			|a, b| "<circle cx=\"${Draw.px(sx(a))}\" cy=\"${Draw.px(sy(b))}\" r=\"2.5\"/>",
		)
		line = match fit {
			Fitted(k, c) => "<line class=\"fit\" x1=\"${Draw.px(sx(x0))}\" y1=\"${Draw.px(sy(c + k * x0))}\" x2=\"${Draw.px(sx(x1))}\" y2=\"${Draw.px(sy(c + k * x1))}\"/>"
			NoFit => ""
		}
		ticks = |lo, hi, f| Stats.decades(lo, hi).map(f)
		xt = ticks(x0, x1, |l| "<text x=\"${Draw.px(sx(l))}\" y=\"${Draw.px(mt + ph + 16)}\" text-anchor=\"middle\">${Draw.tick(l)}</text><line class=\"grid\" x1=\"${Draw.px(sx(l))}\" y1=\"${Draw.px(mt)}\" x2=\"${Draw.px(sx(l))}\" y2=\"${Draw.px(mt + ph)}\"/>")
		yt = ticks(y0, y1, |l| "<text x=\"${Draw.px(ml - 6)}\" y=\"${Draw.px(sy(l) + 4)}\" text-anchor=\"end\">${Draw.tick(l)}</text><line class=\"grid\" x1=\"${Draw.px(ml)}\" y1=\"${Draw.px(sy(l))}\" x2=\"${Draw.px(ml + pw)}\" y2=\"${Draw.px(sy(l))}\"/>")
		axes = "<rect class=\"frame\" x=\"${Draw.px(ml)}\" y=\"${Draw.px(mt)}\" width=\"${Draw.px(pw)}\" height=\"${Draw.px(ph)}\"/>"
		labels = "<text x=\"${Draw.px(ml + pw / 2)}\" y=\"${Draw.px(height.to_f64() - 4)}\" text-anchor=\"middle\" class=\"axis\">${Fmt.xml(x_label)} (log)</text><text x=\"12\" y=\"${Draw.px(mt + ph / 2)}\" text-anchor=\"middle\" class=\"axis\" transform=\"rotate(-90 12 ${Draw.px(mt + ph / 2)})\">${Fmt.xml(y_label)} (log)</text>"
		"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"${width.to_str()}\" height=\"${height.to_str()}\" viewBox=\"0 0 ${width.to_str()} ${height.to_str()}\" class=\"scatter-svg\">${Str.join_with(xt, "")}${Str.join_with(yt, "")}${axes}<g class=\"dots\">${Str.join_with(dots, "")}</g>${line}${labels}</svg>"
	}

	## A decade tick's label, e.g. `10k`.
	tick : F64 -> Str
	tick = |l| {
		v = Stats.exp(l) * 1.000001
		if v >= 1000000000 {
			"${Fmt.fixed(v / 1000000000, 0)}G"
		} else if v >= 1000000 {
			"${Fmt.fixed(v / 1000000, 0)}M"
		} else if v >= 1000 {
			"${Fmt.fixed(v / 1000, 0)}k"
		} else {
			Fmt.fixed(v, 0)
		}
	}
}

expect {
	svg = Draw.flame(
		{ fns: [{ name: "a<b", mod_name: "m", kind: Roc }], node_fn: [Flame.root_fn, 0], parent: [0, 0], depth: [0, 1], total: [2, 2], self: [0, 2], children: [[1], []], max_depth: 1, grand_total: 2 },
		[{ node: 0, x: 0, w: 1, depth: 0 }, { node: 1, x: 0, w: 0.5, depth: 1 }],
		200,
	)
	svg.contains("a&lt;b") and svg.contains("height=\"36\"") and svg.contains("width=\"99.5\"")
}

expect Draw.color({ name: "x", mod_name: "", kind: Host }).starts_with("hsl(0,0%")
