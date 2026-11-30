import pf.Engine exposing [Elem, Signal]
import pf.Html
import Decode
import Live

Api := [].{
	Load : [Waiting, Failed(Str), Loaded(Decode.Slice)]

	get : Str, Str -> Engine.Ask(Engine.Response, Engine.HttpFailure)
	get = |token, url| Engine.http({ url, headers: [(Live.token_header, token)], cache: NoStore })

	post_sql : Str, Str -> Engine.Ask(Engine.Response, Engine.HttpFailure)
	post_sql = |token, query| Engine.http({ url: "/api/sql", method: "POST", headers: [("content-type", "text/plain; charset=utf-8"), (Live.token_header, token)], body: query, cache: NoStore })

	post_json : Str, Str, Str -> Engine.Ask(Engine.Response, Engine.HttpFailure)
	post_json = |token, url, body| Engine.http({ url, method: "POST", headers: [("content-type", "application/json"), (Live.token_header, token)], body, cache: NoStore })

	answer : Try(Engine.Response, Engine.HttpFailure) -> Try(Str, Str)
	answer = |result| match result {
		Ok(response) => if response.status >= 200 and response.status < 300 {
			Ok(response.body)
		} else if response.status == 401 {
			Err("Open the full report URL printed by the target to load its data.")
		} else {
			message = Decode.error_message(response.body)
			Err(if message.is_empty() { "The server answered HTTP ${response.status.to_str()}." } else { message })
		}
		Err(Network(_)) => Err("Could not reach the report server.")
		Err(Timeout) => Err("The report request timed out.")
		Err(Refused) => Err("The browser refused the report request.")
	}

	loaded : Try(Engine.Response, Engine.HttpFailure) -> Api.Load
	loaded = |result| match Api.answer(result).map_ok(Decode.slice) {
		Ok(Ok(data)) => Loaded(data)
		Ok(Err(why)) => Failed(why)
		Err(why) => Failed(why)
	}

	contents : Api.Load -> Decode.Slice
	contents = |state| match state { Loaded(data) => data, _ => [] }

	## Watch a nested slice only while it has an active URL. A saved run's
	## source or sample set is read when its inspector is opened.
	slice : Signal(ctx, Str), Signal(ctx, Str), (Signal(Engine.In(ctx, Api.Load), Decode.Slice) -> Elem(Engine.In(ctx, Api.Load))) -> Elem(ctx)
	slice = |token, url, view| Engine.state(Waiting, |state| {
		request = url.lift().map2(token.lift(), |u, t| (u, t))
		Html.div("", [
			Engine.keep_current(request, |(u, t)| if u.is_empty() { [] } else { [Api.get(t, u)] }, state.on_result(|_, _, result| Api.loaded(result))),
			Api.display(state.signal(), view),
		])
	})

	display : Signal(ctx, Api.Load), (Signal(ctx, Decode.Slice) -> Elem(ctx)) -> Elem(ctx)
	display = |state, view| Engine.switch(
		state.map(|s| match s { Waiting => "loading", Failed(_) => "error", Loaded(_) => "ready" }),
		["loading", "error", "ready"],
		|status| if status == "ready" {
			view(state.map(Api.contents))
		} else if status == "error" {
			Html.p_s(state.map(|s| match s { Failed(why) => why, _ => "" }), [Engine.class("status error")])
		} else {
			Html.p("Loading report data…", "muted")
		},
	)
}
