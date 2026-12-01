import Decode
import Chart
import Draw
import Fmt

DrawFuzz := [].{
	coverage : List(Decode.Row), List(Decode.Row) -> Chart.Layout
	coverage = |ticks, goal_rows| {
		observed = ticks.fold([], |points, row| match Decode.number(row, "cov_edges") {
			Ok(edges) => points.append((Decode.number(row, "elapsed_ms") ?? 0, edges))
			Err(_) => points
		})
		if observed.is_empty() {
			return { svg: "<p class=\"muted\">No coverage samples.</p>", hits: [] }
		}
		end = (Decode.number(ticks.last() ?? [], "elapsed_ms") ?? 0).max(1)
		high = observed.fold(1.F64, |maximum, (_, edges)| maximum.max(edges))
		x_at = |ms| 48 + (ms / end).min(1).max(0) * 540
		y_at = |edges| 124 - (edges / high).min(1).max(0) * 98
		path = observed.map(|(ms, edges)| "${Draw.px(x_at(ms))},${Draw.px(y_at(edges))}")
		line = Str.join_with(path, " ")
		mid_y = Draw.px(y_at(high / 2))
		mid_x = Draw.px(x_at(end / 2))
		tick_hits = observed.map(|(ms, edges)| {
			x = x_at(ms)
			y = y_at(edges)
			{
				id: "",
				label: "${Fmt.fixed(ms / 1000, 2)} s · ${Fmt.compact(edges)} coverage edges",
				x: (x * 10000 / 600).round_to_u64_try() ?? 0,
				y: (y * 10000 / 146).round_to_u64_try() ?? 0,
				half_x: (5000 // observed.len().max(1)).max(120),
				half_y: 4200,
			}
		})
		goal_pins = goal_rows.fold([], |acc, g| match Decode.number(g, "first_elapsed_ms") {
			Ok(ms) => {
				gx = x_at(ms)
				name = Decode.text(g, "name")
				wid = Decode.text(g, "witness_id")
				svg_pin = "<line x1=\"${Draw.px(gx)}\" y1=\"24\" x2=\"${Draw.px(gx)}\" y2=\"124\" stroke=\"var(--ok)\" stroke-dasharray=\"2 2\" opacity=\"0.55\"/><polygon points=\"${Draw.px(gx)},16 ${Draw.px(gx + 4)},21 ${Draw.px(gx)},26 ${Draw.px(gx - 4)},21\" fill=\"var(--ok)\"/>"
				hit_pin = {
					id: wid,
					label: "Goal reached: ${name} at ${Fmt.fixed(ms / 1000, 2)} s${if wid.is_empty() { "" } else { " (click to inspect input)" }}",
					x: (gx * 10000 / 600).round_to_u64_try() ?? 0,
					y: 1500,
					half_x: 180,
					half_y: 1200,
				}
				acc.append({ svg: svg_pin, hit: hit_pin })
			}
			Err(_) => acc
		})
		pin_svg = Str.join_with(goal_pins.map(|p| p.svg), "")
		hits = goal_pins.map(|p| p.hit).concat(tick_hits)
		svg = "<svg class=\"suite-svg fuzz-coverage-svg\" viewBox=\"0 0 600 146\" role=\"img\" aria-label=\"Recorded coverage edges over time\"><path class=\"grid\" d=\"M48 26H588M48 ${mid_y}H588M48 124H588\"/><text x=\"42\" y=\"30\" text-anchor=\"end\" font-size=\"10\">${Fmt.compact(high)}</text><text x=\"42\" y=\"${mid_y}\" text-anchor=\"end\" dominant-baseline=\"middle\" font-size=\"10\">${Fmt.compact(high / 2)}</text><text x=\"42\" y=\"126\" text-anchor=\"end\" font-size=\"10\">0</text><text x=\"13\" y=\"75\" text-anchor=\"middle\" font-size=\"10\" fill=\"var(--muted)\" transform=\"rotate(-90 13 75)\">Edges</text><polygon points=\"48,124 ${line} 588,124\" fill=\"var(--c0)\" opacity=\"0.12\"/><polyline points=\"${line}\" fill=\"none\" stroke=\"var(--c0)\" stroke-width=\"2\"/>${pin_svg}<text x=\"48\" y=\"140\" font-size=\"10\" fill=\"var(--muted)\">0 s</text><text x=\"${mid_x}\" y=\"140\" text-anchor=\"middle\" font-size=\"10\" fill=\"var(--muted)\">${Fmt.fixed(end / 2000, 1)} s</text><text x=\"588\" y=\"140\" text-anchor=\"end\" font-size=\"10\" fill=\"var(--muted)\">${Fmt.fixed(end / 1000, 1)} s</text></svg>"
		{ svg, hits }
	}

	## The share of attempted inputs represented by each outcome between two
	## committed ticks. Stacked bottom-to-top: Accepted (green), Property-rejected
	## (amber), Decode-rejected (red), Unclassified (muted).
	rejections : List(Decode.Row) -> Chart.Layout
	rejections = |ticks| {
		if ticks.is_empty() { return { svg: "<p class=\"muted\">No throughput samples.</p>", hits: [] } }
		last = Decode.uint(ticks.last() ?? [], "elapsed_ms").max(1)
		segments = ticks.map_with_index(|row, i| {
			previous = if i == 0 { [] } else { ticks.get(i - 1) ?? [] }
			delta = |key| {
				end = Decode.uint(row, key)
				start = Decode.uint(previous, key)
				if end >= start { end - start } else { 0 }
			}
			attempts = delta("attempted")
			acc = delta("accepted")
			prop = delta("property_rejected")
			dec = delta("decode_rejected")
			classified = acc + prop + dec
			unclass = if attempts > classified { attempts - classified } else { 0 }
			elapsed = Decode.uint(row, "elapsed_ms")
			start = Decode.uint(previous, "elapsed_ms")
			x = 540 * start.to_f64() / last.to_f64()
			width = (540 * elapsed.to_f64() / last.to_f64() - x).max(1.5)
			total = attempts.max(classified).max(1).to_f64()
			# Top-to-bottom in SVG coordinates so Accepted sits firmly at the bottom baseline.
			ordered = [(unclass, "var(--muted)", True), (dec, "var(--bad)", False), (prop, "var(--warnc)", True), (acc, "var(--ok)", False)]
			boxes = ordered.fold({ y: 12.0, out: [] }, |held, (n, color, dashed)| {
				height = 64 * n.to_f64() / total
				if n == 0 {
					held
				} else {
					pattern = if dashed { " stroke=\"var(--bg)\" stroke-width=\"0.6\" stroke-dasharray=\"2 2\"" } else { "" }
					box = "<rect x=\"${Draw.px(x + 48)}\" y=\"${Draw.px(held.y)}\" width=\"${Draw.px(width)}\" height=\"${Draw.px(height)}\" fill=\"${color}\"${pattern}/>"
					{ y: held.y + height, out: held.out.append(box) }
				}
			})
			fraction = |n| Fmt.fixed(n.to_f64() * 100 / total, 1)
			label = "${Fmt.fixed(start.to_f64() / 1000, 2)} to ${Fmt.fixed(elapsed.to_f64() / 1000, 2)} s · ${Fmt.grouped(attempts)} attempts · ${fraction(acc)}% accepted · ${fraction(prop)}% property rejects · ${fraction(dec)}% decode rejects"
			{
				boxes: Str.join_with(boxes.out, ""),
				hit: {
					id: "", label, x: (((x + 48 + width / 2) / 600) * 10000).round_to_u64_try() ?? 0, y: 4400,
					half_x: ((width / 1200) * 10000).round_to_u64_try() ?? 0, half_y: 3200,
				},
			}
		})
		svg = "<svg class=\"suite-ribbon\" viewBox=\"0 0 600 98\" role=\"img\" aria-label=\"Share of inputs accepted or rejected by time\"><path class=\"grid\" d=\"M48 12H588M48 44H588M48 76H588\"/><text x=\"42\" y=\"16\" text-anchor=\"end\" font-size=\"10\">100%</text><text x=\"42\" y=\"48\" text-anchor=\"end\" font-size=\"10\">50%</text><text x=\"42\" y=\"78\" text-anchor=\"end\" font-size=\"10\">0%</text>${Str.join_with(segments.map(|s| s.boxes), "")}<text x=\"48\" y=\"92\" font-size=\"10\" fill=\"var(--muted)\">0 s</text><text x=\"588\" y=\"92\" text-anchor=\"end\" font-size=\"10\" fill=\"var(--muted)\">${Fmt.fixed(last.to_f64() / 1000, 1)} s</text></svg>"
		{ svg, hits: segments.map(|s| s.hit) }
	}

	has_unclassified : List(Decode.Row) -> Bool
	has_unclassified = |ticks| ticks.any(|row| {
		attempts = Decode.uint(row, "attempted")
		classified = Decode.uint(row, "accepted") + Decode.uint(row, "property_rejected") + Decode.uint(row, "decode_rejected")
		attempts > classified
	})

	goals : List(Decode.Row), Str -> Chart.Layout
	goals = |rows, selected_witness| {
		if rows.is_empty() {
			return { svg: "<p class=\"muted\">No goals were declared.</p>", hits: [] }
		}
		sorted = rows.sort_with(|a, b| {
			ha = Decode.uint(a, "hit_inputs")
			hb = Decode.uint(b, "hit_inputs")
			if ha < hb { Before } else if ha > hb { After } else { Same }
		})
		max_hits = sorted.fold(1.U64, |m, r| m.max(Decode.uint(r, "hit_inputs")))
		max_log = log10(max_hits.to_f64() + 1).max(1)
		row_h = 26.F64
		svg_h = 34 + sorted.len() * 26
		items = sorted.map_with_index(|r, i| {
			y = 22 + i.to_f64() * row_h
			hits = Decode.uint(r, "hit_inputs")
			name = Decode.text(r, "name")
			wid = Decode.text(r, "witness_id")
			src = Decode.text(r, "first_source")
			frac = if hits == 0 { 0.F64 } else { log10(hits.to_f64() + 1) / max_log }
			x = 186 + frac * 308
			is_sel = !wid.is_empty() and wid == selected_witness
			color = if hits == 0 { "var(--bad)" } else { "var(--c0)" }
			ring = if is_sel { "<circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"8\" fill=\"none\" stroke=\"var(--ink)\" stroke-width=\"1.5\"/>" } else { "" }
			mark = if hits == 0 {
				"<path d=\"M ${Draw.px(x - 3.5)} ${Draw.px(y - 3.5)} l 7 7 m -7 0 l 7 -7\" stroke=\"var(--bad)\" stroke-width=\"2\"/>"
			} else {
				"<line x1=\"186\" y1=\"${Draw.px(y)}\" x2=\"${Draw.px(x)}\" y2=\"${Draw.px(y)}\" stroke=\"${color}\" stroke-width=\"2\" opacity=\"0.55\"/><circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"4.5\" fill=\"${color}\"/>"
			}
			count_txt = if hits == 0 { "Never reached" } else { "${Fmt.compact(hits.to_f64())} inputs" }
			count_col = if hits == 0 { "var(--bad)" } else { "var(--muted)" }
			row_svg = "<text x=\"176\" y=\"${Draw.px(y + 4)}\" text-anchor=\"end\" font-size=\"11\" fill=\"var(--ink)\">${Fmt.xml(Fmt.clip(name, 26))}</text>${mark}${ring}<text x=\"${Draw.px(x + 10)}\" y=\"${Draw.px(y + 4)}\" font-size=\"10.5\" fill=\"${count_col}\">${Fmt.xml(count_txt)}</text>"
			tip = "${name} · ${count_txt}${if src.is_empty() { "" } else { " · first in ${src}" }}"
			row_hit = {
				id: wid,
				label: tip,
				x: (x * 10000 / 600).round_to_u64_try() ?? 0,
				y: (y * 10000 / svg_h.to_f64()).round_to_u64_try() ?? 0,
				half_x: 4200,
				half_y: (120000 // svg_h).max(120),
			}
			{ svg: row_svg, hit: row_hit }
		})
		baseline = "<line x1=\"186\" y1=\"10\" x2=\"186\" y2=\"${(svg_h - 14).to_str()}\" stroke=\"var(--line)\"/>"
		svg = "<svg class=\"suite-svg\" viewBox=\"0 0 600 ${svg_h.to_str()}\" role=\"img\" aria-label=\"Goal reach counts sorted from unreached and rarest first\">${baseline}${Str.join_with(items.map(|x| x.svg), "")}</svg>"
		{ svg, hits: items.map(|x| x.hit) }
	}

	region_depth : List(Decode.Row), Decode.Row -> U64
	region_depth = |all, row| {
		by_id = Dict.from_list(all.map(|r| (Decode.text(r, "region_id"), Decode.text(r, "parent_region_id"))))
		var $parent = Decode.text(row, "parent_region_id")
		var $depth = 0.U64
		while !$parent.is_empty() and $depth < 4 {
			$depth = $depth + 1
			$parent = by_id.get($parent) ?? ""
		}
		$depth
	}

	region_bullet : Decode.Row, U64 -> Str
	region_bullet = |r, depth| {
		name = Decode.text(r, "name")
		prefix = if depth == 0 { "" } else { "↳ " }
		indent = (depth * 18).to_f64()
		value = Decode.number(r, "peak_live_bytes") ?? 0
		baseline = Decode.number(r, "baseline_peak_live_bytes")
		ceiling = baseline ?? 0
		max_v = value.max(ceiling).max(1)
		track_w = (540 - indent).max(160)
		width = if ceiling == 0 and value == 0 { 0 } else { (value / max_v * track_w).min(track_w) }
		marker = if ceiling > 0 { indent + (ceiling / max_v * track_w).min(track_w) } else { 0 }
		exceeded = value > ceiling and baseline != Err(Missing)
		stroke = if exceeded { "var(--bad)" } else { "var(--c0)" }
		status_txt = match baseline {
			Ok(n) => if exceeded { "Exceeds ${Fmt.unit(n, "bytes")} baseline" } else { "Within ${Fmt.unit(n, "bytes")} baseline" }
			Err(_) => "No baseline"
		}
		label = "${prefix}${name} · ${Fmt.unit(value, "bytes")} (${status_txt})"
		target = if ceiling > 0 { "<line x1=\"${Draw.px(marker)}\" x2=\"${Draw.px(marker)}\" y1=\"19\" y2=\"35\" stroke=\"var(--ink)\" stroke-width=\"1.8\"/>" } else { "" }
		"<svg class=\"suite-svg\" viewBox=\"0 0 600 40\" role=\"img\" aria-label=\"${Fmt.xml(label)}\"><text x=\"${Draw.px(indent)}\" y=\"13\" font-size=\"11\" fill=\"var(--ink)\">${Fmt.xml("${prefix}${name}")}</text><text x=\"${Draw.px(indent + track_w)}\" y=\"13\" text-anchor=\"end\" font-size=\"10.5\" fill=\"${if exceeded { "var(--bad)" } else { "var(--muted)" }}\">${Fmt.xml("${Fmt.unit(value, "bytes")} · ${status_txt}")}</text><rect x=\"${Draw.px(indent)}\" y=\"21\" width=\"${Draw.px(track_w)}\" height=\"10\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"${Draw.px(indent)}\" y=\"21\" width=\"${Draw.px(width)}\" height=\"10\" rx=\"3\" fill=\"${stroke}\"/>${target}</svg>"
	}

	region : Decode.Row -> Str
	region = |r| DrawFuzz.region_bullet(r, 0)

	trace_swimlane : List(Decode.Row) -> Chart.Layout
	trace_swimlane = |events| {
		shown = events.take_first(60)
		if shown.is_empty() {
			return { svg: "<p class=\"muted\">No trace events were recorded.</p>", hits: [] }
		}
		lanes = shown.fold([], |acc, r| {
			reg = Decode.text(r, "region_name")
			label = if reg.is_empty() { "Global" } else { reg }
			if acc.contains(label) { acc } else { acc.append(label) }
		})
		row_h = 28.F64
		svg_h = 34 + lanes.len() * 28
		n = shown.len().max(1)
		x_at = |i| if n == 1 { 340.F64 } else { 150 + i.to_f64() * 430 / (n - 1).to_f64() }
		lane_lines = lanes.map_with_index(|lane, li| {
			y = 22 + li.to_f64() * row_h
			"<line x1=\"140\" y1=\"${Draw.px(y)}\" x2=\"586\" y2=\"${Draw.px(y)}\" stroke=\"var(--line)\"/><text x=\"132\" y=\"${Draw.px(y + 4)}\" text-anchor=\"end\" font-size=\"10.5\" fill=\"var(--muted)\">${Fmt.xml(Fmt.clip(lane, 18))}</text>"
		})
		dots = shown.map_with_index(|r, i| {
			reg = Decode.text(r, "region_name")
			lane_lbl = if reg.is_empty() { "Global" } else { reg }
			li = lanes.find_first_index(|l| l == lane_lbl) ?? 0
			x = x_at(i)
			y = 22 + li.to_f64() * row_h
			kind = Decode.text(r, "event_kind")
			ev_name = Decode.text(r, "name")
			seq = Decode.text(r, "seq")
			color = if kind.contains("fail") or kind.contains("error") { "var(--bad)" } else if kind.contains("enter") or kind.contains("start") { "var(--ok)" } else if kind.contains("exit") or kind.contains("end") { "var(--c1)" } else { "var(--c0)" }
			{
				svg: "<circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"4.5\" fill=\"${color}\" stroke=\"var(--panel)\" stroke-width=\"1\"/>",
				hit: {
					id: seq,
					label: "Step ${seq} · ${lane_lbl} · ${kind}: ${ev_name}",
					x: (x * 10000 / 600).round_to_u64_try() ?? 0,
					y: (y * 10000 / svg_h.to_f64()).round_to_u64_try() ?? 0,
					half_x: (4200 // n).max(160),
					half_y: (120000 // svg_h).max(180),
				},
			}
		})
		svg = "<svg class=\"suite-svg\" viewBox=\"0 0 600 ${svg_h.to_str()}\" role=\"img\" aria-label=\"Trace events timeline by region\">${Str.join_with(lane_lines, "")}${Str.join_with(dots.map(|d| d.svg), "")}<text x=\"150\" y=\"${(svg_h - 6).to_str()}\" font-size=\"9.5\" fill=\"var(--muted)\">Step 1</text><text x=\"580\" y=\"${(svg_h - 6).to_str()}\" text-anchor=\"end\" font-size=\"9.5\" fill=\"var(--muted)\">Step ${shown.len().to_str()}</text></svg>"
		{ svg, hits: dots.map(|d| d.hit) }
	}
}

log10 : F64 -> F64
log10 = |v| {
	# Natural log approximation via simple binary reduction for positive values >= 1
	if v <= 1 {
		0
	} else {
		var $x = v
		var $k = 0.F64
		while $x >= 10 {
			$x = $x / 10
			$k = $k + 1
		}
		# Linear interpolation of log10 on [1, 10] refined with sqrt
		if $x >= 3.16227766 {
			$k + 0.5 + 0.5 * ($x - 3.16227766) / (10 - 3.16227766)
		} else {
			$k + 0.5 * ($x - 1) / (3.16227766 - 1)
		}
	}
}
