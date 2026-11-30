import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import DrawModel
import SliceUi
import SuiteLenses
import ReportTable
import Fmt

ModelView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, active, event| {
		run = data.map(|d| Decode.first(d, "run"))
		depth = data.map(|d| Decode.rows(d, "frontier"))
		trace_steps = data.map(|d| Decode.rows(d, "traces"))
		edges = data.map(|d| Decode.rows(d, "edges"))
		rules = data.map(|d| Decode.rows(d, "rules"))
		available = rules.map(|rs| rs.keep_if(|r| !Decode.text(r, "shortest_trace_id").is_empty()))
		first = SliceUi.selected(available, "shortest_trace_id", active)
		# The selected rule stores shortest_trace_id while step rows store trace_id.
		selected_trace = trace_steps.map2(
			first,
			|steps, r| {
				id = Decode.text(r, "shortest_trace_id")
				wanted = if id.is_empty() {
					Decode.text(steps.first() ?? [], "trace_id")
				} else {
					id
				}
				steps.keep_if(|s| Decode.text(s, "trace_id") == wanted)
			},
		)

		frontier = depth.map2(run, DrawModel.frontier)
		visible_edges = edges.map2(event.signal(), |rs, name| rs.keep_if(|r| name.is_empty() or Decode.text(r, "event_name") == name))
		Engine.state(
			"",
			|lens| {
				document = data.lift()
				steps = trace_steps.lift()
				graph_edges = edges.lift()
				filtered_edges = visible_edges.lift()
				options = available.lift()
				trace = selected_trace.lift()
				rule_rows = rules.lift()
				shown = lens.signal().map2(
					steps,
					|current, rs| if current.is_empty() {
						if rs.is_empty() {
							"Search coverage"
						} else {
							"Witness trace"
						}
					} else {
						current
					},
				)
				lenses = ["Witness trace", "Search coverage", "Transitions"]
				Html.div(
					"suite-discipline",
					[
						SuiteLenses.bar(lenses, shown, lens, []),
						Engine.switch(
							shown,
							lenses,
							|view_name| match view_name {
								"Witness trace" => Engine.when(
									steps.map(|rs| !rs.is_empty()),
									|| Html.section(
										"Shortest recorded trace",
										"suite-panel",
										[
											Html.h2_s(trace.map(|rs| "Shortest recorded trace (${(rs.len().max(1) - 1).to_str()} steps)"), []),
											Html.p_s(run.lift().map(ModelView.horizon), [Engine.class("bench-section-note"), Engine.test_id("model-horizon")]),
											SliceUi.pick(options, "shortest_trace_id", "name", "Rule witness", active),
											ModelView.filmstrip(trace),
										],
									),
									|| Html.p("No witness trace was recorded.", "muted"),
								)
								"Transitions" => Html.div(
									"suite-lenses",
									[
										Engine.when(
											graph_edges.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Small-world transitions",
												"suite-panel",
												[
													Chart.view("model-graph", "Small-world transitions", graph_edges.map(ModelView.graph), |name| [event.set(name)]),
													SliceUi.pick(graph_edges.map(|rs| [[("event_name", ""), ("label", "All transitions")]].concat(rs.map(|r| r.append(("label", Decode.text(r, "event_name")))))), "event_name", "label", "Transition", event),
													ReportTable.named("Transition edges", [ModelView.col("from_label", "From"), ModelView.col("event_name", "Event"), ModelView.col("to_label", "To"), ModelView.col("transition_count", "Count")], filtered_edges),
												],
											),
											|| Engine.text(""),
										),
										Engine.when(document.map(|d| !Decode.rows(d, "companion").is_empty()), || ModelView.companion(document), || Engine.text("")),
										ReportTable.named("Event activity", [ModelView.col("event_name", "Event"), ModelView.col("times_enabled", "Enabled"), ModelView.col("times_taken", "Taken"), ModelView.col("self_loops", "Self-loops"), ModelView.col("times_disabled", "Disabled"), ModelView.col("rules_violated_json", "Rules violated"), ModelView.col("rules_reached_json", "Rules reached")], document.map(|d| Decode.rows(d, "events"))),
									],
								)
								_ => Html.div(
									"suite-split-equal",
									[
										Html.div(
											"suite-panel",
											[
												Html.p_s(run.lift().map(ModelView.horizon), [Engine.class("bench-section-note"), Engine.test_id("model-horizon")]),
												Chart.view("model-frontier", "States found by depth", frontier.lift(), |_| []),
											],
										),
										ReportTable.named("Rules checked", [ModelView.col("name", "Rule"), ModelView.col("rule_kind", "Kind"), ModelView.col("verdict", "Verdict"), ModelView.col("hit_count", "Hits")], rule_rows),
									],
								)
							},
						),
					],
				)
			},
		)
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
	filmstrip = |steps| Engine.remount_on(
		steps.map(|rs| Decode.text(rs.first() ?? [], "trace_id")),
		|| Engine.state(
			0.U64,
			|cursor| {
				rs = steps.lift()
				chosen = rs.map2(cursor.signal(), |xs, i| xs.get(i) ?? [])
				count = rs.map(|xs| xs.len())
				left = Engine.Chord.plain("ArrowLeft")
				right = Engine.Chord.plain("ArrowRight")
				Html.div_attrs(
					[
						Engine.class("suite-filmstrip"),
						Engine.attr("tabindex", "0"),
						Html.aria_label("Trace steps. Use the left and right arrows to step."),
						Engine.on_key(
							{ keymap: Engine.const(Engine.Keymap.prevent([left, right])) },
							cursor.set_value_by(
								count,
								|i, n, press|
									if press.heard == left {
										if i == 0 {
											0
										} else {
											i - 1
										}
									} else if i + 1 < n {
										i + 1
									} else {
										i
									},
							),
						),
					],
					[
						Html.div(
							"toolbar",
							[
								Html.action_button(
									Engine.const("Previous step"),
									cursor.signal().map(|i| i == 0),
									[],
									cursor.update(
										|i| if i == 0 {
											0
										} else {
											i - 1
										},
									),
								),
								Html.p_s(cursor.signal().map2(count, |i, n| "Step ${(i + 1).to_str()} of ${n.to_str()}"), [Engine.class("muted")]),
								Html.action_button(
									Engine.const("Next step"),
									cursor.signal().map2(count, |i, n| i + 1 >= n),
									[],
									cursor.update_by(
										count,
										|i, n| if i + 1 < n {
											i + 1
										} else {
											i
										},
									),
								),
							],
						),
						Html.div(
							"suite-step-buttons suite-trace-cards",
							[
								Engine.each(
									rs.map(|xs| xs.map_with_index(|r, i| (i, r))),
									|(i, _)| i.to_str(),
									|r| {
										step = r.field(|(i, _)| i)
										n = cursor.signal().lift_row()
										Html.button_s(
											r.field(
												|(i, entry)| if i == 0 {
													"Start"
												} else {
													"Step ${i.to_str()} · ${Decode.text(entry, "event_name")}"
												},
											),
											[
												Engine.class_s(
													step.map2(
														n,
														|i, active| if i == active {
															"chip active"
														} else {
															"chip"
														},
													),
												),
											],
											cursor.lift_row().update_by(step, |_, i| i),
										)
									},
								),
							],
						),
						Html.div(
							"suite-twin",
							[
								ModelView.state_change(chosen),
								Html.section(
									"Possible events",
									"suite-panel",
									[
										ModelView.event_list("Enabled", chosen, "enabled_events_json"),
										ModelView.event_list("Disabled", chosen, "disabled_events_json"),
										ModelView.event_list("Rules triggered", chosen, "rules_triggered_json"),
									],
								),
							],
						),
					],
				)
			},
		),
	)

	Change : { field : Str, before : Str, after : Str }

	changes : Decode.Row -> List(ModelView.Change)
	changes = |step| Decode.object_text(Decode.text(step, "diff_json")).map(|(field, json)| {
		pair = Decode.list_text(json)
		{ field, before: pair.get(0) ?? "", after: pair.get(1) ?? "" }
	})

	summary : Decode.Row, Str -> Str
	summary = |step, key| {
		text = Decode.text(step, key)
		decoded = Decode.object_text(text)
		value = Decode.text(decoded, "summary")
		if value.is_empty() { text } else { value }
	}

	state_change : Signal(ctx, Decode.Row) -> Elem(ctx)
	state_change = |step| Html.section("State change", "suite-panel", [
		Html.h3("State change", ""),
		Html.div("suite-twin", [
			Html.div("", [Engine.element("h4", [], [Engine.text("Before")]), Html.pre_s(step.map(|r| ModelView.summary(r, "state_before_json")), [Engine.class("suite-source")])]),
			Html.div("", [Engine.element("h4", [], [Engine.text("After")]), Html.pre_s(step.map(|r| ModelView.summary(r, "state_after_json")), [Engine.class("suite-source")])]),
		]),
		Engine.each(step.map(ModelView.changes), |change| change.field, |r| {
			cl = r.field(|c| if c.before.is_empty() { "suite-added" } else if c.after.is_empty() { "suite-removed" } else { "suite-changed" })
			Html.p_s(r.field(|c| {
				before = if c.before.is_empty() { "—" } else { c.before }
				after = if c.after.is_empty() { "—" } else { c.after }
				"${c.field} · ${before} → ${after}"
			}), [Engine.class_s(cl), Engine.test_id("model-field-change")])
		}),
	])

	event_list : Str, Signal(ctx, Decode.Row), Str -> Elem(ctx)
	event_list = |label, step, key| Html.div("", [
		Engine.element("h4", [], [Engine.text(label)]),
		Html.p_s(step.map(|r| {
			events = Decode.list_text(Decode.text(r, key))
			if events.is_empty() { "None recorded" } else { Str.join_with(events, " · ") }
		}), []),
	])

	companion : Signal(ctx, Decode.Slice) -> Elem(ctx)
	companion = |data| Html.section("Paired fuzz target", "suite-panel", [
		SliceUi.detail("Paired fuzz target", data.map(|d| Decode.first(d, "companion")), [ModelView.col("name", "Target"), ModelView.col("outside_rejects", "Outside rejects"), ModelView.col("trace_len_p50", "Median trace length"), ModelView.col("trace_len_max", "Longest trace")]),
		ReportTable.named("Goals reached while fuzzing", [ModelView.col("name", "Goal"), ModelView.col("reached", "Reached"), ModelView.col("hit_inputs", "Inputs")], data.map(|d| Decode.rows(d, "companion_goals"))),
		ReportTable.named("Trace length distribution", [ModelView.col("minimum", "From"), ModelView.col("maximum", "Through"), ModelView.col("count", "Traces")], data.map(|d| Decode.rows(d, "companion_histogram"))),
	])

	graph : List(Decode.Row) -> Chart.Layout
	graph = |edges| {
		nodes = edges.fold([], |xs, edge| {
			from = { id: Decode.text(edge, "from_state_id"), title: Decode.text(edge, "from_label"), depth: Decode.uint(edge, "from_depth") }
			to = { id: Decode.text(edge, "to_state_id"), title: Decode.text(edge, "to_label"), depth: Decode.uint(edge, "to_depth") }
			w_from = if xs.any(|n| n.id == from.id) { xs } else { xs.append(from) }
			if w_from.any(|n| n.id == to.id) { w_from } else { w_from.append(to) }
		})
		if nodes.is_empty() or nodes.len() > 40 { return { svg: "", hits: [] } }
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
			event_name = Decode.text(edge, "event_name")
			style = if Decode.text(edge, "on_counterexample") == "1" { "stroke=\"var(--bad)\" stroke-width=\"2\"" } else { "stroke=\"var(--muted)\" stroke-dasharray=\"3 3\"" }
			x = (a.x + b.x) // 2
			y = (a.y + b.y) // 2
			{
				shape: "<line x1=\"${a.x.to_str()}\" y1=\"${a.y.to_str()}\" x2=\"${b.x.to_str()}\" y2=\"${b.y.to_str()}\" ${style}/><circle cx=\"${x.to_str()}\" cy=\"${y.to_str()}\" r=\"3\" fill=\"var(--muted)\"/>",
				hit: {
					x: x * 10000 // 600, y: y * 10000 // 260, half_x: 220, half_y: 270, id: event_name,
					label: "${Decode.text(edge, "from_label")} → ${Decode.text(edge, "to_label")} · ${event_name}",
				},
			}
		})
		dots = nodes.map(|n| {
			p = pos(n.id)
			"<circle cx=\"${p.x.to_str()}\" cy=\"${p.y.to_str()}\" r=\"5\" fill=\"var(--c0)\"><title>${Fmt.xml(n.title)}</title></circle>"
		})
		{
			svg: "<svg class=\"suite-svg\" viewBox=\"0 0 600 260\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"State-transition graph\">${Str.join_with(arcs.map(|a| a.shape), "")}${Str.join_with(dots, "")}</svg>",
			hits: arcs.map(|a| a.hit),
		}
	}
}
