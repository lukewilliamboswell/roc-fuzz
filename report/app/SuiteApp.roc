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
		discipline = page.map(|p| match p { Suite => "suite", Sql => "sql", Bench(_) => "bench", Fuzz(_) => "fuzz", Model(_) => "model", Solve(_) => "solve", Profile(_) => "profile", Unknown => "unknown" })
		Html.div("suite-report", [
			Engine.watch(Engine.const({}), |_| [Engine.popstate({})], Engine.react(|_, response| match response {
				Ok(url) => SuiteApp.clear(cells, Route.parse(url))
				Err(_) => []
			})),
			Engine.watch(Engine.const({}), |_| [Engine.interval(2000)], Engine.react_by(answer, |content, _, _| if SuiteApp.running(content) { [cells.refresh.update(|n| n + 1)] } else { [] })),
			Engine.keep_current(request, |r| if r.needed { [Api.get(r.token, r.path)] } else { [] }, Engine.react(|r, result| {
				entry = { path: r.path, token: r.token, revision: r.revision, content: Api.loaded(result) }
				[cells.cache.update(|xs| xs.keep_if(|e| e.path != r.path or e.token != r.token).append(entry))]
			})),
			Engine.element("nav", [Engine.class("suite-navigation"), Engine.attr("aria-label", "Suite navigation")], [
				Engine.element("span", [Engine.class("suite-brand")], [Engine.text("roc-star")]),
				Engine.text("/"),
				Engine.when(page.map(|p| p == Suite),
					|| SuiteApp.link(Suite, "Suite", location, cells),
					|| SuiteApp.link(Suite, "← All checks", location, cells),
				),
				Engine.when(page.map(|p| p != Suite and p != Sql), || Html.span_s(answer.map(|content| {
					target = Decode.first(Api.contents(content), "target")
					name = Decode.text(target, "name")
					if name.is_empty() { "" } else { "/  ${name}" }
				}), [Engine.class("suite-current-target")]), || Engine.text("")),
				Engine.when(page.map(|p| p == Sql), || Engine.text("/ Query data"), || Engine.text("")),
			]),
			Engine.remount_on(path, || Engine.switch(discipline, ["suite", "sql", "bench", "fuzz", "model", "solve", "profile", "unknown"], |kind| {
				if kind == "sql" {
					SqlView.view(token)
				} else if kind == "unknown" {
					Html.p("This report link does not identify a suite page.", "status error")
				} else {
					Api.display(answer, |document| {
						target_header = document.map(|d| Decode.first(d, "target"))
						detail = match kind {
							"suite" => SuiteView.view(document, token, token.map(|key| Route.link(Sql, key)))
							"bench" => Html.div("suite-lenses", [
								BenchSuiteView.view(document, path, token, cells.active, cells.secondary, cells.focus),
								ProbeView.bench(token, target_header.map(|r| Decode.uint(r, "target_id")), |_| [cells.refresh.update(|n| n + 1)]),
							])
							"fuzz" => FuzzView.view(document, token, cells.active)
							"model" => ModelView.view(document, cells.active, cells.secondary)
							"solve" => SolveView.view(document, cells.active, cells.secondary)
							_ => ProfileView.view(document, token, location.map(Route.probe_id), cells.active, cells.secondary, cells.focus)
						}
						Html.div("suite-document", [
							Engine.when(target_header.map(|r| !r.is_empty()), || SuiteApp.header(target_header), || Engine.text("")),
							detail,
							SuiteApp.notes(document.map(|d| Decode.rows(d, "notes")), target_header),
						])
					})
				}
			})),
		])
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
