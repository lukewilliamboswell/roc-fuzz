import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Live
import Route

ProbeView := [].{
	Mode : [Bench, Profile]
	Post : [Idle, Send(Str, Str)]
	State : { data : Decode.Slice, refresh : U64, sizes : Str, serial : U64, post : ProbeView.Post, submitting : Bool, message : Str }

	blank : ProbeView.State
	blank = { data: [], refresh: 0, sizes: "", serial: 0, post: Idle, submitting: False, message: "" }

	bench : Signal(ctx, Str), Signal(ctx, U64), Signal(ctx, Bool), ({} -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	bench = |token, id, is_scenario, refreshed| ProbeView.view(Bench, token, id, is_scenario, Engine.const([]), Engine.const(0), refreshed)

	profile : Signal(ctx, Str), Signal(ctx, U64), Signal(ctx, List(U64)), Signal(ctx, U64) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	profile = |token, id, witnesses, selected| ProbeView.view(Profile, token, id, Engine.const(False), witnesses, selected, |_| [])

	enabled : Decode.Slice -> Bool
	enabled = |data| Decode.uint(Decode.first(data, "live"), "enabled") == 1

	busy : Decode.Slice -> Bool
	busy = |data| Decode.uint(Decode.first(data, "live"), "busy") == 1

	pending : Decode.Row -> Bool
	pending = |r| ["pending", "queued", "running", "cancelling"].contains(Decode.text(r, "status"))

	completed : Decode.Row -> Bool
	completed = |r| ["completed", "done", "verified", "passed", "succeeded", "failed", "cancelled", "error"].contains(Decode.text(r, "status"))

	changed : Decode.Slice, Decode.Slice -> Bool
	changed = |old, current| {
		seen = Decode.rows(old, "probes")
		Decode.rows(current, "probes").any(|p| ProbeView.completed(p) and !seen.any(|q|
			Decode.text(q, "probe_id") == Decode.text(p, "probe_id") and Decode.text(q, "status") == Decode.text(p, "status")
		))
	}

	view : ProbeView.Mode, Signal(ctx, Str), Signal(ctx, U64), Signal(ctx, Bool), Signal(ctx, List(U64)), Signal(ctx, U64), ({} -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |mode, token, target, is_scenario, witnesses, selected, refreshed| Engine.state(ProbeView.blank, |state| {
		control = state.signal()
		api_token = token.lift()
		id = target.lift()
		query = { token: api_token, target: id, revision: control.map(|s| s.refresh) }.Engine.Signal
		post = { token: api_token, post: control.map(|s| s.post), serial: control.map(|s| s.serial) }.Engine.Signal
		records = control.map(|s| Decode.rows(s.data, "probes"))
		current = { id, witnesses: witnesses.lift(), is_scenario: is_scenario.lift() }.Engine.Signal
		Html.div("", [
			Engine.keep_current(
				query,
				|r| if r.target == 0 { [] } else { [Api.get(r.token, "/api/probes?target=${r.target.to_str()}")] },
				Engine.react_by(control, |held, _, answer| {
					data = ProbeView.decoded(answer)
					if held.refresh > 0 and ProbeView.changed(held.data, data) { refreshed({}) } else { [] }
				}).also(state.on_result(|held, _, result| { ..held, data: ProbeView.decoded(result) })),
			),
			Engine.keep_current(
				post,
				|r| match r.post {
					Idle => []
					Send(url, body) => [Api.post_json(r.token, url, body)]
				},
				state.on_result(|held, _, result| {
					message = match Api.answer(result) { Ok(_) => "Measurement request accepted.", Err(why) => why }
					{ ..held, submitting: False, message, refresh: held.refresh + 1, post: Idle }
				}),
			),
			Engine.when(control.map(|s| ProbeView.enabled(s.data)), || Engine.watch(Engine.const({}), |_| [Engine.interval(1000)], state.on_result(|held, _, _| {
				if ProbeView.busy(held.data) or Decode.rows(held.data, "probes").any(ProbeView.pending) { { ..held, refresh: held.refresh + 1 } } else { held }
			})), || Engine.text("")),
			Engine.when(control.map(|s| ProbeView.enabled(s.data) or !Decode.rows(s.data, "probes").is_empty()), || Html.section("Supplemental measurements", "suite-panel", [
				Html.h3("Supplemental measurements", ""),
				Engine.when(control.map(|s| ProbeView.enabled(s.data)), || ProbeView.form(mode, current, state), || Engine.text("")),
				Html.p_s(control.map(|s| s.message), [Engine.class("muted"), Engine.test_id("probe-message")]),
				Engine.when(selected.lift().map(|probe| mode == Profile and probe > 0), || Engine.element("a", [Engine.attr_s("href", api_token.map2(id, |key, n| Route.link(Profile(n), key)))], [Engine.text("Show original profile")]), || Engine.text("")),
				Engine.each(records, |r| Decode.text(r, "probe_id"), |r| {
					info = r.field(|row| row)
					href = { token: api_token.lift_row(), row: info }.Engine.Signal.map(|entry| Route.profile_probe(Decode.uint(entry.row, "target_id"), Decode.uint(entry.row, "probe_id"), entry.token))
					live = control.lift_row().map(|s| ProbeView.enabled(s.data))
					Html.div("toolbar", [
						Html.span_s(info.map(|row| "Measurement ${Decode.text(row, "probe_id")} · ${Decode.text(row, "status")}"), [Engine.class("mono")]),
						Html.span_s(info.map(|row| Decode.text(row, "summary")), [Engine.class("muted")]),
						Engine.when(info.map2(live, |row, attached| attached and ProbeView.pending(row)), ||
							Html.button("Cancel", [], state.lift_row().update_by(info, |held, row| ProbeView.send(held, "/api/bench/cancel", "{\"id\":${Decode.uint(row, "probe_id").to_str()}}"))),
							|| Engine.text(""),
						),
						Engine.when(
							info.map2(selected.lift().lift_row(), |row, shown| mode == Profile and ["completed", "done", "verified", "passed", "succeeded"].contains(Decode.text(row, "status")) and Decode.uint(row, "probe_id") != shown),
							|| Engine.element("a", [Engine.attr_s("href", href)], [Engine.text("Open profile")]),
							|| Engine.text(""),
						),
					])
				}),
			]), || Engine.text("")),
		])
	})

	decoded : Try(Engine.Response, Engine.HttpFailure) -> Decode.Slice
	decoded = |answer| match Api.answer(answer) {
		Ok(body) => Decode.slice(body) ?? []
		Err(_) => []
	}

	send : ProbeView.State, Str, Str -> ProbeView.State
	send = |state, url, body| { ..state, post: Send(url, body), serial: state.serial + 1, submitting: True, message: "Sending measurement request…" }

	form : ProbeView.Mode, Signal(ctx, { id : U64, witnesses : List(U64), is_scenario : Bool }), Engine.State(ctx, ProbeView.State) -> Elem(ctx)
	form = |mode, current, state| {
		signal = state.signal()
		disabled = signal.map2(current, |s, r| s.submitting or ProbeView.busy(s.data) or (mode == Profile and r.witnesses.is_empty()))
		btn_label = current.map(|r| if mode == Bench {
			if r.is_scenario { "Re-measure scenario" } else { "Measure workload" }
		} else if r.witnesses.is_empty() {
			"Re-profile selected inputs"
		} else {
			"Re-profile ${r.witnesses.len().to_str()} selected ${if r.witnesses.len() == 1 { "input" } else { "inputs" }}"
		})
		Html.div("toolbar", [
			Engine.when(current.map(|r| mode == Bench and !r.is_scenario), || Html.text_input(Engine.const("Benchmark sizes"), Text, signal.map(|s| s.sizes), [Engine.attr("placeholder", "Use declared sizes")], state.set_value(|s, sizes| { ..s, sizes })), || Engine.text("")),
			Html.action_button(
				btn_label,
				disabled,
				[Engine.test_id("probe-submit")],
				state.update_by(current, |s, r| {
					t = r.id.to_str()
					if mode == Profile {
						ids = Str.join_with(r.witnesses.map(|n| n.to_str()), ",")
						ProbeView.send(s, "/api/profile", "{\"target_id\":${t},\"witness_ids\":[${ids}]}")
					} else if r.is_scenario or s.sizes.trim().is_empty() {
						ProbeView.send(s, "/api/bench/runs", "{\"target_id\":${t}}")
					} else {
						match Live.parse_sizes(s.sizes) {
							Ok(values) => ProbeView.send(s, "/api/bench/runs", "{\"target_id\":${t},\"sizes\":[${Live.sizes_text(values)}]}"),
							Err(why) => { ..s, message: why },
						}
					}
				}),
			),
		])
	}
}
