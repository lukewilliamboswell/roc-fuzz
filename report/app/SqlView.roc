import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import ReportTable

SqlView := [].{
	views = ["v_suite_overview", "v_bench_run_health", "v_bench_case_summary", "v_fuzz_goal_gaps", "v_solve_pressure"]

	view : Signal(ctx, Str) -> Elem(ctx)
	view = |token| Engine.state({ query: "SELECT * FROM v_suite_overview", execute: "", serial: 0.U64, result: Idle }, |panel| {
		state = panel.signal()
		posted = state.map(|s| (s.serial, s.execute)).map2(token.lift(), |(serial, query), key| (serial, query, key))
		Html.div("suite-panel", [
			Html.h2("Query recorded data (SQL)", ""),
			Html.p("Read from the current suite database. Each query returns up to 5,000 rows.", "muted"),
			Html.div("toolbar", SqlView.views.map(|name| Html.button(name, [Engine.class("mono small")], panel.update(|s| { ..s, query: "SELECT * FROM ${name}" })))),
			Html.textarea(Engine.const("SQL query"), state.map(|s| s.query), [Engine.test_id("suite-sql-text"), Engine.class("suite-sql")], panel.set_value(|s, text| { ..s, query: text })),
			Html.button("Run query", [Engine.test_id("suite-sql-run")], panel.update(|s| { ..s, execute: s.query, serial: s.serial + 1, result: Running })),
			Engine.keep_current(
				posted,
				|(serial, query, key)| if serial == 0 { [] } else { [Api.post_sql(key, query)] },
				panel.on_result(|s, _, answer_| {
					result = match Api.answer(answer_).map_ok(Decode.sql) {
						Ok(Ok(data)) => Done(data)
						Ok(Err(why)) => Failed(why)
						Err(why) => Failed(why)
					}
					{ ..s, result }
				}),
			),
			Engine.switch(state.map(|s| match s.result { Idle => "idle", Running => "running", Failed(_) => "error", Done(_) => "done" }), ["idle", "running", "error", "done"], |mode| {
				if mode == "done" {
					rows = state.map(|s| match s.result { Done(d) => d, _ => { columns: [], rows: [], elapsed_ms: 0, truncated: False } })
					Html.div("", [
						Html.p_s(rows.map(|d| "${d.rows.len().to_str()} rows · ${d.elapsed_ms.to_str()} ms${if d.truncated { " · results truncated" } else { "" }}"), [Engine.class("muted")]),
						ReportTable.dynamic(rows.map(|d| d.columns), rows.map(|d| d.rows)),
					])
				} else if mode == "error" {
					Html.p_s(state.map(|s| match s.result { Failed(why) => why, _ => "" }), [Engine.class("status error")])
				} else if mode == "running" {
					Html.p("Running query…", "muted")
				} else {
					Engine.text("")
				}
			}),
		])
	})
}
