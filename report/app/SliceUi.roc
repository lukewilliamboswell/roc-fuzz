import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode
import Chart
import ReportTable

SliceUi := [].{
	Plot : { uid : Str, title : Str, x : Str, y : Str, x_label : Str, y_label : Str, id : Str, label : Str, style : Chart.Style, scale : Chart.Scale }

	pick : Signal(ctx, List(Decode.Row)), Str, Str, Str, Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pick = |items, key, label, name, chosen| {
		choices = items.map(|rs| {
			unique = rs.fold({ seen: Set.empty(), out: [] }, |held, r| {
				id = Decode.text(r, key)
				if held.seen.contains(id) { held } else { { seen: held.seen.insert(id), out: held.out.append((id, Decode.text(r, label))) } }
			})
			unique.out
		})
		value = choices.map2(chosen.signal(), |rs, id| {
			rs.find_first(|(k, _)| k == id) ?? (rs.first() ?? ("", ""))
		})
		Html.div("toolbar", [
			Html.span_s(Engine.const(name), [Engine.class("muted")]),
			Html.select(
				Engine.const(name),
				value,
				choices,
				{ key: |(id, _)| id, label: |(id, text)| if text.is_empty() { id } else { text } },
				[],
				Engine.handle(|event| match event { Chose((id, _)) => [chosen.set(id)], NotOffered => [] }),
			),
		])
	}

	selected : Signal(ctx, List(Decode.Row)), Str, Engine.Cell(st, Str) -> Signal(ctx, Decode.Row)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	selected = |items, key, active| items.map2(active.signal(), |rs, id| rs.find_first(|r| Decode.text(r, key) == id) ?? (rs.first() ?? []))

	selected_rows : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Str, Str -> Signal(ctx, List(Decode.Row))
	selected_rows = |data, active, section, key| data.map2(active, |d, selected_| {
		id = Decode.text(selected_, key)
		Decode.rows(d, section).keep_if(|row| Decode.text(row, key) == id)
	})

	series : List(Decode.Row), Str, Str, Str, List((Str, Str)) -> List(Chart.Point)
	series = |rs, x, id, label, ys| {
		series_points = ys.map_with_index(|(key, title), idx|
			rs.fold([], |out, row| {
				coord = Chart.point(row, x, key, id, label, idx)
				out.concat(coord.map(|p| { ..p, label: "${p.label} · ${title} ${Decode.text(row, key)}" }))
			})
		)
		series_points.fold([], |out, ps| out.concat(ps))
	}

	plot : SliceUi.Plot, Signal(ctx, List(Decode.Row)), (Str -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	plot = |config, items, choose| {
		geometry = items.map(|rs|
			Chart.layout(
				config.uid,
				config.x_label,
				config.y_label,
				config.scale,
				config.style,
				SliceUi.series(rs, config.x, config.id, config.label, [(config.y, config.y_label)]),
			)
		)
		Chart.view(config.uid, config.title, geometry, choose)
	}

	detail : Str, Signal(ctx, Decode.Row), List(ReportTable.Column) -> Elem(ctx)
	detail = |title, row, columns| Html.section(title, "suite-panel", [
		Html.h3(title, ""),
		Engine.element("dl", [Engine.class("suite-details")], columns.map(|c|
			Html.div("", [
				Engine.element("dt", [], [Engine.text(c.label)]),
				Engine.element("dd", [], [Engine.text_s(row.map(|r| {
					value = Decode.text(r, c.key)
					if value.is_empty() { "—" } else { value }
				}))]),
			]),
		)),
	])
}
