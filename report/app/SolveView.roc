import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import Fmt
import SliceUi
import ReportTable

SolveView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, active, active_solution| {
		claims = data.map(|d| Decode.rows(d, "claims"))
		claim = SliceUi.selected(claims, "claim_id", active)
		all_vars = SliceUi.selected_rows(data, claim, "variables", "claim_id")
		solutions = all_vars.map(|rs| rs.fold([], |out, row| {
			id = Decode.text(row, "solution_index")
			if out.any(|d| Decode.text(d, "solution_index") == id) { out } else { out.append([("solution_index", id), ("label", "Solution ${(Decode.uint(row, "solution_index") + 1).to_str()}")]) }
		}))
		solution = SliceUi.selected(solutions, "solution_index", active_solution)
		vars = all_vars.map2(solution, |rs, selected| rs.keep_if(|r| Decode.text(r, "solution_index") == Decode.text(selected, "solution_index")))
		formulas = SliceUi.selected_rows(data, claim, "eval_nodes", "claim_id")
		ops = SliceUi.selected_rows(data, claim, "blast_ops", "claim_id")
		Html.div("suite-lenses", [
			Engine.when(claims.map(|rs| rs.len() > 1), || Html.div("suite-panel", [
				SliceUi.plot({ uid: "solve-portfolio", title: "Proof portfolio", x: "clauses", y: "conflicts", x_label: "Clauses", y_label: "Conflicts", id: "claim_id", label: "name", style: Dots, scale: Log10 }, claims, |id| [active.set(id)]),
				SliceUi.pick(claims, "claim_id", "name", "Claim", active),
			]), || Engine.text("")),
			Engine.when(claim.map(|c| !Decode.text(c, "verdict").is_empty()), || Html.div("suite-panel", [
				Html.h2_s(claim.map(|c| "${Decode.text(c, "name")} · ${Decode.text(c, "verdict")}"), [Engine.test_id("solve-verdict")]),
				Html.p_s(claim.map(SolveView.verdict), [Engine.class("banner info")]),
				Html.p_s(claim.map(|c| Decode.text(c, "error_message")), [Engine.class("muted")]),
				Html.unsafe_html("div", [], claim.map(SolveView.budget)),
				SliceUi.detail("Solver effort", claim, [
					SolveView.col("clauses", "Clauses"), SolveView.col("input_bits", "Input bits"), SolveView.col("solver_variables", "Solver variables"), SolveView.col("decisions", "Decisions"),
					SolveView.col("propagations", "Propagations"), SolveView.col("restarts", "Restarts"), SolveView.col("wall_ns", "Wall time (ns)"),
				]),
			]), || Html.p("No claim result recorded.", "muted")),
			Engine.when(vars.map(|rs| !rs.is_empty()), || Html.section("Concrete assignment", "suite-panel", [
				Html.h3("Concrete assignment", ""),
				Engine.when(solutions.map(|items| items.len() > 1), || SliceUi.pick(solutions, "solution_index", "label", "Solution", active_solution), || Engine.text("")),
				Engine.each(vars, |r| Decode.text(r, "var_order"), |r| {
					row = r.field(|v| v)
					Html.div("suite-bit-row", [
						Html.p_s(row.map(SolveView.variable_label), [Engine.class("mono suite-variable")]),
						Html.unsafe_html("div", [], row.map(SolveView.bit_tape)),
					])
				}),
			]), || Engine.text("")),
			Engine.when(formulas.map(|ns| !ns.is_empty()), || Html.section("Concrete expression", "suite-panel", [
				Html.h3("Concrete expression", ""),
				Html.unsafe_html("div", [], formulas.map(SolveView.tree)),
			]), || Engine.text("")),
			Engine.when(ops.map(|rs| !rs.is_empty()), || ReportTable.named("Bit-blast clause costs", [SolveView.col("op_name", "Operator"), SolveView.col("width_bits", "Width"), SolveView.col("op_count", "Uses"), SolveView.col("clauses_added", "Clauses")], ops), || Engine.text("")),
		])
	}

	verdict : Decode.Row -> Str
	verdict = |r| match Decode.text(r, "verdict") {
		"Proved" => "The solver found no counterexample in the declared input range."
		"None" => "No solution exists in the declared range."
		"Refuted" => "This assignment makes the claim false."
		"Crashes" => "This assignment makes the claim undefined."
		"GaveUp" => "The solver stopped at its conflict budget. The claim remains unresolved."
		"Disagreement" => "The concrete evaluator rejected the solver’s model. Treat this result as a tool defect."
		"Problem" => "The solver could not construct this query."
		_ => "The solver found a concrete assignment."
	}

	budget : Decode.Row -> Str
	budget = |r| {
		limit = Decode.uint(r, "conflict_budget")
		actual = Decode.uint(r, "conflicts")
		if limit == 0 { return "" }
		ratio = actual.to_f64() / limit.to_f64()
		fill = if ratio >= 1 { "var(--bad)" } else if ratio >= 0.75 { "var(--warnc)" } else { "var(--c0)" }
		caption = "${Fmt.grouped(actual)} / ${Fmt.grouped(limit)} conflicts (${Fmt.fixed(ratio * 100, 1)}%)"
		warning = if ratio >= 0.75 and ratio < 1 and Decode.text(r, "verdict") == "Proved" { "<p class=\"banner warn\">This proof is close to its conflict budget.</p>" } else { "" }
		"<svg viewBox=\"0 0 400 38\" class=\"suite-meter\" role=\"img\" aria-label=\"${caption}\"><text x=\"0\" y=\"12\" fill=\"var(--ink)\">${caption}</text><rect x=\"0\" y=\"21\" width=\"400\" height=\"12\" fill=\"var(--line)\"/><rect x=\"0\" y=\"21\" width=\"${Fmt.fixed(ratio.min(1) * 400, 1)}\" height=\"12\" fill=\"${fill}\"/><line x1=\"300\" x2=\"300\" y1=\"19\" y2=\"35\" stroke=\"var(--ink)\" stroke-dasharray=\"2 2\"/></svg>${warning}"
	}

	hex : U64, U64 -> Str
	hex = |n, width| {
		digits = "0123456789abcdef".to_utf8()
		count = (width + 3) // 4
		var $value = n
		var $bytes = []
		var $i = 0
		while $i < count {
			$bytes = $bytes.prepend(digits.get($value % 16) ?? '0')
			$value = $value // 16
			$i = $i + 1
		}
		"0x${Str.from_utf8_lossy($bytes)}"
	}

	variable_label : Decode.Row -> Str
	variable_label = |r| {
		name = Decode.text(r, "name")
		width = Decode.uint(r, "width_bits").min(64)
		u = Decode.text(r, "value_u64")
		signed = Decode.text(r, "signed_i64")
		tag = Decode.text(r, "boundary_tag")
		boundary = if tag.is_empty() { "" } else { " · ${tag}" }
		range_lo = Decode.text(r, "range_lo")
		range_hi = Decode.text(r, "range_hi")
		range_ = if range_lo.is_empty() or range_hi.is_empty() { "" } else { " · range ${range_lo}…${range_hi}" }
		if Decode.text(r, "sort") == "flag" {
			"${name} · Bool · ${if u == "1" { "True" } else { "False" }}"
		} else {
			"${name} · ${width.to_str()} bits${range_} · unsigned ${u} · signed ${signed} · ${SolveView.hex(U64.from_str(u) ?? 0, width)}${boundary}"
		}
	}

	bit_tape : Decode.Row -> Str
	bit_tape = |r| {
		n = Decode.uint(r, "value_u64")
		width = Decode.uint(r, "width_bits").min(64)
		if width == 0 or Decode.text(r, "value_u64").is_empty() { return "" }
		compare = Decode.text(r, "near_proposal_u64")
		proposal = U64.from_str(compare) ?? 0
		range_max = U64.from_str(Decode.text(r, "range_hi")) ?? U64.highest
		var $i = 0
		var $value = n
		var $other = proposal
		var $max = range_max
		var $rects = []
		while $i < width {
			set = $value % 2 == 1
			diff = !compare.is_empty() and $other % 2 != $value % 2
			ord = width - $i - 1
			x = ord * 12 + ord // 4 * 4
			text = if set { "1" } else { "0" }
			kind = if diff { " stroke=\"var(--warnc)\" stroke-width=\"2\"" } else if ord == 0 and set { " stroke=\"var(--bad)\" stroke-width=\"2\"" } else { "" }
			fill = if $max == 0 { "var(--line)" } else if set { "var(--info-bg)" } else { "var(--panel)" }
			hatch = if $max == 0 { "<path fill=\"none\" stroke=\"var(--muted)\" stroke-width=\"0.5\" d=\"M ${x.to_str()} 17 l 10 -13\"/>" } else { "" }
			$rects = $rects.append("<rect x=\"${x.to_str()}\" y=\"3\" width=\"11\" height=\"16\" fill=\"${fill}\"${kind}/>${hatch}<text x=\"${(x + 5).to_str()}\" y=\"15\" text-anchor=\"middle\" fill=\"var(--ink)\"><title>b${$i.to_str()}</title>${text}</text>")
			$value = $value // 2
			$other = $other // 2
			$max = $max // 2
			$i = $i + 1
		}
		"<svg class=\"suite-tape\" viewBox=\"0 0 ${(width * 13).to_str()} 24\" role=\"img\" aria-label=\"${width.to_str()}-bit value\">${Str.join_with($rects, "")}</svg>"
	}

	tree : List(Decode.Row) -> Str
	tree = |nodes| {
		# The database may contain a DAG or an incomplete evaluation. Keep
		# the stored parent links visible even if the evaluator stopped early.
		rows = nodes.map(|r| {
			id = Decode.text(r, "node_id")
			parent = Decode.text(r, "parent_node_id")
			context = if parent.is_empty() { "" } else { "<span class=\"muted\">↳ ${Fmt.xml(parent)}</span> " }
			fault = if Decode.text(r, "is_fault_origin") == "1" { " · Fault origin" } else { "" }
			status = if Decode.text(r, "defined") == "0" { "Undefined" } else if Decode.text(r, "claim_holds") == "1" { "True" } else if Decode.text(r, "claim_holds") == "0" { "False" } else { Decode.text(r, "value_u64") }
			"<li>${context}<code>${Fmt.xml(id)}</code> ${Fmt.xml(Decode.text(r, "label"))} <strong>${Fmt.xml(status)}${fault}</strong></li>"
		})
		"<ol class=\"suite-expression\">${Str.join_with(rows, "")}</ol>"
	}

	expect SolveView.hex(0, 32) == "0x00000000"
	expect SolveView.hex(18446744073709551615, 64) == "0xffffffffffffffff"
}
