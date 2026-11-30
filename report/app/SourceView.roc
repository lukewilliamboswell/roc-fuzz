import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Fmt
import Stats

SourceView := [].{
	view : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	view = |token, source, metrics| Engine.when(source.map(|id| !id.is_empty()), || Engine.remount_on(source, || {
		url = source.map(|id| "/api/source/${id}")
		Api.slice(token, url, |data| {
			file = data.map(|d| Decode.first(d, "source"))
			lines = file.map(|r| Decode.text(r, "content").split_on("\n"))
			samples = metrics.lift().map2(source.lift(), |rs, id| rs.keep_if(|r| Decode.text(r, "source_id") == id))
			Html.section("Source", "suite-panel", [
				Html.h3("Source", ""),
				Html.p_s(file.map(|r| Decode.text(r, "path")), [Engine.class("mono")]),
				Engine.when(file.map(|r| Decode.text(r, "mtime_mismatch") == "1"), || Html.p("The source differed from the file used to build the executable.", "banner warn"), || Engine.text("")),
				SourceView.gutters(lines, samples),
			])
		})
	}), || Engine.text(""))

	gutters : Signal(ctx, List(Str)), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	gutters = |lines, samples| Engine.state(0.U64, |page| {
		source = lines.lift()
		count = source.map(|rs| (rs.len() + 99) // 100)
		rows = source.map2(page.signal(), |rs, index| rs.sublist({ start: 100 * index, len: 100 }).map_with_index(|code, i| { code, line: index * 100 + i + 1 }))
		hot = samples.lift().map(|rs| {
			peak = rs.fold(0.F64, |n, r| n.max((Decode.number(r, "cpu_samples") ?? 0)))
			{ rs, peak }
		})
		Html.div("", [
			Html.p("Coverage hits, CPU samples and allocation bytes appear beside each measured line.", "muted"),
			Html.div("suite-source", [
				Engine.each(rows, |r| r.line.to_str(), |r| {
					line = r.field(|x| x.line)
					heat = hot.lift_row().map2(line, |table, n| {
						m = table.rs.find_first(|entry| Decode.uint(entry, "line") == n) ?? []
						hits = Decode.text(m, "hits")
						cpu = Decode.text(m, "cpu_samples")
						bytes = Decode.text(m, "alloc_bytes")
						{ hits, cpu, bytes, heat: if table.peak > 0 { (Decode.number(m, "cpu_samples") ?? 0) / table.peak } else { 0 } }
					})
					Html.div("suite-source-row", [
						Html.span_s(line.map(|n| n.to_str()), [Engine.class("suite-line-number")]),
						Html.span_s(heat.map(|m| m.hits), [Engine.class_s(heat.map(|m| if m.hits == "0" { "suite-miss" } else if m.hits.is_empty() { "" } else { "suite-hit" })), Engine.attr("title", "Coverage hits")]),
						Html.span_s(heat.map(|m| m.cpu), [Engine.attr("title", "CPU samples"), Engine.attr_s("style", heat.map(|m| "background:color-mix(in srgb, var(--warn-bg) ${Fmt.fixed(m.heat * 100, 1)}%, transparent)"))]),
						Html.span_s(heat.map(|m| m.bytes), [Engine.attr("title", "Allocation bytes")]),
						Engine.element("code", [], [Engine.text_s(r.field(|x| x.code))]),
					])
				}),
			]),
			Engine.when(count.map(|n| n > 1), || Html.div("toolbar", [
				Html.action_button(Engine.const("Previous lines"), page.signal().map(|i| i == 0), [], page.update(|i| if i == 0 { 0 } else { i - 1 })),
				Html.p_s(page.signal().map2(count, |i, n| "${(i + 1).to_str()} of ${n.to_str()}"), [Engine.class("muted")]),
				Html.action_button(Engine.const("Next lines"), page.signal().map2(count, |i, n| i + 1 >= n), [], page.update_by(count, |i, n| if i + 1 < n { i + 1 } else { i })),
			]), || Engine.text("")),
		])
	})
}
