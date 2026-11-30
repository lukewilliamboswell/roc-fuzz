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
												Engine.when(
													discovered.map(|rs| !rs.is_empty()),
													|| Html.div(
														"suite-panel",
														[
															Chart.view("fuzz-goals", "Goal rarity", discovered.map(FuzzView.goal_layout), |id| [witness.set(id)]),
															ReportTable.named("Goals", [FuzzView.col("name", "Goal"), FuzzView.col("hit_inputs", "Inputs"), FuzzView.col("reached", "Reached"), FuzzView.col("first_source", "First reached in")], discovered),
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
										ReportTable.named("Declared examples", [FuzzView.col("name", "Example"), FuzzView.col("outcome", "Outcome"), FuzzView.col("duration_ms", "Run time (ms)"), FuzzView.col("trace_rules_passed", "Trace rules passed")], document.map(|d| Decode.rows(d, "examples"))),
										Engine.when(
											allocations.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Allocation baselines",
												"suite-panel",
												[
													Html.h3("Peak live bytes and baselines", ""),
													Engine.each(allocations.map(|rs| rs.take_first(30)), |r| Decode.text(r, "region_id"), |r| Html.unsafe_html("div", [], r.field(DrawFuzz.region))),
												],
											),
											|| Engine.text(""),
										),
										ReportTable.named("Region budgets", [FuzzView.col("name", "Region"), FuzzView.col("scope_kind", "Scope"), FuzzView.col("requested_bytes", "Requested bytes"), FuzzView.col("baseline_requested_bytes", "Baseline bytes"), FuzzView.col("baseline_status", "Baseline status"), FuzzView.col("observed_inputs", "Observed inputs"), FuzzView.col("sampled_inputs", "Retained samples")], document.map(|d| Decode.rows(d, "regions"))),
										ReportTable.named("Trace events", [FuzzView.col("seq", "Step"), FuzzView.col("event_kind", "Kind"), FuzzView.col("region_name", "Region"), FuzzView.col("name", "Event")], document.map(|d| Decode.rows(d, "trace_events"))),
										ReportTable.named("Trace rules", [FuzzView.col("region_name", "Region"), FuzzView.col("rule_kind", "Rule"), FuzzView.col("arg_a", "Event"), FuzzView.col("passed", "Passed")], document.map(|d| Decode.rows(d, "trace_rules"))),
									],
								)
								"Failures" => Html.div(
									"suite-split-equal",
									[
										Engine.when(
											failures.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Findings",
												"suite-panel",
												[
													Html.h2("Findings", ""),
													Html.p_s(picked.map(|r| "${Decode.text(r, "finding_kind")} · ${Decode.text(r, "message")}"), [Engine.class("banner warn")]),
													SliceUi.pick(failures.map(|rs| rs.map(|r| r.append(("saved_witness", FuzzView.finding_witness(r))))), "saved_witness", "message", "Finding evidence", witness),
													Html.unsafe_html("div", [], picked.map(FuzzView.reduction)),
													SliceUi.detail("Evidence and shrinking", picked, [FuzzView.col("original_bytes", "Original bytes"), FuzzView.col("minimized_bytes", "Minimized bytes"), FuzzView.col("shrink_steps", "Shrink steps"), FuzzView.col("shrink_duration_ms", "Shrink time (ms)"), FuzzView.col("input_captured", "Input captured"), FuzzView.col("trace_complete", "Complete trace"), FuzzView.col("dropped_trace_events", "Dropped trace events")]),
													Engine.when(picked.map(|r| !["", "[]"].contains(Decode.text(r, "breadcrumbs_json"))), || Html.pre_s(picked.map(|r| Decode.text(r, "breadcrumbs_json")), [Engine.class("suite-source")]), || Engine.text("")),
												],
											),
											|| Engine.text(""),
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
										Engine.when(failures.map(|rs| rs.is_empty()), || Html.p("No failures were recorded.", "muted"), || Engine.text("")),
									],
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
															Html.p("Coverage above. Input outcomes below, grouped by measurement interval.", "bench-section-note"),
															Chart.view("fuzz-discovery", "Coverage discovery", observations.map(DrawFuzz.coverage), |_| []),
															Chart.view("fuzz-throughput", "Throughput by outcome", observations.map(DrawFuzz.rejections), |_| []),
															Html.div("suite-plot-legend", [
																Html.p("Accepted", "plot-key accepted"), Html.p("Rejected by property", "plot-key budget"),
																Html.p("Failed to decode", "plot-key worst"), Html.p("Unclassified", "plot-key unclassified"),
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
													|| Html.div(
														"",
														[
															Chart.view("fuzz-frontier", "Cost frontier", costs.map(FuzzView.frontier_plot), |id| [witness.set(id)]),
															Html.div("suite-plot-legend", [
																Html.p("Typical median", "plot-key typical"), Html.p("Worst observed", "plot-key worst"),
																Html.p("Budget ceiling", "plot-key budget"),
															]),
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

	frontier_plot : List(Decode.Row) -> Chart.Layout
	frontier_plot = |rows| {
		# A frontier may store multiple metrics. Show one unit on the y-axis.
		metric = Decode.text(rows.first() ?? [], "metric")
		points = rows.keep_if(|r| Decode.text(r, "metric") == metric).fold([], |out, r| {
			out.concat(Chart.point(r, "size_class_bytes", "typical_median", "", "metric", 0))
				.concat(Chart.point(r, "size_class_bytes", "worst_value", "witness_id", "metric", 4))
				.concat(Chart.point(r, "size_class_bytes", "budget_limit", "", "metric", 3))
		})
		Chart.layout("fuzz-frontier", "Input size (bytes)", metric, Log10, Lines, points)
	}

	reduction : Decode.Row -> Str
	reduction = |finding| {
		original = Decode.number(finding, "original_bytes") ?? 0
		remaining = Decode.number(finding, "minimized_bytes") ?? original
		if original <= 0 or remaining >= original { return "" }
		share = ((original - remaining) / original).min(1).max(0)
		label = "${Fmt.fixed(100 * share, 1)}% smaller"
		width = Fmt.fixed(share * 360, 2)
		"<svg class=\"suite-meter\" viewBox=\"0 0 360 30\" role=\"img\" aria-label=\"Minimized witness is ${label}\"><text x=\"0\" y=\"11\" fill=\"var(--ink)\">${label}</text><rect y=\"17\" width=\"360\" height=\"10\" rx=\"2\" fill=\"var(--line)\"/><rect y=\"17\" width=\"${width}\" height=\"10\" rx=\"2\" fill=\"var(--ok)\"/></svg>"
	}

	finding_witness : Decode.Row -> Str
	finding_witness = |r| {
		minimized = Decode.text(r, "minimized_witness_id")
		if minimized.is_empty() { Decode.text(r, "witness_id") } else { minimized }
	}

	commands : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	commands = |witness, target| Engine.state(Engine.outbox({}), |copied| {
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
			Html.button("Copy replay command", [], copied.update_by(steps, |box, cmd| box.post(cmd.replay))),
			Html.button("Copy minimize command", [], copied.update_by(steps, |box, cmd| box.post(cmd.minimize))),
			Html.button("Copy retain command", [], copied.update_by(steps, |box, cmd| box.post(cmd.retain))),
			Engine.on_post(copied.signal(), |command| [Clipboard.text(command)], Engine.ignore({})),
		])
	})

	goal_layout : List(Decode.Row) -> Chart.Layout
	goal_layout = |goals| {
		points = goals.map_with_index(|r, i| {
			hits = Decode.uint(r, "hit_inputs")
			{ x: (i + 1).to_f64(), y: hits.to_f64(), label: "${Decode.text(r, "name")} · ${hits.to_str()} inputs", id: Decode.text(r, "witness_id"), series: if hits == 0 { 4 } else { 0 } }
		})
		Chart.layout("fuzz-goals", "Goal", "Inputs", Linear, Dots, points)
	}
}
