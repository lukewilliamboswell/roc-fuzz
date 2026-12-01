import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import ReportTable

SqlView := [].{
	State : { query : Str, execute : Str, serial : U64, result : [Idle, Running, Failed(Str), Done(Decode.Sql)] }

	presets : List({ label : Str, sql : Str })
	presets = [
		{ label: "Suite overview", sql: "SELECT * FROM v_suite_overview" },
		{ label: "CPU speed & IPC health", sql: "SELECT * FROM v_bench_run_health LIMIT 100" },
		{ label: "Bench case summary", sql: "SELECT * FROM v_bench_case_summary" },
		{ label: "Missed fuzz goals", sql: "SELECT * FROM v_fuzz_goal_gaps" },
		{ label: "Solver effort", sql: "SELECT * FROM v_solve_pressure" },
		{ label: "List all tables", sql: "SELECT type, name FROM sqlite_schema WHERE type IN ('table', 'view') ORDER BY type, name" },
	]

	view : Signal(ctx, Str) -> Elem(ctx)
	view = |token| {
		initial : SqlView.State
		initial = { query: "SELECT * FROM v_suite_overview", execute: "", serial: 0.U64, result: Idle }
		Engine.state(initial, |panel| {
		state = panel.signal()
		posted = state.map(|s| (s.serial, s.execute)).map2(token.lift(), |(serial, query), key| (serial, query, key))
		Html.div("suite-panel", [
			Html.h2("Query recorded data (SQL)", ""),
			Html.p("Run read-only SELECT queries directly against this SQLite file (up to 5,000 rows, 2 s timeout). Click any starter query below to load and run it.", "muted"),
			Html.div("toolbar", SqlView.presets.map(|entry| Html.button(entry.label, [Engine.class("chip")], panel.update(|s| { query: entry.sql, execute: entry.sql, serial: s.serial + 1, result: Running })))),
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
}
