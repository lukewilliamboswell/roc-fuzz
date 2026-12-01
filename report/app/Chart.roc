import pf.Engine exposing [Elem, Signal]
import pf.Html
import Draw
import Fmt
import Stats
import Decode

Chart := [].{
	Scale : [Linear, Log10, NormalizedPerX]
	Point : { x : F64, y : F64, label : Str, id : Str, series : U64 }
	Hit : { id : Str, label : Str, x : U64, y : U64, half_x : U64, half_y : U64 }
	Layout : { svg : Str, hits : List(Chart.Hit) }
	Style : [Dots, Lines, Bars]

	point : Decode.Row, Str, Str, Str, Str, U64 -> List(Chart.Point)
	point = |row, x, y, id, label, series| match (Decode.number(row, x), Decode.number(row, y)) {
		(Ok(a), Ok(b)) => [{ x: a, y: b, id: Decode.text(row, id), label: Decode.text(row, label), series }]
		_ => []
	}

	scale : Chart.Point, Chart.Scale -> List(Chart.Point)
	scale = |p, style| match style {
		Linear => [p]
		Log10 => if p.x > 0 and p.y > 0 [{ ..p, x: Stats.ln(p.x) / Stats.ln(10), y: Stats.ln(p.y) / Stats.ln(10) }] else []
		NormalizedPerX => if p.x > 0 [{ ..p, y: p.y / p.x }] else []
	}

	ticks : F64, F64 -> List(F64)
	ticks = |lo, hi| {
		if hi <= lo {
			return [lo]
		}
		rough = (hi - lo) / 5
		magnitude = F64.pow(10, ((Stats.ln(rough) / Stats.ln(10)).floor_to_i64_try() ?? 0).to_f64())
		ratio = rough / magnitude
		step = magnitude * (if ratio <= 1 { 1 } else if ratio <= 2 { 2 } else if ratio <= 5 { 5 } else { 10 })
		start = ((lo / step).ceiling_to_i64_try() ?? 0).to_f64() * step
		[0, 1, 2, 3, 4, 5].map(|i| start + i * step).keep_if(|v| v <= hi)
	}

	bin : F64, F64, F64, U64 -> U64
	bin = |lo, hi, value, count|
		if count <= 1 {
			0
		} else if hi <= lo {
			count // 2
		} else {
			step = (value - lo).max(0) / (hi - lo) * count.to_f64()
			(step.floor_to_u64_try() ?? 0).min(count - 1)
		}

	color : U64 -> Str
	color = |series| ["var(--c0)", "var(--c2)", "var(--c1)", "var(--warnc)", "var(--bad)", "var(--ok)", "var(--muted)"].get(series % 7) ?? "var(--c0)"

	marker : F64, F64, U64 -> Str
	marker = |x, y, series| {
		fill = Chart.color(series)
		sx = Draw.px(x)
		sy = Draw.px(y)
		match series % 5 {
			1 => "<rect x=\"${Draw.px(x - 4)}\" y=\"${Draw.px(y - 4)}\" width=\"8\" height=\"8\" rx=\"1.5\" fill=\"${fill}\"/>"
			2 => "<path d=\"M ${sx} ${Draw.px(y - 5.5)} l 5.5 5.5 -5.5 5.5 -5.5 -5.5 Z\" fill=\"${fill}\"/>"
			3 => "<path d=\"M ${sx} ${Draw.px(y - 5.5)} l 5.5 9.5 h -11 Z\" fill=\"${fill}\"/>"
			4 => "<circle cx=\"${sx}\" cy=\"${sy}\" r=\"4.5\" fill=\"var(--panel)\" stroke=\"${fill}\" stroke-width=\"1.8\"/>"
			_ => "<circle cx=\"${sx}\" cy=\"${sy}\" r=\"4.2\" fill=\"${fill}\"/>"
		}
	}

	tick_text : F64, Chart.Scale -> Str
	tick_text = |v, scale_| {
		raw = if scale_ == Log10 { F64.pow(10, v) } else { v }
		mag = raw.abs()
		if mag >= 1000 {
			Fmt.compact(raw)
		} else if mag >= 10 or mag == 0 {
			Fmt.fixed(raw, 0)
		} else if mag >= 1 {
			Fmt.fixed(raw, 1)
		} else {
			Fmt.fixed(raw, 2)
		}
	}

	layout : Str, Str, Str, Chart.Scale, Chart.Style, List(Chart.Point) -> Chart.Layout
	layout = |uid, x_label, y_label, scale_, style, points| Chart.layout_ext(uid, x_label, y_label, scale_, style, points, "", Err(NoCeiling))

	layout_ext : Str, Str, Str, Chart.Scale, Chart.Style, List(Chart.Point), Str, Try({ y : F64, label : Str }, [NoCeiling]) -> Chart.Layout
	layout_ext = |uid, x_label, y_label, scale_, style, points, selected_id, ceiling| {
		ps = points.fold([], |out, p| out.concat(Chart.scale(p, scale_)))
		if ps.is_empty() {
			return { svg: "<p class=\"muted\">No measurements for this view.</p>", hits: [] }
		}
		xs = ps.map(|p| p.x)
		ceil_y = match ceiling {
			Ok(c) => if scale_ == Log10 { if c.y > 0 { [Stats.ln(c.y) / Stats.ln(10)] } else { [] } } else { [c.y] }
			Err(NoCeiling) => []
		}
		ys = ps.map(|p| p.y).concat(ceil_y)
		x0 = Stats.min(xs)
		x1 = Stats.max(xs)
		y0 = if style == Bars { 0 } else { Stats.min(ys) }
		y1 = Stats.max(ys)
		dx = if x1 > x0 { (x1 - x0) * 0.06 } else { 1 }
		dy = if y1 > y0 { (y1 - y0) * 0.1 } else { 1 }
		lx = x0 - dx
		hx = x1 + dx
		ly = if style == Bars { 0 } else { y0 - dy }
		hy = y1 + dy
		x_of = |x| 74 + 496 * (x - lx) / (hx - lx)
		y_of = |y| 182 - 164 * (y - ly) / (hy - ly)
		xt = Chart.ticks(lx, hx).map(|v| {
			x = Draw.px(x_of(v))
			"<path class=\"grid\" d=\"M ${x} 18 V 182\"/><text x=\"${x}\" y=\"198\" text-anchor=\"middle\">${Chart.tick_text(v, scale_)}</text>"
		})
		yt = Chart.ticks(ly, hy).map(|v| {
			y = Draw.px(y_of(v))
			"<path class=\"grid\" d=\"M 74 ${y} H 570\"/><text x=\"67\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${Chart.tick_text(v, scale_)}</text>"
		})
		width = (120 / xs.len().to_f64()).min(18).max(3)
		marks = ps.map(|p| {
			x = x_of(p.x)
			y = y_of(p.y)
			ring = if !selected_id.is_empty() and p.id == selected_id {
				"<circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"8.5\" fill=\"none\" stroke=\"var(--ink)\" stroke-width=\"1.6\" stroke-dasharray=\"3 2\"/>"
			} else {
				""
			}
			base = if style == Bars {
				"<rect x=\"${Draw.px(x - width / 2)}\" y=\"${Draw.px(y)}\" width=\"${Draw.px(width)}\" height=\"${Draw.px(182 - y)}\" rx=\"2\" fill=\"${Chart.color(p.series)}\"/>"
			} else {
				Chart.marker(x, y, p.series)
			}
			"${ring}${base}"
		})
		lines = if style == Lines {
			[0, 1, 2, 3, 4, 5].map(|series| {
				coords = Str.join_with(ps.keep_if(|p| p.series == series).map(|p| "${Draw.px(x_of(p.x))},${Draw.px(y_of(p.y))}"), " ")
				if coords.is_empty() {
					""
				} else {
					dash = if series == 0 or series == 4 { "" } else { " stroke-dasharray=\"6 3\"" }
					"<polyline points=\"${coords}\" fill=\"none\" stroke=\"${Chart.color(series)}\" stroke-width=\"1.7\"${dash}/>"
				}
			})
		} else {
			[]
		}
		ceil_svg = match ceiling {
			Ok(c) => match ceil_y.first() {
				Ok(cy_val) => {
					cy = y_of(cy_val)
					"<line x1=\"74\" y1=\"${Draw.px(cy)}\" x2=\"570\" y2=\"${Draw.px(cy)}\" stroke=\"var(--bad)\" stroke-width=\"1.3\" stroke-dasharray=\"5 3\"/><text x=\"568\" y=\"${Draw.px((cy - 5).max(14))}\" text-anchor=\"end\" fill=\"var(--bad)\">${Fmt.xml(c.label)}</text>"
				}
				Err(_) => ""
			}
			Err(NoCeiling) => ""
		}
		clip = "plot-${Fmt.xml(uid)}"
		mode = if scale_ == Log10 { " (log scale)" } else { "" }
		svg = "<svg class=\"suite-svg scatter-svg\" role=\"img\" aria-label=\"${Fmt.xml(y_label)}\" viewBox=\"0 0 600 230\"><defs><clipPath id=\"${clip}\"><rect x=\"74\" y=\"18\" width=\"496\" height=\"164\"/></clipPath></defs>${Str.join_with(xt, "")}${Str.join_with(yt, "")}<line x1=\"74\" y1=\"182\" x2=\"570\" y2=\"182\" stroke=\"var(--line)\"/><g clip-path=\"url(#${clip})\">${Str.join_with(lines, "")}${ceil_svg}${Str.join_with(marks, "")}</g><text x=\"322\" y=\"218\" text-anchor=\"middle\" fill=\"var(--muted)\">${Fmt.xml(x_label)}${mode}</text><text x=\"16\" y=\"100\" text-anchor=\"middle\" fill=\"var(--muted)\" transform=\"rotate(-90 16 100)\">${Fmt.xml(y_label)}</text></svg>"
		hits = ps.map(|p| {
			x = (x_of(p.x) * 10000 / 600).round_to_u64_try() ?? 0
			y = (y_of(p.y) * 10000 / 230).round_to_u64_try() ?? 0
			half_y = if style == Bars { (182 * 10000 // 230 - y) // 2 } else { 420 }
			{ x, y: if style == Bars { y + half_y } else { y }, half_x: 320, half_y, id: p.id, label: p.label }
		})
		{ svg, hits }
	}

	at : Chart.Layout, Engine.Pointer -> Try(Chart.Hit, [Outside])
	at = |l, pointer| match pointer.at {
		In({ x, y, .. }) => l.hits.fold(Err(Outside), |best, h| {
			distance = |hit| {
				dx = hit.x.to_i64_wrap() - x.to_i64()
				dy = hit.y.to_i64_wrap() - y.to_i64()
				dx * dx + dy * dy
			}
			in_box = (h.x.to_i64_wrap() - x.to_i64()).abs() <= h.half_x.to_i64_wrap() and (h.y.to_i64_wrap() - y.to_i64()).abs() <= h.half_y.to_i64_wrap()
			if in_box and match best { Ok(last) => distance(h) < distance(last), Err(_) => True } { Ok(h) } else { best }
		})
		Outside => Err(Outside)
	}

	view : Str, Str, Signal(ctx, Chart.Layout), (Str -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |uid, label, geometry, pick| Engine.derive(geometry, |laid_out|
		Engine.state(Err(Outside), |hover| Html.div("suite-chart", [
			Html.h3(label, ""),
			Html.div_attrs(
				[
					Engine.class("suite-chart-stage"),
					Html.zone(uid),
					Html.on_pointer_move_paced(hover.set_value_by(laid_out.lift(), |_, l, pointer| Chart.at(l, pointer))),
					Html.on_pointer_down(Engine.handle_by(laid_out.lift(), |l, pointer| match Chart.at(l, pointer) { Ok(h) => if h.id.is_empty() { [] } else { pick(h.id) }, Err(_) => [] })),
					Engine.on("pointerleave", hover.update(|_| Err(Outside))),
				],
				[
					Html.unsafe_html("div", [], laid_out.lift().map(|l| l.svg)),
					Html.div_attrs(
						[
							Engine.class("suite-hover-pin"),
							Engine.attr("aria-hidden", "true"),
							Engine.attr_s("style", hover.signal().map(|h| match h {
								Ok(hit) => "display:block;left:${Fmt.fixed(hit.x.to_f64() / 100, 2)}%;top:${Fmt.fixed(hit.y.to_f64() / 100, 2)}%"
								Err(Outside) => "display:none"
							})),
						],
						[],
					),
				],
			),
			Html.p_s(hover.signal().map(|h| match h { Ok(hit) => hit.label, Err(Outside) => "" }), [Engine.class("suite-tooltip muted"), Engine.attr("aria-hidden", "true")]),
		])),
	)

	expect Chart.bin(0, 10, 1.99, 5) == 0
	expect Chart.bin(0, 10, 2, 5) == 1
	expect Chart.bin(0, 10, 10, 5) == 4
	expect Chart.ticks(0.01, 0.07).len() > 1
}
