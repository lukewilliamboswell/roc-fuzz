import Chart
import Decode
import Draw
import Fmt

DrawModel := [].{
	frontier : List(Decode.Row), Decode.Row -> Chart.Layout
	frontier = |depth, run| {
		if depth.is_empty() { return { svg: "<p class=\"muted\">No frontier counts recorded.</p>", hits: [] } }
		series = ["new_states", "revisited_transitions", "self_loops"]
		sizes = depth.map(|r| series.map(|key| Decode.uint(r, key)))
		maximum = sizes.fold(1.U64, |max_, parts| max_.max(parts.fold(0.U64, |a, n| a + n))).to_f64()
		pitch = 485 / depth.len().to_f64()
		width = pitch.min(34)
		shades = ["var(--c0)", "var(--muted)", "var(--warnc)"]
		stacks = sizes.map_with_index(|parts, i| {
			row = depth.get(i) ?? []
			i_d = Decode.text(row, "depth")
			center = 70 + pitch * (i.to_f64() + 0.5)
			x = center - width / 2
			bars = parts.fold({ y: 177.0, n: 0.U64, boxes: [] }, |state, v| {
				height = 152 * v.to_f64() / maximum
				y = state.y - height
				fill = shades.get(state.n) ?? "var(--muted)"
				dash = if state.n == 1 { " stroke=\"var(--panel)\" stroke-dasharray=\"2 2\"" } else { "" }
				box = "<rect x=\"${Draw.px(x)}\" y=\"${Draw.px(y)}\" width=\"${Draw.px(width)}\" height=\"${Draw.px(height)}\" fill=\"${fill}\"${dash}/>"
				{ y, n: state.n + 1, boxes: state.boxes.append(box) }
			})
			visible_label = if depth.len() < 14 or i % (depth.len() // 10 + 1) == 0 { "<text x=\"${Draw.px(center)}\" y=\"195\" text-anchor=\"middle\">${Fmt.xml(i_d)}</text>" } else { "" }
			{
				shapes: "${Str.join_with(bars.boxes, "")}${visible_label}",
				hit: {
					id: "",
					label: "Depth ${i_d} · ${Decode.text(row, "new_states")} new states · ${Decode.text(row, "revisited_transitions")} revisited transitions · ${Decode.text(row, "self_loops")} self-loops",
					x: (center * 10000 / 600).round_to_u64_try() ?? 0,
					y: ((bars.y + 177) * 5000 / 230).round_to_u64_try() ?? 0,
					half_x: (width * 5000 / 600).round_to_u64_try() ?? 0,
					half_y: ((177 - bars.y) * 5000 / 230).round_to_u64_try() ?? 0,
				},
			}
		})
		ticks = Chart.ticks(0, maximum).map(|n| {
			y = Draw.px(177 - 152 * n / maximum)
			"<path class=\"grid\" d=\"M 70 ${y} H 555\"/><text x=\"64\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${Fmt.fixed(n, 0)}</text>"
		})
		extent = Decode.text(run, "extent")
		horizon = match extent {
			"Exhausted" => "<line x1=\"555\" x2=\"555\" y1=\"22\" y2=\"177\" stroke=\"var(--ok)\" stroke-width=\"2\"/>"
			"Bounded" => "<line x1=\"555\" x2=\"555\" y1=\"22\" y2=\"177\" stroke=\"var(--warnc)\" stroke-width=\"2\" stroke-dasharray=\"4 4\"/>"
			_ => ""
		}
		svg = "<svg class=\"suite-svg\" viewBox=\"0 0 600 230\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"States and transitions by depth\">${Str.join_with(ticks, "")}${Str.join_with(stacks.map(|p| p.shapes), "")}${horizon}<text x=\"312\" y=\"218\" text-anchor=\"middle\">Depth</text></svg>"
		{ svg, hits: stacks.map(|p| p.hit) }
	}
}
