import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import Fmt
import DrawFlame
import ReportTable
import SliceUi
import SourceView
import WitnessView
import ProbeView

ProfileView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, U64), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token_, probe, input, source, focus| Engine.state(
		ProfileView.blank_brush,
		|brush| {
			document = data.lift()
			token = token_.lift()
			items = document.map(|d| Decode.rows(d, "inputs"))
			visible = items.map2(
				brush.signal(),
				|rows, selected| match selected.filter {
					All => rows
					Brushed(ids) => rows.keep_if(|r| ids.contains(Decode.text(r, "input_id")))
				},
			)
			selection = SliceUi.selected(visible, "input_id", input)
			probe_inputs = { chosen: selection, visible, filter: brush.signal().map(|s| s.filter) }.Engine.Signal.map(
				|r| {
					rows = if r.filter == All {
						[r.chosen]
					} else {
						r.visible
					}
					rows.map(|row| Decode.uint(row, "witness_id")).keep_if(|id| id > 0)
				},
			)
			target = document.map(|d| Decode.uint(Decode.first(d, "target"), "target_id"))
			sources = document.map(|d| Decode.rows(d, "sources"))
			snapshot = SliceUi.selected(sources, "source_id", source).map(|r| Decode.text(r, "source_id"))
			functions = document.map(ProfileView.app_functions)
			focused = functions.map2(focus.signal(), |rows, name| rows.find_first(|r| !name.is_empty() and Decode.text(r, "name") == name) ?? [])
			location = sources.map2(
				focused,
				|rows, r| {
					module_ = Decode.text(r, "module")
					match rows.find_first(|s| !module_.is_empty() and Decode.text(s, "module") == module_) {
						Ok(src) => { id: Decode.text(src, "source_id"), line: Decode.uint(r, "line") }
						Err(_) => { id: "", line: 0 }
					}
				},
			)
			tabs = ["Inputs", "Source & coverage"]
			shown = brush.signal().map(|state| state.lens)
			Html.div(
				"suite-discipline",
				[
					Html.div(
						"bench-lens-bar",
						[
							Html.div(
								"tabs",
								tabs.map(
									|label| Html.button(
										label,
										[
											Engine.class_s(
												shown.map(
													|now| if now == label {
														"tab active"
													} else {
														"tab"
													},
												),
											),
											Engine.attr_s(
												"aria-pressed",
												shown.map(
													|now| if now == label {
														"true"
													} else {
														"false"
													},
												),
											),
										],
										brush.update(|state| { ..state, lens: label }),
									),
								),
							),
						],
					),
					Engine.switch(
						shown,
						tabs,
						|pane| if pane == "Inputs" {
							Html.div(
								"suite-lenses",
								[
									Html.div(
										"bench-split-main",
										[
											Engine.state(
												"Per byte",
												|metric_lens| {
													geometry = items.lift().map2(metric_lens.signal(), ProfileView.scatter)
													Html.section(
														"Input cost",
														"suite-panel suite-profile-plot",
														[
															Html.h2_s(items.lift().map(|rs| "Cost of each saved input (${rs.len().to_str()} ${if rs.len() == 1 { "input" } else { "inputs" }})"), []),
															Html.p("Select a point to inspect it. Drag across the plot to select several inputs.", "bench-section-note"),
															Html.div(
																"toolbar",
																["Per byte", "Log–log", "Linear"].map(
																	|name| Html.button(
																		name,
																		[
																			Engine.class_s(
																				metric_lens.signal().map(
																					|mode| if mode == name {
																						"chip active"
																					} else {
																						"chip"
																					},
																				),
																			),
																		],
																		metric_lens.update(|_| name),
																	),
																),
															),
															ProfileView.input_chart(geometry, brush.lift(), input),
															Html.div("suite-plot-legend", [
																Html.p("Accepted corpus", "plot-key accepted"), Html.p("Example", "plot-key typical"),
																Html.p("Worst-case witness", "plot-key worst"), Html.p("Rejected corpus", "plot-key budget"),
															]),
														],
													)
												},
											),
											Html.div(
												"suite-panel suite-profile-selected",
												[
													Html.h2_s(selection.map(|r| {
														name = Decode.text(r, "name")
														if name.is_empty() { "Selected input" } else { "Selected input · ${name}" }
													}), []),
													Html.p_s(selection.map(ProfileView.input_summary), [Engine.class("bench-section-note")]),
													WitnessView.preview(token, selection.map(|r| Decode.text(r, "witness_id"))),
													Engine.when(brush.signal().map(|r| r.filter != All), || Html.button("Clear input selection", [], brush.update(|_| ProfileView.blank_brush)), || Engine.text("")),
													Engine.when(visible.map(|rs| rs.len() > 1), || SliceUi.pick(visible, "input_id", "name", "Saved input", input), || Engine.text("")),
												],
											),
										],
									),

									Engine.element("details", [Engine.class("suite-lens-details")], [
										Engine.element("summary", [], [Engine.text("Saved inputs table")]),
										ReportTable.named("Saved inputs", [ProfileView.col("name", "Input"), ProfileView.col("source_kind", "Source"), ProfileView.col("byte_len", "Bytes"), ProfileView.col("ns_median", "Median time (ns)"), ProfileView.col("alloc_bytes", "Allocated bytes")], visible),
									]),
								],
							)
						} else {
							Html.div(
								"suite-lenses",
								[
									Engine.when(
										document.map(|d| !Decode.rows(d, "weights").is_empty()),
										|| Engine.state(
											"",
											|series| {
												series_options = document.lift().map(ProfileView.series_keys)
												displayed = series_options.map2(
													series.signal(),
													|keys, key| {
														if keys.contains(key) {
															key
														} else if keys.contains("cpu_uninstrumented") {
															"cpu_uninstrumented"
														} else if keys.contains("cpu") {
															"cpu"
														} else {
															keys.first() ?? ""
														}
													},
												)
												Html.section(
													"Profile stacks",
													"suite-panel",
													[
														Html.div(
															"toolbar",
															[
																Html.select(
																	Engine.const("Profile series"),
																	displayed,
																	series_options,
																	{ key: |s| s, label: |s| s.replace_each("_", " ") },
																	[],
																	series.set_value(
																		|held, change| match change {
																			Chose(value) => value
																			NotOffered => held
																		},
																	),
																),
															],
														),
														DrawFlame.graph(document.lift(), displayed, focus),
													],
												)
											},
										),
										|| Engine.text(""),
									),
									Engine.when(
										functions.map(|rs| !rs.is_empty()),
										|| Html.div(
											"suite-panel",
											[
												SliceUi.pick(functions, "name", "name", "Highlight function", focus),
												ReportTable.named("Function coverage", [ProfileView.col("name", "Function"), ProfileView.col("module", "Module"), ProfileView.col("line", "Line"), ProfileView.col("edges_hit", "Edges hit"), ProfileView.col("edges_total", "Total edges")], functions),
											],
										),
										|| Engine.text(""),
									),
									Engine.when(
										sources.map(|rs| !rs.is_empty()),
										|| Html.div(
											"suite-panel",
											[
												SliceUi.pick(sources, "source_id", "path", "Source file", source),
												Engine.watch_changes(
													location,
													|_| [Engine.again({})],
													Engine.react(
														|loc, _| if loc.id.is_empty() {
															[]
														} else {
															[source.set(loc.id)]
														},
													),
												),
												SourceView.view(
													token,
													snapshot,
													document.map(|d| Decode.rows(d, "lines")),
													location.map2(
														snapshot,
														|loc, id| if loc.id == id {
															loc.line
														} else {
															0
														},
													),
												),
											],
										),
										|| Engine.text(""),
									),
								],
							)
						},
					),
					ProbeView.profile(token, target, probe_inputs, probe.lift()),
				],
			)
		},
	)

	input_summary : Decode.Row -> Str
	input_summary = |row| {
		unit = |key, format| Decode.number(row, key).map_ok(|value| Fmt.unit(value, format)) ?? ""
		bytes = unit("byte_len", "bytes")
		instructions = Decode.number(row, "insns_median").map_ok(|value| "${Fmt.compact(value)} instructions") ?? ""
		time = unit("ns_median", "ns")
		spread = unit("ns_iqr", "ns")
		Str.join_with([
			bytes, instructions,
			if time.is_empty() { "" } else { "median ${time}" },
			if spread.is_empty() { "" } else { "middle 50% spread ${spread}" },
		].drop_if(Str.is_empty), " · ")
	}

	Position : { x : U64, y : U64 }
	Brush : { drag : [Idle, Dragging(ProfileView.Position, ProfileView.Position)], filter : [All, Brushed(Set(Str))], hover : Str, lens : Str }

	blank_brush : ProfileView.Brush
	blank_brush = { drag: Idle, filter: All, hover: "", lens: "Inputs" }

	position : Engine.Pointer -> Try(ProfileView.Position, [Outside])
	position = |pointer| match pointer.at {
		In({ x, y, .. }) => Ok({ x: x.to_u64(), y: y.to_u64() })
		Outside => Err(Outside)
	}

	between : U64, U64, U64 -> Bool
	between = |n, a, b| n >= a.min(b) and n <= a.max(b)

	box_style : ProfileView.Brush -> Str
	box_style = |gesture| match gesture.drag {
		Idle => "display:none"
		Dragging(a, b) => {
			percent = |n| Fmt.fixed(n.to_f64() / 100, 2)
			"left:${percent(a.x.min(b.x))}%;top:${percent(a.y.min(b.y))}%;width:${percent(a.x.max(b.x) - a.x.min(b.x))}%;height:${percent(a.y.max(b.y) - a.y.min(b.y))}%"
		}
	}

	input_chart : Signal(ctx, Chart.Layout), Engine.State(ctx, ProfileView.Brush), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	input_chart = |geometry, brush, active| Engine.derive(geometry, |layout| {
		state = brush.lift()
		held = state.signal()
		Html.div("suite-chart", [
			Html.h3("Input cost by size", ""),
			Html.div_attrs([
				Engine.class("suite-brush-zone"),
				Html.zone("profile-inputs"),
				Html.on_pointer_down_capture(state.set_value(|b, pointer| match ProfileView.position(pointer) { Ok(at) => { ..b, drag: Dragging(at, at) }, Err(_) => b })),
				Html.on_pointer_move_paced(state.set_value_by(layout, |b, geometry_, pointer| {
					hover = (Chart.at(geometry_, pointer).map_ok(|hit| hit.label)) ?? ""
					next = match (b.drag, ProfileView.position(pointer)) {
						(Dragging(start, _), Ok(at)) => Dragging(start, at)
						_ => b.drag
					}
					{ ..b, hover, drag: next }
				})),
				Html.on_pointer_up(
					Engine.handle_by(layout.map2(held, |g, b| (g, b)), |(g, b), pointer| match (b.drag, ProfileView.position(pointer)) {
						(Dragging(a, _), Ok(end)) => if !ProfileView.was_drag(a, end) {
							match Chart.at(g, pointer) { Ok(hit) => [active.set(hit.id)], Err(_) => [] }
						} else {
							[]
						}
						_ => []
					}).also(state.set_value_by(layout, ProfileView.released)),
				),
				Html.on_pointer_cancel(state.update(|b| { ..b, drag: Idle, hover: "" })),
				Engine.on("pointerleave", state.update(|b| { ..b, hover: "" })),
			], [
				Html.unsafe_html("div", [], layout.map(|l| l.svg)),
				Html.div_attrs([Engine.class("suite-brush-region"), Engine.attr_s("style", held.map(ProfileView.box_style))], []),
			]),
			Html.p_s(held.map(|b| b.hover), [Engine.class("suite-tooltip muted")]),
		])
	})

	was_drag : ProfileView.Position, ProfileView.Position -> Bool
	was_drag = |a, b| (a.x.max(b.x) - a.x.min(b.x)) > 250 or (a.y.max(b.y) - a.y.min(b.y)) > 250

	released : ProfileView.Brush, Chart.Layout, Engine.Pointer -> ProfileView.Brush
	released = |brush, layout, pointer| match (brush.drag, ProfileView.position(pointer)) {
		(Dragging(a, _), Ok(end)) => if ProfileView.was_drag(a, end) {
			ids = layout.hits.fold(Set.empty(), |xs, hit| if ProfileView.between(hit.x, a.x, end.x) and ProfileView.between(hit.y, a.y, end.y) { xs.insert(hit.id) } else { xs })
			{ ..brush, drag: Idle, filter: Brushed(ids) }
		} else {
			{ ..brush, drag: Idle, filter: All }
		}
		_ => { ..brush, drag: Idle }
	}

	series_keys : Decode.Slice -> List(Str)
	series_keys = |data| Decode.rows(data, "weights").fold([], |xs, r| {
		key = Decode.text(r, "series")
		if xs.contains(key) { xs } else { xs.append(key) }
	})

	app_functions : Decode.Slice -> List(Decode.Row)
	app_functions = |data| {
		frames = Dict.from_list(Decode.rows(data, "frames").map(|r| (Decode.text(r, "frame_id"), r)))
		Decode.rows(data, "functions").fold([], |rs, r| {
			f = frames.get(Decode.text(r, "frame_id")) ?? []
			# Limit missing-coverage lists to the reader's app code.
			if Decode.text(f, "kind") == "roc" { rs.append(r.concat(f)) } else { rs }
		})
	}

	scatter : List(Decode.Row), Str -> Chart.Layout
	scatter = |items, mode| {
		points = items.fold([], |xs, r| {
			series = match Decode.text(r, "source_kind") { "example" => 0, "worst_witness" => 4, "corpus_rejected" => 3, _ => 1 }
			xs.concat(Chart.point(r, "byte_len", "ns_median", "input_id", "name", series))
		})
		scale = match mode { "Per byte" => NormalizedPerX, "Log–log" => Log10, _ => Linear }
		Chart.layout("profile-inputs", "Input bytes", if scale == NormalizedPerX { "ns / byte" } else { "Median ns" }, scale, Dots, points)
	}
}
