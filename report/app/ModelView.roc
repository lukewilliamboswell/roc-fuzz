import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import SliceUi
import ReportTable
import Fmt

ModelView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, active| {
		run = data.map(|d| Decode.first(d, "run"))
		depth = data.map(|d| Decode.rows(d, "frontier"))
		trace_steps = data.map(|d| Decode.rows(d, "traces"))
		edges = data.map(|d| Decode.rows(d, "edges"))
		rules = data.map(|d| Decode.rows(d, "rules"))
		available = rules.map(|rs| rs.keep_if(|r| !Decode.text(r, "shortest_trace_id").is_empty()))
		first = SliceUi.selected(available, "shortest_trace_id", active)
		trace = SliceUi.selected_rows(data, first, "traces", "trace_id")
		# The selected rule stores shortest_trace_id while step rows store trace_id.
		selected_trace = trace_steps.map2(first, |steps, r| {
			id = Decode.text(r, "shortest_trace_id")
			steps.keep_if(|s| !id.is_empty() and Decode.text(s, "trace_id") == id)
		})
		frontier = depth.map(|rs| Chart.layout(
			"model-frontier",
			"Depth",
			"States and transitions",
			Linear,
			Bars,
			SliceUi.series(rs, "depth", "", "depth", [("new_states", "new states"), ("revisited_transitions", "revisited transitions"), ("self_loops", "self loops")]).map(|p| { ..p, x: p.x + (p.series.to_f64() - 1) * 0.18 }),
		))
		Html.div("suite-lenses", [
			Html.p_s(run.map(ModelView.horizon), [Engine.class("banner info"), Engine.test_id("model-horizon")]),
			Html.div("suite-panel", [
				Chart.view("model-frontier", "Search frontier by depth", frontier, |_| []),
				Html.p("Bars at each depth show new states, revisited transitions, and self-loops from left to right.", "muted"),
			]),
			ReportTable.named("Rules", [ModelView.col("name", "Rule"), ModelView.col("rule_kind", "Kind"), ModelView.col("verdict", "Verdict"), ModelView.col("hit_count", "Hits")], rules),
			Engine.when(trace_steps.map(|rs| !rs.is_empty()), || Html.section("Shortest traces", "suite-panel", [
				Html.h3("Shortest traces", ""),
				SliceUi.pick(available, "shortest_trace_id", "name", "Rule witness", active),
				ModelView.filmstrip(selected_trace.map2(trace, |rs, fallback| if rs.is_empty() { fallback } else { rs })),
			]), || Engine.text("")),
			Engine.when(edges.map(|rs| !rs.is_empty()), || Html.section("Small-world transitions", "suite-panel", [
				Html.h3("Small-world transitions", ""),
				Html.unsafe_html("div", [], edges.map(ModelView.graph)),
				ReportTable.named("Transition edges", [ModelView.col("from_label", "From"), ModelView.col("event_name", "Event"), ModelView.col("to_label", "To"), ModelView.col("transition_count", "Count")], edges),
			]), || Engine.text("")),
			ReportTable.named("Event activity", [ModelView.col("event_name", "Event"), ModelView.col("times_enabled", "Enabled"), ModelView.col("times_taken", "Taken"), ModelView.col("self_loops", "Self-loops"), ModelView.col("times_disabled", "Disabled")], data.map(|d| Decode.rows(d, "events"))),
		])
	}

	horizon : Decode.Row -> Str
	horizon = |run| {
		states = Decode.text(run, "total_states")
		match Decode.text(run, "extent") {
			"Exhausted" => "Exhausted · no open states · ${states} unique states"
			"Bounded" => "Bounded at depth ${Decode.text(run, "depth_limit")} · ${states} unique states · the search made no claim beyond this depth"
			_ => Decode.text(run, "verdict")
		}
	}

	filmstrip : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	filmstrip = |steps| Engine.remount_on(steps.map(|rs| Decode.text(rs.first() ?? [], "trace_id")), || Engine.state(0.U64, |cursor| {
		rs = steps.lift()
		chosen = rs.map2(cursor.signal(), |xs, i| xs.get(i) ?? [])
		count = rs.map(|xs| xs.len())
		Html.div("suite-filmstrip", [
			Html.div("toolbar", [
				Html.action_button(Engine.const("Previous step"), cursor.signal().map(|i| i == 0), [], cursor.update(|i| if i == 0 { 0 } else { i - 1 })),
				Html.p_s(cursor.signal().map2(count, |i, n| "Step ${(i + 1).to_str()} of ${n.to_str()}"), [Engine.class("muted")]),
				Html.action_button(Engine.const("Next step"), cursor.signal().map2(count, |i, n| i + 1 >= n), [], cursor.update_by(count, |i, n| if i + 1 < n { i + 1 } else { i })),
			]),
			Html.p_s(chosen.map(|r| Decode.text(r, "event_name")), [Engine.class("suite-step-event")]),
			Html.div("suite-twin", [
				SliceUi.detail("State change", chosen, [ModelView.col("state_before_json", "Before"), ModelView.col("state_after_json", "After"), ModelView.col("diff_json", "Changed fields")]),
				SliceUi.detail("Possible events", chosen, [ModelView.col("enabled_events_json", "Enabled"), ModelView.col("disabled_events_json", "Disabled"), ModelView.col("rules_triggered_json", "Rules triggered")]),
			]),
		])
	}))

	graph : List(Decode.Row) -> Str
	graph = |edges| {
		nodes = edges.fold([], |xs, edge| {
			from = { id: Decode.text(edge, "from_state_id"), title: Decode.text(edge, "from_label"), depth: Decode.uint(edge, "from_depth") }
			to = { id: Decode.text(edge, "to_state_id"), title: Decode.text(edge, "to_label"), depth: Decode.uint(edge, "to_depth") }
			w_from = if xs.any(|n| n.id == from.id) { xs } else { xs.append(from) }
			if w_from.any(|n| n.id == to.id) { w_from } else { w_from.append(to) }
		})
		if nodes.is_empty() or nodes.len() > 40 { return "" }
		max_depth = nodes.fold(1.U64, |m, n| m.max(n.depth)).min(40)
		pos = |id| {
			n = nodes.find_first(|node| node.id == id) ?? { id, title: id, depth: 0 }
			layer = nodes.keep_if(|node| node.depth == n.depth)
			index = layer.fold({ ordinal: 0.U64, seen: False }, |m, node| if m.seen { m } else if node.id == id { { ..m, seen: True } } else { { ..m, ordinal: m.ordinal + 1 } }).ordinal
			{ x: 40 + n.depth.min(max_depth) * 520 // max_depth, y: 20 + (index + 1) * 220 // (layer.len() + 1) }
		}
		arcs = edges.map(|edge| {
			a = pos(Decode.text(edge, "from_state_id"))
			b = pos(Decode.text(edge, "to_state_id"))
			style = if Decode.text(edge, "on_counterexample") == "1" { "stroke=\"var(--bad)\" stroke-width=\"2\"" } else { "stroke=\"var(--muted)\" stroke-dasharray=\"3 3\"" }
			"<line x1=\"${a.x.to_str()}\" y1=\"${a.y.to_str()}\" x2=\"${b.x.to_str()}\" y2=\"${b.y.to_str()}\" ${style}/>"
		})
		dots = nodes.map(|n| {
			p = pos(n.id)
			"<circle cx=\"${p.x.to_str()}\" cy=\"${p.y.to_str()}\" r=\"5\" fill=\"var(--c0)\"><title>${Fmt.xml(n.title)}</title></circle>"
		})
		"<svg class=\"suite-svg\" viewBox=\"0 0 600 260\" role=\"img\" aria-label=\"State-transition graph\">${Str.join_with(arcs, "")}${Str.join_with(dots, "")}</svg>"
	}
}
