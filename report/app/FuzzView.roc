import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import WitnessView
import Decode
import SliceUi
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
		Html.div("suite-lenses", [
			Engine.when(findings.map(|rs| !rs.is_empty()), || ReportTable.named("Findings", [FuzzView.col("finding_kind", "Finding"), FuzzView.col("message", "Message"), FuzzView.col("original_bytes", "Original bytes"), FuzzView.col("minimized_bytes", "Minimized bytes"), FuzzView.col("breadcrumbs_json", "Breadcrumbs"), FuzzView.col("trace_complete", "Complete trace")], findings), || Engine.text("")),
			Engine.when(progress.map(|rs| !rs.is_empty()), || Html.section("Exploration", "suite-panel", [
				Chart.view("fuzz-discovery", "Coverage discovery", progress.map(|rs| Chart.layout("fuzz-discovery", "Elapsed ms", "Coverage edges", Linear, Lines, SliceUi.series(rs, "elapsed_ms", "", "tick_idx", [("cov_edges", "edges")]))), |_| []),
				Chart.view("fuzz-rejects", "Accepted and rejected inputs", progress.map(|rs| Chart.layout("fuzz-rejects", "Elapsed ms", "Inputs", Linear, Lines, SliceUi.series(rs, "elapsed_ms", "", "tick_idx", [("accepted", "accepted"), ("decode_rejected", "decode rejected"), ("property_rejected", "property rejected")]))), |_| []),
				Html.p("● Accepted · ■ Rejected at decode · ◆ Rejected by property", "muted"),
				Engine.when(progress.map(|rs| Decode.text(rs.last() ?? [], "accepted") == "0"), || Html.p("No accepted inputs reached the property during this run.", "banner warn"), || Engine.text("")),
			]), || Engine.text("")),
			Engine.when(goals.map(|rs| !rs.is_empty()), || Html.div("suite-panel", [
				Chart.view("fuzz-goals", "Goal rarity", goals.map(FuzzView.goal_layout), |id| [witness.set(id)]),
				ReportTable.named("Goals", [FuzzView.col("name", "Goal"), FuzzView.col("hit_inputs", "Inputs"), FuzzView.col("reached", "Reached"), FuzzView.col("first_source", "First reached in")], goals),
			]), || Engine.text("")),
			Engine.when(frontier.map(|rs| !rs.is_empty()), || Html.div("suite-panel", [
				Chart.view("fuzz-frontier", "Cost frontier", frontier.map(|rs| Chart.layout("fuzz-frontier", "Input size in bytes", "Cost", Linear, Lines, SliceUi.series(rs, "size_class_bytes", "witness_id", "metric", [("typical_median", "typical"), ("worst_value", "worst"), ("budget_limit", "budget")]))), |id| [witness.set(id)]),
				Html.p("● Typical median · ■ Worst observed · ◆ Budget ceiling", "muted"),
			]), || Engine.text("")),
			WitnessView.view(token, witness.signal()),
			ReportTable.named("Declared examples", [FuzzView.col("name", "Example"), FuzzView.col("outcome", "Outcome"), FuzzView.col("duration_ms", "Run time (ms)"), FuzzView.col("trace_rules_passed", "Trace rules passed")], data.map(|d| Decode.rows(d, "examples"))),
			ReportTable.named("Region budgets", [FuzzView.col("name", "Region"), FuzzView.col("scope_kind", "Scope"), FuzzView.col("requested_bytes", "Requested bytes"), FuzzView.col("baseline_requested_bytes", "Baseline bytes"), FuzzView.col("baseline_status", "Baseline status")], data.map(|d| Decode.rows(d, "regions"))),
			ReportTable.named("Trace events", [FuzzView.col("seq", "Step"), FuzzView.col("event_kind", "Kind"), FuzzView.col("region_name", "Region"), FuzzView.col("name", "Event")], data.map(|d| Decode.rows(d, "trace_events"))),
			ReportTable.named("Trace rules", [FuzzView.col("region_name", "Region"), FuzzView.col("rule_kind", "Rule"), FuzzView.col("arg_a", "Event"), FuzzView.col("passed", "Passed")], data.map(|d| Decode.rows(d, "trace_rules"))),
		])
	}

	goal_layout : List(Decode.Row) -> Chart.Layout
	goal_layout = |goals| {
		points = goals.map_with_index(|r, i| {
			hits = Decode.uint(r, "hit_inputs")
			{ x: (i + 1).to_f64(), y: hits.to_f64(), label: "${Decode.text(r, "name")} · ${hits.to_str()} inputs", id: Decode.text(r, "witness_id"), series: if hits == 0 { 4 } else { 0 } }
		})
		Chart.layout("fuzz-goals", "Goal", "Inputs", Linear, Dots, points)
	}
}
