import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import DrawFlame
import ReportTable
import SliceUi
import SourceView
import WitnessView

ProfileView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, input, source, focus| {
		items = data.map(|d| Decode.rows(d, "inputs"))
		selection = SliceUi.selected(items, "input_id", input)
		sources = data.map(|d| Decode.rows(d, "sources"))
		snapshot = SliceUi.selected(sources, "source_id", source).map(|r| Decode.text(r, "source_id"))
		functions = data.map(ProfileView.app_functions)
		Html.div("suite-lenses", [
			Engine.state("Cost per byte", |lens| {
				geometry = items.lift().map2(lens.signal(), ProfileView.scatter)
				Html.section("Input cost", "suite-panel", [
					Html.div("toolbar", ["Cost per byte", "Log–log", "Linear"].map(|name| Html.button(name, [Engine.class_s(lens.signal().map(|mode| if mode == name { "chip active" } else { "chip" }))], lens.update(|_| name)))),
					Chart.view("profile-inputs", "Input cost by size", geometry, |id| [input.set(id)]),
					Html.p("● Accepted corpus · ■ Example · ◆ Worst-case witness · ○ Rejected corpus", "muted"),
				])
			}),
			Html.div("suite-panel", [
				SliceUi.pick(items, "input_id", "name", "Input", input),
				SliceUi.detail("Selected input", selection, [ProfileView.col("name", "Name"), ProfileView.col("source_kind", "Source"), ProfileView.col("byte_len", "Bytes"), ProfileView.col("ns_median", "Median time (ns)"), ProfileView.col("ns_iqr", "Middle 50% width (ns)"), ProfileView.col("alloc_bytes", "Allocated bytes")]),
				WitnessView.view(token, selection.map(|r| Decode.text(r, "witness_id"))),
			]),
			Engine.when(data.map(|d| !Decode.rows(d, "weights").is_empty()), || Engine.state("cpu", |series| Html.section("Profile stacks", "suite-panel", [
				Html.div("toolbar", [
					Html.select(Engine.const("Profile series"), series.signal(), data.lift().map(ProfileView.series_keys), { key: |s| s, label: |s| s.replace_each("_", " ") }, [], series.set_value(|held, change| match change { Chose(s) => s, NotOffered => held })),
				]),
				DrawFlame.graph(data.lift(), series.signal(), focus),
			])), || Engine.text("")),
			Engine.when(functions.map(|rs| !rs.is_empty()), || Html.div("suite-panel", [
				SliceUi.pick(functions, "name", "name", "Highlight function", focus),
				ReportTable.named("Function coverage", [ProfileView.col("name", "Function"), ProfileView.col("module", "Module"), ProfileView.col("line", "Line"), ProfileView.col("edges_hit", "Edges hit"), ProfileView.col("edges_total", "Total edges")], functions),
			]), || Engine.text("")),
			Engine.when(sources.map(|rs| !rs.is_empty()), || Html.div("suite-panel", [
				SliceUi.pick(sources, "source_id", "path", "Source file", source),
				SourceView.view(token, snapshot, data.map(|d| Decode.rows(d, "lines"))),
			]), || Engine.text("")),
			ReportTable.named("Saved inputs", [ProfileView.col("name", "Input"), ProfileView.col("source_kind", "Source"), ProfileView.col("byte_len", "Bytes"), ProfileView.col("ns_median", "Median time (ns)"), ProfileView.col("alloc_bytes", "Allocated bytes")], items),
		])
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
			series = match Decode.text(r, "source_kind") { "example" => 1, "worst_witness" => 2, "corpus_rejected" => 4, _ => 0 }
			xs.concat(Chart.point(r, "byte_len", "ns_median", "input_id", "name", series))
		})
		scale = match mode { "Cost per byte" => NormalizedPerX, "Log–log" => Log10, _ => Linear }
		Chart.layout("profile-inputs", "Input bytes", if scale == NormalizedPerX { "ns / byte" } else { "Median ns" }, scale, Dots, points)
	}
}
