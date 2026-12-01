import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import DrawFlame
import Fmt

BenchSource := [].{
	Heat : { cpu : F64, bytes : U64 }
	Pick : { source : Str, line : U64, name : Str, module_ : Str }
	Selection : { expanded : Bool, jump : U64 }

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, focus, case_id| {
		selected = data.map2(focus, BenchSource.selected_frame)
		source = selected.map(|v| v.source)
		heat = { data, selected, case_id }.Engine.Signal.map(|s| BenchSource.rollup(s.data, s.case_id, s.selected.module_))
		Engine.when(
			selected.map(|v| !v.name.is_empty()),
			|| Html.section(
				"Source code",
				"suite-panel bench-source-panel",
				[
					Engine.element("h2", [], [Engine.text_s(selected.map(|v| "Source code (${v.module_})"))]),
					Html.p_s(
						selected.map(
							|v| "${v.name}${
								if v.line > 0 {
									" · line ${v.line.to_str()}"
								} else {
									""
								}
							}",
						),
						[Engine.class("mono muted")],
					),
					Engine.when(
						source.map(|id| !id.is_empty()),
						|| Engine.remount_on(
							source,
							||
								Api.slice(
									token,
									source.map(|id| "/api/source/${id}"),
									|body| {
										file = body.map(|b| Decode.first(b, "source"))
										Html.div(
											"",
											[
												Engine.when(file.map(|r| Decode.text(r, "mtime_mismatch") == "1"), || Html.p("The source differed from the file used to build the executable.", "banner warn"), || Engine.text("")),
												BenchSource.lines(file.map(|r| Decode.text(r, "content").split_on("\n")), selected.lift().map(|v| v.line), heat.lift()),
											],
										)
									},
								),
						),
						|| Html.p("No source snapshot is available for this function.", "muted"),
					),
				],
			),
			|| Html.div("suite-panel bench-source-panel", [
				Html.h2("Source code", ""),
				Html.p("Select a function in the call stack or contribution chart to inspect its recorded source.", "muted"),
			]),
		)
	}

	selected_frame : Decode.Slice, Str -> BenchSource.Pick
	selected_frame = |data, focused| {
		key = DrawFlame.focus_key(focused)
		frames = Decode.rows(data, "functions").concat(Decode.rows(data, "frames"))
		sources = Dict.from_list(Decode.rows(data, "sources").map(|r| (Decode.text(r, "module"), Decode.text(r, "source_id"))))
		chosen = if key.is_empty() {
			frames.find_first(|r| sources.contains(Decode.text(r, "module")) and Decode.uint(r, "line") > 0) ?? []
		} else {
			frames.find_first(|r| Decode.text(r, "frame_id") == key or DrawFlame.frame_key(r) == key or Decode.text(r, "name") == key) ?? []
		}
		module_ = Decode.text(chosen, "module")
		decl = Decode.uint(chosen, "decl_line")
		{
			source: sources.get(module_) ?? "",
			line: if decl > 0 {
				decl
			} else {
				Decode.uint(chosen, "line")
			},
			name: Decode.text(chosen, "name"),
			module_,
		}
	}

	rollup : Decode.Slice, Str, Str -> Dict(U64, BenchSource.Heat)
	rollup = |data, case_id, module_| {
		frames = Dict.from_list(Decode.rows(data, "frames").keep_if(|r| Decode.text(r, "module") == module_).map(|r| (Decode.text(r, "frame_id"), Decode.uint(r, "line"))))
		by_cpu = Decode.rows(data, "function_cases").fold(
			Dict.empty(),
			|map, r| {
				line = frames.get(Decode.text(r, "frame_id")) ?? 0
				if line == 0 or Decode.text(r, "case_id") != case_id or Decode.text(r, "series") != "cpu" {
					map
				} else {
					cpu = Decode.number(r, "share") ?? 0
					entry = map.get(line) ?? blank
					map.insert(line, { ..entry, cpu: entry.cpu + cpu })
				}
			},
		)
		Decode.rows(data, "alloc_sites").fold(
			by_cpu,
			|map, r| {
				line = frames.get(Decode.text(r, "frame_id")) ?? 0
				if line == 0 or Decode.text(r, "case_id") != case_id {
					map
				} else {
					bytes = Decode.uint(r, "requested_bytes")
					entry = map.get(line) ?? blank
					map.insert(line, { ..entry, bytes: entry.bytes + bytes })
				}
			},
		)
	}

	lines : Signal(ctx, List(Str)), Signal(ctx, U64), Signal(ctx, Dict(U64, BenchSource.Heat)) -> Elem(ctx)
	lines = |text, declaration, data| {
		start : BenchSource.Selection
		start = { expanded: False, jump: 0 }
		Engine.state(
			start,
			|pane| {
				hots = data.lift().map(
					|heat| heat.to_list().fold(
						{ cpu: 0.F64, bytes: 0.U64, cpu_at: 0.U64, bytes_at: 0.U64 },
						|best, (line, count)| {
							{
								cpu: best.cpu.max(count.cpu),
								bytes: best.bytes.max(count.bytes),
								cpu_at: if count.cpu > best.cpu {
									line
								} else {
									best.cpu_at
								},
								bytes_at: if count.bytes > best.bytes {
									line
								} else {
									best.bytes_at
								},
							}
						},
					),
				)
				window = { text: text.lift(), line: declaration.lift(), heat: data.lift(), view: pane.signal(), peaks: hots }.Engine.Signal.map(
					|s| {
						anchor = if s.view.jump > 0 {
							s.view.jump
						} else {
							s.line
						}
						first = if anchor < 7 {
							0
						} else {
							anchor - 7
						}
						count = if s.view.expanded {
							100
						} else {
							15
						}
						page = s.text.sublist({ start: first, len: count }).map_with_index(
							|code, i| {
								line = first + i + 1
								value = s.heat.get(line) ?? blank
								{
									line,
									code,
									anchor: line == anchor,
									cpu: if value.cpu > 0 {
										Fmt.share(value.cpu)
									} else {
										""
									},
									bytes: if value.bytes > 0 {
										Fmt.unit(value.bytes.to_f64(), "bytes")
									} else {
										""
									},
									cpu_heat: if s.peaks.cpu > 0 {
										value.cpu / s.peaks.cpu
									} else {
										0
									},
									alloc_heat: if s.peaks.bytes > 0 {
										value.bytes.to_f64() / s.peaks.bytes.to_f64()
									} else {
										0
									},
								}
							},
						)
						{ page, anchor, total: s.text.len(), earlier: first > 0, later: first + count < s.text.len() }
					},
				)
				Html.div(
					"suite-lenses",
					[
						Html.div(
							"toolbar",
							[
								Html.button("Declaration", [], pane.update(|s| { ..s, jump: 0 })),
								Html.action_button(Engine.const("Highest CPU share"), hots.map(|h| h.cpu_at == 0), [], pane.update_by(hots, |s, h| { ..s, jump: h.cpu_at })),
								Html.action_button(Engine.const("Most allocated bytes"), hots.map(|h| h.bytes_at == 0), [], pane.update_by(hots, |s, h| { ..s, jump: h.bytes_at })),
								Html.action_button(
									pane.signal().map(
										|s| if s.expanded {
											"Show excerpt"
										} else {
											"Browse file"
										},
									),
									Engine.const(False),
									[],
									pane.update(|s| { ..s, expanded: !s.expanded }),
								),
							],
						),
						Html.p("The gutters show recorded CPU share and allocated bytes at each captured line for the selected case.", "muted"),
						Html.div(
							"suite-source",
							[
								Html.div_attrs(
									[Engine.class("suite-source-row suite-source-head"), Engine.attr("style", "grid-template-columns:4em 6em 9em minmax(20em,1fr)")],
									[
										Html.span_s(Engine.const("Line"), [Engine.class("suite-line-number")]),
										Html.span_s(Engine.const("CPU %"), []),
										Html.span_s(Engine.const("Allocated"), []),
										Html.span_s(Engine.const("Source"), []),
									],
								),
								Engine.each(
									window.map(|w| w.page),
									|r| r.line.to_str(),
									|row| {
										Html.div_attrs(
											[
												Engine.class("suite-source-row"),
												Engine.attr_s(
													"style",
													row.field(
														|r| "grid-template-columns:4em 6em 9em minmax(20em,1fr)${
															if r.anchor {
																";outline:1px solid var(--c0);outline-offset:-1px"
															} else {
																""
															}
														}",
													),
												),
											],
											[
												Html.span_s(row.field(|r| r.line.to_str()), [Engine.class("suite-line-number")]),
												Html.span_s(row.field(|r| r.cpu), [Engine.attr("title", "CPU share"), Engine.attr_s("style", row.field(|r| cpu_heat_style(r.cpu_heat)))]),
												Html.span_s(row.field(|r| r.bytes), [Engine.attr("title", "Allocated bytes"), Engine.attr_s("style", row.field(|r| alloc_heat_style(r.alloc_heat)))]),
												Engine.element("code", [], [Engine.text_s(row.field(|r| r.code))]),
											],
										)
									},
								),
							],
						),
						Engine.when(
							pane.signal().map(|s| s.expanded),
							|| Html.div(
								"toolbar",
								[
									Html.action_button(
										Engine.const("Previous lines"),
										window.map(|w| !w.earlier),
										[],
										pane.update_by(
											window,
											|s, w| {
												..s,
												jump: if w.anchor > 100 {
													w.anchor - 100
												} else {
													1
												},
											},
										),
									),
									Html.action_button(Engine.const("Next lines"), window.map(|w| !w.later), [], pane.update_by(window, |s, w| { ..s, jump: (w.anchor + 100).min(w.total.max(1)) })),
								],
							),
							|| Engine.text(""),
						),
					],
				)
			},
		)
	}
}

blank : BenchSource.Heat
blank = { cpu: 0, bytes: 0 }

cpu_heat_style : F64 -> Str
cpu_heat_style = |value| "background:color-mix(in srgb, var(--warn-bg) ${Fmt.fixed(value.min(1) * 100, 1)}%, transparent)"

alloc_heat_style : F64 -> Str
alloc_heat_style = |value| "background:color-mix(in srgb, var(--c0) ${Fmt.fixed(value.min(1) * 28, 1)}%, transparent)"

expect {
	fixture = [
		("frames", [[("frame_id", "3"), ("line", "14"), ("module", "Array")]]),
		(
			"function_cases",
			[
				[("case_id", "1"), ("frame_id", "3"), ("series", "cpu"), ("share", "0.75")],
				[("case_id", "2"), ("frame_id", "3"), ("series", "cpu"), ("share", "0.5")],
			],
		),
		("alloc_sites", [[("case_id", "1"), ("frame_id", "3"), ("requested_bytes", "128")]]),
	]
	BenchSource.rollup(fixture, "1", "Array").get(14) == Ok({ cpu: 0.75, bytes: 128 })
}
