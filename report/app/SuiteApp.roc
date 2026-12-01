import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Route
import Decode
import Fmt
import SuiteView
import BenchSuiteView
import FuzzView
import ModelView
import MutantsView
import SolveView
import ProfileView
import SqlView
import ProbeView

SuiteApp := [].{
	Entry : { path : Str, token : Str, revision : U64, content : Api.Load }

	Cells(st) : {
		location : Engine.Cell(st, Route.Location),
		cache : Engine.Cell(st, List(SuiteApp.Entry)),
		refresh : Engine.Cell(st, U64),
		active : Engine.Cell(st, Str),
		secondary : Engine.Cell(st, Str),
		focus : Engine.Cell(st, Str),
		theme : Engine.Cell(st, Str),
		welcome_dismissed : Engine.Cell(st, Bool),
	}

	lookup : List(SuiteApp.Entry), Route.Location -> Try(SuiteApp.Entry, [Missing])
	lookup = |cache, location| cache.find_first(|entry| entry.path == Route.api(location) and entry.token == location.token).map_err(|_| Missing)

	clear : SuiteApp.Cells(st), Route.Location -> List(Engine.Write(st))
	clear = |cells, location| [
		cells.location.set(location),
		cells.active.set((location.query.find_first(|(k, _)| k == "case").map_ok(|(_, id)| id)) ?? ""),
		cells.secondary.set((location.query.find_first(|(k, _)| k == "diff_case").map_ok(|(_, id)| id)) ?? ""),
		cells.focus.set(""),
	]

	running : Api.Load -> Bool
	running = |content| match content {
		Loaded(data) => {
			meta = Decode.first(data, "run_meta")
			target = Decode.first(data, "target")
			Decode.text(meta, "status") == "running" or ["running", "pending"].contains(Decode.text(target, "status"))
		}
		_ => False
	}

	link : Route.Page, Str, Signal(ctx, Route.Location), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	link = |page, label, current, cells| {
		href = current.map(|loc| Route.link(page, loc.token))
		# Let the browser change the fragment so native history traversal and
		# copied report links use the same route.
		Engine.element("a", [
			Engine.attr_s("href", href),
			Engine.class_s(current.map(|loc| if loc.page == page { "tab active" } else { "tab" })),
			Engine.on_click(Engine.handle_by(current, |loc, click| if click.ctrl or click.meta or click.shift or click.alt { [] } else { SuiteApp.clear(cells, Route.parse(Route.link(page, loc.token))) })),
		], [Engine.text(label)])
	}

	view : SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |cells| {
		location = cells.location.signal()
		token = location.map(|loc| loc.token)
		page = location.map(|loc| loc.page)
		path = location.map(Route.api)
		answer = location.map2(cells.cache.signal(), |loc, stored| (SuiteApp.lookup(stored, loc).map_ok(|entry| entry.content)) ?? Waiting)
		request = { loc: location, cache: cells.cache.signal(), refresh: cells.refresh.signal() }.Engine.Signal.map(|r| {
			loaded = SuiteApp.lookup(r.cache, r.loc).map_ok(|entry| entry.revision == r.refresh) ?? False
			{ path: Route.api(r.loc), token: r.loc.token, revision: r.refresh, needed: !loaded and r.loc.page != Sql and r.loc.page != Unknown }
		})
		discipline = page.map(|p| match p { Suite => "suite", Sql => "sql", Bench(_) => "bench", Fuzz(_) => "fuzz", Model(_) => "model", Solve(_) => "solve", Profile(_) => "profile", Mutants(_) => "mutants", Unknown => "unknown" })
		Html.div_attrs([Engine.class("suite-report"), Engine.attr_s("data-suite-theme", cells.theme.signal())], [
			Engine.watch(Engine.const({}), |_| [Engine.popstate({})], Engine.react(|_, response| match response {
				Ok(url) => SuiteApp.clear(cells, Route.parse(url))
				Err(_) => []
			})),
			Engine.watch(Engine.const({}), |_| [Engine.interval(2000)], Engine.react_by(answer, |content, _, _| if SuiteApp.running(content) { [cells.refresh.update(|n| n + 1)] } else { [] })),
			Engine.keep_current(request, |r| if r.needed { [Api.get(r.token, r.path)] } else { [] }, Engine.react(|r, result| {
				entry = { path: r.path, token: r.token, revision: r.revision, content: Api.loaded(result) }
				[cells.cache.update(|xs| xs.keep_if(|e| e.path != r.path or e.token != r.token).append(entry))]
			})),
			SuiteApp.navigation(location, answer.map(Api.contents), cells),
			SuiteApp.welcome(cells.welcome_dismissed),
			Engine.remount_on(path, || Engine.switch(discipline, ["suite", "sql", "bench", "fuzz", "model", "solve", "profile", "mutants", "unknown"], |kind| {
				if kind == "sql" {
					Html.div("suite-document", [SqlView.view(token)])
				} else if kind == "unknown" {
					Html.p("This report link does not identify a suite page.", "status error")
				} else {
					Api.display(answer, |document| {
						mutants_id = location.map(|loc| match loc.page { Mutants(id) => id, _ => 0 })
						target_header = document.map2(mutants_id, |d, mid| {
							row = Decode.first(d, "target")
							if !row.is_empty() or mid == 0 {
								row
							} else {
								Decode.rows(d, "targets").find_first(|r| Decode.uint(r, "target_id") == mid) ?? []
							}
						})
						target_notes = document.map2(mutants_id, |d, mid| {
							rows = Decode.rows(d, "notes")
							if mid == 0 { rows } else { rows.keep_if(|n| Decode.text(n, "target_id") == mid.to_str()) }
						})
						detail = match kind {
							"suite" => SuiteView.view(document, token)
							"bench" => Html.div("suite-lenses", [
								BenchSuiteView.view(document, path, token, cells.active, cells.secondary, cells.focus),
								ProbeView.bench(token, target_header.map(|r| Decode.uint(r, "target_id")), target_header.map(|r| Decode.text(r, "kind") == "bench_scenario"), |_| [cells.refresh.update(|n| n + 1)]),
							])
							"fuzz" => FuzzView.view(document, token, cells.active)
							"model" => ModelView.view(document, cells.active, cells.secondary)
							"solve" => SolveView.view(document, cells.active, cells.secondary)
							"mutants" => MutantsView.view(mutants_id, token)
							_ => ProfileView.view(document, token, location.map(Route.probe_id), cells.active, cells.secondary, cells.focus)
						}
						Html.div("suite-document", [
							Engine.when(target_header.map(|r| !r.is_empty()), || SuiteApp.header(target_header), || Engine.text("")),
							detail,
							SuiteApp.notes(target_notes, target_header),
						])
					})
				}
			})),
		])
	}

	welcome : Engine.Cell(st, Bool) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	welcome = |dismissed| Engine.when(
		dismissed.signal().map(|hidden| !hidden),
		|| Engine.element("aside", [Engine.class("suite-welcome"), Engine.attr("aria-label", "About the experimental suite report"), Engine.test_id("suite-welcome")], [
			Html.div("suite-welcome-copy", [
				Engine.element("strong", [], [Engine.text("This suite report is experimental")]),
				Html.p("I’m exploring ways to present suite results so you can spot problems quickly and understand what happened in a run. The design is still evolving, and I’d love your help improving it.", ""),
				Engine.element("p", [], [
					Engine.text("If the report helped or something was hard to understand, "),
					Engine.element("a", [Engine.attr("href", "https://github.com/lukewilliamboswell/roc-star/issues")], [Engine.text("please share your feedback on GitHub")]),
					Engine.text("."),
				]),
			]),
			Html.button("Dismiss", [Engine.attr("aria-label", "Dismiss experimental report banner"), Engine.test_id("suite-welcome-dismiss")], Engine.handle(|_| [dismissed.set(True)])),
		]),
		|| Engine.text(""),
	)

	navigation : Signal(ctx, Route.Location), Signal(ctx, Decode.Slice), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	navigation = |location, data, cells| {
		page = location.map(|loc| loc.page)
		token = location.map(|loc| loc.token)
		meta = data.map(|doc| Decode.first(doc, "run_meta"))
		entries = data.map(|doc| {
			nav = Decode.rows(doc, "navigation")
			if !nav.is_empty() { nav } else { Decode.rows(doc, "targets") }
		})
		Engine.element(
			"nav",
			[Engine.class("suite-navigation"), Engine.attr("aria-label", "Suite navigation")],
			[
				Html.div(
					"suite-crumb",
					[
						Engine.when(
							page.map(|p| p == Suite),
							|| Html.div(
								"suite-crumb",
								[
									Engine.element("span", [Engine.class("suite-brand")], [Engine.text("roc-star")]),
									Engine.text("/"),
									Html.span_s(
										data.map(
											|doc| {
												name = Decode.text(Decode.first(doc, "report_file"), "name")
												if name.is_empty() {
													"Suite report"
												} else {
													name
												}
											},
										),
										[Engine.class("mono")],
									),
								],
							),
							|| SuiteApp.link(Suite, "← All checks", location, cells),
						),
						Engine.when(
							page.map(|p| p != Suite and p != Sql),
							|| Engine.remount_on(
								page.map(Route.path),
								|| {
									current = data.map2(location, |doc, loc| {
										first = Decode.first(doc, "target")
										if !first.is_empty() {
											first
										} else {
											match loc.page {
												Mutants(mid) => Decode.rows(doc, "targets").find_first(|r| Decode.uint(r, "target_id") == mid) ?? []
												_ => []
											}
										}
									})
									label = current.map(SuiteApp.target_label)
									Html.div(
										"suite-crumb",
										[
											Engine.text("/"),
											Engine.when(
												entries.map(|rs| !rs.is_empty()),
												|| Engine.element(
													"details",
													[Engine.class("suite-nav-menu")],
													[
														Engine.element("summary", [], [Engine.text_s(label)]),
														Html.div(
															"suite-nav-popover suite-target-menu",
															[
																Engine.each(
																	entries,
																	|r| Decode.text(r, "target_id"),
																	|entry| {
																		row = entry.field(|value| value)
																		href = row.map2(token.lift_row(), SuiteView.target_href)
																		Engine.element("a", [Engine.attr_s("href", href)], [Engine.text_s(row.map(SuiteApp.target_label))])
																	},
																),
															],
														),
													],
												),
												|| Html.span_s(label, [Engine.class("suite-current-target")]),
											),
										],
									)
								},
							),
							|| Engine.text(""),
						),
						Engine.when(page.map(|p| p == Sql), || Engine.text("/ Query data"), || Engine.text("")),
					],
				),
				Html.div(
					"suite-top-controls",
					[
						Engine.when(
							meta.map(|r| !r.is_empty()),
							|| Engine.element(
								"details",
								[Engine.class("suite-nav-menu suite-environment")],
								[
									Engine.element(
										"summary",
										[],
										[
											Engine.text_s(
												meta.map(
													|r| {
														host = SuiteApp.os_name(Decode.text(r, "os"))
														cpu = Decode.text(r, "cpu_model")
														if cpu.is_empty() {
															"Recorded on ${host} ▾"
														} else {
															"Recorded on ${host} (${cpu}) ▾"
														}
													},
												),
											),
										],
									),
									Html.div(
										"suite-nav-popover suite-environment-card",
										[
											Html.h3("Run environment and measurement notes", ""),
											Html.p_s(meta.map(SuiteView.measurement), [Engine.test_id("suite-measurement")]),
											Engine.element(
												"dl",
												[Engine.class("suite-details")],
												[
													Engine.each(
														meta.map(SuiteApp.env_rows),
														|(label, _)| label,
														|item| Html.div("", [
															Engine.element("dt", [], [Engine.text_s(item.field(|(label, _)| label))]),
															Engine.element("dd", [], [Engine.text_s(item.field(|(_, value)| value))]),
														]),
													),
												],
											),
											Engine.when(meta.map(|r| Decode.text(r, "instrumented") == "1"), || Html.p("Fuzz instrumentation was enabled; CPU and timing measurements are higher than normal.", "banner warn"), || Engine.text("")),
											Engine.each(data.map(|doc| Decode.rows(doc, "notes").keep_if(|note| Decode.text(note, "target_id").is_empty())), |note| Decode.text(note, "note_id"), |note| Html.p_s(note.field(|n| Decode.text(n, "message")), [Engine.class("suite-note")])),
										],
									),
								],
							),
							|| Engine.text(""),
						),
						Engine.element(
							"button",
							[
								Engine.class("suite-theme"),
								Engine.attr_s("title", cells.theme.signal().map(|theme| "Color theme: ${theme} (click to cycle)")),
								Engine.on_click(
									Engine.handle(
										|_| [
											cells.theme.update(
												|theme| match theme {
													"light" => "dark"
													"dark" => "system"
													_ => "light"
												},
											),
										],
									),
								),
							],
							[
								Engine.text_s(
									cells.theme.signal().map(|theme| match theme {
										"light" => "Theme: Light"
										"dark" => "Theme: Dark"
										_ => "Theme: Auto"
									}),
								),
							],
						),
					],
				),
			],
		)
	}

	os_name : Str -> Str
	os_name = |raw| match raw {
		"macos" => "macOS"
		"linux" => "Linux"
		"windows" => "Windows"
		_ => raw
	}

	env_rows : Decode.Row -> List((Str, Str))
	env_rows = |r| [
		("Machine", SuiteApp.machine_desc(r)),
		("Operating system", SuiteApp.os_desc(r)),
		("Code & build", SuiteApp.build_desc(r)),
		("Clock & empty floor", SuiteApp.clock_desc(r)),
		("Allocator", SuiteApp.alloc_desc(r)),
	].keep_if(|(_, value)| !value.is_empty())

	machine_desc : Decode.Row -> Str
	machine_desc = |r| {
		cpu = Decode.text(r, "cpu_model")
		p = Decode.uint(r, "p_cores")
		e = Decode.uint(r, "e_cores")
		logical = Decode.uint(r, "logical_cores")
		cores = if p > 0 or e > 0 { "${p.to_str()}P+${e.to_str()}E cores" } else if logical > 0 { "${logical.to_str()} cores" } else { "" }
		ram = Decode.number(r, "ram_bytes") ?? 0
		ram_txt = if ram > 0 { "${Fmt.fixed(ram / 1073741824, 0)} GiB RAM" } else { "" }
		Str.join_with([cpu, cores, ram_txt].drop_if(Str.is_empty), " · ")
	}

	os_desc : Decode.Row -> Str
	os_desc = |r| {
		os = SuiteApp.os_name(Decode.text(r, "os"))
		ver = Decode.text(r, "os_version")
		abi = Decode.text(r, "abi")
		arch = Decode.text(r, "arch")
		pg = Decode.uint(r, "page_size")
		pg_txt = if pg > 0 { "${pg.to_str()} B pages" } else { "" }
		Str.join_with([Str.join_with([os, ver].drop_if(Str.is_empty), " "), if abi.is_empty() { arch } else { abi }, pg_txt].drop_if(Str.is_empty), " · ")
	}

	build_desc : Decode.Row -> Str
	build_desc = |r| {
		branch = Decode.text(r, "git_branch")
		rev = Fmt.clip(Decode.text(r, "git_rev"), 7)
		dirty = if Decode.text(r, "git_dirty") == "1" { " (modified)" } else { "" }
		rev_part = if rev.is_empty() { "" } else { " @ ${rev}" }
		git = if branch.is_empty() and rev.is_empty() { "" } else { "${branch}${rev_part}${dirty}" }
		roc_ver = Decode.text(r, "roc_version")
		roc_part = if roc_ver.is_empty() { "" } else { "roc ${roc_ver}" }
		debug_txt = if Decode.text(r, "debug_info") == "1" { "debug symbols on" } else if Decode.text(r, "debug_info") == "0" { "no debug symbols" } else { "" }
		Str.join_with([git, roc_part, debug_txt].drop_if(Str.is_empty), " · ")
	}

	clock_desc : Decode.Row -> Str
	clock_desc = |r| {
		clk = Decode.text(r, "clock_source")
		tick = Decode.number(r, "clock_tick_ns") ?? 0
		tick_txt = if tick > 0 { "${Fmt.fixed(tick, 1)} ns tick" } else { "" }
		fl = Decode.number(r, "floor_insns") ?? 0
		fl_txt = if fl > 0 { "floor ${Fmt.compact(fl)} insns" } else { "" }
		Str.join_with([clk, tick_txt, fl_txt].drop_if(Str.is_empty), " · ")
	}

	alloc_desc : Decode.Row -> Str
	alloc_desc = |r| {
		lb = if Decode.text(r, "large_blocks_enabled") == "1" { "large-block reuse on" } else { "" }
		rc = if Decode.text(r, "realloc_always_copies") == "1" { "realloc copies to new block" } else { "" }
		Str.join_with([lb, rc].drop_if(Str.is_empty), " · ")
	}

	target_label : Decode.Row -> Str
	target_label = |row| {
		name = Decode.text(row, "name")
		if name.is_empty() {
			""
		} else {
			"${name} (${SuiteView.kind_name(Decode.text(row, "kind"))})"
		}
	}

	notes : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row) -> Elem(ctx)
	notes = |entries, target| {
		visible = entries.map2(target, |rows, row| !row.is_empty() and !rows.is_empty())
		Engine.when(visible, || Engine.element("details", [Engine.class("suite-notes"), Engine.test_id("suite-target-notes")], [
			Engine.element("summary", [], [Engine.text_s(entries.map(|rows| "Measurement and execution notes (${rows.len().to_str()})"))]),
			Engine.each(entries, |row| Decode.text(row, "note_id"), |entry| Html.p_s(entry.field(|note| Decode.text(note, "message")), [
				Engine.class_s(entry.field(|note| if Decode.text(note, "severity") == "info" { "suite-note" } else { "suite-note banner warn" })),
			])),
		]), || Engine.text(""))
	}

	header : Signal(ctx, Decode.Row) -> Elem(ctx)
	header = |row| Html.div("suite-document-header", [
		Html.p_s(row.map(|r| {
			kind = SuiteView.kind_name(Decode.text(r, "kind"))
			module_ = Decode.text(r, "module_hint")
			ms = Decode.number(r, "duration_ms") ?? 0
			Str.join_with([kind, if module_.is_empty() { "" } else { "Module ${module_}" }, if ms <= 0 { "" } else { "${Fmt.fixed(ms / 1000, 1)} s" }].drop_if(Str.is_empty), " · ")
		}), [Engine.class("suite-kind")]),
		Html.div("suite-title-row", [
			Engine.element("h1", [Engine.test_id("suite-target-title")], [Engine.text_s(row.map(|r| Decode.text(r, "name")))]),
			SuiteView.badge(row),
			Engine.when(row.map(|r| ["caveat", "degraded"].contains(Decode.text(r, "trust_level"))), || Html.span_s(row.map(|r| SuiteView.trust(Decode.text(r, "trust_level"))), [Engine.class("suite-badge caution")]), || Engine.text("")),
		]),
		Engine.when(row.map(|r| Decode.text(r, "summary_line") != Decode.text(r, "status")), || Html.p_s(row.map(|r| Decode.text(r, "summary_line")), [Engine.class("muted")]), || Engine.text("")),
	])
}
