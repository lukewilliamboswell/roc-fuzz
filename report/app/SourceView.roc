import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Fmt

SourceView := [].{
	view : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, List(Decode.Row)), Signal(ctx, U64) -> Elem(ctx)
	view = |token, source, metrics, line| Engine.when(source.map(|id| !id.is_empty()), || Engine.remount_on(source, || {
		url = source.map(|id| "/api/source/${id}")
		Api.slice(token, url, |data| {
			file = data.map(|d| Decode.first(d, "source"))
			lines = file.map(|r| Decode.text(r, "content").split_on("\n"))
			samples = metrics.lift().map2(source.lift(), |rs, id| rs.keep_if(|r| Decode.text(r, "source_id") == id))
			Html.section("Source", "suite-panel", [
				Html.h3("Source", ""),
				Html.p_s(file.map(|r| Decode.text(r, "path")), [Engine.class("mono")]),
				Engine.when(file.map(|r| Decode.text(r, "mtime_mismatch") == "1"), || Html.p("The source differed from the file used to build the executable.", "banner warn"), || Engine.text("")),
				SourceView.gutters(lines, samples, line.lift()),
			])
		})
	}), || Engine.text(""))

	gutters : Signal(ctx, List(Str)), Signal(ctx, List(Decode.Row)), Signal(ctx, U64) -> Elem(ctx)
	gutters = |lines, samples, focus| Engine.state({ page: 0.U64, jump: 0.U64 }, |state| {
		source = lines.lift()
		count = source.map(|rs| (rs.len() + 99) // 100)
		rows = source.map2(state.signal(), |rs, s| rs.sublist({ start: 100 * s.page, len: 100 }).map_with_index(|code, i| { code, line: s.page * 100 + i + 1 }))
		hot = samples.lift().map(|rs| {
			stats = rs.fold({ peak_cpu: 0.F64, peak_alloc: 0.F64, total_cpu: 0.F64, total_alloc: 0.F64, covered: 0.U64, measured: 0.U64, hot_line: 0.U64, miss_line: 0.U64 }, |acc, r| {
				ln = Decode.uint(r, "line")
				cpu = Decode.number(r, "cpu_samples") ?? 0
				alloc = Decode.number(r, "alloc_bytes") ?? 0
				hits_txt = Decode.text(r, "hits")
				is_cov = !hits_txt.is_empty() and hits_txt != "0"
				is_meas = !hits_txt.is_empty()
				{
					peak_cpu: acc.peak_cpu.max(cpu),
					peak_alloc: acc.peak_alloc.max(alloc),
					total_cpu: acc.total_cpu + cpu,
					total_alloc: acc.total_alloc + alloc,
					covered: acc.covered + if is_cov { 1 } else { 0 },
					measured: acc.measured + if is_meas { 1 } else { 0 },
					hot_line: if cpu > acc.peak_cpu { ln } else { acc.hot_line },
					miss_line: if acc.miss_line == 0 and hits_txt == "0" { ln } else { acc.miss_line },
				}
			})
			{ rs, stats }
		})
		active_line = focus.lift().map2(state.signal(), |f, s| if s.jump > 0 { s.jump } else { f })
		Html.div("suite-lenses", [
			Engine.watch(focus.lift(), |_| [Engine.again({})], state.on_result(|s, line, _| if line == 0 { s } else { { page: (line - 1) // 100, jump: 0 } })),
			Html.div("toolbar", [
				Html.p_s(hot.map(|h| {
					st = h.stats
					cov = if st.measured > 0 { "${Fmt.pct(st.covered, st.measured)} of measured lines covered (${st.covered.to_str()}/${st.measured.to_str()})" } else { "" }
					cpu = if st.total_cpu > 0 { "${Fmt.compact(st.total_cpu)} CPU samples" } else { "" }
					alloc = if st.total_alloc > 0 { "${Fmt.unit(st.total_alloc, "bytes")} allocated" } else { "" }
					summary = Str.join_with([cov, cpu, alloc].drop_if(Str.is_empty), " · ")
					if summary.is_empty() { "Coverage hits, CPU samples, and allocation bytes appear beside each measured line." } else { summary }
				}), [Engine.class("muted")]),
				Engine.when(hot.map(|h| h.stats.hot_line > 0), || Html.button("Hottest CPU line", [], state.update_by(hot, |_, h| { page: (h.stats.hot_line - 1) // 100, jump: h.stats.hot_line })), || Engine.text("")),
				Engine.when(hot.map(|h| h.stats.miss_line > 0), || Html.button("First uncovered line", [], state.update_by(hot, |_, h| { page: (h.stats.miss_line - 1) // 100, jump: h.stats.miss_line })), || Engine.text("")),
			]),
			Html.div("suite-source", [
				Html.div("suite-source-row suite-source-head", [
					Html.span_s(Engine.const("Line"), [Engine.class("suite-line-number")]),
					Html.span_s(Engine.const("Hits"), []),
					Html.span_s(Engine.const("CPU"), []),
					Html.span_s(Engine.const("Alloc"), []),
					Html.span_s(Engine.const("Source"), []),
				]),
				Engine.each(rows, |r| r.line.to_str(), |r| {
					line = r.field(|x| x.line)
					heat = hot.lift_row().map2(line, |table, n| {
						m = table.rs.find_first(|entry| Decode.uint(entry, "line") == n) ?? []
						hits_raw = Decode.text(m, "hits")
						hits = match Decode.number(m, "hits") { Ok(v) => if v == 0 { "0" } else { "${Fmt.compact(v)}×" }, Err(_) => hits_raw }
						cpu = match Decode.number(m, "cpu_samples") { Ok(v) => if v > 0 { Fmt.compact(v) } else { "" }, Err(_) => "" }
						bytes = match Decode.number(m, "alloc_bytes") { Ok(v) => if v > 0 { Fmt.unit(v, "bytes") } else { "" }, Err(_) => "" }
						cpu_h = if table.stats.peak_cpu > 0 { (Decode.number(m, "cpu_samples") ?? 0) / table.stats.peak_cpu } else { 0 }
						alloc_h = if table.stats.peak_alloc > 0 { (Decode.number(m, "alloc_bytes") ?? 0) / table.stats.peak_alloc } else { 0 }
						{ hits_raw, hits, cpu, bytes, cpu_h, alloc_h }
					})
					Html.div_attrs([Engine.class_s(line.map2(active_line.lift_row(), |n, focus_| if n == focus_ { "suite-source-row suite-source-focus" } else { "suite-source-row" }))], [
						Html.span_s(line.map(|n| n.to_str()), [Engine.class("suite-line-number")]),
						Html.span_s(heat.map(|m| m.hits), [Engine.class_s(heat.map(|m| if m.hits_raw == "0" { "suite-miss" } else if m.hits_raw.is_empty() { "" } else { "suite-hit" })), Engine.attr("title", "Coverage hits")]),
						Html.span_s(heat.map(|m| m.cpu), [Engine.attr("title", "CPU samples"), Engine.attr_s("style", heat.map(|m| "background:color-mix(in srgb, var(--warn-bg) ${Fmt.fixed(m.cpu_h.min(1) * 100, 1)}%, transparent)"))]),
						Html.span_s(heat.map(|m| m.bytes), [Engine.attr("title", "Allocation bytes"), Engine.attr_s("style", heat.map(|m| "background:color-mix(in srgb, var(--c0) ${Fmt.fixed(m.alloc_h.min(1) * 28, 1)}%, transparent)"))]),
						Engine.element("code", [], [Engine.text_s(r.field(|x| x.code))]),
					])
				}),
			]),
			Engine.when(count.map(|n| n > 1), || Html.div("toolbar", [
				Html.action_button(Engine.const("Previous lines"), state.signal().map(|s| s.page == 0), [], state.update(|s| { ..s, page: if s.page == 0 { 0 } else { s.page - 1 } })),
				Html.p_s(state.signal().map2(count, |s, n| "Page ${(s.page + 1).to_str()} of ${n.to_str()}"), [Engine.class("muted")]),
				Html.action_button(Engine.const("Next lines"), state.signal().map2(count, |s, n| s.page + 1 >= n), [], state.update_by(count, |s, n| { ..s, page: if s.page + 1 < n { s.page + 1 } else { s.page } })),
			]), || Engine.text("")),
		])
	})
}
