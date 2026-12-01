import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import Draw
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
											ModelView.filmstrip(trace, document.map(|d| Decode.text(Decode.first(d, "target"), "status") == "finding"), run.lift()),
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
													Html.div("suite-plot-legend", [
														Html.p("Start state", "plot-key typical"),
														Html.p("At-rest state", "plot-key accepted"),
														Html.p("Stranded state", "plot-key budget"),
														Html.p("Counterexample edge", "plot-key worst"),
													]),
													SliceUi.pick(graph_edges.map(|rs| [[("event_name", ""), ("label", "All transitions")]].concat(rs.map(|r| r.append(("label", Decode.text(r, "event_name")))))), "event_name", "label", "Transition", event),
													ReportTable.named("Transition edges", [ModelView.col("from_label", "From"), ModelView.col("event_name", "Event"), ModelView.col("to_label", "To"), ModelView.col("transition_count", "Count")], filtered_edges),
												],
											),
											|| Engine.text(""),
										),
										Engine.when(document.map(|d| !Decode.rows(d, "companion").is_empty()), || ModelView.companion(document), || Engine.text("")),
										ReportTable.named(
											"Event activity",
											[
												ModelView.col("event_name", "Event"),
												ModelView.col("times_enabled", "Enabled"),
												ModelView.col("times_taken", "Taken"),
												ModelView.col("self_loops", "Self-loops"),
												ModelView.col("times_disabled", "Disabled"),
												ModelView.col("violated_fmt", "Rules violated"),
												ModelView.col("reached_fmt", "Rules reached"),
											],
											document.map(|d| Decode.rows(d, "events").map(|r| {
												fmt_list = |k| {
													items = Decode.list_text(Decode.text(r, k))
													if items.is_empty() { "—" } else { Str.join_with(items, ", ") }
												}
												r.concat([("violated_fmt", fmt_list("rules_violated_json")), ("reached_fmt", fmt_list("rules_reached_json"))])
											})),
										),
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
										ReportTable.named(
											"Rules checked",
											[ModelView.col("name", "Rule"), ModelView.col("kind_fmt", "Kind"), ModelView.col("verdict_fmt", "Verdict"), ModelView.col("hit_count", "Hits")],
											rule_rows.map(|rs| rs.map(|r| {
												kind_fmt = match Decode.text(r, "rule_kind") {
													"invariant" | "always" => "Always holds"
													"step_always" => "Step always holds"
													"at_rest" => "At rest when halted"
													"always_reachable" => "Always reachable"
													"eventually" => "Must eventually hold"
													"leads_to" => "Response (leads to)"
													"weakly_fair" => "Weak fairness assumption"
													"strongly_fair" => "Strong fairness assumption"
													"never" => "Must never happen"
													"goal" | "sometimes" | "step_sometimes" | "reach" => "Reachable scenario"
													"liveness" => "Must eventually recover"
													other => other.replace_each("_", " ")
												}
												verdict_fmt = match Decode.text(r, "verdict") {
													"passed" | "verified" | "held" => "✓ Passed"
													"reached" => "✓ Reached"
													"violated" | "failed" | "finding" => "! Violated"
													"stranded" => "! Stranded"
													"unfulfilled" => "! Unfulfilled"
													"unreached" => "! Never reached"
													"assumption" => "Assumed fair"
													"bounded" | "passed_bounded" => "◐ Passed within depth limit"
													other => other.replace_each("_", " ")
												}
												r.concat([("kind_fmt", kind_fmt), ("verdict_fmt", verdict_fmt)])
											})),
										),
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
		mode = Decode.text(run, "mode")
		verdict_ = Decode.text(run, "verdict")
		extent = Decode.text(run, "extent")
		depth_lim = Decode.text(run, "depth_limit")
		k_bound = Decode.text(run, "k_bound")
		actions = Decode.text(run, "actions_checked")
		cycle_start = Decode.text(run, "cycle_start_step")
		bounded_why = Decode.text(run, "bounded_reason")
		por_off = Decode.text(run, "por_disabled_reason")
		dedup = Decode.text(run, "dedup_mode")
		extras = Str.join_with(
			[
				if k_bound.is_empty() { "" } else { "k = ${k_bound}" },
				if actions.is_empty() { "" } else { "${actions} actions checked" },
				if bounded_why.is_empty() or bounded_why == "None" { "" } else { "stopped by ${bounded_why}" },
				if por_off.is_empty() { "" } else { "POR off (${por_off})" },
				if dedup.is_empty() or dedup == "Exact" { "" } else { "dedup: ${dedup}" },
			].drop_if(Str.is_empty),
			" · ",
		)
		base = if verdict_ == "Crashed" {
			"Crashed during verification · pre-crash snapshot recovered"
		} else if mode.starts_with("symbolic_") {
			match verdict_ {
				"Proved" => "Symbolically proved across all reachable states"
				"Holds" => "Bounded symbolic check held up to k = ${if k_bound.is_empty() { depth_lim } else { k_bound }} · no unbounded proof"
				"NotInductive" => "Invariant is not inductive · reachable or unreachable spurious predecessor"
				"Stuck" => "Deadlock candidate in inductive step · verify reachability from init"
				"StepCrashes" | "InductiveCrashes" | "BaseCrashes" => "Transition crashes under symbolic assignment"
				"WeakProgressWitness" => "Parameterized progress witness missed a valid step"
				"GaveUp" => "Symbolic solver reached its conflict budget"
				_ => "${mode.replace_each("_", " ")} · ${verdict_}"
			}
		} else if verdict_ == "Unfulfilled" {
			if cycle_start.is_empty() {
				"Unfulfilled liveness · ${states} unique states · finite halting trace"
			} else {
				"Unfulfilled liveness · ${states} unique states · repeating lasso cycle starts at step ${cycle_start}"
			}
		} else {
			match extent {
				"Exhausted" => "Exhausted · no open states · ${states} unique states"
				"Bounded" => "Bounded at depth ${depth_lim} · ${states} unique states · the search made no claim beyond this depth"
				_ => verdict_
			}
		}
		if extras.is_empty() { base } else { "${base} · ${extras}" }
	}

	filmstrip : Signal(ctx, List(Decode.Row)), Signal(ctx, Bool), Signal(ctx, Decode.Row) -> Elem(ctx)
	filmstrip = |steps, finding, run_row| Engine.remount_on(steps.map(|rs| Decode.text(rs.first() ?? [], "trace_id")), || Engine.state(U64.highest, |cursor| {
		rows = steps.lift()
		cycle_start_sig = run_row.lift().map(|r| Decode.uint(r, "cycle_start_step"))
		position = { rows, finding: finding.lift(), picked: cursor.signal() }.Engine.Signal.map(|r| {
			last = r.rows.len().max(1) - 1
			index = if r.picked == U64.highest { if r.finding { last } else { 0 } } else { r.picked.min(last) }
			{ index, last }
		})
		chosen = rows.map2(position, |rs, pos| rs.get(pos.index) ?? [])
		lasso_info = rows.map2(cycle_start_sig, |rs, cs| {
			has_cycle = cs > 0 or rs.any(|r| Decode.text(r, "trace_purpose") == "lasso_cycle")
			has_crash = rs.any(|r| Decode.text(r, "trace_purpose") == "crash_trace")
			if has_crash {
				"Recovered pre-crash trace snapshot"
			} else if has_cycle {
				effective = if cs > 0 {
					cs
				} else {
					rs.fold({ found: 0.U64, idx: 0.U64 }, |acc, r| if acc.found > 0 { acc } else if acc.idx > 0 and Decode.text(r, "trace_purpose") == "lasso_cycle" { { found: acc.idx, idx: acc.idx + 1 } } else { { ..acc, idx: acc.idx + 1 } }).found
				}
				if effective > 0 { "Lasso cycle repeats from Step ${effective.to_str()}" } else { "Fairness lasso counterexample" }
			} else {
				""
			}
		})
		loop_target = rows.map2(cycle_start_sig, |rs, cs| {
			last = rs.len().max(1) - 1
			effective = if cs > 0 {
				cs
			} else {
				rs.fold({ found: 0.U64, idx: 0.U64 }, |acc, r| if acc.found > 0 { acc } else if acc.idx > 0 and Decode.text(r, "trace_purpose") == "lasso_cycle" { { found: acc.idx, idx: acc.idx + 1 } } else { { ..acc, idx: acc.idx + 1 } }).found
			}
			if effective > 0 and effective <= last { Ok(effective) } else { Err(NoLasso) }
		})
		left = Engine.Chord.plain("ArrowLeft")
		right = Engine.Chord.plain("ArrowRight")
		Html.div_attrs([
			Engine.class("suite-filmstrip"),
			Engine.attr("tabindex", "0"),
			Html.aria_label("Trace steps. Use the left and right arrows to step."),
			Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([left, right])) }, cursor.set_value_by(position, |_, pos, press|
				if press.heard == left { pos.index.max(1) - 1 } else { (pos.index + 1).min(pos.last) }
			)),
		], [
			Html.div("suite-trace-toolbar", [
				Html.div("suite-crumb", [
					Html.p_s(position.map(|pos| "Step ${pos.index.to_str()} of ${pos.last.to_str()}"), [Engine.class("muted")]),
					Engine.when(lasso_info.map(|s| !s.is_empty()), || Html.span_s(lasso_info, [Engine.class("suite-event-chip warn"), Engine.test_id("model-lasso-summary")]), || Engine.text("")),
				]),
				Html.div("bench-segment", [
					Html.action_button(Engine.const("← Previous"), position.map(|pos| pos.index == 0), [Engine.attr("aria-label", "Previous step")], cursor.update_by(position, |_, pos| pos.index.max(1) - 1)),
					Html.action_button(Engine.const("Next →"), position.map(|pos| pos.index == pos.last), [Engine.attr("aria-label", "Next step"), Engine.test_id("model-next-step")], cursor.update_by(position, |_, pos| (pos.index + 1).min(pos.last))),
				]),
			]),
			Html.div("suite-step-buttons suite-trace-cards", [
				Engine.each(rows.map(|rs| rs.map_with_index(|entry, i| (i, entry))), |(i, _)| i.to_str(), |entry| {
					index = entry.field(|(i, _)| i)
					current = position.lift_row().map2(index, |pos, i| pos.index == i)
					transition = entry.field(|(_, r)| Decode.text(r, "event_name"))
					is_cycle = { cs: cycle_start_sig.lift_row(), item: entry.field(|x| x) }.Engine.Signal.map(|x| {
						(i, r) = x.item
						i > 0 and (Decode.text(r, "trace_purpose") == "lasso_cycle" or (x.cs > 0 and i >= x.cs))
					})
					is_fault = { pos: position.lift_row(), fin: finding.lift().lift_row(), item: entry.field(|x| x) }.Engine.Signal.map(|x| {
						(i, r) = x.item
						deadlock = i > 0 and Decode.list_text(Decode.text(r, "enabled_events_json")).is_empty() and !Decode.text(r, "enabled_events_json").is_empty()
						crashed = Decode.text(r, "trace_purpose") == "crash_trace" and Decode.text(r, "state_after_json") == "\"<crashed>\""
						(x.fin and i == x.pos.last) or deadlock or crashed
					})
					card_cls = { selected: current, fault: is_fault, cycle: is_cycle }.Engine.Signal.map(|c| {
						base_ = if c.selected and c.fault { "suite-trace-card active fault" }
						else if c.selected { "suite-trace-card active" }
						else if c.fault { "suite-trace-card fault" }
						else { "suite-trace-card" }
						if c.cycle { "${base_} lasso-cycle" } else { base_ }
					})
					phase_label = entry.field(|(i, r)| {
						purpose = Decode.text(r, "trace_purpose")
						if purpose == "crash_trace" and Decode.text(r, "state_after_json") == "\"<crashed>\"" {
							"Crash"
						} else if i > 0 and purpose == "lasso_cycle" {
							"Cycle"
						} else if i > 0 and purpose == "lasso_stem" {
							"Stem"
						} else {
							""
						}
					})
					Html.div("suite-trace-step", [
						Engine.when(index.map(|i| i > 0), || Html.span_s(transition.map(|event| "→ ${event} →"), [Engine.class("suite-trace-arrow")]), || Engine.text("")),
						Engine.element("button", [
							Engine.attr("type", "button"),
							Engine.class_s(card_cls),
							Engine.attr_s("aria-pressed", current.map(|selected| if selected { "true" } else { "false" })),
							Engine.on_click(cursor.lift_row().update_by(index, |_, i| i)),
						], [
							Html.span_s(index.map(|i| if i == 0 { "Start" } else { "Step ${i.to_str()}" }), [Engine.class("suite-trace-step-name")]),
							Html.span_s(entry.field(|(i, r)| {
								if i == 0 {
									"initial state"
								} else {
									n_ch = ModelView.changes(r).len()
									if n_ch == 0 { "state unchanged" } else { "${n_ch.to_str()} ${if n_ch == 1 { "field changed" } else { "fields changed" }}" }
								}
							}), [Engine.class("suite-trace-step-meta")]),
							Engine.when(phase_label.map(|lbl| !lbl.is_empty()), || Html.span_s(phase_label, [Engine.class("suite-event-chip warn")]), || Engine.text("")),
						]),
					])
				}),
				Engine.when(
					loop_target.map(|res| match res { Ok(_) => True, Err(_) => False }),
					|| Engine.element("button", [
						Engine.attr("type", "button"),
						Engine.class("suite-lasso-loop"),
						Engine.test_id("model-lasso-loop"),
						Engine.on_click(cursor.set_value_by(loop_target, |_, res, _| match res { Ok(step) => step, Err(_) => 0 })),
					], [
						Engine.text_s(loop_target.map(|res| match res { Ok(step) => "↻ Loops back to Step ${step.to_str()}", Err(_) => "" })),
					]),
					|| Engine.text(""),
				),
			]),
			Html.div("suite-split-equal suite-trace-evidence", [
				ModelView.state_change(chosen),
				Html.section("Possible events", "", [
					Html.h3("Events available in this state", ""),
					Html.div("suite-trace-state", [
						ModelView.event_list("Enabled", chosen, "enabled_events_json", "enabled"),
						ModelView.event_list("Disabled", chosen, "disabled_events_json", "disabled"),
						ModelView.event_list("Rules triggered", chosen, "rules_triggered_json", "triggered"),
					]),
				]),
			]),
		])
	}))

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
	state_change = |step| Html.section("State after selected step", "", [
		Html.h3("State after selected step", ""),
		Html.div("suite-trace-state", [
			Html.pre_s(step.map(|r| ModelView.summary(r, "state_after_json")), [Engine.class("suite-trace-code")]),
			Engine.each(step.map(ModelView.changes), |change| change.field, |r| {
				cl = r.field(|c| if c.before.is_empty() { "suite-added" } else if c.after.is_empty() { "suite-removed" } else { "suite-changed" })
				Html.p_s(r.field(|c| {
					before = if c.before.is_empty() { "—" } else { c.before }
					after = if c.after.is_empty() { "—" } else { c.after }
					"${c.field} · ${before} → ${after}"
				}), [Engine.class_s(cl), Engine.test_id("model-field-change")])
			}),
		]),
		Engine.element("details", [Engine.class("suite-trace-before")], [
			Engine.element("summary", [], [Engine.text("State before this step")]),
			Html.pre_s(step.map(|r| ModelView.summary(r, "state_before_json")), [Engine.class("suite-source")]),
		]),
	])

	event_list : Str, Signal(ctx, Decode.Row), Str, Str -> Elem(ctx)
	event_list = |label, step, key, tone| {
		items = step.map(|r| Decode.list_text(Decode.text(r, key)))
		Html.div("suite-trace-events", [
			Engine.element("h4", [], [Engine.text(label)]),
			Engine.when(
				items.map(|xs| xs.is_empty()),
				|| Html.p("None recorded", "muted"),
				|| Html.div("suite-chip-row", [
					Engine.each(items, |ev| ev, |ev| Html.span_s(ev.field(|v| v), [Engine.class("suite-event-chip ${tone}")])),
				]),
			),
		])
	}

	companion : Signal(ctx, Decode.Slice) -> Elem(ctx)
	companion = |data| Html.section("Paired fuzz target", "suite-panel", [
		SliceUi.detail("Paired fuzz target", data.map(|d| Decode.first(d, "companion")), [ModelView.col("name", "Target"), ModelView.col("outside_rejects", "Outside rejects"), ModelView.col("trace_len_p50", "Median trace length"), ModelView.col("trace_len_max", "Longest trace")]),
		ReportTable.named(
			"Goals reached while fuzzing",
			[ModelView.col("name", "Goal"), ModelView.col("reached_fmt", "Status"), ModelView.col("hit_inputs", "Inputs")],
			data.map(|d| Decode.rows(d, "companion_goals").map(|r| r.append(("reached_fmt", if Decode.text(r, "reached") == "1" { "Reached" } else { "Never reached" })))),
		),
		ReportTable.named("Trace length distribution", [ModelView.col("minimum", "From"), ModelView.col("maximum", "Through"), ModelView.col("count", "Traces")], data.map(|d| Decode.rows(d, "companion_histogram"))),
	])

	graph : List(Decode.Row) -> Chart.Layout
	graph = |edges| {
		nodes = edges.fold([], |xs, edge| {
			from = {
				id: Decode.text(edge, "from_state_id"),
				title: Decode.text(edge, "from_label"),
				depth: Decode.uint(edge, "from_depth"),
				is_init: Decode.text(edge, "from_is_init") == "1" or Decode.text(edge, "is_init") == "1" or Decode.uint(edge, "from_depth") == 0,
				is_rest: Decode.text(edge, "from_is_at_rest") == "1",
				is_stranded: Decode.text(edge, "from_is_stranded_scc") == "1",
			}
			to = {
				id: Decode.text(edge, "to_state_id"),
				title: Decode.text(edge, "to_label"),
				depth: Decode.uint(edge, "to_depth"),
				is_init: Decode.text(edge, "to_is_init") == "1" or Decode.uint(edge, "to_depth") == 0,
				is_rest: Decode.text(edge, "to_is_at_rest") == "1" or Decode.text(edge, "is_at_rest") == "1",
				is_stranded: Decode.text(edge, "to_is_stranded_scc") == "1" or Decode.text(edge, "is_stranded_scc") == "1",
			}
			w_from = if xs.any(|n| n.id == from.id) { xs } else { xs.append(from) }
			if w_from.any(|n| n.id == to.id) { w_from } else { w_from.append(to) }
		})
		if nodes.is_empty() { return { svg: "<p class=\"muted\">No abstract state transitions were recorded.</p>", hits: [] } }
		if nodes.len() > 40 { return { svg: "<p class=\"muted\">The transition graph has ${nodes.len().to_str()} states and is hidden to keep the diagram readable. Filter the transition table below or query model_abstract_edges in SQL.</p>", hits: [] } }
		max_depth = nodes.fold(1.U64, |m, n| m.max(n.depth)).min(40)
		svg_h = 280.U64
		pos = |id| {
			n = nodes.find_first(|node| node.id == id) ?? { id, title: id, depth: 0, is_init: False, is_rest: False, is_stranded: False }
			layer = nodes.keep_if(|node| node.depth == n.depth)
			index = layer.fold({ ordinal: 0.U64, seen: False }, |m, node| if m.seen { m } else if node.id == id { { ..m, seen: True } } else { { ..m, ordinal: m.ordinal + 1 } }).ordinal
			{ x: 56 + n.depth.min(max_depth) * 488 // max_depth, y: 26 + (index + 1) * 228 // (layer.len() + 1) }
		}
		arcs = edges.map(|edge| {
			from_id = Decode.text(edge, "from_state_id")
			to_id = Decode.text(edge, "to_state_id")
			a = pos(from_id)
			b = pos(to_id)
			event_name = Decode.text(edge, "event_name")
			on_ce = Decode.text(edge, "on_counterexample") == "1"
			stroke = if on_ce { "var(--bad)" } else { "var(--muted)" }
			sw = if on_ce { "2" } else { "1.2" }
			marker_end = if on_ce { "url(#model-arr-ce)" } else { "url(#model-arr)" }
			(shape, mx, my) = if from_id == to_id {
				lx = a.x.to_f64()
				ly = a.y.to_f64()
				("<path d=\"M ${Draw.px(lx - 10)} ${Draw.px(ly - 11)} C ${Draw.px(lx - 18)} ${Draw.px(ly - 34)} ${Draw.px(lx + 18)} ${Draw.px(ly - 34)} ${Draw.px(lx + 10)} ${Draw.px(ly - 11)}\" fill=\"none\" stroke=\"${stroke}\" stroke-width=\"${sw}\" marker-end=\"${marker_end}\"/>", a.x, a.y.max(24) - 24)
			} else if a.x >= b.x {
				cx = (a.x + b.x) // 2
				cy = ((a.y + b.y) // 2 + 28).min(266)
				("<path d=\"M ${a.x.to_str()} ${a.y.to_str()} Q ${cx.to_str()} ${cy.to_str()} ${b.x.to_str()} ${b.y.to_str()}\" fill=\"none\" stroke=\"${stroke}\" stroke-width=\"${sw}\" stroke-dasharray=\"4 2\" marker-end=\"${marker_end}\"/>", cx, (a.y + b.y + cy * 2) // 4)
			} else {
				("<line x1=\"${a.x.to_str()}\" y1=\"${a.y.to_str()}\" x2=\"${b.x.to_str()}\" y2=\"${b.y.to_str()}\" stroke=\"${stroke}\" stroke-width=\"${sw}\" marker-end=\"${marker_end}\"/>", (a.x + b.x) // 2, (a.y + b.y) // 2)
			}
			{
				shape,
				hit: {
					x: mx * 10000 // 600, y: my * 10000 // svg_h, half_x: 240, half_y: 260, id: event_name,
					label: "${Decode.text(edge, "from_label")} → ${Decode.text(edge, "to_label")} via ${event_name} (${Decode.text(edge, "transition_count")}×)",
				},
			}
		})
		node_elems = nodes.map(|n| {
			p = pos(n.id)
			lbl = Fmt.clip(n.title, 12)
			w = (lbl.to_utf8().len() * 6 + 14).max(34).min(88)
			rx = p.x.to_f64() - w.to_f64() / 2
			ry = p.y.to_f64() - 11
			(fill, stroke) = if n.is_stranded {
				("var(--warn-bg)", "var(--warnc)")
			} else if n.is_rest {
				("var(--ok-bg)", "var(--ok)")
			} else if n.is_init {
				("var(--info-bg)", "var(--c0)")
			} else {
				("var(--panel)", "var(--line)")
			}
			"<g><rect x=\"${Draw.px(rx)}\" y=\"${Draw.px(ry)}\" width=\"${w.to_str()}\" height=\"22\" rx=\"6\" fill=\"${fill}\" stroke=\"${stroke}\" stroke-width=\"1.4\"/><text x=\"${p.x.to_str()}\" y=\"${(p.y + 4).to_str()}\" text-anchor=\"middle\" font-size=\"10\" fill=\"var(--ink)\">${Fmt.xml(lbl)}</text><title>${Fmt.xml(n.title)}</title></g>"
		})
		defs = "<defs><marker id=\"model-arr\" viewBox=\"0 0 10 10\" refX=\"18\" refY=\"5\" markerWidth=\"6\" markerHeight=\"6\" orient=\"auto-start-reverse\"><path d=\"M 0 1 L 10 5 L 0 9 z\" fill=\"var(--muted)\"/></marker><marker id=\"model-arr-ce\" viewBox=\"0 0 10 10\" refX=\"18\" refY=\"5\" markerWidth=\"6\" markerHeight=\"6\" orient=\"auto-start-reverse\"><path d=\"M 0 1 L 10 5 L 0 9 z\" fill=\"var(--bad)\"/></marker></defs>"
		{
			svg: "<svg class=\"suite-svg\" viewBox=\"0 0 600 ${svg_h.to_str()}\" role=\"img\" aria-label=\"State-transition graph\">${defs}${Str.join_with(arcs.map(|a| a.shape), "")}${Str.join_with(node_elems, "")}</svg>",
			hits: arcs.map(|a| a.hit),
		}
	}
}
