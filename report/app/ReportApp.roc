import pf.Engine exposing [Elem, Signal, Table, In]
import pf.Html
import pf.Order
import pf.Url
import pf.Clipboard
import Profile
import Bench
import BenchView
import Flame
import Draw
import Fmt
import Stats
import Detail

## The roc-star profile report. The page is served by the fuzz target
## itself (`TARGET profile --serve`), or by `report/dev/serve.py` during
## development: it loads the profile model from `GET /api/profile` and asks
## the running target for more (`GET /api/input`, `POST /api/profile`).
##
## What the page has loaded and what the reader chose are cells of the
## store. The call tree and the laid-out boxes are `derive`d from them, so
## they are computed once per change of the profile, the fold or the zoom,
## and a pointer move only re-reads the boxes to hit-test them.
ReportApp := [Report].{

	Loaded : [Loading, Failed(Str), Ready(Profile.Model), ReadyBench(BenchView.Prepared)]

	## Which page of a bench report is shown.
	BenchAt : [Summary, Open(U64)]

	Hover : [NoHover, Over({ node : U64, x : U64, y : U64 })]

	## A row of the inputs table, keyed by its place in the document.
	InputRow : { idx : U64, name : Str, size : U64, accepted : Bool, metrics : List(Profile.Metric) }

	InputQuery : { metric : Str, desc : Bool, show : [All, Accepted, Rejected] }

	HotRow : { fn : Flame.Fn, self : U64, total : U64 }

	HotQuery : { by : [BySelf, ByTotal, ByName], kind : Str }

	store = Engine.store(
		ReportApp.Report,
		{
			doc: Engine.cell(Loading),
			## The full profile while a re-profile of some inputs is shown.
			full: Engine.cell(NoFull),
			tab: Engine.cell("flame"),
			series: Engine.cell("cpu"),
			fold: Engine.cell(False),
			inverted: Engine.cell(False),
			zoom: Engine.cell(0.U64),
			hover: Engine.cell(NoHover),
			width: Engine.cell(1200.U64),
			inputs: Engine.table(Table.empty({})),
			## The inputs' metric columns, worked out once per profile: a
			## signal mapped from the document would run again for every row
			## a table view draws.
			columns: Engine.cell([]),
			input_query: Engine.cell({ metric: "ns", desc: True, show: All }),
			input_window: Engine.cell({ start: 0.U64, count: 30.U64 }),
			hot: Engine.table(Table.empty({})),
			hot_query: Engine.cell({ by: BySelf, kind: "all" }),
			hot_window: Engine.cell({ start: 0.U64, count: 30.U64 }),
			picks: Engine.cell(Engine.outbox({})),
			detail: Engine.cell(Idle),
			reprofiles: Engine.cell(Engine.outbox({})),
			polls: Engine.cell(Engine.outbox({})),
			reprofile_status: Engine.cell(""),
			searches: Engine.cell(Engine.outbox({})),
			search: Engine.cell(NoSearch),
			search_seconds: Engine.cell(10.U64),
			## Whether a target answers (`GET /api/info`): a saved report
			## answers 503, and the page hides what needs the target.
			live: Engine.cell(Checking),
			## A bench report: the page shown, the metric its chart and
			## statistics show, the case and profile its flame graph shows,
			## and the function picked out in the flame graph.
			bench_at: Engine.cell(Summary),
			bench_metric: Engine.cell("instructions"),
			bench_pick: Engine.cell(Merged),
			bench_series: Engine.cell("cpu"),
			focus: Engine.cell(""),
			copies: Engine.cell(Engine.outbox({})),
			copy_status: Engine.cell(""),
		}.Engine.Cells,
	)

	cell_set = ReportApp.store.cells()

	program : Engine.Program
	program = Engine.program_store({ storage_keys: [], max_inflight: 32 }, |_boot| ReportApp.store, |_boot| ReportApp.view({}))

	row_px : U64
	row_px = 26

	# ------------------------------------------------------------ decisions

	## The series to show by default: `cpu_uninstrumented` for a `--fuzz`
	## build (its raw `cpu` is mostly instrumentation), else `cpu` when
	## present, else the first.
	default_series : Profile.Model -> Str
	default_series = |m|
		if m.instrumented and m.profiles.any(|p| p.key == "cpu_uninstrumented") {
			"cpu_uninstrumented"
		} else if m.profiles.any(|p| p.key == "cpu") {
			"cpu"
		} else {
			(m.profiles.first() ?? { key: "", unit: "", total: 0, interval_ns: 0, weights: [] }).key
		}

	series_of : Profile.Model, Str -> Profile.Series
	series_of = |m, key| m.profiles.find_first(|p| p.key == key) ?? { key, unit: "", total: 0, interval_ns: 0, weights: [] }

	## The hot-function rows of one series.
	hot_table : Profile.Model, Str, Bool -> Table(U64, ReportApp.HotRow)
	hot_table = |m, key, fold| {
		rows = Flame.hot(m, ReportApp.series_of(m, key), fold).map_with_index(|h, i| { key: i, row: h })
		Table.from_list(rows) ?? Table.empty({})
	}

	input_table : Profile.Model -> Table(U64, ReportApp.InputRow)
	input_table = |m| {
		rows = m.inputs.map_with_index(|x, i| { key: i, row: { idx: i, name: x.name, size: x.size, accepted: x.accepted, metrics: x.metrics } })
		Table.from_list(rows) ?? Table.empty({})
	}

	## What a decoded profile writes: the document, the default series and
	## sort, and the two tables built from it.
	loaded : Profile.Model -> List(Engine.Write(_))
	loaded = |m| {
		series = ReportApp.default_series(m)
		keys = Profile.metric_keys(m.inputs)
		metric = if (keys.contains("ns")) "ns" else keys.find_first(|k| k != "size") ?? "size"
		[
			ReportApp.cell_set.doc.set(Ready(m)),
			ReportApp.cell_set.series.set(series),
			ReportApp.cell_set.zoom.set(0),
			ReportApp.cell_set.hover.set(NoHover),
			ReportApp.cell_set.hot.set(ReportApp.hot_table(m, series, False)),
			ReportApp.cell_set.fold.set(False),
			ReportApp.cell_set.inputs.set(ReportApp.input_table(m)),
			ReportApp.cell_set.columns.set(ReportApp.columns(m)),
			ReportApp.cell_set.input_query.set({ metric, desc: True, show: All }),
			ReportApp.cell_set.input_window.update(|w| { ..w, start: 0 }),
			ReportApp.cell_set.hot_window.update(|w| { ..w, start: 0 }),
		]
	}

	answered : Try(Str, Engine.HttpError) -> List(Engine.Write(_))
	answered = |res| match res {
		Ok(body) => ReportApp.decoded(body.to_utf8())
		Err(e) => [ReportApp.cell_set.doc.set(Failed("GET /api/profile failed: ${ReportApp.http_error(e)}"))]
	}

	## A document is a bench report or a profile by its `schema`.
	decoded : List(U8) -> List(Engine.Write(_))
	decoded = |bytes|
		if ReportApp.schema_is(bytes, "roc-star-bench/") {
			match Bench.decode(bytes) {
				Ok(m) => ReportApp.bench_loaded(BenchView.prepare(m))
				Err(why) => [ReportApp.cell_set.doc.set(Failed(why))]
			}
		} else {
			match Profile.decode(bytes) {
				Ok(m) => ReportApp.loaded(m)
				Err(why) => [ReportApp.cell_set.doc.set(Failed(why))]
			}
		}

	## Whether the document's first `"schema"` key has a value starting
	## with `prefix`; found by a byte search, so the document is decoded
	## once.
	schema_is : List(U8), Str -> Bool
	schema_is = |bytes, prefix| {
		key = "\"schema\"".to_utf8()
		want = "\"${prefix}".to_utf8()
		n = bytes.len()
		var $i = 0
		while $i + key.len() <= n {
			if bytes.get($i) == Ok('"') and bytes.sublist({ start: $i, len: key.len() }) == key {
				var $j = $i + key.len()
				while $j < n and ReportApp.is_gap(bytes.get($j) ?? 0) {
					$j = $j + 1
				}
				return bytes.sublist({ start: $j, len: want.len() }) == want
			}
			$i = $i + 1
		}
		False
	}

	is_gap : U8 -> Bool
	is_gap = |b| b == ' ' or b == ':' or b == '\n' or b == '\t' or b == '\r'

	bench_loaded : BenchView.Prepared -> List(Engine.Write(_))
	bench_loaded = |p| [
		ReportApp.cell_set.doc.set(ReadyBench(p)),
		ReportApp.cell_set.bench_at.set(Summary),
		ReportApp.cell_set.focus.set(""),
		ReportApp.cell_set.zoom.set(0),
		ReportApp.cell_set.hover.set(NoHover),
		ReportApp.cell_set.fold.set(False),
		ReportApp.cell_set.inverted.set(False),
	]

	got_info : Try(Str, Engine.HttpError) -> List(Engine.Write(_))
	got_info = |res| {
		l = match res {
			Ok(body) =>
				match Detail.decode_info(body) {
					Ok(i) => Live(i)
					Err(why) => Offline(why)
				}
			Err(Status(503)) => Offline("This is a saved report. Decoded inputs, re-profiling and the worst-case search need the running target: TARGET profile CORPUS --serve.")
			Err(e) => Offline("The target is not answering (${ReportApp.http_error(e)}): decoded inputs, re-profiling and search are unavailable.")
		}
		[ReportApp.cell_set.live.set(l)]
	}

	offline_text : Detail.Live -> Str
	offline_text = |l| match l {
		Offline(why) => why
		_ => ""
	}

	## What a `--fuzz` build means for the CPU series on screen.
	build_note : Profile.Model, Str -> Str
	build_note = |m, series|
		if !m.instrumented {
			""
		} else if series == "cpu_uninstrumented" {
			"A --fuzz build: coverage instrumentation runs inside every Roc function. This view drops the samples taken inside the instrumentation hooks, so it finds the hot functions, but not their exact shares (the hooks still slow the code around them). For exact CPU time, profile a build without --fuzz: roc build --debug."
		} else if series == "cpu" {
			"A --fuzz build: this raw CPU profile includes the time inside the coverage instrumentation hooks (the instrumentation boxes), often most of it. \"cpu uninstrumented\" drops those samples; a build without --fuzz has none."
		} else {
			""
		}

	chose_series : Str, ReportApp.Loaded, Bool -> List(Engine.Write(_))
	chose_series = |key, doc, fold| match doc {
		Ready(m) => [ReportApp.cell_set.series.set(key), ReportApp.cell_set.zoom.set(0), ReportApp.cell_set.hover.set(NoHover), ReportApp.cell_set.hot.set(ReportApp.hot_table(m, key, fold)), ReportApp.cell_set.hot_window.update(|w| { ..w, start: 0 })]
		_ => [ReportApp.cell_set.series.set(key)]
	}

	chose_fold : Bool, ReportApp.Loaded, Str -> List(Engine.Write(_))
	chose_fold = |fold, doc, key| match doc {
		Ready(m) => [ReportApp.cell_set.fold.set(fold), ReportApp.cell_set.zoom.set(0), ReportApp.cell_set.hover.set(NoHover), ReportApp.cell_set.hot.set(ReportApp.hot_table(m, key, fold))]
		_ => [ReportApp.cell_set.fold.set(fold)]
	}

	## A pointer over the flame graph: the box under it, if any.
	pointed : ReportApp.Layout, Engine.Pointer -> ReportApp.Hover
	pointed = |l, pointer| match pointer.at {
		In({ x, y, .. }) => {
			fx = x.to_f64() / 10000
			depth = (y.to_u64() * l.rows) // 10000
			match Flame.hit(l.rects, fx, depth) {
				Ok(r) => Over({ node: r.node, x: (fx * l.width.to_f64()).round_to_u64_try() ?? 0, y: depth * Draw.row_h })
				Err(_) => NoHover
			}
		}
		Outside => NoHover
	}

	# ------------------------------------------------------------ the page

	view : {} -> Elem(Engine.StoreRoot(_))
	view = |{}| {
		cells = ReportApp.cell_set
		Html.div(
			"report",
			[
				Engine.watch(
					Engine.const({}),
					|_| [Engine.http_body({ url: "/api/profile", cache: NoStore })],
					Engine.react(|_, res| ReportApp.answered(res)),
				),
				Engine.watch(
					Engine.const({}),
					|_| [Engine.http_body({ url: "/api/info", cache: NoStore })],
					Engine.react(|_, res| ReportApp.got_info(res)),
				),
				Engine.switch(
					cells.doc.signal().map(
						|d| match d {
							Loading => "loading"
							Failed(_) => "failed"
							Ready(_) => "ready"
							ReadyBench(_) => "bench"
						},
					),
					["loading", "failed", "ready", "bench"],
					|state|
						if state == "loading" {
							Html.p("Loading the profile…", "status")
						} else if state == "failed" {
							Html.p_s(
								cells.doc.signal().map(
									|d| match d {
										Failed(why) => why
										_ => ""
									},
								),
								[Engine.class("status error"), Engine.test_id("load-error")],
							)
						} else if state == "bench" {
							ReportApp.bench_page({})
						} else {
							ReportApp.ready({})
						},
				),
			],
		)
	}

	model_of : ReportApp.Loaded -> Profile.Model
	model_of = |d| match d {
		Ready(m) => m
		_ => Profile.empty
	}

	ready : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	ready = |{}| {
		cells = ReportApp.cell_set
		doc = cells.doc.signal().map(ReportApp.model_of)
		Html.div(
			"page",
			[
				ReportApp.header(doc),
				ReportApp.tabs(doc),
				Engine.switch(
					cells.tab.signal(),
					["flame", "hot", "inputs", "coverage", "notes"],
					|tab|
						if tab == "flame" {
							ReportApp.flame_tab({})
						} else if tab == "hot" {
							ReportApp.hot_tab(doc)
						} else if tab == "inputs" {
							ReportApp.inputs_tab(doc)
						} else if tab == "coverage" {
							ReportApp.coverage_tab(doc)
						} else {
							ReportApp.notes_tab(doc)
						},
				),
				ReportApp.sites({}),
			],
		)
	}

	header : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	header = |doc| {
		Html.section(
			"Profile",
			"header",
			[
				Engine.element(
					"h1",
					[],
					[Engine.text_s(doc.map(|m| if (m.target.is_empty()) "roc-star profile" else "${m.target} — roc-star profile"))],
				),
				Html.p_s(doc.map(ReportApp.workload_text), [Engine.class("workload"), Engine.test_id("workload")]),
				Html.p_s(doc.map(|m| m.executable), [Engine.class("muted mono")]),
				Engine.when(
					ReportApp.cell_set.live.signal().map(|l| !ReportApp.offline_text(l).is_empty()),
					|| Html.p_s(ReportApp.cell_set.live.signal().map(ReportApp.offline_text), [Engine.class("banner warn"), Engine.test_id("offline")]),
					|| Engine.text(""),
				),
				Engine.when(
					doc.map(|m| !m.debug_info),
					|| Html.p("No debug info: Roc frames show as addresses and coverage has no function names. Rebuild the target with --debug.", "banner warn"),
					|| Engine.text(""),
				),
				Engine.when(
					ReportApp.cell_set.full.signal().map(|f| f != NoFull),
					|| Html.div(
						"banner info",
						[
							Html.span_s(ReportApp.cell_set.reprofile_status.signal(), []),
							Html.button("Back to the full profile", [Engine.class("small")], Engine.handle_by(ReportApp.cell_set.full.signal(), |f, _| ReportApp.back(f))),
						],
					),
					|| Engine.text(""),
				),
			],
		)
	}

	back : [NoFull, Full(Profile.Model)] -> List(Engine.Write(_))
	back = |f| match f {
		Full(m) => ReportApp.loaded(m).append(ReportApp.cell_set.full.set(NoFull)).append(ReportApp.cell_set.reprofile_status.set(""))
		NoFull => []
	}

	workload_text : Profile.Model -> Str
	workload_text = |m| {
		parts = m.workload.map(
			|f| {
				v = match U64.from_str(f.value) {
					Ok(n) => if (f.key.ends_with("_ns")) Fmt.unit(n.to_f64(), "ns") else Fmt.grouped(n)
					Err(_) => f.value
				}
				"${f.key.replace_each("_", " ")}: ${v}"
			},
		)
		Str.join_with(parts, " · ")
	}

	tabs : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	tabs = |doc| {
		tab = |key, label, present| Html.button_s(
			Engine.const(label),
			[
				Engine.class_s(ReportApp.cell_set.tab.signal().map(|t| if (t == key) "tab active" else "tab")),
				Html.disabled(doc.map(|m| !present(m))),
				Engine.test_id("tab-${key}"),
			],
			Engine.does([ReportApp.cell_set.tab.set(key)]),
		)
		Html.div(
			"tabs",
			[
				tab("flame", "Flame graph", |m| !m.profiles.is_empty()),
				tab("hot", "Hot functions", |m| !m.profiles.is_empty()),
				tab("inputs", "Inputs", |m| !m.inputs.is_empty()),
				tab("coverage", "Coverage", |m| m.coverage != NoCoverage),
				tab("notes", "Notes", |_| True),
			],
		)
	}

	## The series switcher, shared by the flame graph and the hot table.
	series_bar : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	series_bar = |{}| {
		cells = ReportApp.cell_set
		keys = cells.doc.signal().map(|d| ReportApp.model_of(d).profiles.map(|p| "${p.key}\t${p.total.to_str()}\t${p.unit}"))
		Html.div(
			"toolbar",
			[
				Html.span_s(Engine.const("Profile"), [Engine.class("label")]),
				Engine.each(
					keys,
					|k| k,
					|row| {
						text = row.key()
						Html.button_s(
							text.map(ReportApp.series_label),
							[
								Engine.class_s(text.map2(cells.series.signal(), |k, s| if (ReportApp.series_key(k) == s) "chip active" else "chip")),
							],
							Engine.handle_by(
								{ k: text, doc: cells.doc.signal(), fold: cells.fold.signal() }.Engine.Signal,
								|r, _| ReportApp.chose_series(ReportApp.series_key(r.k), r.doc, r.fold),
							),
						)
					},
				),
				Html.span_s(Engine.const(""), [Engine.class("spacer")]),
				Engine.element(
					"label",
					[Engine.class("check")],
					[
						Html.checkbox(
							Engine.const("Fold platform, builtin, runtime and host frames into their app caller"),
							cells.fold.signal(),
							[Engine.test_id("fold")],
							Engine.handle_by(
								{ doc: cells.doc.signal(), key: cells.series.signal() }.Engine.Signal,
								|r, b| ReportApp.chose_fold(b, r.doc, r.key),
							),
						),
						Engine.text(" app code only"),
					],
				),
			],
		)
	}

	series_key : Str -> Str
	series_key = |k| match k.split_first("\t") {
		Ok({ before, .. }) => before
		Err(_) => k
	}

	series_label : Str -> Str
	series_label = |k| match k.split_on("\t") {
		[key, total, unit] => "${key.replace_each("_", " ")} (${Fmt.unit((U64.from_str(total) ?? 0).to_f64(), unit)})"
		_ => k
	}

	# ------------------------------------------------------------ flame graph

	tree_of : { doc : ReportApp.Loaded, series : Str, fold : Bool, inverted : Bool } -> Flame.Tree
	tree_of = |r| {
		m = ReportApp.model_of(r.doc)
		Flame.tree(m, ReportApp.series_of(m, r.series), { fold: r.fold, inverted: r.inverted })
	}

	flame_tab : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	flame_tab = |{}| {
		cells = ReportApp.cell_set
		inputs = { doc: cells.doc.signal(), series: cells.series.signal(), fold: cells.fold.signal(), inverted: cells.inverted.signal() }.Engine.Signal
		Html.section(
			"Flame graph",
			"panel",
			[
				ReportApp.series_bar({}),
				ReportApp.build_banner({}),
				Html.div(
					"toolbar",
					[
						Html.button("Reset zoom", [Engine.test_id("reset-zoom")], Engine.does([cells.zoom.set(0), cells.hover.set(NoHover)])),
						Engine.element(
							"label",
							[Engine.class("check")],
							[
								Html.checkbox(Engine.const("Inverted (callers of the hottest leaves)"), cells.inverted.signal(), [Engine.test_id("inverted")], Engine.handle(|b| [cells.inverted.set(b), cells.zoom.set(0), cells.hover.set(NoHover)])),
								Engine.text(" inverted (bottom-up)"),
							],
						),
						ReportApp.legend({}),
					],
				),
				Engine.derive(
					inputs.map(ReportApp.tree_of),
					|tree| ReportApp.flame_body(tree),
				),
			],
		)
	}

	build_banner : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	build_banner = |{}| {
		cells = ReportApp.cell_set
		note = cells.doc.signal().map2(cells.series.signal(), |d, k| ReportApp.build_note(ReportApp.model_of(d), k))
		Engine.when(
			note.map(|t| !t.is_empty()),
			|| Html.p_s(note, [Engine.class("banner info"), Engine.test_id("build-note")]),
			|| Engine.text(""),
		)
	}

	legend : {} -> Elem(ctx)
	legend = |{}| Html.div(
		"legend",
		[Roc, Platform, Builtin, Runtime, Host, Instrumentation, Unknown].map(
			|k| Html.span_s(Engine.const(Profile.kind_name(k)), [Engine.class("key"), Engine.attr("style", "background:${Draw.color({ name: "", mod_name: "", kind: k })}")]),
		),
	)

	Layout : { rects : List(Flame.Rect), rows : U64, width : U64, svg : Str }

	layout_of : Flame.Tree, U64, U64, Str -> ReportApp.Layout
	layout_of = |t, zoom, width, focus| {
		z = if (zoom < t.node_fn.len()) zoom else 0
		rects = Flame.layout(t, z, 0.75 / width.to_f64())
		rows = rects.fold(0, |m, r| if (r.depth > m) r.depth else m) + 1
		{ rects, rows, width, svg: Draw.flame_focused(t, rects, width, focus) }
	}

	flame_body : Signal(In(ctx, Flame.Tree), Flame.Tree) -> Elem(In(ctx, Flame.Tree))
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	flame_body = |tree| {
		cells = ReportApp.cell_set
		Engine.derive(
			tree.map2({ zoom: cells.zoom.signal(), width: cells.width.signal(), focus: cells.focus.signal() }.Engine.Signal, |t, r| ReportApp.layout_of(t, r.zoom, r.width, r.focus)),
			|layout| {
				Html.div_attrs(
					[Engine.class("flame-wrap"), Html.on_size(Engine.handle(|size| if (size.width > 100) [cells.width.set(size.width.to_u64())] else []))],
					[
						Html.p_s(tree.lift().map2({ zoom: cells.zoom.signal(), focus: cells.focus.signal() }.Engine.Signal, |t, r| ReportApp.zoom_text(t, r.zoom, r.focus)), [Engine.class("muted"), Engine.test_id("zoom-text")]),
						Engine.element(
							"div",
							[
								Html.zone("flame"),
								Engine.class("flame"),
								Html.aria_label("Flame graph"),
								Html.on_pointer_move_paced(Engine.handle_by(layout, |l, p| [cells.hover.set(ReportApp.pointed(l, p))])),
								Html.on_pointer_down(Engine.handle_by(layout, |l, p| match ReportApp.pointed(l, p) {
									Over({ node, .. }) => [cells.zoom.set(node)]
									NoHover => []
								})),
								Engine.on("pointerleave", Engine.handle(|_| [cells.hover.set(NoHover)])),
							],
							[
								Html.unsafe_html("div", [Engine.class("flame-svg-host")], layout.map(|l| l.svg)),
								Html.div_attrs(
									[
										Engine.class("tip"),
										Engine.test_id("flame-tip"),
										Engine.attr_s("style", cells.hover.signal().map2(cells.width.signal(), ReportApp.tip_style)),
									],
									[Html.pre_s(tree.lift().map2(cells.hover.signal(), ReportApp.tip_text), [])],
								),
							],
						),
					],
				)
			},
		)
	}

	zoom_text : Flame.Tree, U64, Str -> Str
	zoom_text = |t, zoom, focus| {
		z = if (zoom < t.node_fn.len()) zoom else 0
		focused =
			if focus.is_empty() {
				""
			} else {
				name = match focus.split_first("|") {
					Ok({ before, .. }) => before
					Err(_) => focus
				}
				" ${name} (outlined) is in ${Fmt.pct(Flame.focus_total(t, focus), t.grand_total)} of it."
			}
		if t.grand_total == 0 {
			"This profile has no samples."
		} else if z == 0 {
			"${Fmt.grouped(t.grand_total)} in ${Fmt.grouped(t.node_fn.len() - 1)} nodes, ${t.max_depth.to_str()} deep.${focused} Click a box to zoom; hover for details."
		} else if !focused.is_empty() {
			f = Flame.fn_of(t, z)
			"Zoomed on ${f.name}: ${Fmt.pct(t.total.get(z) ?? 0, t.grand_total)} of the total.${focused} Click the top row or Reset zoom to go back."
		} else if z == 0 {
			"${Fmt.grouped(t.grand_total)} in ${Fmt.grouped(t.node_fn.len() - 1)} nodes, ${t.max_depth.to_str()} deep. Click a box to zoom; hover for details."
		} else {
			f = Flame.fn_of(t, z)
			"Zoomed on ${f.name}: ${Fmt.pct(t.total.get(z) ?? 0, t.grand_total)} of the total. Click the top row or Reset zoom to go back."
		}
	}

	tip_style : ReportApp.Hover, U64 -> Str
	tip_style = |h, width| match h {
		NoHover => "display:none"
		Over({ x, y, .. }) => {
			left = if (x + 340 > width) (if (width > 340) width - 340 else 0) else x + 12
			"left:${left.to_str()}px;top:${(y + 22).to_str()}px"
		}
	}

	tip_text : Flame.Tree, ReportApp.Hover -> Str
	tip_text = |t, h| match h {
		NoHover => ""
		Over({ node, .. }) => {
			f = Flame.fn_of(t, node)
			total = t.total.get(node) ?? 0
			self = t.self.get(node) ?? 0
			where_ = if (f.mod_name.is_empty()) Profile.kind_name(f.kind) else "${f.mod_name} (${Profile.kind_name(f.kind)})"
			"${f.name}\n${where_}\ntotal ${Fmt.grouped(total)}  ${Fmt.pct(total, t.grand_total)}\nself  ${Fmt.grouped(self)}  ${Fmt.pct(self, t.grand_total)}\ndepth ${(t.depth.get(node) ?? 0).to_str()}"
		}
	}

	# ------------------------------------------------------------ hot functions

	hot_plan : ReportApp.HotQuery -> Engine.QueryPlan(U64, ReportApp.HotRow, (Order.Direction(I64), U64))
	hot_plan = |q| Engine.sort_by({
		keep: |_, r| q.kind == "all" or Profile.kind_name(r.fn.kind) == q.kind,
		sort: |_, r| match q.by {
			BySelf => Order.directed(r.self.to_i64_wrap(), True)
			ByTotal => Order.directed(r.total.to_i64_wrap(), True)
			ByName => Order.directed(0, False)
		},
	})

	hot_tab : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	hot_tab = |doc| {
		cells = ReportApp.cell_set
		grand = doc.map2(cells.series.signal(), |m, k| ReportApp.series_of(m, k).total)
		sorter = |label, by| Html.button_s(
			Engine.const(label),
			[Engine.class_s(cells.hot_query.signal().map(|q| if (q.by == by) "th sort active" else "th sort"))],
			Engine.does([cells.hot_query.update(|q| { ..q, by }), cells.hot_window.update(|w| { ..w, start: 0 })]),
		)
		kind_chip = |k| Html.button_s(
			Engine.const(k),
			[Engine.class_s(cells.hot_query.signal().map(|q| if (q.kind == k) "chip active" else "chip"))],
			Engine.does([cells.hot_query.update(|q| { ..q, kind: k }), cells.hot_window.update(|w| { ..w, start: 0 })]),
		)
		Html.section(
			"Hot functions",
			"panel",
			[
				ReportApp.series_bar({}),
				ReportApp.build_banner({}),
				Html.div("toolbar", [Html.span_s(Engine.const("Kind"), [Engine.class("label")])].concat(["all", "roc", "platform", "builtin", "runtime", "host", "instrumentation", "unknown"].map(kind_chip))),
				Html.div(
					"grid-head hot-cols",
					[Html.span_s(Engine.const("Function"), [Engine.class("th")]), Html.span_s(Engine.const("Module"), [Engine.class("th")]), sorter("Self", BySelf), Html.span_s(Engine.const("Self %"), [Engine.class("th num")]), sorter("Total", ByTotal), Html.span_s(Engine.const("Total %"), [Engine.class("th num")])],
				),
				ReportApp.scroller(
					cells.hot.signal().map(|t| t.len()),
					cells.hot_window,
					Engine.table_view(
						cells.hot,
						{ query: cells.hot_query.signal(), plan: ReportApp.hot_plan, window: cells.hot_window.signal() },
						|_key, row| {
							r = row.signal()
							g = grand.lift_row()
							Html.div_attrs(
								[Engine.class("grid-row hot-cols")],
								[
									Html.span_s(r.map(|h| h.fn.name), [Engine.class("td name"), Engine.attr_s("title", r.map(|h| h.fn.name))]),
									Html.span_s(r.map(|h| "${h.fn.mod_name} ${Profile.kind_name(h.fn.kind)}"), [Engine.class_s(r.map(|h| "td kind-${Profile.kind_name(h.fn.kind)}"))]),
									Html.span_s(r.map(|h| Fmt.grouped(h.self)), [Engine.class("td num")]),
									Html.span_s(r.map2(g, |h, t| Fmt.pct(h.self, t)), [Engine.class("td num")]),
									Html.span_s(r.map(|h| Fmt.grouped(h.total)), [Engine.class("td num")]),
									Html.span_s(r.map2(g, |h, t| Fmt.pct(h.total, t)), [Engine.class("td num")]),
								],
							)
						},
					),
				),
			],
		)
	}

	## A fixed-height scroller over a table view: the spacer keeps the full
	## row count's height and the scroll report moves the window.
	scroller : Signal(ctx, U64), Engine.Cell(_, { start : U64, count : U64 }), Elem(ctx) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	scroller = |count, window, body| Engine.element(
		"div",
		[
			Engine.class("scroller"),
			Html.on_scroll(Engine.handle(|pos| [window.update(|w| { ..w, start: pos.top.to_u64() // ReportApp.row_px })])),
		],
		[
			Engine.element(
				"div",
				[Engine.attr_s("style", count.map(|n| "height:${(n * ReportApp.row_px).to_str()}px;position:relative"))],
				[
					Engine.element(
						"div",
						[Engine.attr_s("style", window.signal().map(|w| "position:absolute;left:0;right:0;top:${(w.start * ReportApp.row_px).to_str()}px"))],
						[body],
					),
				],
			),
		],
	)

	# ------------------------------------------------------------ inputs

	metric_i64 : List(Profile.Metric), Str -> I64
	metric_i64 = |ms, key| match ms.find_first(|m| m.key == key) {
		Ok(m) => m.value.round_to_i64_try() ?? 0
		Err(_) => -1
	}

	input_plan : ReportApp.InputQuery -> Engine.QueryPlan(U64, ReportApp.InputRow, (Order.Direction(I64), U64))
	input_plan = |q| Engine.sort_by({
		keep: |_, r| match q.show {
			All => True
			Accepted => r.accepted
			Rejected => !r.accepted
		},
		sort: |_, r| Order.directed(ReportApp.metric_i64(r.metrics, q.metric), q.desc),
	})

	## Metric columns: every numeric field but `size`, which has its own.
	columns : Profile.Model -> List(Str)
	columns = |m| Profile.metric_keys(m.inputs).keep_if(|k| k != "size")

	cols_style : U64 -> Str
	cols_style = |n| "grid-template-columns:minmax(12rem,2.5fr) 5rem 4rem repeat(${n.to_str()},minmax(5.5rem,1fr))"

	inputs_tab : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	inputs_tab = |doc| {
		cells = ReportApp.cell_set
		cols = cells.columns.signal()
		style = cols.map(|c| ReportApp.cols_style(c.len()))
		sort_button = |label, key| Html.button_s(
			cells.input_query.signal().map(|q| if (q.metric == key) (if (q.desc) "${label} ▼" else "${label} ▲") else label),
			[Engine.class_s(cells.input_query.signal().map(|q| if (q.metric == key) "th sort num active" else "th sort num"))],
			Engine.handle_by(Engine.const(key), |k, _| [cells.input_query.update(|q| if (q.metric == k) { ..q, desc: !q.desc } else { ..q, metric: k, desc: True }), cells.input_window.update(|w| { ..w, start: 0 })]),
		)
		show_chip = |label, show| Html.button_s(
			Engine.const(label),
			[Engine.class_s(cells.input_query.signal().map(|q| if (q.show == show) "chip active" else "chip"))],
			Engine.does([cells.input_query.update(|q| { ..q, show }), cells.input_window.update(|w| { ..w, start: 0 })]),
		)
		Html.section(
			"Inputs",
			"panel",
			[
				ReportApp.scaling_panel(doc),
				ReportApp.search_bar({}),
				Html.div(
					"toolbar",
					[
						Html.span_s(Engine.const("Show"), [Engine.class("label")]),
						show_chip("all", All),
						show_chip("accepted", Accepted),
						show_chip("rejected", Rejected),
						Html.span_s(doc.map(|m| "${Fmt.grouped(m.inputs.len())} inputs. Click a column to sort by it, a row to see the input."), [Engine.class("muted")]),
					],
				),
				Html.div_attrs(
					[Engine.class("grid-head"), Engine.attr_s("style", style)],
					[
						Html.span_s(Engine.const("Input"), [Engine.class("th")]),
						sort_button("size", "size"),
						Html.span_s(Engine.const("ok"), [Engine.class("th")]),
						Engine.each(cols, |k| k, |row| ReportApp.metric_head(row.key())),
					],
				),
				ReportApp.scroller(
					cells.inputs.signal().map(|t| t.len()),
					cells.input_window,
					Engine.table_view(
						cells.inputs,
						{ query: cells.input_query.signal(), plan: ReportApp.input_plan, window: cells.input_window.signal() },
						|_key, row| {
							r = row.signal()
							c = cols.lift_row()
							Html.div_attrs(
								[
									Engine.class_s(r.map2(cells.detail.signal(), |x, d| if (Detail.showing(d) == x.name) "grid-row input selected" else "grid-row input")),
									Engine.attr_s("style", style.lift_row()),
									Engine.on_click(Engine.handle_by(r, |x, _| ReportApp.picked(x.name))),
								],
								[
									Html.span_s(r.map(|x| Fmt.short_name(x.name)), [Engine.class("td name mono"), Engine.attr_s("title", r.map(|x| x.name))]),
									Html.span_s(r.map(|x| Fmt.unit(x.size.to_f64(), "bytes")), [Engine.class("td num")]),
									Html.span_s(r.map(|x| if (x.accepted) "yes" else "no"), [Engine.class_s(r.map(|x| if (x.accepted) "td" else "td rejected"))]),
									Engine.each(
										r.map2(c, |x, keys| keys.map(|k| "${k}\t${ReportApp.cell_text(x.metrics, k)}")),
										|s| ReportApp.series_key(s),
										|cell| Html.span_s(cell.field(ReportApp.after_tab), [Engine.class("td num")]),
									),
								],
							)
						},
					),
				),
			],
		)
	}

	after_tab : Str -> Str
	after_tab = |s| match s.split_first("\t") {
		Ok({ after, .. }) => after
		Err(_) => ""
	}

	metric_head : Signal(ctx, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	metric_head = |key| {
		cells = ReportApp.cell_set
		Html.button_s(
			key.map2(cells.input_query.signal(), |k, q| { label = k.replace_each("_", " ")
				if (q.metric == k) (if (q.desc) "${label} ▼" else "${label} ▲") else label }),
			[Engine.class_s(key.map2(cells.input_query.signal(), |k, q| if (q.metric == k) "th sort num active" else "th sort num"))],
			Engine.handle_by(key, |k, _| [cells.input_query.update(|q| if (q.metric == k) { ..q, desc: !q.desc } else { ..q, metric: k, desc: True }), cells.input_window.update(|w| { ..w, start: 0 })]),
		)
	}

	cell_text : List(Profile.Metric), Str -> Str
	cell_text = |ms, key| match ms.find_first(|m| m.key == key) {
		Ok(m) => Fmt.unit(m.value, Fmt.field_unit(key))
		Err(_) => "–"
	}

	## The scatter of the sorted metric against size, the fit in words, and
	## the slowest inputs by that metric.
	scaling_panel : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	scaling_panel = |doc| {
		cells = ReportApp.cell_set
		Engine.derive(
			doc.map2(cells.input_query.signal(), |m, q| ReportApp.scaling_of(m, q.metric)),
			|s| Html.div(
				"scaling",
				[
					Html.div(
						"scatter",
						[
							Html.p_s(s.map(|x| x.sentence), [Engine.class("fit-sentence"), Engine.test_id("fit-sentence")]),
							Html.p_s(s.map(|x| x.host_sentence), [Engine.class("muted")]),
							Html.unsafe_html("div", [Engine.class("scatter-host")], s.map(|x| x.svg)),
						],
					),
					Html.div(
						"slowest",
						[
							ReportApp.h3_s(s.map(|x| "Costliest inputs by ${x.metric}")),
							Engine.each(
								s.map(|x| x.slowest),
								|x| x.name,
								|row| Html.button_s(
									row.field(|x| "${Fmt.clip(Fmt.short_name(x.name), 36)}  ${x.text}"),
									[Engine.class("slow-row mono")],
									Engine.handle_by(row.item(), |x, _| ReportApp.picked(x.name)),
								),
							),
						],
					),
				],
			),
		)
	}

	Scaling : { metric : Str, sentence : Str, host_sentence : Str, svg : Str, slowest : List({ name : Str, text : Str }) }

	scaling_of : Profile.Model, Str -> ReportApp.Scaling
	scaling_of = |m, metric| {
		pts = m.inputs.keep_oks(|x| Profile.metric(x, metric).map_ok(|v| { x: x.size.to_f64(), y: v }))
		fit = Stats.fit(pts)
		sentence = match fit {
			Ok(f) => Stats.sentence(metric, f.exponent, f.r2, f.points)
			Err(_) => "Too few inputs with a positive size and ${metric} to fit a scaling exponent."
		}
		host_sentence = match m.scaling.find_first(|f| f.metric == metric) {
			Ok(f) => "The target's own fit: exponent ${Fmt.fixed(f.exponent, 2)}, R² ${Fmt.fixed(f.r2, 2)}."
			Err(_) => ""
		}
		line = match fit {
			Ok(f) => Fitted(f.exponent, f.intercept)
			Err(_) => NoFit
		}
		svg = if (metric == "size") "" else Draw.scatter(pts.map(|p| { x: p.x, y: p.y, mark: False }), line, 640, 300, "size", metric)
		slowest =
			m.inputs
			.keep_oks(|x| Profile.metric(x, metric).map_ok(|v| { name: x.name, v }))
			.sort_with(|a, b| if (a.v > b.v) Before else if (a.v < b.v) After else Same)
			.take_first(10)
			.map(|x| { name: x.name, text: Fmt.unit(x.v, Fmt.field_unit(metric)) })
		{ metric, sentence, host_sentence, svg, slowest }
	}

	# ------------------------------------------------------------ coverage

	coverage_tab : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	coverage_tab = |doc| {
		cov = doc.map(
			|m| match m.coverage {
				Covered(c) => c
				NoCoverage => { edges_total: 0, edges_hit: 0, lines: 0, lines_hit: 0, functions: [] }
			},
		)
		Html.section(
			"Coverage",
			"panel",
			[
				Html.p_s(cov.map(|c| "Edges: ${Fmt.grouped(c.edges_hit)} of ${Fmt.grouped(c.edges_total)} hit (${Fmt.pct(c.edges_hit, c.edges_total)}). Lines: ${Fmt.grouped(c.lines_hit)} of ${Fmt.grouped(c.lines)} hit (${Fmt.pct(c.lines_hit, c.lines)})."), [Engine.class("summary"), Engine.test_id("coverage-summary")]),
				ReportApp.h3_s(cov.map(|c| "Never reached (${c.functions.keep_if(|f| f.edges_hit == 0).len().to_str()})")),
				Html.div(
					"never",
					[
						Engine.each(
							cov.map(|c| c.functions.keep_if(|f| f.edges_hit == 0)),
							|f| "${f.mod_name}.${f.name}:${f.line.to_str()}",
							|row| Html.span_s(row.field(|f| "${f.name}  ${f.mod_name}:${f.line.to_str()}"), [Engine.class("chip never-chip mono")]),
						),
					],
				),
				ReportApp.h3_s(Engine.const("Per function, least covered first")),
				Html.div("grid-head cov-cols", [Html.span_s(Engine.const("Function"), [Engine.class("th")]), Html.span_s(Engine.const("Module:line"), [Engine.class("th")]), Html.span_s(Engine.const("Edges hit"), [Engine.class("th num")]), Html.span_s(Engine.const("Coverage"), [Engine.class("th")])]),
				Engine.each(
					cov.map(|c| c.functions.sort_with(ReportApp.least_covered)),
					|f| "${f.mod_name}.${f.name}:${f.line.to_str()}",
					|row| Html.div(
						"grid-row cov-cols",
						[
							Html.span_s(row.field(|f| f.name), [Engine.class("td name")]),
							Html.span_s(row.field(|f| "${f.mod_name}:${f.line.to_str()}"), [Engine.class("td mono")]),
							Html.span_s(row.field(|f| "${f.edges_hit.to_str()} / ${f.edges.to_str()}"), [Engine.class("td num")]),
							Html.div_attrs(
								[Engine.class("td bar")],
								[Html.span_s(Engine.const(""), [Engine.attr_s("style", row.field(|f| "width:${Fmt.pct(f.edges_hit, f.edges).replace_each("–", "0%")}"))])],
							),
						],
					),
				),
			],
		)
	}

	least_covered : Profile.FnCoverage, Profile.FnCoverage -> [Before, Same, After]
	least_covered = |a, b| {
		fa = if (a.edges == 0) 1.0 else a.edges_hit.to_f64() / a.edges.to_f64()
		fb = if (b.edges == 0) 1.0 else b.edges_hit.to_f64() / b.edges.to_f64()
		if (fa < fb) Before else if (fa > fb) After else Same
	}

	h3_s : Signal(ctx, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	h3_s = |text| Engine.element("h3", [], [Engine.text_s(text)])

	# ------------------------------------------------------------ interaction

	http_error : Engine.HttpError -> Str
	http_error = |e| match e {
		Network(why) => "network error (${why})"
		Timeout => "timed out"
		Status(code) => "HTTP ${code.to_str()}"
		Refused => "refused"
	}

	## Choosing an input: the panel shows it as fetching, and the name is
	## posted for the site that asks the target about it.
	picked : Str -> List(Engine.Write(_))
	picked = |name| [ReportApp.cell_set.detail.set(Fetching(name)), ReportApp.cell_set.picks.update(|o| o.post(name))]

	input_url : Url
	input_url = "/api/input"

	search_url : Url
	search_url = "/api/search"

	got_input : { doc : ReportApp.Loaded, live : Detail.Live }, Str, Try(Str, Engine.HttpError) -> List(Engine.Write(_))
	got_input = |held, name, res| {
		d = match res {
			Ok(body) =>
				match Detail.decode_input(body) {
					Ok(s) => Shown(s)
					Err(why) => Failed(name, why)
				}
			Err(e) =>
				if Detail.is_live(held.live) {
					Failed(name, "GET /api/input failed: ${ReportApp.http_error(e)}")
				} else {
					ReportApp.saved_input(ReportApp.model_of(held.doc), name)
				}
		}
		[ReportApp.cell_set.detail.set(d)]
	}

	## An input as a saved report knows it: its metrics, no value or bytes.
	saved_input : Profile.Model, Str -> Detail.State
	saved_input = |m, name| match m.inputs.find_first(|x| x.name == name) {
		Ok(x) => Shown({ name, size: x.size, show: "(a saved report has no decoded value: run the target with profile --serve to see it)", hex: "", metrics: x.metrics.keep_if(|k| k.key != "size"), note: "" })
		Err(_) => Failed(name, "not in this profile")
	}

	## The answer to a re-profile: a profile of just those inputs, shown in
	## place of the full one, which is kept to go back to.
	reprofiled : { doc : ReportApp.Loaded, full : [NoFull, Full(Profile.Model)] }, List(Str), Try(Str, Engine.HttpError) -> List(Engine.Write(_))
	reprofiled = |held, names, res| match res {
		Ok(body) =>
			match Profile.decode(body.to_utf8()) {
				Ok(m) => {
					keep = match (held.full, held.doc) {
						(NoFull, Ready(current)) => [ReportApp.cell_set.full.set(Full(current))]
						_ => []
					}
					ReportApp.loaded(m)
					.concat(keep)
					.append(ReportApp.cell_set.reprofile_status.set("Showing a fresh profile of ${Str.join_with(names, ", ")} (${Fmt.grouped(m.profiles.fold(0, |a, p| if (p.key == "cpu") a + p.total else a))} cpu samples)."))
				}
				Err(why) => [ReportApp.cell_set.reprofile_status.set(why)]
			}
		Err(e) => [ReportApp.cell_set.reprofile_status.set("POST /api/profile failed: ${ReportApp.http_error(e)}")]
	}

	searched : Try(Str, Engine.HttpError) -> List(Engine.Write(_))
	searched = |res| {
		s = match res {
			Ok(body) =>
				match Detail.decode_progress(body) {
					Ok(p) => Running(p)
					Err(why) => SearchFailed(why)
				}
			Err(e) => SearchFailed("The search request failed: ${ReportApp.http_error(e)}")
		}
		[ReportApp.cell_set.search.set(s)]
	}

	search_running : Detail.Search -> Bool
	search_running = |s| match s {
		Starting(_) => True
		Running(p) => !p.done
		_ => False
	}

	search_id : Detail.Search -> Str
	search_id = |s| match s {
		Running(p) => p.id
		_ => ""
	}

	## The effect sites, which live as long as the page.
	sites : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	sites = |{}| {
		cells = ReportApp.cell_set
		Html.div(
			"sites",
			[
				Engine.on_post(
					cells.picks.signal(),
					|name| [Engine.http_body({ url: ReportApp.input_url.append_query_param("name", name).request_target(), cache: NoStore })],
					Engine.react_by({ doc: cells.doc.signal(), live: cells.live.signal() }.Engine.Signal, ReportApp.got_input),
				),
				Engine.on_post(
					cells.reprofiles.signal(),
					|names| [Engine.http_body({ method: "POST", url: "/api/profile", headers: [("content-type", "application/json")], body: "{\"inputs\":[${Str.join_with(names.map(Detail.quote), ",")}]}", cache: NoStore })],
					Engine.react_by({ doc: cells.doc.signal(), full: cells.full.signal() }.Engine.Signal, ReportApp.reprofiled),
				),
				Engine.on_post(
					cells.searches.signal(),
					|q| [Engine.http_body({ method: "POST", url: "/api/search", headers: [("content-type", "application/json")], body: "{\"metric\":${Detail.quote(q.metric)},\"seconds\":${q.seconds.to_str()}}", cache: NoStore })],
					Engine.react(|_, res| ReportApp.searched(res)),
				),
				Engine.on_post(
					cells.polls.signal(),
					|id| [Engine.http_body({ url: ReportApp.search_url.append_query_param("id", id).request_target(), cache: NoStore })],
					Engine.react(|_, res| ReportApp.searched(res)),
				),
				Engine.when(
					cells.search.signal().map(ReportApp.search_running),
					|| Engine.watch(
						Engine.const({}),
						|_| [Engine.interval(400)],
						Engine.react_by(cells.search.signal(), |s, _, _| if (ReportApp.search_id(s).is_empty()) [] else [cells.polls.update(|o| o.post(ReportApp.search_id(s)))]),
					),
					|| Engine.text(""),
				),
				ReportApp.detail_panel({}),
			],
		)
	}

	detail_panel : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	detail_panel = |{}| {
		cells = ReportApp.cell_set
		d = cells.detail.signal()
		Engine.when(
			d.map(|x| x != Idle),
			|| Html.section(
				"Input",
				"detail",
				[
					Html.div(
						"detail-head",
						[
							Html.p_s(d.map(ReportApp.detail_title), [Engine.class("detail-title mono"), Engine.test_id("detail-title")]),
							Engine.when(
								cells.live.signal().map(Detail.is_live),
								|| Html.button(
									"Re-profile this input",
									[Engine.test_id("reprofile")],
									Engine.handle_by(d, |x, _| [cells.reprofiles.update(|o| o.post([Detail.showing(x)])), cells.reprofile_status.set("Re-profiling ${Detail.showing(x)}…")]),
								),
								|| Engine.text(""),
							),
							Html.button("Close", [Engine.class("small")], Engine.does([cells.detail.set(Idle)])),
						],
					),
					Html.p_s(d.map(ReportApp.detail_metrics), [Engine.class("muted mono"), Engine.test_id("detail-metrics")]),
					Html.p_s(cells.reprofile_status.signal(), [Engine.class("muted")]),
					Engine.element("h4", [], [Engine.text("Decoded value (show)")]),
					Html.pre_s(d.map(ReportApp.detail_show), [Engine.class("show"), Engine.test_id("detail-show")]),
					Engine.element("h4", [], [Engine.text("Bytes")]),
					Html.pre_s(d.map(ReportApp.detail_hex), [Engine.class("hex"), Engine.test_id("detail-hex")]),
				],
			),
			|| Engine.text(""),
		)
	}

	detail_title : Detail.State -> Str
	detail_title = |d| match d {
		Idle => ""
		Fetching(n) => "${n} (asking the target…)"
		Shown(s) => "${s.name} · ${Fmt.unit(s.size.to_f64(), "bytes")}"
		Failed(n, why) => "${n}: ${why}"
	}

	detail_metrics : Detail.State -> Str
	detail_metrics = |d| match d {
		Shown(s) => Str.join_with(s.metrics.map(|m| "${m.key} ${Fmt.unit(m.value, Fmt.field_unit(m.key))}"), " · ").concat(if (s.note.is_empty()) "" else "  (${s.note})")
		_ => ""
	}

	detail_show : Detail.State -> Str
	detail_show = |d| match d {
		Shown(s) => if (s.show.is_empty()) "(the target did not decode this input)" else s.show
		Fetching(_) => "…"
		_ => ""
	}

	detail_hex : Detail.State -> Str
	detail_hex = |d| match d {
		Shown(s) => Detail.hex_rows(s.hex)
		_ => ""
	}

	## The worst-case search controls, for the inputs tab; a saved report
	## shows why there are none.
	search_bar : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	search_bar = |{}| {
		cells = ReportApp.cell_set
		Engine.when(
			cells.live.signal().map(Detail.is_live),
			|| ReportApp.search_controls({}),
			|| Html.p_s(Engine.const("Worst-case search needs the running target."), [Engine.class("muted search"), Engine.test_id("search-offline")]),
		)
	}

	search_controls : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	search_controls = |{}| {
		cells = ReportApp.cell_set
		setup = { q: cells.input_query.signal(), secs: cells.search_seconds.signal(), live: cells.live.signal(), s: cells.search.signal() }.Engine.Signal
		secs_chip = |n| Html.button_s(
			Engine.const("${n.to_str()} s"),
			[Engine.class_s(cells.search_seconds.signal().map(|v| if (v == n) "chip active" else "chip"))],
			Engine.does([cells.search_seconds.set(n)]),
		)
		Html.div(
			"search",
			[
				Html.div(
					"toolbar",
					[
						Html.button_s(
							setup.map(|r| "Search ${r.secs.to_str()} s for a worst case by ${r.q.metric}"),
							[Engine.test_id("search"), Html.disabled(setup.map(|r| ReportApp.search_running(r.s) or !Detail.searchable(r.live, r.q.metric)))],
							Engine.handle_by(setup, |r, _| [cells.search.set(Starting(r.q.metric)), cells.searches.update(|o| o.post({ metric: r.q.metric, seconds: r.secs }))]),
						),
						secs_chip(5.U64),
						secs_chip(10.U64),
						secs_chip(60.U64),
						Html.span_s(setup.map(ReportApp.search_hint), [Engine.class("muted")]),
					],
				),
				Html.p_s(cells.search.signal().map(ReportApp.search_text), [Engine.class("muted"), Engine.test_id("search-status")]),
				Html.div(
					"toolbar",
					[
						Engine.each(
							cells.search.signal().map(
								|s| match s {
									Running(p) => p.best.map(|b| { name: b.name, text: "${Fmt.short_name(b.name)} (${Fmt.unit(b.size.to_f64(), "bytes")}): ${Fmt.unit(b.value, Fmt.field_unit(p.metric))}" })
									_ => []
								},
							),
							|b| b.name,
							|row| Html.button_s(row.field(|b| b.text), [Engine.class("chip mono"), Engine.test_id("search-find")], Engine.handle_by(row.item(), |b, _| ReportApp.picked(b.name))),
						),
					],
				),
			],
		)
	}

	search_hint : { q : ReportApp.InputQuery, secs : U64, live : Detail.Live, s : Detail.Search } -> Str
	search_hint = |r| match r.live {
		Live(i) =>
			if i.search_metrics.contains(r.q.metric) {
				"Sort the table by another column to search by it."
			} else {
				"The searcher ranks by ${Str.join_with(i.search_metrics, ", ")}: sort the table by one of those."
			}
		_ => ""
	}

	search_text : Detail.Search -> Str
	search_text = |s| match s {
		NoSearch => "Ask the running target to mutate the corpus towards the costliest input."
		Starting(m) => "Starting a search by ${m}…"
		Running(p) => {
			head = "${if (p.done) "Done" else "Searching"}: ${Fmt.grouped(p.executions)} executions (${Fmt.grouped(p.rejected)} rejected) in ${Fmt.fixed(p.elapsed_ms.to_f64() / 1000, 1)} of ${p.seconds.to_str()} s, inputs up to ${Fmt.unit(p.max_size.to_f64(), "bytes")}."
			found = if (p.best.is_empty()) " No input beat the corpus yet." else " New worst inputs, saved to ${p.saved_to}:"
			"${head}${found} ${p.note}"
		}
		SearchFailed(why) => why
	}

	# ------------------------------------------------------------ bench report

	bench_of : ReportApp.Loaded -> BenchView.Prepared
	bench_of = |d| match d {
		ReadyBench(p) => p
		_ => BenchView.empty
	}

	## The workload a detail page is about.
	Sel : { p : BenchView.Prepared, card : BenchView.Card, w : Bench.Workload }

	selected : ReportApp.Loaded, ReportApp.BenchAt -> ReportApp.Sel
	selected = |d, at| {
		p = ReportApp.bench_of(d)
		i = match at {
			Open(n) => n
			Summary => 0
		}
		{ p, card: p.cards.get(i) ?? BenchView.empty_card, w: p.model.workloads.get(i) ?? Bench.empty_workload }
	}

	## Opening a workload: its largest case in the flame graph (where a
	## growth problem is plainest), its headline metric, nothing focused.
	opened : BenchView.Prepared, U64 -> List(Engine.Write(_))
	opened = |p, i| {
		cells = ReportApp.cell_set
		card = p.cards.get(i) ?? BenchView.empty_card
		w = p.model.workloads.get(i) ?? Bench.empty_workload
		keys = BenchView.series_keys(w)
		[
			cells.bench_at.set(Open(i)),
			cells.bench_pick.set(One(card.largest)),
			cells.bench_metric.set(BenchView.primary(w)),
			cells.bench_series.set(keys.first() ?? "cpu"),
			cells.focus.set(""),
			cells.zoom.set(0),
			cells.hover.set(NoHover),
			cells.copy_status.set(""),
		]
	}

	## Picking a function out in the flame graph; picking it again lets go.
	focus_writes : Str, Str -> List(Engine.Write(_))
	focus_writes = |current, key| {
		cells = ReportApp.cell_set
		[cells.focus.set(if (current == key) "" else key), cells.zoom.set(0), cells.hover.set(NoHover)]
	}

	bench_page : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	bench_page = |{}| {
		cells = ReportApp.cell_set
		p = cells.doc.signal().map(ReportApp.bench_of)
		Html.div(
			"page bench",
			[
				ReportApp.bench_header(p),
				Engine.switch(
					cells.bench_at.signal().map(
						|a| match a {
							Summary => "summary"
							Open(_) => "detail"
						},
					),
					["summary", "detail"],
					|k| if (k == "summary") ReportApp.bench_summary(p) else ReportApp.bench_detail({}),
				),
				Engine.on_post(
					cells.copies.signal(),
					|text| [Clipboard.text(text)],
					Engine.react(
						|_, res| [
							cells.copy_status.set(
								match res {
									Ok(_) => "Copied to the clipboard."
									Err(_) => "The browser did not allow the copy: select the text and copy it by hand."
								},
							),
						],
					),
				),
			],
		)
	}

	bench_header : Signal(ctx, BenchView.Prepared) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	bench_header = |p| Html.section(
		"Bench report",
		"header",
		[
			Engine.element("h1", [], [Engine.text_s(p.map(|x| if (x.model.target.is_empty()) "roc-star bench" else "${x.model.target} — roc-star bench"))]),
			Html.p_s(p.map(|x| x.model.executable), [Engine.class("muted mono")]),
			Engine.when(
				p.map(|x| x.model.instrumented),
				|| Html.p("A --fuzz build: coverage instrumentation runs inside every Roc function, so every number here is inflated and the shares are distorted. Bench a plain roc build --debug executable.", "banner warn"),
				|| Engine.text(""),
			),
			Engine.when(
				p.map(|x| !x.model.debug_info),
				|| Html.p("No debug info: functions show as addresses and have no source locations. Rebuild the target with --debug.", "banner warn"),
				|| Engine.text(""),
			),
		],
	)

	# ------------------------------------------------------------ bench summary

	bench_summary : Signal(ctx, BenchView.Prepared) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	bench_summary = |p| {
		Html.div(
			"bench-summary",
			[
				Html.p_s(
					p.map(|x| if (x.cards.is_empty()) "This report has no workloads." else "${x.cards.len().to_str()} workload${if (x.cards.len() == 1) "" else "s"}. Each leads with what its numbers say; open one for its growth chart, functions, runs and flame graph."),
					[Engine.class("muted"), Engine.test_id("bench-count")],
				),
				Html.div(
					"cards",
					[
						Engine.each(
							p.map(|x| x.cards),
							|c| c.idx.to_str(),
							|row| {
								c = row.item()
								open = Engine.handle_by({ c, p: p.lift_row() }.Engine.Signal, |r, _| ReportApp.opened(r.p, r.c.idx))
								Html.div_attrs(
									[Engine.class_s(c.map(|x| "card sev-${x.severity}")), Engine.on_click(open)],
									[
										Html.div(
											"card-head",
											[
												Html.button_s(c.map(|x| x.name), [Engine.class("card-name")], open),
												Html.span_s(c.map(|x| x.kind), [Engine.class("badge")]),
												Html.span_s(c.map(|x| x.cases_text), [Engine.class("muted")]),
											],
										),
										Html.p_s(c.map(|x| if (x.finding.is_empty()) "No finding: see the detail." else x.finding), [Engine.class("finding")]),
										Html.div(
											"facts",
											[
												Html.div(
													"verdict",
													[
														Html.unsafe_html("span", [Engine.class("spark-host")], c.map(|x| x.spark)),
														Html.span_s(c.map(|x| x.verdict), [Engine.class_s(c.map(|x| "sev-text-${x.severity}"))]),
													],
												),
												Html.span_s(c.map(|x| x.headline), [Engine.class("headline")]),
												Html.span_s(c.map(|x| x.stability), [Engine.class("muted")]),
											],
										),
									],
								)
							},
						),
					],
				),
				ReportApp.text_block("Text summary", "The same findings as plain text, for a terminal, an issue or an agent.", p.map(|x| x.text), "bench-text"),
				Html.p_s(p.map(|x| "schema ${x.model.schema} · ${Fmt.grouped(x.model.frames.len())} frames · ${Fmt.grouped(x.model.stacks.len())} stacks"), [Engine.class("muted")]),
			],
		)
	}

	## A titled plain-text block with a copy button.
	text_block : Str, Str, Signal(ctx, Str), Str -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	text_block = |title, hint, text, id| {
		cells = ReportApp.cell_set
		Html.section(
			title,
			"text-block",
			[
				Html.div(
					"toolbar",
					[
						Engine.element("h3", [], [Engine.text(title)]),
						Html.button("Copy", [Engine.class("small"), Engine.test_id("${id}-copy")], Engine.handle_by(text, |t, _| [cells.copies.update(|o| o.post(t))])),
						Html.span_s(cells.copy_status.signal(), [Engine.class("muted")]),
					],
				),
				Html.p(hint, "muted"),
				Html.pre_s(text, [Engine.class("text-summary"), Engine.test_id(id)]),
			],
		)
	}

	# ------------------------------------------------------------ bench detail

	bench_detail : {} -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	bench_detail = |{}| {
		cells = ReportApp.cell_set
		Engine.derive(
			{ doc: cells.doc.signal(), at: cells.bench_at.signal() }.Engine.Signal.map(|r| ReportApp.selected(r.doc, r.at)),
			|s| Html.div(
				"bench-detail",
				[
					Html.div(
						"toolbar crumbs",
						[
							Html.button("← All workloads", [Engine.test_id("bench-back")], Engine.does([cells.bench_at.set(Summary), cells.focus.set(""), cells.copy_status.set("")])),
							Engine.each(
								s.map(|x| x.p.cards.map(|c| { idx: c.idx, name: c.name, sev: c.severity })),
								|c| c.idx.to_str(),
								|row| Html.button_s(
									row.field(|c| c.name),
									[Engine.class_s(row.field(|c| c.idx).map2(cells.bench_at.signal(), |i, a| if (a == Open(i)) "chip active" else "chip"))],
									Engine.handle_by({ c: row.item(), s: s.lift_row() }.Engine.Signal, |r, _| ReportApp.opened(r.s.p, r.c.idx)),
								),
							),
						],
					),
					Html.section(
						"Workload",
						"block lead",
						[
							Html.div(
								"card-head",
								[
									Engine.element("h2", [Engine.test_id("bench-title")], [Engine.text_s(s.map(|x| x.card.name))]),
									Html.span_s(s.map(|x| x.card.kind), [Engine.class("badge")]),
									Html.span_s(s.map(|x| x.card.cases_text), [Engine.class("muted")]),
								],
							),
							Engine.element(
								"ul",
								[Engine.class("findings"), Engine.test_id("bench-findings")],
								[Engine.each(s.map(|x| x.card.findings.map_with_index(|f, i| "${i.to_str()}\t${f}")), |f| f, |row| Engine.element("li", [], [Engine.text_s(row.key().map(ReportApp.after_tab))]))],
							),
							Html.div(
								"facts",
								[
									Html.div(
										"verdict",
										[
											Html.unsafe_html("span", [Engine.class("spark-host")], s.map(|x| x.card.spark)),
											Html.span_s(s.map(|x| x.card.verdict), [Engine.class_s(s.map(|x| "sev-text-${x.card.severity}")), Engine.test_id("bench-verdict")]),
										],
									),
									Html.span_s(s.map(|x| x.card.headline), [Engine.class("headline")]),
									Html.span_s(s.map(|x| x.card.stability), [Engine.class("muted")]),
								],
							),
						],
					),
					Engine.switch(
						s.map(|x| if (x.card.sized) "sized" else "scenario"),
						["sized", "scenario"],
						|k|
							if k == "sized" {
								Html.div(
									"sections",
									[
										ReportApp.cost_section(s),
										ReportApp.growth_section(s),
										ReportApp.bench_flame(s),
										ReportApp.runs_section(s),
									],
								)
							} else {
								Html.div(
									"sections",
									[
										ReportApp.scenario_runs(s),
										ReportApp.hottest_section(s),
										ReportApp.bench_flame(s),
									],
								)
							},
					),
					ReportApp.text_block("As text", "This workload's summary as plain text.", s.map(|x| x.card.text), "workload-text"),
				],
			),
		)
	}

	metric_chips : Signal(ctx, List(Str)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	metric_chips = |keys| {
		cells = ReportApp.cell_set
		Html.div(
			"toolbar",
			[
				Html.span_s(Engine.const("Metric"), [Engine.class("label")]),
				Engine.each(
					keys,
					|k| k,
					|row| Html.button_s(
						row.key().map(Bench.metric_label),
						[Engine.class_s(row.key().map2(cells.bench_metric.signal(), |k, m| if (k == m) "chip active" else "chip"))],
						Engine.handle_by(row.key(), |k, _| [cells.bench_metric.set(k)]),
					),
				),
			],
		)
	}

	cost_section : Signal(ctx, ReportApp.Sel) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	cost_section = |s| {
		cells = ReportApp.cell_set
		chart = s.map2(cells.bench_metric.signal(), |x, m| BenchView.chart(x.card, x.w, m))
		Html.section(
			"Cost against size",
			"block",
			[
				Engine.element("h3", [], [Engine.text("Cost against size")]),
				ReportApp.metric_chips(s.map(|x| x.card.metrics.keep_if(|k| k != "realloc_moved_bytes" or x.card.metrics.len() < 2))),
				Html.div(
					"cost",
					[
						Html.div(
							"cost-chart",
							[
								Html.p_s(chart.map(|c| c.sentence), [Engine.class("fit-sentence"), Engine.test_id("cost-sentence")]),
								Html.unsafe_html("div", [Engine.class("cost-host")], chart.map(|c| c.svg)),
								Html.div(
									"chart-legend",
									[
										Html.span_s(Engine.const("● median, │ fastest to slowest run"), [Engine.class("key-case")]),
										Html.span_s(Engine.const("╌ fitted"), [Engine.class("key-fit")]),
										Html.span_s(Engine.const("⋯ n and n² from the smallest case"), [Engine.class("key-ref")]),
										Engine.each(chart.map(|c| c.legend), |l| l.cls, |row| Html.span_s(row.field(|l| "— ${l.name}"), [Engine.class_s(row.field(|l| "key-fn ${l.cls}"))])),
									],
								),
							],
						),
						Html.div(
							"growth-list",
							[
								Engine.element("h4", [], [Engine.text("Growth by metric")]),
								Engine.each(
									s.map(|x| x.card.metrics.keep_oks(|k| BenchView.growth_of(x.w, k).map_ok(|g| { key: k, text: "${BenchView.power(g.exponent)}  ${g.class}", r2: "R² ${Fmt.fixed(g.r2, 2)}", sev: BenchView.severity_of(g.exponent) }))),
									|g| g.key,
									|row| Html.button_s(
										row.field(|g| "${Bench.metric_label(g.key)}\t${g.text}\t${g.r2}"),
										[Engine.class_s(row.field(|g| g.key).map2(cells.bench_metric.signal(), |k, m| if (k == m) "growth-row active" else "growth-row"))],
										Engine.handle_by(row.field(|g| g.key), |k, _| [cells.bench_metric.set(k)]),
									),
								),
								Html.p("The exponent k of a fit cost ∝ sizeᵏ over the cases' medians: 1 is linear, 2 quadratic. The time metrics' function lines are the CPU share of each function times the metric.", "muted small-note"),
							],
						),
					],
				),
			],
		)
	}

	growth_section : Signal(ctx, ReportApp.Sel) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	growth_section = |s| {
		cells = ReportApp.cell_set
		head = |label, cls| Html.span_s(Engine.const(label), [Engine.class("th ${cls}")])
		Html.section(
			"Functions by growth",
			"block",
			[
				Engine.element("h3", [], [Engine.text("Functions by growth")]),
				Html.p("Each function's inclusive share of the CPU samples per case, and how its cost (share × instructions) grows with size. Functions with 5% or more of the largest case come first, fastest-growing first; a caller whose cost is mostly one listed callee's is greyed and follows it. Click a function to outline it in the flame graph below.", "muted"),
				Html.div(
					"fn-table",
					[
						Html.div("grid-head fn-cols", [head("Function", ""), head("Location", "opt"), head("Share of largest", ""), head("Growth", "num"), head("Class", "opt2"), head("Share per case", "opt")]),
						Engine.each(
							s.map(|x| x.card.rows),
							|r| r.key,
							|row| {
								r = row.item()
								Html.div_attrs(
									[
										Engine.class_s(r.map2(cells.focus.signal(), |x, f| "grid-row fn-cols fn-row${if (x.caller) " caller" else ""}${if (x.key == f) " focused" else ""}")),
										Engine.on_click(Engine.handle_by({ r, f: cells.focus.signal() }.Engine.Signal, |q, _| ReportApp.focus_writes(q.f, q.r.key))),
										Engine.attr_s("title", r.map(|x| if (x.caller) "${x.name}: its cost is mostly ${x.callee}'s" else x.name)),
									],
									[
										Html.span_s(r.map(|x| x.name), [Engine.class_s(r.map(|x| "td name kind-${Profile.kind_name(x.kind)}"))]),
										Html.span_s(r.map(|x| x.location), [Engine.class("td mono opt")]),
										Html.div_attrs(
											[Engine.class("td sharecell")],
											[
												Html.div_attrs([Engine.class("sharebar")], [Html.span_s(Engine.const(""), [Engine.attr_s("style", r.map(|x| "width:${Fmt.share(x.share).replace_each("–", "0%")}"))])]),
												Html.span_s(r.map(|x| Fmt.share(x.share)), [Engine.class("num")]),
											],
										),
										Html.span_s(r.map(|x| if (x.fitted) BenchView.power(x.exponent) else "–"), [Engine.class_s(r.map(|x| "td num ${if (x.fitted) "sev-text-${BenchView.severity_of(x.exponent)}" else "muted"}"))]),
										Html.span_s(r.map(|x| if (x.caller) "${x.class} (via ${x.callee})" else x.class), [Engine.class("td opt2")]),
										Html.unsafe_html("span", [Engine.class("td opt strip")], r.map(|x| x.strip)),
									],
								)
							},
						),
					],
				),
				Engine.when(s.map(|x| x.card.rows.is_empty()), || Html.p("This report lists no functions for this workload.", "muted"), || Engine.text("")),
			],
		)
	}

	## The cases as flame graph choices: every case weighted equally, then
	## each case.
	Choice : { key : Str, label : Str, pick : BenchView.Pick }

	case_choices : Bench.Workload -> List(ReportApp.Choice)
	case_choices = |w|
		if w.cases.len() <= 1 {
			[]
		} else {
			[{ key: "all", label: "all cases", pick: Merged }].concat(w.cases.map_with_index(|c, i| { key: i.to_str(), label: BenchView.case_label(c), pick: One(i) }))
		}

	bench_flame : Signal(ctx, ReportApp.Sel) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	bench_flame = |s| {
		cells = ReportApp.cell_set
		inputs = { s, pick: cells.bench_pick.signal(), key: cells.bench_series.signal(), fold: cells.fold.signal(), inverted: cells.inverted.signal() }.Engine.Signal
		Html.section(
			"Flame graph",
			"block",
			[
				Engine.element("h3", [], [Engine.text("Where the time goes")]),
				Html.div(
					"toolbar",
					[
						Html.span_s(s.map(|x| if (x.w.cases.len() > 1) "Case" else ""), [Engine.class("label")]),
						Engine.each(
							s.map(|x| ReportApp.case_choices(x.w)),
							|c| c.key,
							|row| Html.button_s(
								row.field(|c| c.label),
								[Engine.class_s(row.field(|c| c.pick).map2(cells.bench_pick.signal(), |a, b| if (a == b) "chip active" else "chip"))],
								Engine.handle_by(row.field(|c| c.pick), |pk, _| [cells.bench_pick.set(pk), cells.zoom.set(0), cells.hover.set(NoHover)]),
							),
						),
					],
				),
				Html.div(
					"toolbar",
					[
						Html.span_s(Engine.const("Profile"), [Engine.class("label")]),
						Engine.each(
							s.map(|x| BenchView.series_keys(x.w)),
							|k| k,
							|row| Html.button_s(
								row.key().map(BenchView.series_label),
								[Engine.class_s(row.key().map2(cells.bench_series.signal(), |a, b| if (a == b) "chip active" else "chip"))],
								Engine.handle_by(row.key(), |k, _| [cells.bench_series.set(k), cells.zoom.set(0), cells.hover.set(NoHover)]),
							),
						),
						Html.span_s(Engine.const(""), [Engine.class("spacer")]),
						Html.button("Reset zoom", [Engine.class("small")], Engine.does([cells.zoom.set(0), cells.hover.set(NoHover)])),
						Engine.when(
							cells.focus.signal().map(|f| !f.is_empty()),
							|| Html.button_s(cells.focus.signal().map(|f| "Clear outline: ${ReportApp.focus_name(f)}"), [Engine.class("small"), Engine.test_id("clear-focus")], Engine.does([cells.focus.set("")])),
							|| Engine.text(""),
						),
						Engine.element(
							"label",
							[Engine.class("check")],
							[
								Html.checkbox(Engine.const("Fold platform, builtin, runtime and host frames into their app caller"), cells.fold.signal(), [], Engine.handle(|b| [cells.fold.set(b), cells.zoom.set(0), cells.hover.set(NoHover)])),
								Engine.text(" app code only"),
							],
						),
						Engine.element(
							"label",
							[Engine.class("check")],
							[
								Html.checkbox(Engine.const("Inverted (callers of the hottest leaves)"), cells.inverted.signal(), [], Engine.handle(|b| [cells.inverted.set(b), cells.zoom.set(0), cells.hover.set(NoHover)])),
								Engine.text(" inverted"),
							],
						),
					],
				),
				Html.p_s(inputs.map(ReportApp.pick_note), [Engine.class("muted")]),
				Engine.derive(
					inputs.map(
						|r| {
							series = BenchView.series_of(r.s.w, r.pick, r.key)
							Flame.tree(BenchView.trimmed(r.s.p.flame, series).model, series, { fold: r.fold, inverted: r.inverted })
						},
					),
					|tree| ReportApp.flame_body(tree),
				),
				ReportApp.legend({}),
				Engine.derive(
					{ s, focus: cells.focus.signal(), pick: cells.bench_pick.signal(), key: cells.bench_series.signal() }.Engine.Signal.map(|r| if (r.focus.is_empty()) { title: "", html: "" } else BenchView.source(r.s.p, r.focus, BenchView.series_of(r.s.w, r.pick, r.key))),
					|src| Engine.when(
						src.map(|x| !x.title.is_empty()),
						|| Html.div(
							"source",
							[
								Engine.element("h4", [], [Engine.text_s(src.map(|x| x.title))]),
								Engine.when(src.map(|x| !x.html.is_empty()), || Html.unsafe_html("div", [Engine.class("src"), Engine.test_id("source")], src.map(|x| x.html)), || Engine.text("")),
							],
						),
						|| Engine.text(""),
					),
				),
			],
		)
	}

	focus_name : Str -> Str
	focus_name = |f| match f.split_first("|") {
		Ok({ before, .. }) => before
		Err(_) => f
	}

	pick_note : { s : ReportApp.Sel, pick : BenchView.Pick, key : Str, fold : Bool, inverted : Bool } -> Str
	pick_note = |r| {
		series = BenchView.series_of(r.s.w, r.pick, r.key)
		what = match r.pick {
			Merged => "All cases, each weighted equally"
			One(i) => (r.s.w.cases.get(i) ?? Bench.empty_case).label
		}
		unit = if (series.unit.is_empty()) "" else " ${series.unit}"
		t = BenchView.trimmed(r.s.p.flame, series)
		hidden = if (t.dropped == 0) "" else " The ${t.dropped.to_str()} outer frames every stack shares (${t.first} … ${t.last}) are hidden."
		if series.total == 0 {
			"${what}: no ${BenchView.series_label(r.key)} samples."
		} else {
			match r.pick {
				Merged => "${what}: ${BenchView.series_label(r.key)}.${hidden}"
				One(_) => "${what}: ${Fmt.grouped(series.total)}${unit} of ${BenchView.series_label(r.key)}.${hidden}"
			}
		}
	}

	## The statistics of every case for the chosen metric, as one table.
	runs_section : Signal(ctx, ReportApp.Sel) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	runs_section = |s| {
		cells = ReportApp.cell_set
		Html.section(
			"Runs",
			"block",
			[
				Engine.element("h3", [], [Engine.text("Runs")]),
				ReportApp.metric_chips(s.map(|x| x.card.metrics)),
				Html.unsafe_html("div", [Engine.class("stats-wrap"), Engine.test_id("runs")], s.map2(cells.bench_metric.signal(), |x, m| ReportApp.stats_html("Case", BenchView.case_rows(x.w, m)))),
				Html.p("Each case is warmed up, then run until it has enough runs for its statistics; every run is measured on its own. MAD is the median absolute deviation, robust to the odd slow run; outliers are counted as the report's notes describe. The histogram spans the fastest to the slowest run, the line marks the median, and runs outside Tukey's fences are shaded.", "muted small-note"),
			],
		)
	}

	## A scenario's one case, every metric a row.
	scenario_runs : Signal(ctx, ReportApp.Sel) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	scenario_runs = |s| Html.section(
		"Runs",
		"block",
		[
			Engine.element("h3", [], [Engine.text_s(s.map(|x| "Runs of ${BenchView.case_label(x.w.cases.first() ?? Bench.empty_case)}"))]),
			Html.unsafe_html("div", [Engine.class("stats-wrap"), Engine.test_id("runs")], s.map(|x| ReportApp.stats_html("Metric", BenchView.metric_rows(x.w.cases.first() ?? Bench.empty_case)))),
		],
	)

	stats_html : Str, List(BenchView.StatRow) -> Str
	stats_html = |first, rows|
		if rows.is_empty() {
			"<p class=\"muted\">No runs measured this.</p>"
		} else {
			th = |t, cls| "<th class=\"${cls}\">${t}</th>"
			head = "<tr>${th(first, "")}${th("runs", "num")}${th("min", "num")}${th("median", "num")}${th("mean", "num")}${th("max", "num")}${th("stddev", "num")}${th("MAD", "num")}${th("outliers", "num")}${th("runs, fastest to slowest", "hist")}</tr>"
			td = |t, cls| "<td class=\"${cls}\">${Fmt.xml(t)}</td>"
			body = rows.map(|r| "<tr>${td(r.label, "")}${td(r.runs, "num")}${td(r.min, "num")}<td class=\"num strong\">${Fmt.xml(r.median)}</td>${td(r.mean, "num")}${td(r.max, "num")}${td(r.stddev, "num")}${td(r.mad, "num")}${td(r.outliers, if (r.outliers == "0") "num muted" else "num warnnum")}<td class=\"hist\">${r.hist}</td></tr>")
			"<table class=\"stats\"><thead>${head}</thead><tbody>${Str.join_with(body, "")}</tbody></table>"
		}

	## A scenario's hottest functions by self time, clickable to outline.
	hottest_section : Signal(ctx, ReportApp.Sel) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	hottest_section = |s| {
		cells = ReportApp.cell_set
		head = |label, cls| Html.span_s(Engine.const(label), [Engine.class("th ${cls}")])
		Html.section(
			"Hottest functions",
			"block",
			[
				Engine.element("h3", [], [Engine.text("Hottest functions")]),
				Html.p("By self time (samples that end in the function) in the CPU profile, with their inclusive share. Click one to outline it in the flame graph.", "muted"),
				Html.div("grid-head hotb-cols", [head("Function", ""), head("Location", "opt"), head("Self", "num"), head("Total", "num")]),
				Engine.each(
					s.map(|x| BenchView.hot_rows(x.p, BenchView.series_of(x.w, One(0), "cpu"))),
					|h| h.key,
					|row| {
						h = row.item()
						Html.div_attrs(
							[
								Engine.class_s(h.map2(cells.focus.signal(), |x, f| "grid-row hotb-cols fn-row${if (x.key == f) " focused" else ""}")),
								Engine.on_click(Engine.handle_by({ h, f: cells.focus.signal() }.Engine.Signal, |q, _| ReportApp.focus_writes(q.f, q.h.key))),
							],
							[
								Html.span_s(h.map(|x| x.name), [Engine.class_s(h.map(|x| "td name kind-${x.kind}"))]),
								Html.span_s(h.map(|x| x.location), [Engine.class("td mono opt")]),
								Html.span_s(h.map(|x| x.self), [Engine.class("td num")]),
								Html.span_s(h.map(|x| x.total), [Engine.class("td num")]),
							],
						)
					},
				),
			],
		)
	}

	# ------------------------------------------------------------ notes

	notes_tab : Signal(ctx, Profile.Model) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, _)]
	notes_tab = |doc| Html.section(
		"Notes",
		"panel",
		[
			Engine.each(doc.map(|m| m.notes.map_with_index(|n, i| "${i.to_str()}\t${n}")), |n| n, |row| Html.p_s(row.key().map(ReportApp.after_tab), [Engine.class("note")])),
			Html.p_s(doc.map(|m| "schema ${m.schema} · ${Fmt.grouped(m.frames.len())} frames · ${Fmt.grouped(m.stacks.len())} stacks · ${Str.join_with(m.profiles.map(|p| "${p.key}: ${Fmt.grouped(p.weights.len())} weights"), ", ")}"), [Engine.class("muted")]),
		],
	)
}
