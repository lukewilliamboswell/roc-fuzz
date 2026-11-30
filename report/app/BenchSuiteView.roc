import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Chart
import Decode
import DrawFlame
import Fmt
import ReportTable
import SliceUi
import Stats

BenchSuiteView := [].{
	col = ReportTable.column
	lenses = ["Scaling", "Parameters", "Functions", "Allocations", "Runs", "Flame"]

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, base, token, active, compare, focus| {
		cases = data.map(|d| Decode.rows(d, "cases"))
		selected = SliceUi.selected(cases, "case_id", active)
		cmp = cases.map2(compare.signal(), |rs, id| rs.find_first(|r| Decode.text(r, "case_id") == id) ?? [])
		case_metrics = SliceUi.selected_rows(data, selected, "metrics", "case_id")
		is_scenario = data.map(|d| Decode.text(Decode.first(d, "target"), "kind") == "bench_scenario")
		Html.div("suite-lenses", [
			Html.div("suite-panel", [
				SliceUi.pick(cases, "case_id", "label", "Case", active),
				Engine.when(selected.map(|r| Decode.text(r, "single_run") == "1"), || Html.p("1 run · dispersion unknown", "banner warn"), || Engine.text("")),
				Engine.when(selected.map(|r| !Decode.text(r, "failed_reason").is_empty()), || Html.p_s(selected.map(|r| Decode.text(r, "failed_reason")), [Engine.class("banner warn")]), || Engine.text("")),
				ReportTable.named("Selected case measurements", [
					BenchSuiteView.col("metric", "Metric"), BenchSuiteView.col("median", "Median"), BenchSuiteView.col("q1", "25th percentile"), BenchSuiteView.col("q3", "75th percentile"),
					BenchSuiteView.col("mad", "Median absolute deviation"), BenchSuiteView.col("ci_low", "95% CI low"), BenchSuiteView.col("ci_high", "95% CI high"),
				], case_metrics),
			]),
			Engine.state("Scaling", |lens| {
				d = data.lift()
				case_ = selected.lift()
				all_cases = cases.lift()
				path = base.lift()
				key = token.lift()
				Html.section("Benchmark analysis", "suite-panel", [
					Html.div("tabs", BenchSuiteView.lenses.map(|name|
						Html.button(name, [Engine.class_s(lens.signal().map(|now| if now == name { "tab active" } else { "tab" }))], lens.update(|_| name))
					)),
					Engine.switch(lens.signal(), BenchSuiteView.lenses, |mode| match mode {
						"Parameters" => BenchSuiteView.parameters(d, active)
						"Functions" => BenchSuiteView.functions(d, focus)
						"Allocations" => BenchSuiteView.allocations(d, case_)
						"Runs" => BenchSuiteView.runs(path, key, case_)
						"Flame" => BenchSuiteView.flame_graph(path, key, all_cases, case_, cmp.lift(), compare, focus)
						_ => Engine.when(is_scenario.lift(), || BenchSuiteView.scenario(case_), || BenchSuiteView.scaling(d, active))
					}),
				])
			}),
		])
	}

	scenario : Signal(ctx, Decode.Row) -> Elem(ctx)
	scenario = |case_| SliceUi.detail("Fixed workload", case_, [
		BenchSuiteView.col("label", "Case"), BenchSuiteView.col("runs", "Measured runs"), BenchSuiteView.col("warmup_runs", "Warmup runs"), BenchSuiteView.col("wall_ns", "Total measured time (ns)"),
	])

	default_metric : Str
	default_metric = "instructions"

	scaling : Signal(ctx, Decode.Slice), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	scaling = |data, active| Engine.state({ metric: BenchSuiteView.default_metric, scale: NormalizedPerX }, |settings| {
		d = data.lift()
		metrics = d.map(|source| Decode.rows(source, "metrics").fold([], |keys, row| {
			key = Decode.text(row, "metric")
			if keys.contains(key) { keys } else { keys.append(key) }
		}))
		chosen = metrics.map2(settings.signal(), |keys, s| if keys.contains(s.metric) { s.metric } else { keys.first() ?? "ns" })
		plot = { data: d, selected: chosen, mode: settings.signal().map(|s| s.scale) }.Engine.Signal.map(|v| BenchSuiteView.scaling_layout(v.data, v.selected, v.mode))
		Html.div("suite-lenses", [
			Html.div("toolbar", [
				Html.select(Engine.const("Scaling metric"), chosen, metrics, { key: |v| v, label: |v| v.replace_each("_", " ") }, [], settings.set_value(|s, event| match event { Chose(metric) => { ..s, metric }, NotOffered => s })),
			].concat([(NormalizedPerX, "Cost / size"), (Log10, "Log–log"), (Linear, "Linear")].map(|(mode, label)|
				Html.button(label, [Engine.class_s(settings.signal().map(|s| if s.scale == mode { "chip active" } else { "chip" }))], settings.update(|s| { ..s, scale: mode }))
			))),
			Html.p_s(chosen.map(BenchSuiteView.accuracy), [Engine.class("banner info")]),
			Chart.view("bench-scaling", "Cost by size", plot, |id| [active.set(id)]),
			Html.p("● Included in fit · ■ Below measurement floor · ◆ Excluded", "muted"),
			ReportTable.named("Growth estimates", [
				BenchSuiteView.col("axis_name", "Axis"), BenchSuiteView.col("class", "Class"), BenchSuiteView.col("points", "Cases"), BenchSuiteView.col("exponent", "Exponent"),
				BenchSuiteView.col("r2", "R²"), BenchSuiteView.col("misfit", "Misfit"), BenchSuiteView.col("unsettled_reason", "Unsettled reason"), BenchSuiteView.col("max_growth_declared", "Declared maximum"),
			], d.map2(chosen, |source, metric| Decode.rows(source, "growth").keep_if(|r| Decode.text(r, "metric") == metric))),
		])
	})

	accuracy : Str -> Str
	accuracy = |metric| if metric == "instructions" { "Hardware counter · scope and measurement floor affect this result" } else if metric == "ns" or metric == "cycles" { "Wall clock · affected by scheduling and system load" } else { "Exact · recorded directly for each measured run" }

	scaling_layout : Decode.Slice, Str, Chart.Scale -> Chart.Layout
	scaling_layout = |data, metric, mode| {
		measurements = Dict.from_list(Decode.rows(data, "metrics").keep_if(|r| Decode.text(r, "metric") == metric).map(|r| (Decode.text(r, "case_id"), r)))
		points = Decode.rows(data, "cases").fold([], |xs, r| {
			id = Decode.text(r, "case_id")
			observation = measurements.get(id) ?? []
			x = Decode.number(r, "x_value").map_err(|_| Missing) ?? (Decode.number(r, "size_value") ?? 0)
			match Decode.number(observation, "median") {
				Ok(y) => xs.append({ x, y, id, label: "${Decode.text(r, "label")} · ${metric} ${Fmt.fixed(y, 2)}", series: if Decode.text(r, "at_floor") == "1" { 1 } else if Decode.text(r, "in_fit") == "0" { 2 } else { 0 } })
				Err(_) => xs
			}
		})
		Chart.layout("bench-scaling", "Size", if mode == NormalizedPerX { "${metric} / size" } else { metric }, mode, Dots, points)
	}

	parameters : Signal(ctx, Decode.Slice), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	parameters = |data, active| {
		params = data.map(|d| Decode.rows(d, "params"))
		plot = params.map(|rs| {
			names = rs.fold([], |ns, row| {
				name = Decode.text(row, "param_name")
				if ns.contains(name) { ns } else { ns.append(name) }
			})
			x = names.get(0) ?? ""
			y = names.get(1) ?? ""
			by_case = rs.fold(Dict.empty(), |map, r| {
				id = Decode.text(r, "case_id")
				name = Decode.text(r, "param_name")
				v = Decode.text(r, "param_value")
				map.insert(id, (map.get(id) ?? []).append((name, v)))
			})
			points = if names.len() < 2 { [] } else { by_case.to_list().fold([], |xs, (id, values)| xs.concat(Chart.point(values.append(("case_id", id)), x, y, "case_id", "case_id", 0))) }
			Chart.layout("bench-parameters", x, y, Linear, Dots, points)
		})
		Html.div("", [
			Chart.view("bench-parameters", "Measured parameter combinations", plot, |id| [active.set(id)]),
			ReportTable.named("Case parameters", [BenchSuiteView.col("case_id", "Case"), BenchSuiteView.col("param_name", "Parameter"), BenchSuiteView.col("param_value", "Value")], params),
		])
	}

	functions : Signal(ctx, Decode.Slice), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	functions = |data, focus| {
		rows = data.map(|d| Decode.rows(d, "functions"))
		Html.div("suite-lenses", [
			Chart.view("bench-function-shares", "Cost share and estimated growth", rows.map(|rs| Chart.layout("bench-function-shares", "Share of largest case", "Exponent", Linear, Dots, SliceUi.series(rs, "share_largest", "frame_id", "frame_id", [("exponent", "growth exponent")]))), |id| [focus.set(id)]),
			ReportTable.named("Function attribution", [BenchSuiteView.col("frame_id", "Frame"), BenchSuiteView.col("series", "Series"), BenchSuiteView.col("share_largest", "Largest-case share"), BenchSuiteView.col("exponent", "Exponent"), BenchSuiteView.col("class", "Class"), BenchSuiteView.col("via_callee", "Via callee")], rows),
		])
	}

	allocations : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row) -> Elem(ctx)
	allocations = |data, case_| ReportTable.named("Allocation sites for selected case", [
		BenchSuiteView.col("frame_id", "Frame"), BenchSuiteView.col("allocs", "Allocations"), BenchSuiteView.col("requested_bytes", "Requested bytes"),
		BenchSuiteView.col("moved_bytes", "Copied by reallocation"), BenchSuiteView.col("peak_live_bytes", "Peak live bytes"), BenchSuiteView.col("short_lived_allocs", "Short-lived allocations"), BenchSuiteView.col("is_cow_copy", "Copy on write"),
	], SliceUi.selected_rows(data, case_, "alloc_sites", "case_id"))

	case_url : Str, Decode.Row, Str -> Str
	case_url = |base, case_, suffix| {
		id = Decode.text(case_, "case_id")
		if id.is_empty() { "" } else { "${base}/${suffix}?case=${id}" }
	}

	runs : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Decode.Row) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	runs = |base, token, case_| {
		request = base.map2(case_, |url, row| BenchSuiteView.case_url(url, row, "runs"))
		Engine.when(request.map(|u| !u.is_empty()), || Engine.remount_on(request, || Api.slice(token, request, |data| {
			rs = data.map(|d| Decode.rows(d, "runs"))
			Html.div("suite-lenses", [
				Html.p("Wall clock, cycles and derived rates are sensitive to system load. Missing counter readings stay blank.", "banner info"),
				Chart.view("bench-run-time", "Time in run order", rs.map(|runs_| Chart.layout("bench-run-time", "Run index", "Wall time (ns)", Linear, Lines, SliceUi.series(runs_, "run_idx", "", "run_idx", [("ns", "ns")]))), |_| []),
				Chart.view("bench-run-ipc", "Instructions per cycle", rs.map(|runs_| Chart.layout("bench-run-ipc", "Run index", "Instructions / cycle", Linear, Lines, SliceUi.series(runs_, "run_idx", "", "run_idx", [("ipc", "IPC")]))), |_| []),
				Chart.view("bench-run-ghz", "Effective CPU frequency", rs.map(|runs_| Chart.layout("bench-run-ghz", "Run index", "GHz", Linear, Lines, SliceUi.series(runs_, "run_idx", "", "run_idx", [("effective_ghz", "GHz")]))), |_| []),
				Chart.view("bench-run-histogram", "Wall-time distribution", rs.map(BenchSuiteView.histogram), |_| []),
				ReportTable.named("Synchronized samples", [BenchSuiteView.col("run_idx", "Run"), BenchSuiteView.col("ns", "ns"), BenchSuiteView.col("instructions", "Instructions"), BenchSuiteView.col("cycles", "Cycles"), BenchSuiteView.col("ipc", "IPC"), BenchSuiteView.col("effective_ghz", "GHz")], rs),
			])
		})), || Html.p("No case selected.", "muted"))
	}

	histogram : List(Decode.Row) -> Chart.Layout
	histogram = |rs| {
		values = rs.fold([], |xs, r| match Decode.number(r, "ns") { Ok(n) => xs.append(n), Err(_) => xs })
		count = 12.U64
		lo = Stats.min(values)
		hi = Stats.max(values)
		bins = values.fold(Dict.empty(), |map, v| {
			i = Chart.bin(lo, hi, v, count)
			n = map.get(i) ?? 0.U64
			map.insert(i, n + 1)
		})
		ps = bins.to_list().map(|(i, n)| {
			x = lo + i.to_f64() * (hi - lo) / count.to_f64()
			{ x, y: n.to_f64(), id: "", label: "${Fmt.fixed(x, 1)} ns bin · ${n.to_str()} samples", series: 0 }
		})
		Chart.layout("bench-run-histogram", "Wall time bin (ns)", "Samples", Linear, Bars, ps)
	}

	flame_graph : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, Decode.Row), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	flame_graph = |base, token, cases, case_, cmp, compare, focus| Engine.state("cpu", |series| {
		request = { base: base.lift(), selected: case_.lift(), other: cmp.lift(), series: series.signal() }.Engine.Signal.map(|r| {
			url = BenchSuiteView.case_url(r.base, r.selected, "flame")
			other = Decode.text(r.other, "case_id")
			if url.is_empty() { "" } else { "${url}&series=${r.series}${if other.is_empty() { "" } else { "&diff_case=${other}" }}" }
		})
		Html.section("Stack costs", "", [
			Html.div("toolbar", ["cpu", "alloc_bytes", "allocs"].map(|label| Html.button(label.replace_each("_", " "), [Engine.class_s(series.signal().map(|key| if key == label { "chip active" } else { "chip" }))], series.update(|_| label)))),
			SliceUi.pick(cases.lift().map(|rs| [[("case_id", ""), ("label", "Single case")]].concat(rs)), "case_id", "label", "Compare with case", compare),
			Engine.when(request.map(|u| !u.is_empty()), || Engine.remount_on(request, || Api.slice(token.lift(), request, |data|
				Engine.when(cmp.lift().lift().map(|r| !r.is_empty()), || Chart.view("suite-flame-diff", "Change in stack share", data.map(DrawFlame.diff), |id| [focus.set(id)]), || DrawFlame.graph(data, series.signal().lift(), focus)),
			)), || Html.p("No case selected.", "muted")),
		])
	})
}
