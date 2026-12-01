import pf.Engine exposing [Elem, Signal, File]
import pf.Html
import Api
import Decode
import Fmt
import Live
import ReportTable
import SliceUi

WitnessView := [].{
	view : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	view = |token, id| WitnessView.render(token, id, False)

	preview : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	preview = |token, id| WitnessView.render(token, id, True)

	render : Signal(ctx, Str), Signal(ctx, Str), Bool -> Elem(ctx)
	render = |token, id, compact| Engine.when(
		id.map(|n| !n.is_empty()),
		|| Engine.remount_on(id, || {
			url = id.map(|n| "/api/witness/${n}")
			Api.slice(token, url, |data| {
				row = data.map(|d| {
					r = Decode.first(d, "witness")
					size_txt = match Decode.number(r, "byte_len") { Ok(n) => Fmt.unit(n, "bytes"), Err(_) => Decode.text(r, "byte_len") }
					r.append(("size_fmt", size_txt))
				})
				details = SliceUi.detail("Saved input", row, [ReportTable.column("witness_id", "Witness"), ReportTable.column("size_fmt", "Size"), ReportTable.column("sha256", "SHA-256"), ReportTable.column("hex_preview", "First 256 bytes (hex)")])
				excerpt = Html.pre_s(row.map(|r| Decode.text(r, "shown_text")), [Engine.class("suite-source suite-witness-text")])
				save = WitnessView.download(token.lift(), id.lift())
				if compact {
					Html.div("suite-witness-preview", [
						excerpt,
						Engine.element("details", [], [
							Engine.element("summary", [], [Engine.text("Input bytes and download")]),
							details,
							save,
						]),
					])
				} else {
					Html.div("suite-panel", [details, excerpt, save])
				}
			})
		}),
		|| Engine.text(""),
	)

	Download : [Waiting, Failed, Ready(File)]

	download : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	download = |token, id| Engine.state({ serial: 0.U64, result: Waiting, saves: Engine.outbox({}) }, |state| {
		control = state.signal()
		request = { serial: control.map(|r| r.serial), token: token.lift(), id: id.lift() }.Engine.Signal
		Html.div("toolbar", [
			Engine.keep_current(request, |r| if r.serial == 0 {
				[]
			} else {
				[Engine.fetch({ url: "/api/witness/${r.id}/raw", headers: [(Live.token_header, r.token)] })]
			}, state.on_result(|held, _, answer| {
				result = match answer {
					Ok(r) => if r.status == 200 { Ready(r.body) } else { Failed }
					Err(_) => Failed
				}
				{ ..held, result }
			})),
			Engine.on_post(control.map(|r| r.saves), |(file, file_name)| [Engine.command(File.download(file, { name: Named(file_name) }))], Engine.ignore({})),
			Engine.switch(control.map(|r| match r.result { Waiting => "prepare", Failed => "retry", Ready(_) => "save" }), ["prepare", "retry", "save"], |mode|
				if mode == "save" {
					Html.button("Save raw input", [], state.update_by(id.lift(), |r, witness| match r.result {
						Ready(file) => { ..r, saves: r.saves.post((file, "witness-${witness}.bin")) }
						_ => r
					}))
				} else {
					Html.button(if mode == "retry" { "Retry raw input download" } else { "Prepare raw input download" }, [], state.update(|r| { ..r, serial: r.serial + 1 }))
				},
			),
		])
	})
}
