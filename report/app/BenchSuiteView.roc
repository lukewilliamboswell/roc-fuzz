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
	workload_lenses = ["Scaling", "Functions", "Allocations", "Runs", "Flame"]
	scenario_lenses = ["Summary", "Runs", "Functions", "Allocations", "Flame"]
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
		settings = { lens: "Scaling", metric: "", scale: Linear, slice: ("", ""), series: "cpu" }
		Html.div(
			"suite-lenses",
			[
				Engine.state(
					settings,
					|controls| {
						d = data.lift()
						case_ = selected.lift()
						metric_rows = case_metrics.lift()
						all_cases = cases.lift()
						path = base.lift()
						key = token.lift()
						scenario = is_scenario.lift()
						params = d.map(|v| Decode.rows(v, "params"))
						axes = params.map(BenchPlots.param_axes)
						lenses = scenario.map2(
							axes,
							|fixed, varying| if fixed {
								BenchSuiteView.scenario_lenses
							} else if varying.len() >= 2 {
								["Scaling", "Parameters"].concat(BenchSuiteView.workload_lenses.drop_first(1))
							} else {
								BenchSuiteView.workload_lenses
							},
						)
						lens = lenses.map2(
							controls.signal(),
							|known, s| if known.contains(s.lens) {
								s.lens
							} else {
								known.first() ?? "Scaling"
							},
						)
						keys = d.map(|source| unique(Decode.rows(source, "metrics").map(|r| Decode.text(r, "metric"))))
						metric = { keys, data: d, wanted: controls.signal().map(|s| s.metric) }.Engine.Signal.map(
							|v| {
								headline = Decode.text(Decode.first(v.data, "run_meta"), "headline_metric")
								if v.keys.contains(v.wanted) {
									v.wanted
								} else if v.keys.contains(headline) {
									headline
								} else if v.keys.contains("instructions") {
									"instructions"
								} else if v.keys.contains("ns") {
									"ns"
								} else {
									v.keys.first() ?? ""
								}
							},
						)
						plot_controls = Html.div(
							"toolbar",
							[
								Html.select(
									Engine.const("Metric"),
									metric,
									keys,
									{ key: |v| v, label: friendly },
									[],
									controls.set_value(
										|s, event| match event {
											Chose(wanted) => { ..s, metric: wanted }
											NotOffered => s
										},
									),
								),
							],
						)
						series = controls.signal().map(|s| s.series)
						series_control = Html.div(
							"toolbar",
							BenchSuiteView.series_choices.map(
								|(id, label)|
									Html.button(
										label,
										[
											Engine.class_s(
												series.map(
													|now| if now == id {
														"chip active"
													} else {
														"chip"
													},
												),
											),
										],
										controls.update(|s| { ..s, series: id }),
									),
							),
						)
						allowed = params.map2(
							controls.signal(),
							|rows, s| if s.slice.0.is_empty() {
								[]
							} else {
								BenchPlots.cases_for(rows, s.slice)
							},
						)
						chosen = case_.map(|r| Decode.text(r, "case_id"))
						Html.section(
							"Benchmark analysis",
							"suite-panel",
							[
								Html.div(
									"tabs",
									["Summary", "Scaling", "Parameters", "Functions", "Allocations", "Runs", "Flame"].map(
										|name|
											Engine.when(
												lenses.map(|known| known.contains(name)),
												||
													Html.button(
														name,
														[
															Engine.class_s(
																lens.map(
																	|now| if now == name {
																		"tab active"
																	} else {
																		"tab"
																	},
																),
															),
														],
														controls.update(|settings_| { ..settings_, lens: name }),
													),
												|| Engine.text(""),
											),
									),
								),
								Engine.switch(
									lens,
									["Scaling", "Parameters", "Summary", "Functions", "Allocations", "Runs", "Flame"],
									|mode| match mode {
										"Parameters" => Html.div("suite-lenses", [plot_controls, BenchSuiteView.parameters(d, axes, metric, chosen, active, controls)])
										"Functions" => Html.div("suite-lenses", [series_control, BenchSuiteView.functions(d, series, chosen, active, focus, case_, allowed)])
										"Allocations" => BenchSuiteView.allocations(d, case_, metric_rows, focus)
										"Runs" => BenchSuiteView.runs(path, key, case_, metric_rows)
										"Flame" => Html.div("suite-lenses", [series_control, BenchSuiteView.flame_graph(path, key, all_cases, case_, scenario, series, compare, focus)])
										"Summary" => BenchSuiteView.scenario_summary(path, key, case_, metric_rows)
										_ => Html.div(
											"suite-lenses",
											[
												plot_controls,
												Html.div(
													"toolbar",
													[(NormalizedPerX, "Cost / size"), (Log10, "Log–log"), (Linear, "Linear")].map(
														|(scale, label)|
															Html.button(
																label,
																[
																	Engine.class_s(
																		controls.signal().map(
																			|s| if s.scale == scale {
																				"chip active"
																			} else {
																				"chip"
																			},
																		),
																	),
																],
																controls.update(|s| { ..s, scale }),
															),
													),
												),
												Engine.when(
													controls.signal().map(|s| !s.slice.0.is_empty()),
													|| Html.div(
														"toolbar",
														[
															Html.p_s(controls.signal().map(|s| "${s.slice.0} = ${s.slice.1}"), [Engine.class("muted")]),
															Html.button("Clear parameter slice", [], controls.update(|s| { ..s, slice: ("", "") })),
														],
													),
													|| Engine.text(""),
												),
												BenchSuiteView.scaling(d, metric, controls.signal().map(|s| s.scale), allowed, chosen, active),
											],
										)
									},
								),
								BenchSource.view(d, key, focus.signal(), chosen),
							],
						)
					},
				),
				Html.div(
					"suite-panel",
					[
						SliceUi.pick(cases, "case_id", "label", "Case", active),
						BenchSuiteView.trust(data, selected, case_metrics),
						ReportTable.named(
							"Selected case measurements",
							[
								BenchSuiteView.col("metric", "Metric"),
								BenchSuiteView.col("accuracy", "Measurement"),
								BenchSuiteView.col("median", "Median"),
								BenchSuiteView.col("q1", "25th percentile"),
								BenchSuiteView.col("q3", "75th percentile"),
								BenchSuiteView.col("mad", "Median absolute deviation"),
								BenchSuiteView.col("ci_low", "95% CI low"),
								BenchSuiteView.col("ci_high", "95% CI high"),
							],
							case_metrics.map(|rs| rs.map(|r| r.append(("accuracy", BenchSuiteView.accuracy(Decode.text(r, "metric")))))),
						),
					],
				),
			],
		)
	}

	accuracy : Str -> Str
	accuracy = |metric| if metric == "instructions" {
		"Hardware counter"
	} else if metric == "ns" or metric == "cycles" or metric == "ipc" or metric == "effective_ghz" {
		"Wall clock"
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

	scenario_summary : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	scenario_summary = |base, token, case_, metrics| Html.div(
		"suite-lenses",
		[
			SliceUi.detail(
				"Fixed workload",
				case_,
				[
					BenchSuiteView.col("label", "Case"),
					BenchSuiteView.col("runs", "Measured runs"),
					BenchSuiteView.col("warmup_runs", "Warmup runs"),
					BenchSuiteView.col("wall_ns", "Total measured time (ns)"),
				],
			),
			Html.p_s(metrics.map(BenchSuiteView.churn), [Engine.class("muted")]),
			BenchSuiteView.runs(base, token, case_, metrics),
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
				Html.p("Dots show medians. Thick bars span the middle half of runs and thin bars span the 5th to 95th percentiles. Hollow rings are below the floor. Amber outlines signal drift or two cost groups.", "muted"),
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
				ReportTable.named(
					"Growth estimates",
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
						Engine.const(""),
						data.lift().map2(y, |d, axis| [""].concat(unique(Decode.rows(d, "params").keep_if(|r| Decode.text(r, "param_name") == axis).map(|r| Decode.text(r, "param_value"))))),
						{
							key: |v| v,
							label: |v| if v.is_empty() {
								"Show row in Scaling…"
							} else {
								v
							},
						},
						[],
						settings.lift().set_value_by(
							y,
							|s, axis, event| match event {
								Chose(value) => if value.is_empty() {
									s
								} else {
									{ ..s, lens: "Scaling", slice: (axis, value) }
								}
								NotOffered => s
							},
						),
					),
					Html.p("Darker cells have greater cost per unit. Select a cell to inspect its case.", "muted"),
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
				Html.p("Too few CPU samples reached the benchmark entry for function growth attribution. Inspect the sampled stacks in Flame with this limitation in mind.", "banner warn"),
			|| Html.div(
				"suite-lenses",
				[
					Chart.view(
						"bench-function-areas",
						"Function contribution across cases",
						geometry,
						|key| match key.split_on("|") {
							[id, case_id] => [focus.set(id), case_cell.set(case_id)]
							_ => []
						},
					),
					SliceUi.pick(rows, "frame_id", "name", "Inspect function and source", focus),
					ReportTable.named("Function attribution", [BenchSuiteView.col("name", "Function"), BenchSuiteView.col("module", "Module"), BenchSuiteView.col("share_largest", "Largest-case share"), BenchSuiteView.col("exponent", "Exponent"), BenchSuiteView.col("class", "Class"), BenchSuiteView.col("via_callee", "Via callee")], rows),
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
				Chart.view("bench-alloc-traffic", "Allocation traffic and working set", metrics.map(BenchPlots.allocation), |_| []),
				Html.p_s(metrics.map(BenchSuiteView.churn), [Engine.class("muted")]),
				SliceUi.pick(sites, "frame_id", "name", "Inspect allocation site", focus),
				ReportTable.named(
					"Allocation sites for selected case",
					[
						BenchSuiteView.col("name", "Function"),
						BenchSuiteView.col("module", "Module"),
						BenchSuiteView.col("allocs", "Allocations"),
						BenchSuiteView.col("requested_bytes", "Requested bytes"),
						BenchSuiteView.col("moved_bytes", "Copied by reallocation"),
						BenchSuiteView.col("peak_live_bytes", "Peak live bytes"),
						BenchSuiteView.col("short_lived_allocs", "Short-lived allocations"),
						BenchSuiteView.col("is_cow_copy", "Copy on write"),
					],
					sites,
				),
			],
		)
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
			"Stack costs",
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
