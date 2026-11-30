import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode

ReportTable := [].{
	Column : { key : Str, label : Str }

	column : Str, Str -> ReportTable.Column
	column = |key, label| { key, label }

	## Page over the filtered rows. Any change in the source clamps the page
	## before taking its window, including the end of a live run.
	view : List(Str), Signal(ctx, List(List(Str))) -> Elem(ctx)
	view = |headings, items| ReportTable.dynamic(Engine.const(headings), items)

	dynamic : Signal(ctx, List(Str)), Signal(ctx, List(List(Str))) -> Elem(ctx)
	dynamic = |headings, items| Engine.state(0.U64, |page| {
		all = items.lift()
		window = all.map2(page.signal(), |rs, i| {
			last = if rs.is_empty() { 0 } else { (rs.len() - 1) // 30 }
			valid = i.min(last)
			{ display: rs.sublist({ start: valid * 30, len: 30 }), index: valid, total: last + 1 }
		})
		Html.div("suite-table-wrap", [
			Engine.element("table", [Engine.class("suite-table")], [
				Engine.element("thead", [], [
					Engine.element("tr", [], [
						Engine.each(
							headings.lift().map(|hs| hs.map_with_index(|label, i| { label, id: i.to_str() })),
							|h| h.id,
							|h| Engine.element("th", [Engine.attr("scope", "col")], [Engine.text_s(h.field(|v| v.label))]),
						),
					]),
				]),
				Engine.element("tbody", [], [
					Engine.each(
						window.map(|w| w.display.map_with_index(|cells, i| { cells, id: i.to_str() })),
						|e| e.id,
						|entry| Engine.element("tr", [], [
							Engine.each(
								entry.field(|e| e.cells.map_with_index(|content, i| { content, id: i.to_str() })),
								|cell| cell.id,
								|cell| Engine.element("td", [], [Engine.text_s(cell.field(|c| if c.content.is_empty() { "—" } else { c.content }))]),
							),
						]),
					),
				]),
			]),
			Engine.when(all.map(|rs| rs.is_empty()), || Html.p("No measurements recorded.", "muted"), || Engine.text("")),
			Engine.when(window.map(|w| w.total > 1), || Html.div("toolbar", [
				Html.action_button(Engine.const("Previous"), window.map(|w| w.index == 0), [], page.update_by(window, |_, w| if w.index == 0 { 0 } else { w.index - 1 })),
				Html.p_s(window.map(|w| "${(w.index + 1).to_str()} of ${w.total.to_str()}"), [Engine.class("muted")]),
				Html.action_button(Engine.const("Next"), window.map(|w| w.index + 1 >= w.total), [], page.update_by(window, |_, w| (w.index + 1).min(w.total - 1))),
			]), || Engine.text("")),
		])
	})

	named : Str, List(ReportTable.Column), Signal(ctx, List(Decode.Row)) -> Elem(ctx)
	named = |title, columns, items| Html.section(title, "suite-panel", [
		Html.h3(title, ""),
		ReportTable.view(columns.map(|c| c.label), items.map(|rs| rs.map(|r| columns.map(|c| Decode.text(r, c.key))))),
	])
}
