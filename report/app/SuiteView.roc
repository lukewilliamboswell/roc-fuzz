import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import ReportTable
import SqlView
import Fmt

SuiteView := [].{
	kind_name : Str -> Str
	kind_name = |kind| match kind {
		"solve" => "Proof"
		"model_explore" => "State machine"
		"model_mutants" => "Model mutants"
		"fuzz" => "Fuzz"
		"fuzz_mutants" => "Fuzz mutants"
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

	micro_for : Decode.Slice, Decode.Row -> Str
	micro_for = |data, target| {
		id = Decode.text(target, "target_id")
		kind = Decode.text(target, "kind")
		status_ = Decode.text(target, "status")
		stroke = if ["finding", "error"].contains(status_) {
			"var(--bad)"
		} else if ["inconclusive"].contains(status_) {
			"var(--warnc)"
		} else {
			"var(--ok)"
		}
		if kind == "solve" {
			rows = Decode.rows(data, "solve_points").keep_if(|r| Decode.text(r, "target_id") == id)
			best = rows.fold({ hi_pct: 0.F64, hi_c: 0.F64 }, |acc, r| {
				c = Decode.number(r, "conflicts") ?? 0
				b = Decode.number(r, "conflict_budget") ?? 0
				pct = if b > 0 { (c / b).min(1) } else { 0 }
				if pct >= acc.hi_pct { { hi_pct: pct, hi_c: c } } else { acc }
			})
			if rows.is_empty() {
				return ""
			}
			fill_w = (best.hi_pct * 110).max(3).min(110)
			bar_col = if best.hi_pct >= 1 { "var(--bad)" } else if best.hi_pct >= 0.75 { "var(--warnc)" } else { stroke }
			lbl = if best.hi_pct > 0 { "${Fmt.fixed(best.hi_pct * 100, 0)}% of limit" } else { "${Fmt.compact(best.hi_c)} conflicts" }
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Solver effort ${Fmt.xml(lbl)}\"><rect x=\"2\" y=\"6\" width=\"110\" height=\"6\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"2\" y=\"6\" width=\"${Fmt.fixed(fill_w, 1)}\" height=\"6\" rx=\"3\" fill=\"${bar_col}\"/><text x=\"2\" y=\"24\" fill=\"var(--muted)\" font-size=\"9.5\">${Fmt.xml(lbl)}</text></svg>"
		}
		if kind == "model_explore" {
			rows = Decode.rows(data, "model_points").keep_if(|r| Decode.text(r, "target_id") == id)
			ys = rows.fold([], |acc, r| match Decode.number(r, "new_states") { Ok(n) => acc.append(n), Err(_) => acc })
			if ys.is_empty() {
				return ""
			}
			hi = ys.fold(1.F64, |m, y| m.max(y))
			bw = (104 / ys.len().to_f64()).min(14).max(3)
			gap = 108 / ys.len().to_f64()
			bars = ys.map_with_index(|y, i| {
				h = (22 * y / hi).max(2)
				x = 2 + i.to_f64() * gap
				"<rect x=\"${Fmt.fixed(x, 1)}\" y=\"${Fmt.fixed(25 - h, 1)}\" width=\"${Fmt.fixed(bw - 1, 1)}\" height=\"${Fmt.fixed(h, 1)}\" rx=\"1\" fill=\"var(--c0)\" opacity=\"0.85\"/>"
			})
			wall = if status_ == "passed_bounded" { "<line x1=\"113\" y1=\"2\" x2=\"113\" y2=\"26\" stroke=\"var(--warnc)\" stroke-width=\"1.5\" stroke-dasharray=\"3 2\"/>" } else { "" }
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"States found by depth\">${Str.join_with(bars, "")}${wall}</svg>"
		}
		if kind == "profile" {
			rows = Decode.rows(data, "profile_points").keep_if(|r| Decode.text(r, "target_id") == id)
			pts = rows.fold([], |acc, r| match (Decode.number(r, "byte_len"), Decode.number(r, "ns_median")) {
				(Ok(bx), Ok(by)) => acc.append((bx, by))
				_ => acc
			})
			if pts.is_empty() {
				return ""
			}
			max_x = pts.fold(1.F64, |m, (bx, _)| m.max(bx))
			max_y = pts.fold(1.F64, |m, (_, by)| m.max(by))
			dots = pts.map(|(bx, by)| {
				cx = 6 + 106 * bx / max_x
				cy = 24 - 20 * by / max_y
				"<circle cx=\"${Fmt.fixed(cx, 1)}\" cy=\"${Fmt.fixed(cy, 1)}\" r=\"2.2\" fill=\"var(--c0)\" opacity=\"0.8\"/>"
			})
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Profile input costs\"><line x1=\"4\" y1=\"25\" x2=\"116\" y2=\"25\" stroke=\"var(--line)\"/>${Str.join_with(dots, "")}</svg>"
		}
		ys = SuiteView.card_points(data, target)
		if ys.len() == 1 {
			v = ys.first() ?? 0
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Measured value\"><rect x=\"2\" y=\"19\" width=\"110\" height=\"4\" rx=\"2\" fill=\"${stroke}\" opacity=\"0.45\"/><text x=\"2\" y=\"13\" fill=\"var(--ink)\" font-size=\"10\">${Fmt.xml(Fmt.compact(v))}</text></svg>"
		}
		SuiteView.micro_styled(ys, stroke)
	}

	micro_styled : List(F64), Str -> Str
	micro_styled = |ys, stroke| {
		max_ = ys.fold(0.F64, |hi, y| hi.max(y)).max(1)
		denominator = ys.len().max(2) - 1
		coords = ys.map_with_index(|y, i| "${(2 + i * 112 // denominator).to_str()},${((25 - 21 * y / max_).round_to_u64_try() ?? 0).to_str()}")
		if ys.len() < 2 {
			""
		} else {
			area = "2,25 ${Str.join_with(coords, " ")} 114,25"
			"<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Recorded trend\"><polygon points=\"${area}\" fill=\"${stroke}\" opacity=\"0.12\"/><polyline points=\"${Str.join_with(coords, " ")}\" stroke=\"${stroke}\" fill=\"none\" stroke-width=\"1.8\"/></svg>"
		}
	}

	micro : List(F64) -> Str
	micro = |ys| SuiteView.micro_styled(ys, "var(--c0)")

	timeline_color : Str -> Str
	timeline_color = |status_code| match status_code {
		"finding" => "var(--bad)"
		"error" => "var(--bad)"
		"inconclusive" => "var(--warnc)"
		"passed_bounded" => "var(--warnc)"
		"running" => "var(--accent)"
		_ => "var(--ok)"
	}

	timeline : List(Decode.Row), Str -> Str
	timeline = |entries, token| {
		started = entries.keep_if(|row| !Decode.text(row, "started_ms").is_empty() or (Decode.number(row, "duration_ms") ?? 0) > 0)
		if started.is_empty() { return "" }
		laid = started.fold({ cursor: 0.F64, items: [] }, |acc, row| {
			dur = (Decode.number(row, "duration_ms") ?? 0).max(1)
			start = Decode.number(row, "started_ms") ?? acc.cursor
			{ cursor: (start + dur).max(acc.cursor), items: acc.items.append({ row, start, dur }) }
		})
		extent = laid.cursor.max(1)
		segments = laid.items.map(|item| {
			x = Fmt.fixed(item.start / extent * 776, 2)
			width = Fmt.fixed((item.dur / extent * 776).max(3), 2)
			tlevel = Decode.text(item.row, "trust_level")
			fill = if ["caveat", "degraded"].contains(tlevel) { "var(--warnc)" } else { SuiteView.timeline_color(Decode.text(item.row, "status")) }
			label = Fmt.xml("${Decode.text(item.row, "name")} (${SuiteView.kind_name(Decode.text(item.row, "kind"))}) · ${SuiteView.status(Decode.text(item.row, "status"))} · ${Fmt.fixed(item.dur / 1000, 2)} s")
			href = Fmt.xml(SuiteView.target_href(item.row, token))
			"<a href=\"${href}\" aria-label=\"${label}\"><rect x=\"${x}\" y=\"0\" width=\"${width}\" height=\"6\" fill=\"${fill}\"><title>${label}</title></rect></a>"
		})
		label = "${Fmt.fixed(extent / 1000, 2)} s"
		"<svg class=\"suite-svg\" viewBox=\"0 0 776 6\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"Serial execution over ${label}\"><rect x=\"0\" y=\"0\" width=\"776\" height=\"6\" fill=\"var(--line)\"/>${Str.join_with(segments, "")}</svg>"
	}

	counts : List(Decode.Row) -> Str
	counts = |rows| {
		groups = [("Needs attention", "need attention"), ("Passed with caveats", "passed with caveats"), ("Passed", "passed"), ("In progress", "in progress")]
		Str.join_with(groups.fold([], |parts, (label, caption)| {
			n = rows.keep_if(|row| SuiteView.group(row) == label).len()
			if n == 0 { parts } else { parts.append("${n.to_str()} ${caption}") }
		}), " · ")
	}

	overview_badge : List(Decode.Row) -> (Str, Str)
	overview_badge = |rows| {
		groups = rows.map(SuiteView.group)
		if groups.contains("Needs attention") { ("Attention required", "problem") }
		else if groups.contains("In progress") { ("In progress", "running") }
		else if groups.contains("Passed with caveats") { ("Caveats", "caution") }
		else if groups.contains("Passed") { ("Passed", "pass") }
		else { ("", "") }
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
		spark = data.map2(item, SuiteView.micro_for)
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
				if ["pending", "running"].contains(Decode.text(row, "status")) { "… ›" } else { "${Fmt.fixed(ms.to_f64() / 1000, 1)} s ›" }
			}), [Engine.class("suite-duration")]),
		])
	}

	matrix : Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	matrix = |inventory, token| {
		modules = inventory.map(|rows| {
			named = rows.fold([], |seen, row| {
				name = Decode.text(row, "module_hint")
				if name.is_empty() or seen.contains(name) { seen } else { seen.append(name) }
			})
			has_unassigned = rows.any(|r| Decode.text(r, "module_hint").is_empty())
			if has_unassigned and !named.is_empty() { named.append("Unassigned") } else { named }
		})
		columns = SuiteView.filters.drop_first(1)
		Html.div("suite-panel", [
			Html.h2("What each module is checked with", ""),
			Html.p("Blank cells show where a module has no check of that kind yet. Click any result to open it.", "muted"),
			Engine.when(modules.map(|names| names.is_empty()), || Html.p("This run has no recorded module associations.", "muted"), || {
				Html.div("suite-table-wrap", [
					Engine.element("table", [Engine.class("suite-table")], [
						Engine.element("thead", [], [Engine.element("tr", [], [Engine.element("th", [], [Engine.text("Module")])].concat(columns.map(|(_, label)| Engine.element("th", [], [Engine.text(label)]))))]),
						Engine.element("tbody", [], [
							Engine.each(modules, |name| name, |module_| {
								name = module_.field(|value| value)
								entries = inventory.lift_row().map2(name, |rows, current| rows.keep_if(|r| {
									hint = Decode.text(r, "module_hint")
									if current == "Unassigned" { hint.is_empty() } else { hint == current }
								}))
								Engine.element("tr", [], [
									Engine.element("th", [Engine.attr("scope", "row")], [Engine.text_s(name)])
								].concat(columns.map(|(kind, _)| {
									matching = entries.map(|rows| rows.keep_if(|r| Decode.text(r, "kind").starts_with(kind)))
									Engine.element("td", [], [
										Engine.when(matching.map(|rows| rows.is_empty()), || Engine.element("span", [Engine.class("muted"), Engine.attr("aria-label", "No check")], [Engine.text("·")]), || Engine.text("")),
										Engine.each(matching, |r| Decode.text(r, "target_id"), |target| {
											item = target.field(|r| r)
											Engine.element("a", [Engine.class("suite-matrix-check"), Engine.attr_s("href", item.map2(token.lift_row().lift_row(), SuiteView.target_href)), Engine.attr_s("title", item.map(|r| SuiteView.status(Decode.text(r, "status"))))], [
												Engine.element("span", [Engine.class_s(item.map(|r| "suite-dot ${SuiteView.tone(r)}")), Engine.attr("aria-hidden", "true")], []),
												Engine.text_s(item.map(|r| Decode.text(r, "name"))),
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

	link_label : Str -> Str
	link_label = |kind| match kind {
		"fuzz_to_profile" => "Fuzz input profiled"
		"fuzz_to_bench" => "Fuzz input benchmarked"
		"solve_to_fuzz" => "Proof example fuzzed"
		"model_to_fuzz" => "Model witness fuzzed"
		"mutants_to_spec" => "Mutants audit spec"
		"symbolic_to_model" => "Symbolic proof checks model"
		_ => kind.replace_each("_", " ")
	}

	resolve_link : List(Decode.Row), Str, Str -> { name : Str, href : Str }
	resolve_link = |rows, tid, key| match rows.find_first(|t| Decode.text(t, "target_id") == tid) {
		Ok(t) => { name: Decode.text(t, "name"), href: SuiteView.target_href(t, key) }
		Err(_) => { name: tid, href: "" }
	}

	link_cell : Signal(ctx, { name : Str, href : Str }) -> Elem(ctx)
	link_cell = |info| Engine.when(
		info.map(|x| !x.href.is_empty()),
		|| Engine.element("a", [Engine.class("suite-matrix-check"), Engine.attr_s("href", info.map(|x| x.href))], [Engine.text_s(info.map(|x| x.name))]),
		|| Engine.text_s(info.map(|x| x.name)),
	)

	related_evidence : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	related_evidence = |data, inventory, token| {
		links = data.map(|d| Decode.rows(d, "evidence_links"))
		Engine.when(links.map(|ls| !ls.is_empty()), || Html.div("suite-panel suite-group", [
			Html.h2("Related evidence between checks", ""),
			Html.div("suite-table-wrap", [
				Engine.element("table", [Engine.class("suite-table")], [
					Engine.element("thead", [], [Engine.element("tr", [], [
						Engine.element("th", [], [Engine.text("From")]),
						Engine.element("th", [], [Engine.text("To")]),
						Engine.element("th", [], [Engine.text("Relationship")]),
						Engine.element("th", [], [Engine.text("Note")]),
					])]),
					Engine.element("tbody", [], [
						Engine.each(links, |r| Decode.text(r, "link_id"), |entry| {
							row = entry.field(|r| r)
							from_info = { row, rows: inventory.lift_row(), key: token.lift_row() }.Engine.Signal.map(|x| SuiteView.resolve_link(x.rows, Decode.text(x.row, "from_target_id"), x.key))
							to_info = { row, rows: inventory.lift_row(), key: token.lift_row() }.Engine.Signal.map(|x| SuiteView.resolve_link(x.rows, Decode.text(x.row, "to_target_id"), x.key))
							Engine.element("tr", [], [
								Engine.element("td", [], [SuiteView.link_cell(from_info)]),
								Engine.element("td", [], [SuiteView.link_cell(to_info)]),
								Engine.element("td", [], [Engine.text_s(row.map(|r| SuiteView.link_label(Decode.text(r, "link_kind"))))]),
								Engine.element("td", [], [Engine.text_s(row.map(|r| Decode.text(r, "note")))]),
							])
						}),
					]),
				]),
			]),
		]), || Engine.text(""))
	}

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str) -> Elem(ctx)
	view = |data, token| Engine.state({ tab: "checks", filter: "" }, |panel| {
		inventory = data.map(|d| Decode.rows(d, "targets")).lift()
		state = panel.signal()
		shown = inventory.map2(state, |rows, selection| rows.keep_if(|r| Decode.text(r, "kind").starts_with(selection.filter)))
		Html.div("suite-hub", [
			Html.p_s(inventory.map(SuiteView.elapsed), [Engine.class("suite-kicker")]),
			Html.div("suite-title-row", [
				Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(inventory.map(SuiteView.headline))]),
				Engine.when(inventory.map(|rows| !rows.is_empty()), || Html.span_s(inventory.map(|rows| SuiteView.overview_badge(rows).0), [
					Engine.class_s(inventory.map(|rows| "suite-badge suite-overview-badge ${SuiteView.overview_badge(rows).1}")),
				]), || Engine.text("")),
			]),
			Html.p_s(inventory.map(SuiteView.counts), [Engine.class("suite-takeaway")]),
			Html.unsafe_html("div", [Engine.class("suite-timeline")], inventory.map2(token.lift(), SuiteView.timeline)),
			Html.div("tabs suite-lens-tabs", [
				Html.button("Checks", [Engine.class_s(state.map(|s| if s.tab == "checks" { "tab active" } else { "tab" }))], panel.update(|s| { ..s, tab: "checks" })),
				Html.button("Coverage by module", [Engine.class_s(state.map(|s| if s.tab == "coverage" { "tab active" } else { "tab" }))], panel.update(|s| { ..s, tab: "coverage" })),
				Html.button("Query data (SQL)", [Engine.class_s(state.map(|s| if s.tab == "sql" { "tab active" } else { "tab" }))], panel.update(|s| { ..s, tab: "sql" })),
			]),
			Engine.switch(state.map(|s| s.tab), ["checks", "coverage", "sql"], |tab| if tab == "sql" {
				SqlView.view(token.lift())
			} else if tab == "coverage" {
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
					SuiteView.related_evidence(data.lift(), inventory, token.lift()),
				])
			}),

		])
	})
}
