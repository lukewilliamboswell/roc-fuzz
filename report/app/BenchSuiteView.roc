import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import BenchPlots
import BenchRuns
import BenchSource
import Chart
import Decode
import DrawFlame
import Fmt
import ReportTable
import SliceUi

BenchSuiteView := [].{
	col = ReportTable.column
	workload_lenses = ["Scaling", "Where time goes", "Memory", "Measurement health"]
	scenario_lenses = ["Summary & memory", "Measurement health", "Where time goes"]
	series_choices = [("cpu", "CPU"), ("alloc_bytes", "Allocated bytes"), ("allocs", "Allocation calls")]

	Settings : { lens : Str, metric : Str, scale : Chart.Scale, slice : (Str, Str), series : Str }

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, base, token, active, compare, focus| {
		cases = data.map(|d| Decode.rows(d, "cases"))
		selected = SliceUi.selected(cases, "case_id", active)
		case_metrics = SliceUi.selected_rows(data, selected, "metrics", "case_id")
		is_scenario = data.map(|d| Decode.text(Decode.first(d, "target"), "kind") == "bench_scenario")
		settings : BenchSuiteView.Settings
		settings = { lens: "Scaling", metric: "", scale: NormalizedPerX, slice: ("", ""), series: "cpu" }
		Engine.state(settings, |controls| {
			d = data.lift()
			case_ = selected.lift()
			metric_rows = case_metrics.lift()
			all_cases = cases.lift()
			path = base.lift()
			key = token.lift()
			scenario = is_scenario.lift()
			params = d.map(|v| Decode.rows(v, "params"))
			axes = params.map(BenchPlots.param_axes)
			lenses = scenario.map(|fixed| if fixed { BenchSuiteView.scenario_lenses } else { BenchSuiteView.workload_lenses })
			lens = lenses.map2(controls.signal(), |known, s| if known.contains(s.lens) { s.lens } else { known.first() ?? "Scaling" })
			keys = d.map(|source| unique(Decode.rows(source, "metrics").map(|r| Decode.text(r, "metric"))))
			metric = { keys, data: d, wanted: controls.signal().map(|s| s.metric) }.Engine.Signal.map(|v| {
				headline = Decode.text(Decode.first(v.data, "run_meta"), "headline_metric")
				[v.wanted, headline, "instructions", "ns"].find_first(|name| v.keys.contains(name)) ?? (v.keys.first() ?? "")
			})
			plot_controls = Html.div("bench-metric", [
				Html.span_s(Engine.const("Metric to plot"), [Engine.class("muted")]),
				Html.select(
					Engine.const("Metric"), metric, keys, { key: |v| v, label: friendly }, [],
					controls.set_value(|s, event| match event {
						Chose(wanted) => { ..s, metric: wanted }
						NotOffered => s
					}),
				),
			])
			series = controls.signal().map(|s| s.series)
			series_control = Html.div("bench-segment", BenchSuiteView.series_choices.map(|(id, label)| Html.button(
				label,
				[Engine.class_s(series.map(|now| if now == id { "active" } else { "" }))],
				controls.update(|s| { ..s, series: id }),
			)))
			allowed = params.map2(controls.signal(), |rows, s| if s.slice.0.is_empty() { [] } else { BenchPlots.cases_for(rows, s.slice) })
			chosen = case_.map(|r| Decode.text(r, "case_id"))
			Html.section("Benchmark analysis", "suite-lenses suite-benchmark", [
				Engine.when(scenario.map(|fixed| !fixed), || BenchSuiteView.stat_line(d, case_, metric_rows, metric), || Engine.text("")),
				Html.div("bench-lens-bar", [
					Html.div("tabs", ["Summary & memory", "Scaling", "Where time goes", "Memory", "Measurement health"].map(|name| Engine.when(
						lenses.map(|known| known.contains(name)),
						|| Html.button(name, [Engine.class_s(lens.map(|now| if now == name { "tab active" } else { "tab" }))], controls.update(|s| { ..s, lens: name })),
						|| Engine.text(""),
					))),
					SliceUi.pick(all_cases, "case_id", "label", "Selected case", active),
				]),
				Engine.switch(lens, ["Scaling", "Summary & memory", "Where time goes", "Memory", "Measurement health"], |mode| match mode {
					"Where time goes" => Html.div("suite-lenses", [
						Html.div("suite-panel", [
							Html.div("bench-section-head", [Html.h2("Call-stack flame graph", ""), series_control]),
							BenchSuiteView.flame_graph(path, key, all_cases, case_, scenario, series, compare, focus),
						]),
						Html.div("bench-attribution-split", [
							Html.div("suite-panel", [BenchSuiteView.functions(d, series, chosen, active, focus, case_, allowed)]),
							BenchSource.view(d, key, focus.signal(), chosen),
						]),
					])
					"Memory" => Html.div("suite-lenses", [
						Html.div("suite-panel", [BenchSuiteView.allocations(d, case_, metric_rows, focus)]),
						BenchSource.view(d, key, focus.signal(), chosen),
					])
					"Measurement health" => Html.div("suite-panel", [
						Html.h2("Run-by-run measurement health", ""),
						BenchSuiteView.trust(d, case_, metric_rows),
						BenchSuiteView.runs(path, key, case_, metric_rows),
					])
					"Summary & memory" => BenchSuiteView.scenario_summary(metric_rows)
					_ => Html.div("bench-split-main", [
						Html.div("suite-panel bench-growth", [
							Html.div("bench-section-head", [
								Engine.element("h2", [], [Engine.text_s(metric.map(|m| "How cost grows with input size (${friendly(m)})"))]),
								Html.div("toolbar", [
									plot_controls,
									Html.div("bench-segment", [(NormalizedPerX, "Per unit"), (Log10, "Log–log"), (Linear, "Linear")].map(|(scale, label)| Html.button(
										label,
										[Engine.class_s(controls.signal().map(|s| if s.scale == scale { "active" } else { "" }))],
										controls.update(|s| { ..s, scale }),
									))),
								]),
							]),
							Html.p_s(controls.signal().map(|s| if s.scale == NormalizedPerX { "A flat line means cost grows in proportion to input size. Select a point to inspect that case." } else if s.scale == Log10 { "Log-log axes turn power laws into straight lines; compare your curve against the O(n), O(n log n), and O(n²) reference slopes." } else { "Select a point to inspect that case." }), [Engine.class("bench-section-note")]),
							Engine.when(controls.signal().map(|s| !s.slice.0.is_empty()), || Html.div("toolbar", [
								Html.p_s(controls.signal().map(|s| "Sliced to ${s.slice.0} = ${s.slice.1}"), [Engine.class("muted")]),
								Html.button("Clear parameter slice", [], controls.update(|s| { ..s, slice: ("", "") })),
							]), || Engine.text("")),
							BenchSuiteView.scaling(d, metric, controls.signal().map(|s| s.scale), allowed, chosen, active),
						]),
						Html.div("suite-panel bench-parameters", [
							Engine.element("h2", [], [Engine.text_s(axes.map(|groups| if groups.len() == 2 { "Parameters tested (${groups.first() ?? ""} × ${groups.last() ?? ""})" } else { "Parameters tested" }))]),
							Engine.when(axes.map(|known| known.len() >= 2),
								|| BenchSuiteView.parameters(d, axes, metric, chosen, active, controls),
								|| BenchSuiteView.case_list(d, all_cases, chosen, metric, active),
							),
						]),
					])
				}),
				Engine.when(scenario.map(|fixed| !fixed), || Engine.element("details", [Engine.class("suite-notes")], [
					Engine.element("summary", [], [Engine.text("Recorded case measurements")]),
					BenchSuiteView.measurements(metric_rows),
				]), || Engine.text("")),
			])
		})
	}

	stat_line : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	stat_line = |data, selected_case, metrics, metric| {
		fit = data.map2(metric, BenchPlots.growth_for)
		median = metrics.map2(metric, BenchSuiteView.median_of)
		churn_ratio = metrics.map(|rows| {
			traffic = BenchSuiteView.median_of(rows, "alloc_bytes") ?? (BenchSuiteView.median_of(rows, "requested_bytes") ?? 0)
			peak = BenchSuiteView.median_of(rows, "peak_live_bytes") ?? 0
			if peak > 0 { "${Fmt.fixed(traffic / peak, 1)}× peak live" } else { "—" }
		})
		Html.div("bench-stat-line", [
			BenchSuiteView.stat(metric.map(|name| "Measured growth (${friendly(name)})"), fit.map(|r| Decode.text(r, "class"))),
			BenchSuiteView.stat(selected_case.map(|r| {
				label = Decode.text(r, "label")
				if label.is_empty() { "Selected median" } else { "Median · ${label}" }
			}), median.map2(metric, BenchSuiteView.format_measure)),
			BenchSuiteView.stat(Engine.const("Allocation churn (exact)"), churn_ratio),
			BenchSuiteView.stat(Engine.const("Stack trace completeness"), selected_case.map(|r| {
				if Decode.uint(r, "unwind_samples") + Decode.uint(r, "unwind_dropped") == 0 { "—" } else { Fmt.share(BenchSuiteView.unwind(r).rate) }
			})),
		])
	}

	stat : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	stat = |label, value| Html.div("bench-stat", [
		Html.span_s(label, [Engine.class("bench-stat-label")]),
		Html.span_s(value.map(|v| if v.is_empty() { "—" } else { v }), [Engine.class("bench-stat-value")]),
	])

	median_of : List(Decode.Row), Str -> Try(F64, [Missing])
	median_of = |rows, metric| Decode.number(rows.find_first(|r| Decode.text(r, "metric") == metric) ?? [], "median").map_err(|_| Missing)

	format_measure : Try(F64, [Missing]), Str -> Str
	format_measure = |value, metric| match value {
		Ok(n) => if metric == "ns" or metric.ends_with("bytes") { Fmt.unit(n, metric) } else { Fmt.compact(n) }
		Err(_) => "—"
	}

	case_list : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	case_list = |data, cases, selected_id, metric, active| {
		medians = data.map2(metric, |d, name| Dict.from_list(
			Decode.rows(d, "metrics").keep_if(|r| Decode.text(r, "metric") == name).map(|r| (Decode.text(r, "case_id"), BenchSuiteView.format_measure(Decode.number(r, "median").map_err(|_| Missing), name))),
		))
		Html.div("bench-case-list", [
			Engine.each(cases, |r| Decode.text(r, "case_id"), |row| {
				id = row.field(|r| Decode.text(r, "case_id"))
				label = row.field(|r| Decode.text(r, "label"))
				median = medians.lift_row().map2(id, |values, key| values.get(key) ?? "—")
				pressed = selected_id.lift_row().map2(id, |now, key| now == key)
				Engine.element("button", [
					Engine.attr("type", "button"),
					Engine.attr_s("aria-pressed", pressed.map(|current| if current { "true" } else { "false" })),
					Engine.on_click(Engine.handle_by(id, |key, _| [active.set(key)])),
				], [Engine.text_s(label), Html.span_s(median, [Engine.class("mono")])])
			}),
		])
	}

	measurements : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	measurements = |rows| ReportTable.named("Selected case measurements", [
		BenchSuiteView.col("metric_label", "Metric"),
		BenchSuiteView.col("accuracy", "Measurement"),
		BenchSuiteView.col("median_fmt", "Median"),
		BenchSuiteView.col("q1_fmt", "25th percentile"),
		BenchSuiteView.col("q3_fmt", "75th percentile"),
		BenchSuiteView.col("mad_fmt", "Median absolute deviation"),
		BenchSuiteView.col("ci_low_fmt", "95% CI low"),
		BenchSuiteView.col("ci_high_fmt", "95% CI high"),
	], rows.map(|rs| rs.map(|r| {
		m = Decode.text(r, "metric")
		fmt = |k| BenchSuiteView.format_measure(Decode.number(r, k).map_err(|_| Missing), m)
		r.concat([
			("metric_label", friendly(m)),
			("accuracy", BenchSuiteView.accuracy(m)),
			("median_fmt", fmt("median")),
			("q1_fmt", fmt("q1")),
			("q3_fmt", fmt("q3")),
			("mad_fmt", fmt("mad")),
			("ci_low_fmt", fmt("ci_low")),
			("ci_high_fmt", fmt("ci_high")),
		])
	})))

	accuracy : Str -> Str
	accuracy = |metric| if metric == "instructions" or metric == "cycles" {
		"Hardware counter"
	} else if metric == "ipc" or metric == "effective_ghz" {
		"Hardware counter + wall clock"
	} else if metric == "ns" {
		"Wall clock (load-sensitive)"
	} else {
		"Exact"
	}

	trust : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	trust = |data, case_, metrics| {
		flags = { data, case_, metrics }.Engine.Signal.map(
			|v| {
				run = Decode.first(v.data, "run_meta")
				target = Decode.first(v.data, "target")
				r = v.case_
				validity = Decode.slice("{\"validity\":[${Decode.text(target, "validity_json")}]}") ?? []
				machines = Decode.first(validity, "validity")
				busy = Decode.text(machines, "machine_busy")
				minor = Decode.uint(r, "minor_page_faults")
				major = Decode.uint(r, "major_page_faults")
				[
					(
						if Decode.text(run, "instrumented") == "1" {
							"Fuzz instrumentation changes instruction counts and wall time. Allocation counters still report directly observed events."
						} else {
							""
						}
					),
					(
						if Decode.text(run, "counter_backend") == "none" {
							"Hardware counters unavailable. Wall time and exact allocation metrics remain available."
						} else {
							""
						}
					),
					(
						if busy == "1" or busy == "true" {
							"The runner detected contention from other processes."
						} else {
							""
						}
					),
					(
						if Decode.text(r, "single_run") == "1" {
							"1 run — dispersion unknown."
						} else {
							""
						}
					),
					(
						if Decode.text(r, "at_floor") == "1" {
							"Below the measurement floor. Batch the work or choose a larger case."
						} else {
							""
						}
					),
					(
						if Decode.text(r, "wall_capped") == "1" {
							"The wall-time limit capped the planned runs."
						} else {
							""
						}
					),
					(
						if v.metrics.any(|m| Decode.text(m, "bimodal") == "1") {
							"Measured runs show two cost groups."
						} else {
							""
						}
					),
					(
						if v.metrics.any(|m| (Decode.number(m, "drift_score") ?? 0).abs() > 0.05) {
							"Measured cost shifted by more than 5% between the first and second halves."
						} else {
							""
						}
					),
					(
						if minor > 0 and Decode.text(run, "counter_backend") == "proc_pid_rusage" {
							"Retired instructions include kernel work such as zero-filling faulted pages."
						} else {
							""
						}
					),
					(
						if major > 0 {
							"${major.to_str()} major page faults occurred."
						} else {
							""
						}
					),
					Decode.text(r, "failed_reason"),
				].drop_if(Str.is_empty).map_with_index(|text, n| { text, n })
			},
		)
		Html.div(
			"",
			[
				Engine.when(flags.map(|xs| xs.is_empty()), || Html.p("No measurement warnings or timing drift detected for this case.", "muted"), || Engine.text("")),
				Engine.each(flags, |r| r.n.to_str(), |flag| Html.p_s(flag.field(|r| r.text), [Engine.class("banner warn")])),
				Html.p_s(
					data.map(
						|s| {
							r = Decode.first(s, "run_meta")
							scope = Decode.text(r, "counter_scope")
							if scope == "process_user_kernel" {
								"Instruction counter covers the process in user and kernel space."
							} else if scope == "thread_user_only" {
								"Instruction counter covers user space on the measuring thread."
							} else {
								""
							}
						},
					),
					[Engine.class("muted")],
				),
				Engine.when(
					case_.map(|r| Decode.uint(r, "unwind_samples") + Decode.uint(r, "unwind_dropped") > 0),
					|| {
						quality = case_.map(BenchSuiteView.unwind)
						Html.div(
							"",
							[
								Html.p_s(
									quality.map(|u| u.text),
									[
										Engine.class_s(
											quality.map(
												|u| if u.rate >= 0.98 {
													"muted"
												} else {
													"banner warn"
												},
											),
										),
									],
								),
								Engine.element(
									"meter",
									[
										Engine.attr("min", "0"),
										Engine.attr("max", "1"),
										Engine.attr("low", "0.8"),
										Engine.attr("high", "0.98"),
										Engine.attr("optimum", "1"),
										Engine.attr("aria-label", "Stack samples reaching the benchmark entry"),
										Engine.attr_s("value", quality.map(|u| Fmt.fixed(u.rate, 5))),
									],
									[],
								),
							],
						)
					},
					|| Engine.text(""),
				),
			],
		)
	}

	unwind : Decode.Row -> { rate : F64, text : Str }
	unwind = |r| {
		total = Decode.uint(r, "unwind_samples") + Decode.uint(r, "unwind_dropped")
		rate = if total == 0 {
			0
		} else {
			Decode.uint(r, "unwind_rooted").to_f64() / total.to_f64()
		}
		caveat = if rate < 0.8 {
			" · attribution withheld below 80%"
		} else if rate < 0.98 {
			" · attribution caveat below 98%"
		} else {
			""
		}
		{ rate, text: "${Fmt.share(rate)} of samples reached the benchmark entry${caveat} · ${Decode.uint(r, "unwind_dropped").to_str()} dropped · ${Decode.uint(r, "unwind_too_deep").to_str()} too deep · ${Decode.uint(r, "unwind_rule_misses").to_str()} unwind rule misses" }
	}

	scenario_summary : Signal(ctx, List(Decode.Row)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	scenario_summary = |metrics| Html.div(
		"bench-split-main",
		[
			Html.div(
				"suite-panel",
				[
					Html.h2("Recorded metrics", ""),
					ReportTable.view(
						["Metric", "Accuracy", "Median", "Middle 50%", "95% interval"],
						metrics.map(
							|rows| rows.map(
								|r| {
									name = Decode.text(r, "metric")
									render = |key| BenchSuiteView.format_measure(Decode.number(r, key).map_err(|_| Missing), name)
									range = |lo, hi| if Decode.text(r, lo).is_empty() or Decode.text(r, hi).is_empty() {
										"—"
									} else {
										"${render(lo)} to ${render(hi)}"
									}
									[name, BenchSuiteView.accuracy(name), render("median"), range("q1", "q3"), range("ci_low", "ci_high")]
								},
							),
						),
					),
				],
			),
			Html.div(
				"suite-panel",
				[
					BenchSuiteView.allocation_bars("Memory traffic vs. peak live memory", metrics),
					Html.p_s(metrics.map(BenchSuiteView.churn), [Engine.class("bench-section-note")]),
				],
			),
		],
	)

	scaling : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Chart.Scale), Signal(ctx, List(Str)), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	scaling = |data, metric, scale, allowed, selected, active| {
		plot = { data, metric, scale, allowed, selected }.Engine.Signal.map(|v| BenchPlots.scaling(v.data, v.metric, v.scale, v.allowed, v.selected))
		Html.div(
			"suite-lenses",
			[
				Chart.view("bench-scaling", "Cost by size", plot, |id| [active.set(id)]),
				Html.div("plot-legend", [
					Html.span_s(Engine.const("● Fitted median"), [Engine.class("plot-key")]),
					Html.span_s(Engine.const("┃ IQR & 5–95% spread"), [Engine.class("plot-key")]),
					Html.span_s(Engine.const("○ Below floor"), [Engine.class("plot-key")]),
					Html.span_s(Engine.const("◇ Outside fit"), [Engine.class("plot-key")]),
					Html.span_s(Engine.const("× Failed"), [Engine.class("plot-key")]),
					Html.span_s(Engine.const("◯ Drift or bimodal"), [Engine.class("plot-key")]),
				]),
				Html.p_s(
					data.map2(
						metric,
						|d, m| {
							fit = BenchPlots.growth_for(d, m)
							from = Decode.text(fit, "step_from")
							to = Decode.text(fit, "step_to")
							if from.is_empty() or to.is_empty() {
								""
							} else {
								"The measured cost steps up between ${from} and ${to}."
							}
						},
					),
					[Engine.class("muted")],
				),
				Html.p_s(data.map2(metric, |d, m| {
					fit = BenchPlots.growth_for(d, m)
					class = Decode.text(fit, "class")
					decl = Decode.text(fit, "max_growth_declared")
					passed = Decode.text(fit, "max_growth_passed")
					verdict = if decl.is_empty() {
						""
					} else if passed == "0" or passed == "false" {
						"exceeds declared ${decl} limit"
					} else {
						"within declared ${decl} limit"
					}
					if class.is_empty() {
						""
					} else {
						Str.join_with(["Fitted growth · ${class}", verdict, BenchSuiteView.accuracy(m)].drop_if(Str.is_empty), " · ")
					}
				}), [Engine.class("bench-fit")]),
				Engine.element("details", [Engine.class("bench-model")], [
					Engine.element("summary", [], [Engine.text("Growth estimates")]),
					ReportTable.named(
					"Fit details",
					[
						BenchSuiteView.col("axis_name", "Axis"),
						BenchSuiteView.col("class", "Class"),
						BenchSuiteView.col("points", "Cases"),
						BenchSuiteView.col("exponent", "Exponent"),
						BenchSuiteView.col("r2", "R²"),
						BenchSuiteView.col("misfit", "Misfit"),
						BenchSuiteView.col("unsettled_reason", "Unsettled reason"),
						BenchSuiteView.col("max_growth_declared", "Declared maximum"),
					],
					data.map2(metric, |d, m| Decode.rows(d, "growth").keep_if(|r| Decode.text(r, "metric") == m).map(|r|
						r.map(|(key, value)| {
							display = if ["exponent", "r2", "misfit"].contains(key) {
								F64.from_str(value).map_ok(|n| Fmt.fixed(n, 3)) ?? value
							} else {
								value
							}
							(key, display)
						})
					)),
					),
				]),
			],
		)
	}

	parameters : Signal(ctx, Decode.Slice), Signal(ctx, List(Str)), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.State(ctx, BenchSuiteView.Settings) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	parameters = |data, axes, metric, selected, active, settings| Engine.state(
		{ x: "", y: "" },
		|axes_chosen| {
			options = axes.lift()
			x = options.map2(
				axes_chosen.signal(),
				|known, opts| if known.contains(opts.x) {
					opts.x
				} else {
					known.first() ?? ""
				},
			)
			y_options = options.map2(x, |known, axis| known.drop_if(|name| name == axis))
			y = y_options.map2(
				axes_chosen.signal(),
				|known, opts| if known.contains(opts.y) {
					opts.y
				} else {
					known.first() ?? ""
				},
			)
			geometry = { data: data.lift(), x, y, metric: metric.lift(), selected: selected.lift() }.Engine.Signal.map(|r| BenchPlots.grid(r.data, r.x, r.y, r.metric, r.selected))
			Html.div(
				"",
				[
					Html.div(
						"toolbar",
						[
							Html.select(
								Engine.const("Column parameter"),
								x,
								options,
								{ key: |v| v, label: |v| v },
								[],
								axes_chosen.set_value(
									|s, event| match event {
										Chose(key) => { ..s, x: key }
										NotOffered => s
									},
								),
							),
							Html.select(
								Engine.const("Row parameter"),
								y,
								y_options,
								{ key: |v| v, label: |v| v },
								[],
								axes_chosen.set_value(
									|s, event| match event {
										Chose(key) => { ..s, y: key }
										NotOffered => s
									},
								),
							),
						],
					),
					Chart.view(
						"bench-parameters",
						"Cost per unit by parameter",
						geometry,
						|id| if id.starts_with("@") {
							[]
						} else {
							[active.set(id)]
						},
					),
					Html.select(
						Engine.const("Show row in Scaling"),
						settings.lift().signal().map2(y, |s, axis| if s.slice.0 == axis { s.slice.1 } else { "" }),
						data.lift().map2(y, |d, axis| [""].concat(unique(Decode.rows(d, "params").keep_if(|r| Decode.text(r, "param_name") == axis).map(|r| Decode.text(r, "param_value"))))),
						{
							key: |v| v,
							label: |v| if v.is_empty() {
								"Slice scaling by row…"
							} else {
								v
							},
						},
						[],
						settings.lift().set_value_by(
							y,
							|s, axis, event| match event {
								Chose(value) => if value.is_empty() {
									{ ..s, slice: ("", "") }
								} else {
									{ ..s, lens: "Scaling", slice: (axis, value) }
								}
								NotOffered => s
							},
						),
					),
					Html.p("Darker cells have greater cost per unit. Click a cell to inspect its case, or slice the scaling chart by a parameter row above.", "muted"),
				],
			)
		},
	)

	functions : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Signal(ctx, Decode.Row), Signal(ctx, List(Str)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	functions = |data, series_key, chosen, case_cell, focus, case_, allowed| {
		rows = data.map2(series_key, BenchPlots.function_rows)
		geometry = { data, series_key, chosen, focus: focus.signal().map(DrawFlame.focus_key), allowed }.Engine.Signal.map(|v| BenchPlots.contribution(v.data, v.series_key, v.chosen, v.focus, v.allowed))
		Engine.when(
			case_.map2(series_key, |row, series| series == "cpu" and Decode.uint(row, "unwind_samples") + Decode.uint(row, "unwind_dropped") > 0 and BenchSuiteView.unwind(row).rate < 0.8),
			||
				Html.p("Too few CPU samples reached the benchmark entry for function growth attribution. The call-stack graph still shows the recorded samples.", "banner warn"),
			|| Html.div(
				"suite-lenses",
				[
					Chart.view(
						"bench-function-areas",
						"Share of work by function across sizes",
						geometry,
						|key| match key.split_on("|") {
							[id, case_id] => [focus.set(id), case_cell.set(case_id)]
							_ => []
						},
					),
					SliceUi.pick(rows, "frame_id", "name", "Inspect function and source", focus),
					ReportTable.named(
						"Function attribution",
						[
							BenchSuiteView.col("name", "Function"),
							BenchSuiteView.col("module", "Module"),
							BenchSuiteView.col("share_fmt", "Largest-case share"),
							BenchSuiteView.col("exp_fmt", "Growth exponent"),
							BenchSuiteView.col("class", "Class"),
							BenchSuiteView.col("via_callee", "Via callee"),
						],
						rows.map(|rs| rs.map(|r| {
							share_fmt = match Decode.number(r, "share_largest") {
								Ok(n) => Fmt.share(n)
								Err(_) => "—"
							}
							exp_fmt = match Decode.number(r, "exponent") {
								Ok(n) => "n^${Fmt.fixed(n, 2)}"
								Err(_) => "—"
							}
							r.concat([("share_fmt", share_fmt), ("exp_fmt", exp_fmt)])
						})),
					),
				],
			),
		)
	}

	allocations : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	allocations = |data, case_, metrics, focus| {
		sites = SliceUi.selected_rows(data, case_, "alloc_sites", "case_id")
		Html.div(
			"suite-lenses",
			[
				BenchSuiteView.allocation_bars("Allocation traffic and working set", metrics),
				Html.p_s(metrics.map(BenchSuiteView.churn), [Engine.class("muted")]),
				SliceUi.pick(sites, "frame_id", "name", "Inspect allocation site", focus),
				ReportTable.named(
					"Allocation sites for selected case",
					[
						BenchSuiteView.col("name", "Function"),
						BenchSuiteView.col("module", "Module"),
						BenchSuiteView.col("allocs_fmt", "Allocations"),
						BenchSuiteView.col("requested_fmt", "Requested"),
						BenchSuiteView.col("moved_fmt", "Copied on grow"),
						BenchSuiteView.col("peak_fmt", "Peak live"),
						BenchSuiteView.col("short_fmt", "Short-lived"),
						BenchSuiteView.col("cow_fmt", "Copy-on-write"),
					],
					sites.map(|rs| rs.map(|r| {
						fmt_b = |k| match Decode.number(r, k) { Ok(n) => Fmt.unit(n, "bytes"), Err(_) => "—" }
						fmt_u = |k| Fmt.grouped(Decode.uint(r, k))
						cow = if Decode.text(r, "is_cow_copy") == "1" { "Yes" } else { "No" }
						r.concat([
							("allocs_fmt", fmt_u("allocs")),
							("requested_fmt", fmt_b("requested_bytes")),
							("moved_fmt", fmt_b("moved_bytes")),
							("peak_fmt", fmt_b("peak_live_bytes")),
							("short_fmt", fmt_u("short_lived_allocs")),
							("cow_fmt", cow),
						])
					})),
				),
			],
		)
	}

	allocation_bars : Str, Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	allocation_bars = |label, metrics| {
		bars = metrics.map(|rows| {
			get = |key| BenchSuiteView.median_of(rows, key) ?? 0
			requested = get("requested_bytes").max(get("alloc_bytes"))
			peak = get("peak_live_bytes")
			req_color = if peak > 0 and requested >= peak * 4 { "requested-high" } else { "requested" }
			values = [
				{ title: "Total bytes requested", key: "requested", color: req_color, value: requested },
				{ title: "Bytes copied while growing buffers", key: "copied", color: "copied", value: get("realloc_moved_bytes") },
				{ title: "Peak live memory", key: "live", color: "live", value: peak },
			]
			high = values.fold(0.F64, |largest, row| largest.max(row.value))
			if high == 0 { [] } else { values.map(|r| { title: r.title, key: r.key, color: r.color, value: r.value, fraction: Fmt.share(r.value / high) }) }
		})
		Html.div("suite-memory-bars", [
			Html.h3(label, ""),
			Engine.when(bars.map(|rs| rs.is_empty()), || Html.p("No allocation traffic was recorded for this case.", "muted"), || Engine.text("")),
			Engine.each(bars, |r| r.key, |bar| Html.div("suite-memory-bar", [
				Html.div("suite-memory-label", [
					Engine.text_s(bar.field(|r| r.title)),
					Html.span_s(bar.field(|r| Fmt.unit(r.value, "bytes")), [Engine.class("mono")]),
				]),
				Html.div("suite-memory-track", [
					Html.div_attrs([
						Engine.class_s(bar.field(|r| "suite-memory-fill ${r.color}")),
						Engine.attr_s("style", bar.field(|r| "width:${r.fraction}")),
					], []),
				]),
			])),
		])
	}

	churn : List(Decode.Row) -> Str
	churn = |rows| {
		measure = |metric| Decode.number(rows.find_first(|r| Decode.text(r, "metric") == metric) ?? [], "median")
		traffic = match measure("requested_bytes") {
			Ok(n) => Ok(n)
			Err(_) => measure("alloc_bytes")
		}
		ratio = match (traffic, measure("peak_live_bytes")) {
			(Ok(requested), Ok(peak)) => if peak > 0 {
				"Churn ${Fmt.fixed(requested / peak, 2)}× peak live bytes"
			} else {
				""
			}
			_ => ""
		}
		life = match (measure("short_lived_allocs"), measure("allocs")) {
			(Ok(short), Ok(total)) => if total > 0 {
				"${Fmt.share(short / total)} of allocations were short-lived"
			} else {
				""
			}
			_ => ""
		}
		Str.join_with([ratio, life].drop_if(Str.is_empty), " · ")
	}

	case_url : Str, Decode.Row, Str -> Str
	case_url = |base, case_, suffix| {
		id = Decode.text(case_, "case_id")
		if id.is_empty() {
			""
		} else {
			"${base}/${suffix}?case=${id}"
		}
	}

	runs : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	runs = |base, token, case_, metrics| {
		request = base.map2(case_, |url, row| BenchSuiteView.case_url(url, row, "runs"))
		Engine.when(
			request.map(|u| !u.is_empty()),
			|| Engine.remount_on(request, || Api.slice(token, request, |data| BenchRuns.view(data, metrics.lift()))),
			|| Html.p("No case selected.", "muted"),
		)
	}

	flame_graph : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, Bool), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	flame_graph = |base, token, cases, case_, scenario, series_key, compare, focus| {
		options = { cases, case_, scenario }.Engine.Signal.map(
			|r| {
				selected = Decode.text(r.case_, "case_id")
				kept = r.cases.keep_if(|row| Decode.text(row, "case_id") != selected and Decode.uint(row, "probe_seq") == 0 and Decode.text(row, "failed_reason").is_empty())
				smallest = kept.keep_if(|row| Decode.text(row, "in_fit") == "1").sort_with(
					|a, b| if (Decode.number(a, "x_value") ?? 0) < (Decode.number(b, "x_value") ?? 0) {
						Before
					} else if (Decode.number(a, "x_value") ?? 0) > (Decode.number(b, "x_value") ?? 0) {
						After
					} else {
						Same
					},
				)
				default = if r.scenario {
					""
				} else {
					Decode.text(smallest.first() ?? [], "case_id")
				}
				{
					default,
					rows: if r.scenario {
						[]
					} else {
						kept
					},
				}
			},
		)
		other = options.map2(
			compare.signal(),
			|v, id| if id == "single" {
				""
			} else if v.rows.any(|r| Decode.text(r, "case_id") == id) {
				id
			} else {
				v.default
			},
		)
		choices = options.map(|v| [[("case_id", ""), ("label", "Default comparison")], [("case_id", "single"), ("label", "Single case")]].concat(v.rows))
		request = { base, selected: case_, other, series_key }.Engine.Signal.map(
			|r| {
				url = BenchSuiteView.case_url(r.base, r.selected, "flame")
				to = Decode.text(r.selected, "case_id")
				if url.is_empty() {
					""
				} else if r.other.is_empty() {
					"${url}&series=${r.series_key}"
				} else {
					"${r.base}/flame?case=${r.other}&diff_case=${to}&series=${r.series_key}"
				}
			},
		)
		Html.section(
			"Call-stack comparison",
			"",
			[
				Engine.when(scenario.map(|fixed| !fixed), || SliceUi.pick(choices, "case_id", "label", "Base for scaling comparison", compare), || Engine.text("")),
				Engine.when(
					request.map(|u| !u.is_empty()),
					|| Engine.remount_on(
						request,
						|| Api.slice(
							token,
							request,
							|data|
								Engine.when(other.lift().map(|id| !id.is_empty()), || DrawFlame.diff_view(data, focus), || DrawFlame.bench_graph(data, series_key.lift(), focus)),
						),
					),
					|| Html.p("No case selected.", "muted"),
				),
			],
		)
	}

}

friendly : Str -> Str
friendly = |name| name.replace_each("_", " ")

unique : List(Str) -> List(Str)
unique = |keys| keys.fold(
	[],
	|seen, key| if seen.contains(key) {
		seen
	} else {
		seen.append(key)
	},
)
