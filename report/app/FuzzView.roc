import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import DrawFuzz
import Fmt
import pf.Clipboard
import WitnessView
import Decode
import SliceUi
import SuiteLenses
import ReportTable

FuzzView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, witness| {
		progress = data.map(|d| Decode.rows(d, "progress"))
		goals = data.map(|d| Decode.rows(d, "goals"))
		frontier = data.map(|d| Decode.rows(d, "frontier"))
		findings = data.map(|d| Decode.rows(d, "findings"))
		regions = data.map(|d| Decode.rows(d, "regions"))
		selected = findings.map2(witness.signal(), |rs, id| rs.find_first(|r| FuzzView.finding_witness(r) == id) ?? (rs.first() ?? []))
		shown = witness.signal().map2(
			selected,
			|id, finding| if id.is_empty() {
				FuzzView.finding_witness(finding)
			} else {
				id
			},
		)
		target = data.map(|d| Decode.text(Decode.first(d, "target"), "name"))
		Engine.state(
			"Progress & worst cases",
			|lens| {
				document = data.lift()
				observations = progress.lift()
				discovered = goals.lift()
				costs = frontier.lift()
				failures = findings.lift()
				allocations = regions.lift()
				picked = selected.lift()
				saved = shown.lift()
				name = target.lift()
				key = token.lift()
				lenses = ["Progress & worst cases", "Goals", "Memory & trace", "Failures"]
				Html.div(
					"suite-discipline",
					[
						SuiteLenses.bar(lenses, lens.signal(), lens, []),
						Engine.switch(
							lens.signal(),
							lenses,
							|mode| match mode {
								"Goals" => Html.div(
									"suite-split-equal",
									[
										Html.section(
											"Required scenarios (goals)",
											"suite-panel",
											[
												Html.h2("Required scenarios (goals)", ""),
												Html.p("Goals are sorted with unreached and rarest scenarios first. Click a goal to inspect the first input that reached it.", "bench-section-note"),
												Engine.when(
													discovered.map(|rs| !rs.is_empty()),
													|| Html.div(
														"suite-lenses",
														[
															Chart.view("fuzz-goals", "Goal rarity", discovered.map2(saved, DrawFuzz.goals), |id| [witness.set(id)]),
															ReportTable.named(
																"Goals",
																[
																	FuzzView.col("name", "Goal"),
																	FuzzView.col("hits_fmt", "Inputs"),
																	FuzzView.col("reached_fmt", "Status"),
																	FuzzView.col("first_source", "First reached in"),
																	FuzzView.col("elapsed_fmt", "First reached at"),
																],
																discovered.map(|rs| rs.map(|r| {
																	hits = Decode.uint(r, "hit_inputs")
																	reached_txt = if Decode.text(r, "reached") == "1" or hits > 0 { "Reached" } else { "Never reached" }
																	elapsed_txt = match Decode.number(r, "first_elapsed_ms") {
																		Ok(ms) => "${Fmt.fixed(ms / 1000, 2)} s"
																		Err(_) => "—"
																	}
																	r.concat([("hits_fmt", Fmt.grouped(hits)), ("reached_fmt", reached_txt), ("elapsed_fmt", elapsed_txt)])
																})),
															),
														],
													),
													|| Engine.text(""),
												),
												Engine.when(discovered.map(|rs| rs.is_empty()), || Html.p("No goals were declared.", "muted"), || Engine.text("")),
											],
										),
										Engine.when(
											saved.map(|n| !n.is_empty()),
											|| Html.div(
												"suite-panel",
												[
													WitnessView.view(key, saved),
													FuzzView.commands(saved, name),
												],
											),
											|| Engine.text(""),
										),
									],
								)
								"Memory & trace" => Html.div(
									"suite-lenses",
									[
										ReportTable.named(
											"Declared examples",
											[FuzzView.col("name", "Example"), FuzzView.col("outcome_fmt", "Outcome"), FuzzView.col("dur_fmt", "Run time"), FuzzView.col("rules_fmt", "Trace rules")],
											document.map(|d| Decode.rows(d, "examples").map(|r| {
												dur = match Decode.number(r, "duration_ms") { Ok(ms) => "${Fmt.fixed(ms, 2)} ms", Err(_) => "—" }
												rules = match Decode.text(r, "trace_rules_passed") { "1" => "Passed", "0" => "Failed", other => if other.is_empty() { "—" } else { other } }
												r.concat([("outcome_fmt", Decode.text(r, "outcome").replace_each("_", " ")), ("dur_fmt", dur), ("rules_fmt", rules)])
											})),
										),
										Engine.when(
											allocations.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Allocation baselines",
												"suite-panel",
												[
													Html.h3("Peak live memory vs. baseline by region", ""),
													Html.p("Indented rows are nested inside the region above them. Vertical ticks mark the recorded baseline.", "bench-section-note"),
													Engine.each(
														allocations.map(|rs| rs.take_first(30).map(|r| (r, DrawFuzz.region_depth(rs, r)))),
														|(r, _)| Decode.text(r, "region_id"),
														|entry| Html.unsafe_html("div", [Engine.class("suite-bullet-row")], entry.field(|(r, d)| DrawFuzz.region_bullet(r, d))),
													),
												],
											),
											|| Engine.text(""),
										),
										ReportTable.named(
											"Region budgets",
											[
												FuzzView.col("name", "Region"),
												FuzzView.col("scope_kind", "Scope"),
												FuzzView.col("req_fmt", "Requested"),
												FuzzView.col("base_fmt", "Baseline"),
												FuzzView.col("status_fmt", "Baseline status"),
												FuzzView.col("observed_inputs", "Observed inputs"),
												FuzzView.col("sampled_inputs", "Retained samples"),
											],
											document.map(|d| Decode.rows(d, "regions").map(|r| {
												fmt_b = |k| match Decode.number(r, k) { Ok(n) => Fmt.unit(n, "bytes"), Err(_) => "—" }
												st = match Decode.text(r, "baseline_status") {
													"within" | "ok" => "Within baseline"
													"exceeded" | "regression" => "Exceeds baseline"
													"none" | "" => "No baseline"
													other => other.replace_each("_", " ")
												}
												r.concat([("req_fmt", fmt_b("requested_bytes")), ("base_fmt", fmt_b("baseline_requested_bytes")), ("status_fmt", st)])
											})),
										),
										Engine.when(
											document.map(|d| !Decode.rows(d, "trace_events").is_empty()),
											|| Html.div("suite-panel", [
												Chart.view("fuzz-trace-swimlane", "Trace event timeline", document.map(|d| DrawFuzz.trace_swimlane(Decode.rows(d, "trace_events"))), |_| []),
											]),
											|| Engine.text(""),
										),
										ReportTable.named("Trace events", [FuzzView.col("seq", "Step"), FuzzView.col("event_kind", "Kind"), FuzzView.col("region_name", "Region"), FuzzView.col("name", "Event")], document.map(|d| Decode.rows(d, "trace_events"))),
										ReportTable.named(
											"Trace rules",
											[FuzzView.col("region_name", "Region"), FuzzView.col("rule_kind", "Rule"), FuzzView.col("arg_a", "Event"), FuzzView.col("passed_fmt", "Result")],
											document.map(|d| Decode.rows(d, "trace_rules").map(|r| {
												p = match Decode.text(r, "passed") { "1" => "Passed", "0" => "Failed", other => other }
												r.append(("passed_fmt", p))
											})),
										),
									],
								)
								"Failures" => Engine.state(
									False,
									|show_orig| {
										picked_f = picked.lift()
										failures_f = failures.lift()
										saved_f = saved.lift()
										key_f = key.lift()
										name_f = name.lift()
										active_witness = { row: picked_f, fallback: saved_f, orig: show_orig.signal() }.Engine.Signal.map(|x| {
											orig_id = Decode.text(x.row, "witness_id")
											min_id = Decode.text(x.row, "minimized_witness_id")
											if x.orig and !orig_id.is_empty() {
												orig_id
											} else if !min_id.is_empty() {
												min_id
											} else {
												x.fallback
											}
										})
										has_both = picked_f.map(|r| {
											a = Decode.text(r, "witness_id")
											b = Decode.text(r, "minimized_witness_id")
											!a.is_empty() and !b.is_empty() and a != b
										})
										Html.div(
											"suite-split-equal",
											[
												Engine.when(
													failures_f.map(|rs| !rs.is_empty()),
													|| Html.section(
														"Findings",
														"suite-panel",
														[
															Html.h2("Findings", ""),
															Html.p_s(picked_f.map(|r| "${Decode.text(r, "finding_kind").replace_each("_", " ")} · ${Decode.text(r, "message")}"), [Engine.class("banner warn")]),
															SliceUi.pick(failures_f.map(|rs| rs.map(|r| r.append(("saved_witness", FuzzView.finding_witness(r))))), "saved_witness", "message", "Finding evidence", witness),
															Html.unsafe_html("div", [], picked_f.map(FuzzView.reduction)),
															SliceUi.detail(
																"Evidence and shrinking",
																picked_f.map(|r| {
																	fmt_b = |k| match Decode.number(r, k) { Ok(n) => Fmt.unit(n, "bytes"), Err(_) => "—" }
																	yn = |k| if Decode.text(r, k) == "1" { "Yes" } else if Decode.text(r, k) == "0" { "No" } else { Decode.text(r, k) }
																	r.concat([
																		("orig_fmt", fmt_b("original_bytes")),
																		("min_fmt", fmt_b("minimized_bytes")),
																		("cap_fmt", yn("input_captured")),
																		("tr_fmt", yn("trace_complete")),
																	])
																}),
																[
																	FuzzView.col("orig_fmt", "Original size"),
																	FuzzView.col("min_fmt", "Minimized size"),
																	FuzzView.col("shrink_steps", "Shrink steps"),
																	FuzzView.col("shrink_duration_ms", "Shrink time (ms)"),
																	FuzzView.col("cap_fmt", "Input captured"),
																	FuzzView.col("tr_fmt", "Complete trace"),
																	FuzzView.col("dropped_trace_events", "Dropped trace events"),
																],
															),
															Engine.when(picked_f.map(|r| !["", "[]"].contains(Decode.text(r, "breadcrumbs_json"))), || Html.pre_s(picked_f.map(|r| Decode.text(r, "breadcrumbs_json")), [Engine.class("suite-source")]), || Engine.text("")),
														],
													),
													|| Engine.text(""),
												),
												Engine.when(
													active_witness.map(|n| !n.is_empty()),
													|| Html.div(
														"suite-panel",
														[
															Engine.when(
																has_both,
																|| Html.div("bench-segment", [
																	Html.button("Minimized input", [Engine.class_s(show_orig.signal().map(|o| if !o { "active" } else { "" }))], show_orig.update(|_| False)),
																	Html.button("Original input", [Engine.class_s(show_orig.signal().map(|o| if o { "active" } else { "" }))], show_orig.update(|_| True)),
																]),
																|| Engine.text(""),
															),
															WitnessView.view(key_f, active_witness),
															FuzzView.commands(active_witness, name_f),
														],
													),
													|| Engine.text(""),
												),
												Engine.when(failures_f.map(|rs| rs.is_empty()), || Html.p("No failures were recorded.", "muted"), || Engine.text("")),
											],
										)
									},
								)
								_ => Html.div(
									"suite-split-equal",
									[
										Html.section(
											"Coverage and rejected inputs over time",
											"suite-panel fuzz-progress-panel",
											[
												Html.h2("Coverage and rejected inputs over time", ""),
												Engine.when(
													observations.map(|rs| !rs.is_empty()),
													|| Html.div(
														"",
														[
															Html.p("Code edges discovered above (green diamonds mark when goals were first reached; click a diamond to inspect its input). Input outcomes below.", "bench-section-note"),
															Chart.view("fuzz-discovery", "Coverage discovery", observations.map2(discovered, DrawFuzz.coverage), |id| [witness.set(id)]),
															Chart.view("fuzz-throughput", "Throughput by outcome", observations.map(DrawFuzz.rejections), |_| []),
															Html.div("suite-plot-legend", [
																Html.p("Accepted", "plot-key accepted"),
																Html.p("Rejected by property", "plot-key budget"),
																Html.p("Failed to decode", "plot-key worst"),
																Engine.when(observations.map(DrawFuzz.has_unclassified), || Html.p("Unclassified", "plot-key unclassified"), || Engine.text("")),
															]),
														],
													),
													|| Html.p("The report contains declared examples without a recorded fuzz campaign.", "muted"),
												),
											],
										),
										Html.section(
											"Typical vs. worst-case cost by input size",
											"suite-panel fuzz-frontier-panel",
											[
												Html.h2("Typical vs. worst-case cost by input size", ""),
												Engine.when(
													costs.map(|rs| !rs.is_empty()),
													|| Engine.state(
														"",
														|fmetric| {
															f_costs = costs.lift()
															f_saved = saved.lift()
															f_key = key.lift()
															f_name = name.lift()
															f_metrics = f_costs.map(FuzzView.frontier_metrics)
															chosen_metric = f_metrics.map2(fmetric.signal(), |ms, m| if ms.contains(m) { m } else { ms.first() ?? "" })
															layout = { rows: f_costs, metric: chosen_metric, sel: f_saved }.Engine.Signal.map(|v| FuzzView.frontier_plot(v.rows, v.metric, v.sel))
															Html.div(
																"",
																[
																	Html.p("Compares the typical (median) cost against the worst input seen at each size. Click a red × to inspect that worst-case input.", "bench-section-note"),
																	Engine.when(
																		f_metrics.map(|ms| ms.len() > 1),
																		|| Html.div("toolbar", [
																			Html.span_s(Engine.const("Metric"), [Engine.class("muted")]),
																			Html.select(
																				Engine.const("Frontier metric"),
																				chosen_metric,
																				f_metrics,
																				{ key: |v| v, label: |v| v.replace_each("_", " ") },
																				[],
																				fmetric.set_value(|s, ev| match ev { Chose(v) => v, NotOffered => s }),
																			),
																		]),
																		|| Engine.text(""),
																	),
																	Chart.view("fuzz-frontier", "Cost frontier", layout, |id| [witness.set(id)]),
																	Html.div("suite-plot-legend", [
																		Html.p("Typical median", "plot-key shape-circle typical"),
																		Html.p("Worst observed", "plot-key shape-cross worst"),
																		Html.p("Budget ceiling", "plot-key shape-triangle budget"),
																	]),
																	Engine.when(
																		f_saved.map(|n| !n.is_empty()),
																		|| Html.div(
																			"suite-panel",
																			[
																				WitnessView.view(f_key, f_saved),
																				FuzzView.commands(f_saved, f_name),
																			],
																		),
																		|| Engine.text(""),
																	),
																],
															)
														},
													),
													|| Html.p("No cost frontier was recorded.", "muted"),
												),
											],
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

	frontier_metrics : List(Decode.Row) -> List(Str)
	frontier_metrics = |rows| rows.fold([], |seen, r| {
		m = Decode.text(r, "metric")
		if m.is_empty() or seen.contains(m) { seen } else { seen.append(m) }
	})

	frontier_plot : List(Decode.Row), Str, Str -> Chart.Layout
	frontier_plot = |rows, metric, selected_witness| {
		m = if metric.is_empty() { Decode.text(rows.first() ?? [], "metric") } else { metric }
		points = rows.keep_if(|r| Decode.text(r, "metric") == m).fold([], |out, r| {
			size = Decode.number(r, "size_class_bytes") ?? 0
			size_lbl = Fmt.unit(size, "bytes")
			add_pt = |key, id_key, series, tag| match Decode.number(r, key) {
				Ok(v) => [{
					x: size,
					y: v,
					id: if id_key.is_empty() { "" } else { Decode.text(r, id_key) },
					label: "${size_lbl} · ${tag}: ${Fmt.metric_value(v, m)}",
					series,
				}]
				Err(_) => []
			}
			out.concat(add_pt("typical_median", "", 0, "Typical median"))
				.concat(add_pt("worst_value", "witness_id", 4, "Worst observed"))
				.concat(add_pt("budget_limit", "", 3, "Budget ceiling"))
		})
		Chart.layout_ext("fuzz-frontier", "Input size (bytes)", m.replace_each("_", " "), Log10, Lines, points, selected_witness, Err(NoCeiling))
	}

	reduction : Decode.Row -> Str
	reduction = |finding| {
		original = Decode.number(finding, "original_bytes") ?? 0
		remaining = Decode.number(finding, "minimized_bytes") ?? original
		if original <= 0 { return "" }
		if remaining >= original {
			return "<p class=\"muted\">Shrinking could not reduce the failing input below ${Fmt.xml(Fmt.unit(original, "bytes"))}.</p>"
		}
		share = ((original - remaining) / original).min(1).max(0)
		rem_w = ((remaining / original) * 360).max(4).min(360)
		label = "Shrunk from ${Fmt.unit(original, "bytes")} to ${Fmt.unit(remaining, "bytes")} (${Fmt.fixed(100 * share, 1)}% smaller)"
		"<svg class=\"suite-meter\" viewBox=\"0 0 360 44\" role=\"img\" aria-label=\"${Fmt.xml(label)}\"><text x=\"0\" y=\"12\" font-size=\"11\" fill=\"var(--ink)\">${Fmt.xml(label)}</text><rect y=\"18\" width=\"360\" height=\"8\" rx=\"2\" fill=\"var(--sel)\"/><rect y=\"30\" width=\"${Fmt.fixed(rem_w, 1)}\" height=\"8\" rx=\"2\" fill=\"var(--ok)\"/></svg>"
	}

	finding_witness : Decode.Row -> Str
	finding_witness = |r| {
		minimized = Decode.text(r, "minimized_witness_id")
		if minimized.is_empty() { Decode.text(r, "witness_id") } else { minimized }
	}

	commands : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	commands = |witness, target| Engine.state({ box: Engine.outbox({}), notice: "" }, |copied| {
		steps = witness.lift().map2(target.lift(), |id, name| {
			input = "witness-${id}.bin"
			selector = if name.is_empty() { "" } else { " --target='${name.replace_each("'", "'\"'\"'")}'" }
			{
				replay: "TARGET replay ${input}${selector}",
				minimize: "TARGET minimize ${input} minimized.bin${selector}",
				retain: "TARGET retain ${input} --name=${input} --output=retained${selector}",
			}
		})
		Html.div("toolbar", [
			Html.button("Copy replay command", [], copied.update_by(steps, |s, cmd| { box: s.box.post(cmd.replay), notice: "Copied replay command." })),
			Html.button("Copy minimize command", [], copied.update_by(steps, |s, cmd| { box: s.box.post(cmd.minimize), notice: "Copied minimize command." })),
			Html.button("Copy retain command", [], copied.update_by(steps, |s, cmd| { box: s.box.post(cmd.retain), notice: "Copied retain command." })),
			Html.span_s(copied.signal().map(|s| s.notice), [Engine.class("muted")]),
			Engine.on_post(copied.signal().map(|s| s.box), |command| [Clipboard.text(command)], Engine.ignore({})),
		])
	})
}
