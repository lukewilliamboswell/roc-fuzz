import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import Draw
import Fmt
import ReportTable
import SliceUi
import Stats

BenchRuns := [].{
	columns = [("ns", "Wall time (ns)"), ("instructions", "Retired instructions"), ("ipc", "Instructions per cycle"), ("effective_ghz", "Effective frequency (GHz)")]

	format_cell : Str, F64 -> Str
	format_cell = |key, v| match key {
		"ns" => Fmt.unit(v, "ns")
		"instructions" | "cycles" => Fmt.compact(v)
		"ipc" | "effective_ghz" => Fmt.fixed(v, 2)
		_ => Fmt.compact(v)
	}

	view : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, metrics| {
		rows = data.map(|d| Decode.rows(d, "runs"))
		all_bins = data.map(|d| Decode.rows(d, "histogram"))
		timing = metrics.map(|rs| rs.find_first(|r| Decode.text(r, "metric") == "ns") ?? [])
		Html.div(
			"suite-lenses",
			[
				Engine.when(
					rows.map(|xs| !xs.is_empty()),
					|| Engine.state(
						"",
						|cursor| {
							samples = rows.lift()
							Html.div(
								"suite-lenses",
								[
									Html.p("Point at a sample to follow the same run across all strips. The dashed horizontal line shows the median.", "muted"),
									Html.div("", BenchRuns.columns.map(|(key, label)| BenchRuns.strip(samples, key, label, cursor))),
									Html.p_s(
										samples.map2(
											cursor.signal(),
											|rs, i| {
												row = rs.find_first(|r| Decode.text(r, "run_idx") == i) ?? []
												if row.is_empty() {
													""
												} else {
													values = BenchRuns.columns.fold([], |out, (key, label)| match Decode.number(row, key) {
														Ok(n) => out.append("${label} ${BenchRuns.format_cell(key, n)}")
														Err(_) => out
													})
													"Run ${i} · ${Str.join_with(values, " · ")}"
												}
											},
										),
										[Engine.class("suite-tooltip muted")],
									),
								],
							)
						},
					),
					|| Html.p("No synchronized run samples were recorded for this case.", "muted"),
				),
				Engine.when(
					rows.map(|xs| xs.len() > 1),
					|| Html.div(
						"",
						[
							Chart.view("bench-run-histogram", "Wall-time distribution", { rows, all_bins, timing }.Engine.Signal.map(|r| BenchRuns.distribution(r.rows, r.all_bins, r.timing)), |_| []),
							Html.p_s(
								{ rows, all_bins, timing }.Engine.Signal.map(
									|r| {
										total = Decode.uint(r.timing, "n")
										binned = r.all_bins.fold(0.U64, |count, bin| count + Decode.uint(bin, "count"))
										source = if binned > 0 {
											"Histogram of all ${binned.to_str()} measured runs."
										} else if total > r.rows.len() {
											"Histogram of ${r.rows.len().to_str()} displayed samples from ${total.to_str()} runs."
										} else {
											"Histogram of ${r.rows.len().to_str()} measured runs."
										}
										"${source} The vertical line marks the median. The horizontal lines show the middle half of measurements and the 95% median interval when recorded."
									},
								),
								[Engine.class("muted")],
							),
						],
					),
					|| Engine.text(""),
				),
				ReportTable.named(
					"Synchronized samples",
					[col("run_idx", "Run"), col("ns_fmt", "Wall time"), col("insns_fmt", "Instructions"), col("cycles_fmt", "Cycles"), col("ipc_fmt", "IPC"), col("ghz_fmt", "GHz")],
					rows.map(|rs| rs.map(|r| {
						fmt = |k| match Decode.number(r, k) { Ok(n) => BenchRuns.format_cell(k, n), Err(_) => "—" }
						r.concat([
							("ns_fmt", fmt("ns")),
							("insns_fmt", fmt("instructions")),
							("cycles_fmt", fmt("cycles")),
							("ipc_fmt", fmt("ipc")),
							("ghz_fmt", fmt("effective_ghz")),
						])
					})),
				),
			],
		)
	}

	strip_layout : Str, Str, Str, List(Decode.Row) -> Chart.Layout
	strip_layout = |key, label, id, rs| {
		pts = rs.fold([], |acc, r| match (Decode.number(r, "run_idx"), Decode.number(r, key)) {
			(Ok(x), Ok(y)) => acc.append({ id: Decode.text(r, "run_idx"), x, y })
			_ => acc
		})
		if pts.is_empty() {
			return { svg: "", hits: [] }
		}
		xs = pts.map(|p| p.x)
		ys = pts.map(|p| p.y)
		lo_x = Stats.min(xs)
		hi_x = Stats.max(xs)
		x_span = if hi_x > lo_x { hi_x - lo_x } else { 1 }
		lo_y = Stats.min(ys)
		hi_y = Stats.max(ys)
		pad_y = if hi_y > lo_y { (hi_y - lo_y) * 0.12 } else { (lo_y.abs() * 0.1).max(1) }
		min_y = lo_y - pad_y
		max_y = hi_y + pad_y
		x_at = |v| 68 + 510 * (v - lo_x) / x_span
		y_at = |v| 92 - 74 * (v - min_y) / (max_y - min_y)
		sorted_y = ys.sort_with(|a, b| if a < b { Before } else if a > b { After } else { Same })
		med_y = sorted_y.get(sorted_y.len() // 2) ?? lo_y
		med_line = "<path d='M 68 ${Draw.px(y_at(med_y))} H 578' stroke='var(--muted)' stroke-dasharray='4 3' opacity='0.65'/>"
		y_ticks = [lo_y, med_y, hi_y].map(|v| {
			y = Draw.px(y_at(v))
			"<path class='grid' d='M 68 ${y} H 578'/><text x='62' y='${y}' text-anchor='end' dominant-baseline='middle' font-size='10'>${Fmt.xml(BenchRuns.format_cell(key, v))}</text>"
		})
		poly = if pts.len() > 1 {
			coords = Str.join_with(pts.map(|p| "${Draw.px(x_at(p.x))},${Draw.px(y_at(p.y))}"), " ")
			"<polyline points='${coords}' fill='none' stroke='var(--c0)' stroke-width='1.5'/>"
		} else {
			""
		}
		dots = pts.map(|p| "<circle cx='${Draw.px(x_at(p.x))}' cy='${Draw.px(y_at(p.y))}' r='2.4' fill='var(--c0)'/>")
		x_lbl = "<text x='68' y='108' font-size='9.5' fill='var(--muted)'>Run ${Fmt.fixed(lo_x, 0)}</text><text x='578' y='108' text-anchor='end' font-size='9.5' fill='var(--muted)'>Run ${Fmt.fixed(hi_x, 0)}</text>"
		hits = pts.map(|p| {
			id: p.id,
			label: "Run ${p.id} · ${label} ${BenchRuns.format_cell(key, p.y)}",
			x: (x_at(p.x) * 10000 / 600).round_to_u64_try() ?? 0,
			y: (y_at(p.y) * 10000 / 116).round_to_u64_try() ?? 0,
			half_x: (5000 // pts.len().max(1)).max(120),
			half_y: 4500,
		})
		svg = "<svg class='suite-svg' role='img' aria-label='${Fmt.xml(label)}' data-chart='${id}' viewBox='0 0 600 116'>${Str.join_with(y_ticks, "")}<path d='M 68 18 V 92 H 578' fill='none' stroke='var(--line)'/>${med_line}${poly}${Str.join_with(dots, "")}${x_lbl}</svg>"
		{ svg, hits }
	}

	strip : Signal(ctx, List(Decode.Row)), Str, Str, Engine.State(ctx, Str) -> Elem(ctx)
	strip = |rows, key, label, cursor| {
		id = "bench-run-${key}"
		base = rows.map(|rs| BenchRuns.strip_layout(key, label, id, rs))
		Engine.when(
			rows.map(|rs| rs.any(|r| !Decode.text(r, key).is_empty())),
			|| Engine.derive(
				base,
				|geometry| {
					svg = geometry.map2(
						cursor.lift().signal(),
						|layout, picked| {
							current = layout.hits.find_first(|h| h.id == picked)
							line = match current {
								Ok(h) => {
									x = Draw.px(h.x.to_f64() * 600 / 10000)
									y = Draw.px(h.y.to_f64() * 116 / 10000)
									"<path d='M ${x} 18 V 92' stroke='var(--ink)' stroke-dasharray='3 3'/><circle cx='${x}' cy='${y}' r='4.5' fill='none' stroke='var(--ink)' stroke-width='1.5'/>"
								}
								Err(_) => ""
							}
							layout.svg.replace_each("</svg>", "${line}</svg>")
						},
					)
					Html.div(
						"suite-chart",
						[
							Html.h3(label, ""),
							Html.div_attrs(
								[
									Html.zone(id),
									Html.on_pointer_move_paced(cursor.lift().set_value_by(geometry, |prior, layout, pointer| Chart.at(layout, pointer).map_ok(|h| h.id) ?? prior)),
									Engine.on("pointerleave", cursor.lift().update(|_| "")),
								],
								[Html.unsafe_html("div", [], svg)],
							),
						],
					)
				},
			),
			|| Engine.text(""),
		)
	}

	Bin : { lo : F64, hi : F64, count : U64 }

	sample_bins : List(Decode.Row), Decode.Row -> List(BenchRuns.Bin)
	sample_bins = |samples, timing| {
		values = samples.fold(
			[],
			|xs, r| match Decode.number(r, "ns") {
				Ok(n) => xs.append(n)
				Err(_) => xs
			},
		)
		lo = Stats.min(values).min(Decode.number(timing, "min_val") ?? Stats.min(values))
		hi = Stats.max(values).max(Decode.number(timing, "max_val") ?? Stats.max(values))
		bins = 12.U64
		counts = values.fold(
			Dict.empty(),
			|hist, v| {
				i = Chart.bin(lo, hi, v, bins)
				hist.insert(i, (hist.get(i) ?? 0.U64) + 1)
			},
		)
		width = (hi - lo) / bins.to_f64()
		(0.U64).until(bins).map(|i| { lo: lo + i.to_f64() * width, hi: lo + (i + 1).to_f64() * width, count: counts.get(i) ?? 0 }).collect()
	}

	distribution : List(Decode.Row), List(Decode.Row), Decode.Row -> Chart.Layout
	distribution = |samples, stored, timing| {
		bins = if stored.is_empty() {
			BenchRuns.sample_bins(samples, timing)
		} else {
			stored.map(|r| { lo: Decode.number(r, "lo") ?? 0, hi: Decode.number(r, "hi") ?? 0, count: Decode.uint(r, "count") })
		}
		if bins.fold(0.U64, |n, bin| n + bin.count) < 2 {
			return { svg: "<p class='muted'>Dispersion is unknown.</p>", hits: [] }
		}
		lo = Stats.min(bins.map(|b| b.lo))
		hi = Stats.max(bins.map(|b| b.hi))
		peak = bins.fold(1.U64, |n, bin| n.max(bin.count))
		min_x = if hi > lo {
			lo
		} else {
			lo - 0.5
		}
		max_x = if hi > lo {
			hi
		} else {
			hi + 0.5
		}
		x_at = |n| 70 + 500 * (n - min_x) / (max_x - min_x)
		glyphs = bins.keep_if(|bin| bin.count > 0).map(
			|bin| {
				x = x_at((bin.lo + bin.hi) / 2)
				w = ((x_at(bin.hi) - x_at(bin.lo)) - 1).max(4)
				h = bin.count.to_f64() * 128 / peak.to_f64()
				{
					svg: "<rect x='${Draw.px(x - w / 2)}' y='${Draw.px(158 - h)}' width='${Draw.px(w)}' height='${Draw.px(h)}' rx='2' fill='var(--c0)' opacity='0.68'/>",
					hit: { id: "", label: "${Fmt.unit(bin.lo, "ns")} to ${Fmt.unit(bin.hi, "ns")} · ${bin.count.to_str()} samples", x: (x * 10000 / 600).round_to_u64_try() ?? 0, y: ((158 - h / 2) * 10000 / 226).round_to_u64_try() ?? 0, half_x: (w * 5000 / 600).round_to_u64_try() ?? 0, half_y: (h * 5000 / 226).round_to_u64_try() ?? 0 },
				}
			},
		)
		interval = |a, b, y, width| match (Decode.number(timing, a), Decode.number(timing, b)) {
			(Ok(lower), Ok(upper)) => "<path d='M ${Draw.px(x_at(lower))} ${y} H ${Draw.px(x_at(upper))}' stroke='var(--ink)' stroke-width='${width}' stroke-linecap='round'/>"
			_ => ""
		}
		median = match Decode.number(timing, "median") {
			Ok(value) => "<path d='M ${Draw.px(x_at(value))} 27 V 188' stroke='var(--ink)' stroke-width='1.5'/>"
			Err(_) => ""
		}
		ticks = Chart.ticks(min_x, max_x).map(|val| "<text text-anchor='middle' x='${Draw.px(x_at(val))}' y='211'>${Fmt.xml(Fmt.unit(val, "ns"))}</text>")
		body = "<path d='M 70 158 H 570' fill='none' stroke='var(--line)'/>${Str.join_with(glyphs.map(|r| r.svg), "")}${interval("q1", "q3", "168", "5")}${interval("ci_low", "ci_high", "182", "2")}${median}${Str.join_with(ticks, "")}"
		{ svg: "<svg class='suite-svg' role='img' aria-label='Wall-time distribution with quartiles and median interval' viewBox='0 0 600 226'>${body}</svg>", hits: glyphs.map(|r| r.hit).keep_if(|h| h.half_y > 0) }
	}
}

col : Str, Str -> ReportTable.Column
col = ReportTable.column

expect {
	r = BenchRuns.distribution(
		[[("ns", "2")], [("ns", "4")], [("ns", "4")]],
		[],
		[("min_val", "2"), ("max_val", "4"), ("median", "4"), ("q1", "2"), ("q3", "4"), ("ci_low", "2"), ("ci_high", "4")],
	)
	r.hits.len() == 2 and r.hits.any(|h| h.label.contains("2 samples")) and r.svg.contains("stroke-width='5'") and r.svg.contains("stroke-width='2'")
}

expect {
	d = BenchRuns.distribution(
		[[("ns", "3")], [("ns", "4")]],
		[[("bin", "0"), ("lo", "2"), ("hi", "5"), ("count", "4000")]],
		[("median", "3")],
	)
	d.hits.len() == 1 and d.hits.any(|h| h.label.contains("4000 samples"))
}
