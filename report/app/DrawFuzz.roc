import Decode
import Chart
import Draw
import Fmt

DrawFuzz := [].{
	coverage : List(Decode.Row) -> Chart.Layout
	coverage = |ticks| {
		observed = ticks.fold([], |points, row| match Decode.number(row, "cov_edges") {
			Ok(edges) => points.append((Decode.number(row, "elapsed_ms") ?? 0, edges))
			Err(_) => points
		})
		if observed.is_empty() {
			return { svg: "<p class=\"muted\">No coverage samples.</p>", hits: [] }
		}
		end = (Decode.number(ticks.last() ?? [], "elapsed_ms") ?? 0).max(1)
		high = observed.fold(1.F64, |maximum, (_, edges)| maximum.max(edges))
		path = observed.map(|(ms, edges)| "${Draw.px(38 + ms / end * 552)},${Draw.px(124 - edges / high * 105)}")
		line = Str.join_with(path, " ")
		svg = "<svg class=\"suite-svg fuzz-coverage-svg\" viewBox=\"0 0 600 134\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"Recorded coverage edges over time\"><path class=\"grid\" d=\"M38 19H590M38 124H590\"/><text x=\"32\" y=\"23\" text-anchor=\"end\">${Fmt.compact(high)}</text><text x=\"32\" y=\"126\" text-anchor=\"end\">0</text><polygon points=\"38,124 ${line} 590,124\" fill=\"var(--c0)\" opacity=\"0.11\"/><polyline points=\"${line}\" fill=\"none\" stroke=\"var(--c0)\" stroke-width=\"2\"/></svg>"
		{ svg, hits: [] }
	}

	## The share of attempted inputs represented by each outcome between two
	## committed ticks. An absent counter leaves the segment unclassified.
	rejections : List(Decode.Row) -> Chart.Layout
	rejections = |ticks| {
		if ticks.is_empty() { return { svg: "<p class=\"muted\">No throughput samples.</p>", hits: [] } }
		last = Decode.uint(ticks.last() ?? [], "elapsed_ms").max(1)
		counters = ["decode_rejected", "property_rejected", "accepted"]
		shades = ["var(--bad)", "var(--warnc)", "var(--ok)", "var(--muted)"]
		segments = ticks.map_with_index(|row, i| {
			previous = if i == 0 { [] } else { ticks.get(i - 1) ?? [] }
			delta = |key| {
				end = Decode.uint(row, key)
				start = Decode.uint(previous, key)
				if end >= start { end - start } else { 0 }
			}
			attempts = delta("attempted")
			parts = counters.map(delta)
			classified = parts.fold(0.U64, |a, b| a + b)
			all = parts.append(if attempts > classified { attempts - classified } else { 0 })
			elapsed = Decode.uint(row, "elapsed_ms")
			start = Decode.uint(previous, "elapsed_ms")
			x = 552 * start.to_f64() / last.to_f64()
			width = (552 * elapsed.to_f64() / last.to_f64() - x).max(1)
			total = attempts.max(classified).max(1).to_f64()
			boxes = all.fold({ y: 15.0, id: 0.U64, out: [] }, |held, n| {
				height = 56 * n.to_f64() / total
				color = shades.get(held.id) ?? "var(--muted)"
				pattern = if held.id == 1 or held.id == 3 { " stroke=\"var(--bg)\" stroke-width=\"0.7\" stroke-dasharray=\"2 2\"" } else { "" }
				box = "<rect x=\"${Draw.px(x + 38)}\" y=\"${Draw.px(held.y)}\" width=\"${Draw.px(width)}\" height=\"${Draw.px(height)}\" fill=\"${color}\"${pattern}/>"
				{ y: held.y + height, id: held.id + 1, out: held.out.append(box) }
			})
			fraction = |n| Fmt.fixed(n.to_f64() * 100 / total, 1)
			label = "${Fmt.fixed(start.to_f64() / 1000, 2)}–${Fmt.fixed(elapsed.to_f64() / 1000, 2)} s · ${attempts.to_str()} attempts · ${fraction(parts.get(2) ?? 0)}% accepted · ${fraction(parts.get(0) ?? 0)}% decode rejects · ${fraction(parts.get(1) ?? 0)}% property rejects"
			{
				boxes: Str.join_with(boxes.out, ""),
				hit: {
					id: "", label, x: (((x + 38 + width / 2) / 600) * 10000).round_to_u64_try() ?? 0, y: 4300,
					half_x: ((width / 1200) * 10000).round_to_u64_try() ?? 0, half_y: 2800,
				},
			}
		})
		svg = "<svg class=\"suite-ribbon\" viewBox=\"0 0 600 100\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"Share of inputs accepted or rejected by time\">${Str.join_with(segments.map(|s| s.boxes), "")}<text x=\"38\" y=\"92\">0 s</text><text x=\"590\" y=\"92\" text-anchor=\"end\">${Fmt.fixed(last.to_f64() / 1000, 2)} s</text></svg>"
		{ svg, hits: segments.map(|s| s.hit) }
	}

	region : Decode.Row -> Str
	region = |r| {
		name = Decode.text(r, "name")
		value = Decode.number(r, "peak_live_bytes") ?? 0
		baseline = Decode.number(r, "baseline_peak_live_bytes")
		ceiling = baseline ?? 0
		width = if ceiling == 0 and value == 0 { 0 } else { (value / value.max(ceiling) * 280).min(280) }
		marker = if ceiling > 0 { Draw.px(ceiling / value.max(ceiling) * 280) } else { "0" }
		stroke = if value > ceiling and baseline != Err(Missing) { "var(--bad)" } else { "var(--c0)" }
		label = "${name} · ${Fmt.unit(value, "bytes")}${match baseline { Ok(n) => " / ${Fmt.unit(n, "bytes")} baseline", Err(_) => "" }}"
		target = if ceiling > 0 { "<line x1=\"${marker}\" x2=\"${marker}\" y1=\"18\" y2=\"34\" stroke=\"var(--ink)\" stroke-dasharray=\"3 2\"/>" } else { "" }
		"<svg class=\"suite-meter\" viewBox=\"0 0 280 38\" role=\"img\" aria-label=\"${Fmt.xml(label)}\"><text x=\"0\" y=\"12\" fill=\"var(--ink)\">${Fmt.xml(label)}</text><rect x=\"0\" y=\"20\" width=\"280\" height=\"12\" fill=\"var(--line)\"/><rect x=\"0\" y=\"20\" width=\"${Draw.px(width)}\" height=\"12\" fill=\"${stroke}\"/>${target}</svg>"
	}
}
