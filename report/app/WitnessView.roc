import pf.Engine exposing [Elem, Signal]
import pf.Html
import pf.Files
import pf.Clipboard
import Api
import Decode
import Live
import ReportTable
import SliceUi

WitnessView := [].{
	view : Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	view = |token, id| Engine.when(
		id.map(|n| !n.is_empty()),
		|| Engine.remount_on(id, || {
			url = id.map(|n| "/api/witness/${n}")
			Api.slice(token, url, |data| {
				row = data.map(|d| Decode.first(d, "witness"))
				Html.div("suite-panel", [
					SliceUi.detail("Saved input", row, [ReportTable.column("witness_id", "Witness"), ReportTable.column("byte_len", "Bytes"), ReportTable.column("sha256", "SHA-256"), ReportTable.column("hex_preview", "First 256 bytes (hex)")]),
					Html.pre_s(row.map(|r| Decode.text(r, "shown_text")), [Engine.class("suite-source")]),
				])
			})
		}),
		|| Engine.text(""),
	)
}
