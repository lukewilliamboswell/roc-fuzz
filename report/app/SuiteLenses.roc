import pf.Engine exposing [Elem, Signal]
import pf.Html

SuiteLenses := [].{
	bar : List(Str), Signal(ctx, Str), Engine.State(ctx, Str), List(Elem(ctx)) -> Elem(ctx)
	bar = |names, shown, lens, controls| Html.div("bench-lens-bar", [
		Html.div("tabs", names.map(|name| Html.button(name, [
			Engine.class_s(shown.map(|current| if current == name { "tab active" } else { "tab" })),
			Engine.attr_s("aria-pressed", shown.map(|current| if current == name { "true" } else { "false" })),
		], lens.update(|_| name)))),
		Html.div("suite-lens-context", controls),
	])
}
