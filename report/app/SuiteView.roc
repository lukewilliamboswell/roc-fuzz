import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import Chart
import ReportTable
import Fmt

SuiteView := [].{
	kind_name : Str -> Str
	kind_name = |kind| match kind {
		"solve" => "Solve"
		"model_explore" => "Model"
		"fuzz" => "Fuzz"
		"bench_workload" => "Bench"
		"bench_scenario" => "Scenario"
		"profile" => "Profile"
		_ => kind
	}

	status : Str -> Str
	status = |code| match code {
		"pending" => "○ Waiting"
		"running" => "▷ Running"
		"verified" => "✓ Verified"
		"passed_bounded" => "◐ Passed within bounds"
		"improved" => "↑ Improved"
		"inconclusive" => "◇ Inconclusive"
		"finding" => "! Finding"
		"error" => "× Error"
		_ => code
	}

	trust : Str -> Str
	trust = |trust_code| match trust_code {
		"full" => "Full evidence"
		"caveat" => "Caveats"
		"degraded" => "Partial evidence"
		_ => ""
	}

	measurement : Decode.Row -> Str
	measurement = |meta| {
		headline = Decode.text(meta, "headline_metric")
		if headline == "instructions" and Decode.text(meta, "counter_verified") == "1" {
			scope = match Decode.text(meta, "counter_scope") {
				"process_user_kernel" => "process user + kernel"
				"thread_user_only" => "thread user space"
				_ => "scope unavailable"
			}
			"Hardware counter · ${Decode.text(meta, "counter_backend")} · ${scope}"
		} else {
			"Wall clock · affected by scheduling and system load"
		}
	}

	card_points : Decode.Slice, Decode.Row -> List(F64)
	card_points = |data, target| {
		id = Decode.text(target, "target_id")
		(section, metric) = match Decode.text(target, "kind") {
			"fuzz" => ("fuzz_points", "accepted")
			"model_explore" => ("model_points", "new_states")
			"solve" => ("solve_points", "conflicts")
			"bench_workload" => ("bench_points", "median")
			"bench_scenario" => ("bench_points", "median")
			"profile" => ("profile_points", "ns_median")
			_ => ("", "")
		}
		Decode.rows(data, section).keep_if(|row| Decode.text(row, "target_id") == id).fold([], |ys, row|
			match Decode.number(row, metric) { Ok(n) => ys.append(n), Err(_) => ys }
		)
	}

	micro : List(F64) -> Str
	micro = |ys| {
		max_ = ys.fold(0.F64, |hi, y| hi.max(y)).max(1)
		denominator = ys.len().max(2) - 1
		coords = ys.map_with_index(|y, i| "${(i * 112 // denominator).to_str()},${((28 - 24 * y / max_).round_to_u64_try() ?? 0).to_str()}")
		if ys.is_empty() {
			""
		} else {
			"<svg class=\"suite-micro\" viewBox=\"0 0 112 32\" role=\"img\" aria-label=\"Recorded trend\"><polyline points=\"${Str.join_with(coords, " ")}\" stroke=\"var(--c0)\" fill=\"none\" stroke-width=\"2\"/></svg>"
		}
	}

	timeline_color : Str -> Str
	timeline_color = |status_code| match status_code {
		"finding" => "var(--bad)"
		"error" => "var(--bad)"
		"inconclusive" => "var(--warnc)"
		"passed_bounded" => "var(--warnc)"
		"running" => "var(--accent)"
		_ => "var(--ok)"
	}

	timeline : List(Decode.Row) -> Str
	timeline = |targets| {
		started = targets.keep_if(|row| !Decode.text(row, "started_ms").is_empty())
		extent = started.fold(1.F64, |latest, row| {
			start = Decode.number(row, "started_ms") ?? 0
			duration = Decode.number(row, "duration_ms") ?? 0
			latest.max(start + duration)
		})
		if started.is_empty() { return "" }
		segments = started.map(|row| {
			start = Decode.number(row, "started_ms") ?? 0
			duration = Decode.number(row, "duration_ms") ?? 0
			x = Fmt.fixed(start / extent * 776, 2)
			width = Fmt.fixed((duration / extent * 776).max(2), 2)
			fill = SuiteView.timeline_color(Decode.text(row, "status"))
			label = Fmt.xml("${Decode.text(row, "name")} · ${SuiteView.status(Decode.text(row, "status"))} · ${Fmt.fixed(duration / 1000, 2)} s")
			"<rect x=\"${x}\" y=\"6\" width=\"${width}\" height=\"13\" rx=\"2\" fill=\"${fill}\"><title>${label}</title></rect>"
		})
		label = "${Fmt.fixed(extent / 1000, 2)} s"
		"<svg class=\"suite-svg\" viewBox=\"0 0 800 43\" role=\"img\" aria-label=\"Serial execution over ${label}\"><rect x=\"0\" y=\"6\" width=\"776\" height=\"13\" rx=\"2\" fill=\"var(--line)\"/>${Str.join_with(segments, "")}<text x=\"0\" y=\"36\" fill=\"var(--muted)\" font-size=\"12\">0 s</text><text x=\"776\" y=\"36\" fill=\"var(--muted)\" text-anchor=\"end\" font-size=\"12\">${label}</text></svg>"
	}

	counts : List(Decode.Row) -> Str
	counts = |targets| {
		keys = ["running", "pending", "verified", "passed_bounded", "improved", "inconclusive", "finding", "error"]
		labels = ["running", "waiting", "verified", "passed within bounds", "improved", "inconclusive", "findings", "errors"]
		parts = keys.map_with_index(|key, i| {
			n = targets.keep_if(|row| Decode.text(row, "status") == key).len()
			if n == 0 { "" } else { "${n.to_str()} ${labels.get(i) ?? key}" }
		}).keep_if(|part| !part.is_empty())
		Str.join_with(parts, " · ")
	}

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str) -> Elem(ctx)
	view = |data, token| {
		meta = data.map(|d| Decode.first(d, "run_meta"))
		inventory = data.map(|d| Decode.rows(d, "targets"))
		Html.div("suite-hub", [
			Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text("Suite report")]),
			Html.p_s(meta.map(|m| "${Decode.text(m, "os")} · ${Decode.text(m, "arch")} · ${Decode.text(m, "started_at_utc")}"), [Engine.class("muted")]),
			Html.p_s(meta.map(SuiteView.measurement), [Engine.class("banner info"), Engine.test_id("suite-measurement")]),
			Engine.when(
				meta.map(|m| Decode.text(m, "instrumented") == "1"),
				|| Html.p("Instrumentation affects CPU measurements.", "banner warn"),
				|| Engine.text(""),
			),
			Engine.each(data.map(|d| Decode.rows(d, "notes").keep_if(|r| Decode.text(r, "target_id").is_empty())), |n| Decode.text(n, "note_id"), |r| Html.p_s(r.field(|n| Decode.text(n, "message")), [Engine.class("banner warn")])),
			Html.h2("Execution timeline", ""),
			Html.p_s(inventory.map(SuiteView.counts), [Engine.class("muted")]),
			Html.unsafe_html("div", [], inventory.map(SuiteView.timeline)),
			Html.div("suite-ledger", [
				Engine.each(inventory, |r| Decode.text(r, "target_id"), |r| {
					item = r.field(|row| row)
					href = item.map2(token.lift_row(), |row, key| Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), key))
					spark = data.lift_row().map2(item, |d, row| SuiteView.micro(SuiteView.card_points(d, row)))
					Engine.element("a", [Engine.attr_s("href", href), Engine.class("suite-target"), Engine.test_id("suite-target")], [
						Html.span_s(item.map(|row| SuiteView.kind_name(Decode.text(row, "kind"))), [Engine.class("suite-kind")]),
						Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
						Html.span_s(item.map(|row| SuiteView.status(Decode.text(row, "status"))), [Engine.class("suite-status")]),
						Html.span_s(item.map(|row| {
							elapsed = Decode.uint(row, "duration_ms")
							start = Decode.uint(row, "started_ms")
							if elapsed == 0 and start == 0 { "—" } else { "+${Fmt.fixed(start.to_f64() / 1000, 2)} s · ${Fmt.fixed(elapsed.to_f64() / 1000, 2)} s" }
						}), [Engine.class("muted")]),
						Html.unsafe_html("span", [Engine.class("suite-micro-box")], spark),
						Html.p_s(item.map(|row| Decode.text(row, "summary_line")), [Engine.class("suite-summary")]),
						Html.span_s(item.map(|row| SuiteView.trust(Decode.text(row, "trust_level"))), [Engine.class("muted suite-trust")]),
					])
				}),
			]),
			Engine.when(inventory.map(|rs| rs.is_empty()), || Html.p("There are no targets in this run.", "muted"), || Engine.text("")),
			Engine.when(data.map(|d| !Decode.rows(d, "coverage").is_empty()), || ReportTable.named("Coverage by module", [
				ReportTable.column("module_hint", "Module"), ReportTable.column("kind", "Discipline"), ReportTable.column("targets", "Targets"),
			], data.map(|d| Decode.rows(d, "coverage"))), || Engine.text("")),
			Engine.when(data.map(|d| !Decode.rows(d, "evidence_links").is_empty()), || ReportTable.named("Evidence shared between targets", [
				ReportTable.column("from_target_id", "From"), ReportTable.column("to_target_id", "To"), ReportTable.column("link_kind", "Evidence"), ReportTable.column("note", "Notes"),
			], data.map(|d| Decode.rows(d, "evidence_links"))), || Engine.text("")),
		])
	}
}
