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
		pitch = 475 / depth.len().to_f64()
		width = pitch.min(34)
		shades = ["var(--c0)", "var(--muted)", "var(--warnc)"]
		stacks = sizes.map_with_index(|parts, i| {
			row = depth.get(i) ?? []
			i_d = Decode.text(row, "depth")
			center = 74 + pitch * (i.to_f64() + 0.5)
			x = center - width / 2
			bars = parts.fold({ y: 185.0, n: 0.U64, boxes: [] }, |state, v| {
				height = 148 * v.to_f64() / maximum
				y = state.y - height
				fill = shades.get(state.n) ?? "var(--muted)"
				dash = if state.n == 1 { " stroke=\"var(--panel)\" stroke-dasharray=\"2 2\"" } else { "" }
				box = if v == 0 { "" } else { "<rect x=\"${Draw.px(x)}\" y=\"${Draw.px(y)}\" width=\"${Draw.px(width)}\" height=\"${Draw.px(height)}\" rx=\"1\" fill=\"${fill}\"${dash}/>" }
				{ y, n: state.n + 1, boxes: state.boxes.append(box) }
			})
			visible_label = if depth.len() < 14 or i % (depth.len() // 10 + 1) == 0 { "<text x=\"${Draw.px(center)}\" y=\"202\" text-anchor=\"middle\" font-size=\"10.5\">${Fmt.xml(i_d)}</text>" } else { "" }
			deadlocks = Decode.uint(row, "deadlocks")
			dead_txt = if deadlocks > 0 { " · ${Fmt.grouped(deadlocks)} deadlocks" } else { "" }
			{
				shapes: "${Str.join_with(bars.boxes, "")}${visible_label}",
				hit: {
					id: "",
					label: "Depth ${i_d} · ${Fmt.grouped(Decode.uint(row, "new_states"))} new states · ${Fmt.grouped(Decode.uint(row, "revisited_transitions"))} revisited · ${Fmt.grouped(Decode.uint(row, "self_loops"))} self-loops${dead_txt}",
					x: (center * 10000 / 600).round_to_u64_try() ?? 0,
					y: ((bars.y + 185) * 5000 / 240).round_to_u64_try() ?? 0,
					half_x: (width * 5000 / 600).round_to_u64_try() ?? 0,
					half_y: ((185 - bars.y) * 5000 / 240).round_to_u64_try() ?? 0,
				},
			}
		})
		ticks = Chart.ticks(0, maximum).map(|n| {
			y = Draw.px(185 - 148 * n / maximum)
			"<path class=\"grid\" d=\"M 74 ${y} H 549\"/><text x=\"67\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\" font-size=\"10\">${Fmt.compact(n)}</text>"
		})
		extent = Decode.text(run, "extent")
		horizon = match extent {
			"Exhausted" => "<line x1=\"549\" x2=\"549\" y1=\"32\" y2=\"185\" stroke=\"var(--ok)\" stroke-width=\"2\"/><text x=\"545\" y=\"28\" text-anchor=\"end\" font-size=\"10\" fill=\"var(--ok)\">Exhausted</text>"
			"Bounded" => "<line x1=\"549\" x2=\"549\" y1=\"32\" y2=\"185\" stroke=\"var(--warnc)\" stroke-width=\"2\" stroke-dasharray=\"4 3\"/><text x=\"545\" y=\"28\" text-anchor=\"end\" font-size=\"10\" fill=\"var(--warnc)\">Depth limit</text>"
			_ => ""
		}
		legend = "<rect x=\"74\" y=\"10\" width=\"9\" height=\"9\" rx=\"2\" fill=\"var(--c0)\"/><text x=\"87\" y=\"18\" font-size=\"10\" fill=\"var(--muted)\">New states</text><rect x=\"162\" y=\"10\" width=\"9\" height=\"9\" rx=\"2\" fill=\"var(--muted)\"/><text x=\"175\" y=\"18\" font-size=\"10\" fill=\"var(--muted)\">Revisited</text><rect x=\"240\" y=\"10\" width=\"9\" height=\"9\" rx=\"2\" fill=\"var(--warnc)\"/><text x=\"253\" y=\"18\" font-size=\"10\" fill=\"var(--muted)\">Self-loops</text>"
		svg = "<svg class=\"suite-svg\" viewBox=\"0 0 600 240\" role=\"img\" aria-label=\"States and transitions by depth\">${legend}${Str.join_with(ticks, "")}<path d=\"M 74 37 V 185 H 549\" fill=\"none\" stroke=\"var(--line)\"/>${Str.join_with(stacks.map(|p| p.shapes), "")}${horizon}<text x=\"16\" y=\"110\" text-anchor=\"middle\" font-size=\"10\" fill=\"var(--muted)\" transform=\"rotate(-90 16 110)\">States / transitions</text><text x=\"312\" y=\"226\" text-anchor=\"middle\" font-size=\"11\" fill=\"var(--muted)\">Search depth</text></svg>"
		{ svg, hits: stacks.map(|p| p.hit) }
	}
}
