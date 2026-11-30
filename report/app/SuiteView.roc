import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import ReportTable
import Fmt

SuiteView := [].{
	kind_name : Str -> Str
	kind_name = |kind| match kind {
		"solve" => "Proof"
		"model_explore" => "State machine"
		"fuzz" => "Fuzz"
		"bench_workload" => "Benchmark"
		"bench_scenario" => "Benchmark scenario"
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
		metric = Decode.text(meta, "headline_metric")
		if metric == "instructions" and Decode.text(meta, "counter_verified") == "1" {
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
		if ys.len() < 2 {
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
	timeline = |entries| {
		started = entries.keep_if(|row| !Decode.text(row, "started_ms").is_empty())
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
			fill = if Decode.text(row, "trust_level") == "caveat" { "var(--warnc)" } else { SuiteView.timeline_color(Decode.text(row, "status")) }
			label = Fmt.xml("${Decode.text(row, "name")} · ${SuiteView.status(Decode.text(row, "status"))} · ${Fmt.fixed(duration / 1000, 2)} s")
			"<rect x=\"${x}\" y=\"0\" width=\"${width}\" height=\"6\" rx=\"2\" fill=\"${fill}\"><title>${label}</title></rect>"
		})
		label = "${Fmt.fixed(extent / 1000, 2)} s"
		"<svg class=\"suite-svg\" viewBox=\"0 0 776 6\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"Serial execution over ${label}\"><rect x=\"0\" y=\"0\" width=\"776\" height=\"6\" rx=\"2\" fill=\"var(--line)\"/>${Str.join_with(segments, "")}</svg>"
	}

	counts : List(Decode.Row) -> Str
	counts = |entries| {
		keys = ["running", "pending", "verified", "passed_bounded", "improved", "inconclusive", "finding", "error"]
		labels = ["running", "waiting", "verified", "passed within bounds", "improved", "inconclusive", "findings", "errors"]
		parts = keys.map_with_index(|key, i| {
			n = entries.keep_if(|row| Decode.text(row, "status") == key).len()
			if n == 0 { "" } else { "${n.to_str()} ${labels.get(i) ?? key}" }
		}).keep_if(|part| !part.is_empty())
		Str.join_with(parts, " · ")
	}

	filters = [("", "All"), ("solve", "Proofs"), ("model", "State machines"), ("fuzz", "Fuzz"), ("bench", "Benchmarks"), ("profile", "Profiles")]

	group : Decode.Row -> Str
	group = |row| {
		code = Decode.text(row, "status")
		trust_code = Decode.text(row, "trust_level")
		if ["pending", "running"].contains(code) {
			"In progress"
		} else if ["error", "finding", "inconclusive"].contains(code) or trust_code == "degraded" {
			"Needs attention"
		} else if trust_code == "caveat" or code == "passed_bounded" {
			"Passed with caveats"
		} else {
			"Passed"
		}
	}

	tone : Decode.Row -> Str
	tone = |row| match SuiteView.group(row) {
		"Passed" => "pass"
		"Passed with caveats" => "caution"
		"In progress" => "running"
		_ => "problem"
	}

	headline : List(Decode.Row) -> Str
	headline = |rows| {
		attention = rows.keep_if(|row| SuiteView.group(row) == "Needs attention").len()
		caveats = rows.keep_if(|row| SuiteView.group(row) == "Passed with caveats").len()
		if attention > 0 {
			"${attention.to_str()} ${if attention == 1 { "check needs" } else { "checks need" }} attention"
		} else if rows.any(|row| SuiteView.group(row) == "In progress") {
			"Checks are running"
		} else if caveats > 0 {
			"${caveats.to_str()} ${if caveats == 1 { "check passed" } else { "checks passed" }} with caveats"
		} else if rows.is_empty() {
			"No checks recorded"
		} else {
			"All checks passed"
		}
	}

	elapsed : List(Decode.Row) -> Str
	elapsed = |rows| {
		ms = rows.fold(0.U64, |total, row| total + Decode.uint(row, "duration_ms"))
		"${Fmt.fixed(ms.to_f64() / 1000, 1)} s of checks"
	}

	badge : Signal(ctx, Decode.Row) -> Elem(ctx)
	badge = |row| Html.span_s(row.map(|r| SuiteView.status(Decode.text(r, "status"))), [
		Engine.class_s(row.map(|r| "suite-badge ${SuiteView.tone(r)}")),
	])

	target_href : Decode.Row, Str -> Str
	target_href = |row, key| Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), key)

	check_summary : Decode.Slice, Decode.Row -> Str
	check_summary = |data, record| {
		summary = Decode.text(record, "summary_line")
		if !summary.is_empty() and summary != Decode.text(record, "status") {
			return summary
		}
		if Decode.text(record, "kind").starts_with("bench") {
			validity = Decode.slice("{\"validity\":[${Decode.text(record, "validity_json")}]}") ?? []
			quality = Decode.first(validity, "validity")
			if ["1", "true"].contains(Decode.text(quality, "machine_busy")) {
				return "Noisy wall-clock timings"
			}
			drift = Decode.number(quality, "sentinel_drift") ?? 0
			if drift.abs() > 0.05 {
				return "Repeat timing shifted by ${Fmt.share(drift.abs())}"
			}
			series = SuiteView.card_points(data, record)
			metric = Decode.text(Decode.first(data, "run_meta"), "headline_metric")
			match (series.first(), series.last()) {
				(Ok(first), Ok(last)) => {
					format = |value| if metric == "ns" { Fmt.unit(value, "ns") } else { "${Fmt.compact(value)} instructions" }
					return if series.len() == 1 { format(first) } else { "${format(first)} → ${format(last)}" }
				}
				_ => {}
			}
		}
		if ["caveat", "degraded"].contains(Decode.text(record, "trust_level")) { SuiteView.trust(Decode.text(record, "trust_level")) } else { "" }
	}

	check_row : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str) -> Elem(ctx)
	check_row = |data, item, token| {
		href = item.map2(token, SuiteView.target_href)
		spark = data.map2(item, |d, row| SuiteView.micro(SuiteView.card_points(d, row)))
		Engine.element("a", [Engine.attr_s("href", href), Engine.class("suite-target"), Engine.test_id("suite-target")], [
			Html.div("suite-target-identity", [
				Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
				Html.span_s(item.map(|row| {
					kind = SuiteView.kind_name(Decode.text(row, "kind"))
					module_ = Decode.text(row, "module_hint")
					if module_.is_empty() { kind } else { "${kind} · ${module_}" }
				}), [Engine.class("suite-kind")]),
			]),
			SuiteView.badge(item),
			Html.span_s(data.map2(item, SuiteView.check_summary), [Engine.class("suite-summary")]),
			Html.unsafe_html("span", [Engine.class("suite-micro-box")], spark),
			Html.span_s(item.map(|row| {
				ms = Decode.uint(row, "duration_ms")
				if ["pending", "running"].contains(Decode.text(row, "status")) { "— ›" } else { "${Fmt.fixed(ms.to_f64() / 1000, 1)} s ›" }
			}), [Engine.class("suite-duration")]),
		])
	}

	matrix : Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	matrix = |inventory, token| {
		modules = inventory.map(|rows| rows.fold([], |seen, row| {
			name = Decode.text(row, "module_hint")
			if name.is_empty() or seen.contains(name) { seen } else { seen.append(name) }
		}))
		columns = SuiteView.filters.drop_first(1)
		Html.div("suite-panel", [
			Html.h2("What each module is checked with", ""),
			Engine.when(modules.map(|names| names.is_empty()), || Html.p("This run has no recorded module associations.", "muted"), || {
				Html.div("suite-table-wrap", [
					Engine.element("table", [Engine.class("suite-table")], [
						Engine.element("thead", [], [Engine.element("tr", [], [Engine.element("th", [], [Engine.text("Module")])].concat(columns.map(|(_, label)| Engine.element("th", [], [Engine.text(label)]))))]),
						Engine.element("tbody", [], [
							Engine.each(modules, |name| name, |module_| {
								name = module_.field(|value| value)
								entries = inventory.lift_row().map2(name, |rows, current| rows.keep_if(|r| Decode.text(r, "module_hint") == current))
								Engine.element("tr", [], [
									Engine.element("th", [Engine.attr("scope", "row")], [Engine.text_s(name)])
								].concat(columns.map(|(kind, _)| {
									matching = entries.map(|rows| rows.keep_if(|r| Decode.text(r, "kind").starts_with(kind)))
									Engine.element("td", [], [
										Engine.when(matching.map(|rows| rows.is_empty()), || Engine.text("·"), || Engine.text("")),
										Engine.each(matching, |r| Decode.text(r, "target_id"), |target| {
											item = target.field(|r| r)
											Engine.element("a", [Engine.class("suite-matrix-check"), Engine.attr_s("href", item.map2(token.lift_row().lift_row(), SuiteView.target_href))], [
												Engine.text_s(item.map(|r| Decode.text(r, "name"))),
												SuiteView.badge(item),
											])
										}),
									])
								})))
							}),
						]),
					]),
				])
			}),
		])
	}

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	view = |data, token, sql_href| Engine.state({ tab: "checks", filter: "" }, |panel| {
		meta = data.map(|d| Decode.first(d, "run_meta")).lift()
		inventory = data.map(|d| Decode.rows(d, "targets")).lift()
		state = panel.signal()
		shown = inventory.map2(state, |rows, selection| rows.keep_if(|r| Decode.text(r, "kind").starts_with(selection.filter)))
		Html.div("suite-hub", [
			Html.p_s(inventory.map(SuiteView.elapsed), [Engine.class("suite-kicker")]),
			Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(inventory.map(SuiteView.headline))]),
			Html.p_s(inventory.map(SuiteView.counts), [Engine.class("suite-takeaway")]),
			Html.unsafe_html("div", [Engine.class("suite-timeline")], inventory.map(SuiteView.timeline)),
			Html.div("tabs suite-lens-tabs", [
				Html.button("Checks", [Engine.class_s(state.map(|s| if s.tab == "checks" { "tab active" } else { "tab" }))], panel.update(|s| { ..s, tab: "checks" })),
				Html.button("Coverage by module", [Engine.class_s(state.map(|s| if s.tab == "coverage" { "tab active" } else { "tab" }))], panel.update(|s| { ..s, tab: "coverage" })),
				Engine.element("a", [Engine.class("tab"), Engine.attr_s("href", sql_href.lift())], [Engine.text("Query data (SQL)")]),
			]),
			Engine.switch(state.map(|s| s.tab), ["checks", "coverage"], |tab| if tab == "coverage" {
				SuiteView.matrix(inventory, token.lift())
			} else {
				Html.div("suite-checks", [
					Html.div("suite-filters", SuiteView.filters.map(|(kind, label)| Html.button(label, [
						Engine.class_s(state.map(|s| if s.filter == kind { "active" } else { "" })),
						Engine.attr_s("aria-pressed", state.map(|s| if s.filter == kind { "true" } else { "false" })),
					], panel.update(|s| { ..s, filter: kind })))),
					Engine.when(shown.map(|rows| rows.is_empty()), || Html.p("No checks match this filter.", "muted"), || Engine.text("")),
					Html.div("", ["Needs attention", "In progress", "Passed with caveats", "Passed"].map(|label| {
						rows = shown.map(|all| all.keep_if(|row| SuiteView.group(row) == label))
						Engine.when(rows.map(|rs| !rs.is_empty()), || Html.div("suite-group", [
							Engine.element("h2", [], [Engine.text_s(rows.map(|rs| "${label} (${rs.len().to_str()})"))]),
							Html.div("suite-ledger", [
								Engine.each(rows, |r| Decode.text(r, "target_id"), |r| SuiteView.check_row(data.lift().lift_row(), r.field(|row| row), token.lift().lift_row())),
							]),
						]), || Engine.text(""))
					})),
				])
			}),
			Engine.when(data.lift().map(|d| !Decode.rows(d, "evidence_links").is_empty()), || ReportTable.named("Related evidence", [
				ReportTable.column("from_target_id", "From"), ReportTable.column("to_target_id", "To"), ReportTable.column("link_kind", "Evidence"), ReportTable.column("note", "Notes"),
			], data.lift().map(|d| Decode.rows(d, "evidence_links"))), || Engine.text("")),
			Engine.element("details", [Engine.class("suite-notes"), Engine.test_id("suite-run-notes")], [
				Engine.element("summary", [], [Engine.text("Run environment and measurement notes")]),
				Html.p_s(meta.map(|m| "${Decode.text(m, "os")} · ${Decode.text(m, "arch")} · ${Decode.text(m, "started_at_utc")}"), [Engine.class("muted")]),
				Html.p_s(meta.map(SuiteView.measurement), [Engine.test_id("suite-measurement")]),
				Engine.when(meta.map(|m| Decode.text(m, "instrumented") == "1"), || Html.p("Instrumentation affects CPU measurements.", "banner warn"), || Engine.text("")),
				Engine.each(data.lift().map(|d| Decode.rows(d, "notes").keep_if(|r| Decode.text(r, "target_id").is_empty())), |n| Decode.text(n, "note_id"), |r| Html.p_s(r.field(|n| Decode.text(n, "message")), [])),
			]),
		])
	})
}
