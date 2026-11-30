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
	color = |series| ["var(--c0)", "var(--c2)", "var(--c1)", "var(--warnc)", "var(--bad)"].get(series % 5) ?? "var(--c0)"

	marker : F64, F64, U64 -> Str
	marker = |x, y, series| {
		fill = Chart.color(series)
		sx = Draw.px(x)
		sy = Draw.px(y)
		match series % 5 {
			1 => "<rect x=\"${Draw.px(x - 4)}\" y=\"${Draw.px(y - 4)}\" width=\"8\" height=\"8\" fill=\"${fill}\"/>"
			2 => "<path d=\"M ${sx} ${Draw.px(y - 6)} l 6 6 -6 6 -6 -6 Z\" fill=\"${fill}\"/>"
			3 => "<path d=\"M ${sx} ${Draw.px(y - 6)} l 6 10 h -12 Z\" fill=\"${fill}\"/>"
			4 => "<circle cx=\"${sx}\" cy=\"${sy}\" r=\"4\" fill=\"none\" stroke=\"${fill}\"/>"
			_ => "<circle cx=\"${sx}\" cy=\"${sy}\" r=\"4\" fill=\"${fill}\"/>"
		}
	}

	layout : Str, Str, Str, Chart.Scale, Chart.Style, List(Chart.Point) -> Chart.Layout
	layout = |uid, x_label, y_label, scale_, style, points| {
		ps = points.fold([], |out, p| out.concat(Chart.scale(p, scale_)))
		if ps.is_empty() {
			return { svg: "<p class=\"muted\">No measurements for this view.</p>", hits: [] }
		}
		xs = ps.map(|p| p.x)
		ys = ps.map(|p| p.y)
		x0 = Stats.min(xs)
		x1 = Stats.max(xs)
		y0 = if style == Bars { 0 } else { Stats.min(ys) }
		y1 = Stats.max(ys)
		dx = if x1 > x0 { (x1 - x0) * 0.05 } else { 1 }
		dy = if y1 > y0 { (y1 - y0) * 0.08 } else { 1 }
		lx = x0 - dx
		hx = x1 + dx
		ly = if style == Bars { 0 } else { y0 - dy }
		hy = y1 + dy
		x_of = |x| 72 + 494 * (x - lx) / (hx - lx)
		y_of = |y| 180 - 164 * (y - ly) / (hy - ly)
		label_of = |v| Fmt.fixed(if scale_ == Log10 { F64.pow(10, v) } else { v }, if scale_ == Log10 or ((v < 3) and (v > -3)) { 2 } else { 0 })
		xt = Chart.ticks(lx, hx).map(|v| {
			x = Draw.px(x_of(v))
			"<path class=\"grid\" d=\"M ${x} 16 V 180\"/><text x=\"${x}\" y=\"197\" text-anchor=\"middle\">${label_of(v)}</text>"
		})
		yt = Chart.ticks(ly, hy).map(|v| {
			y = Draw.px(y_of(v))
			"<path class=\"grid\" d=\"M 72 ${y} H 566\"/><text x=\"65\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${label_of(v)}</text>"
		})
		width = (120 / xs.len().to_f64()).min(18).max(3)
		marks = ps.map(|p| {
			x = x_of(p.x)
			y = y_of(p.y)
			if style == Bars {
				"<rect x=\"${Draw.px(x - width / 2)}\" y=\"${Draw.px(y)}\" width=\"${Draw.px(width)}\" height=\"${Draw.px(180 - y)}\" fill=\"${Chart.color(p.series)}\"/>"
			} else {
				Chart.marker(x, y, p.series)
			}
		})
		lines = if style == Lines {
			[0, 1, 2, 3, 4].map(|series| {
				coords = Str.join_with(ps.keep_if(|p| p.series == series).map(|p| "${Draw.px(x_of(p.x))},${Draw.px(y_of(p.y))}"), " ")
				dash = if series == 0 { "" } else { " stroke-dasharray=\"6 3\"" }
				"<polyline points=\"${coords}\" fill=\"none\" stroke=\"${Chart.color(series)}\" stroke-width=\"1.6\"${dash}/>"
			})
		} else {
			[]
		}
		clip = "plot-${Fmt.xml(uid)}"
		mode = if scale_ == Log10 { " (log)" } else { "" }
		svg = "<svg class=\"suite-svg scatter-svg\" role=\"img\" aria-label=\"${Fmt.xml(y_label)}\" viewBox=\"0 0 600 230\" preserveAspectRatio=\"none\"><defs><clipPath id=\"${clip}\"><rect x=\"72\" y=\"16\" width=\"494\" height=\"164\"/></clipPath></defs>${Str.join_with(xt, "")}${Str.join_with(yt, "")}<g clip-path=\"url(#${clip})\">${Str.join_with(lines, "")}${Str.join_with(marks, "")}</g><text x=\"319\" y=\"218\" text-anchor=\"middle\">${Fmt.xml(x_label)}${mode}</text></svg>"
		hits = ps.map(|p| {
			x = (x_of(p.x) * 10000 / 600).round_to_u64_try() ?? 0
			y = (y_of(p.y) * 10000 / 230).round_to_u64_try() ?? 0
			half_y = if style == Bars { (180 * 10000 // 230 - y) // 2 } else { 350 }
			{ x, y: if style == Bars { y + half_y } else { y }, half_x: 250, half_y, id: p.id, label: p.label }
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
		Engine.state("", |hover| Html.div("suite-chart", [
			Html.h3(label, ""),
			Html.div_attrs(
				[
					Html.zone(uid),
					Html.on_pointer_move_paced(hover.set_value_by(laid_out.lift(), |_, l, pointer| (Chart.at(l, pointer).map_ok(|h| h.label)) ?? "")),
					Html.on_pointer_down(Engine.handle_by(laid_out.lift(), |l, pointer| match Chart.at(l, pointer) { Ok(h) => if h.id.is_empty() { [] } else { pick(h.id) }, Err(_) => [] })),
					Engine.on("pointerleave", hover.update(|_| "")),
				],
				[Html.unsafe_html("div", [], laid_out.lift().map(|l| l.svg))],
			),
			Html.p_s(hover.signal(), [Engine.class("suite-tooltip muted"), Engine.attr("aria-hidden", "true")]),
		])),
	)

	expect Chart.bin(0, 10, 1.99, 5) == 0
	expect Chart.bin(0, 10, 2, 5) == 1
	expect Chart.bin(0, 10, 10, 5) == 4
	expect Chart.ticks(0.01, 0.07).len() > 1
}
