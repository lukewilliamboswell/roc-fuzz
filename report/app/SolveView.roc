import pf.Engine exposing [Elem, Signal]
import pf.Html
import pf.Clipboard
import Draw
import Chart
import Decode
import Fmt
import SliceUi
import SuiteLenses
import ReportTable

SolveView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, active, active_solution| {
		claims = data.map(|d| Decode.rows(d, "claims"))
		claim = SliceUi.selected(claims, "claim_id", active)
		all_vars = SliceUi.selected_rows(data, claim, "variables", "claim_id")
		solutions = all_vars.map(
			|rs| rs.fold(
				[],
				|out, row| {
					id = Decode.text(row, "solution_index")
					if out.any(|d| Decode.text(d, "solution_index") == id) {
						out
					} else {
						out.append([("solution_index", id), ("label", "Solution ${(Decode.uint(row, "solution_index") + 1).to_str()}")])
					}
				},
			),
		)
		solution = SliceUi.selected(solutions, "solution_index", active_solution)
		vars = all_vars.map2(solution, |rs, selected| rs.keep_if(|r| Decode.text(r, "solution_index") == Decode.text(selected, "solution_index")))
		formulas = SliceUi.selected_rows(data, claim, "eval_nodes", "claim_id").map2(
			solution,
			|nodes, current| {
				id = Decode.text(current, "solution_index")
				nodes.keep_if(
					|r| {
						index = Decode.text(r, "solution_index")
						if id.is_empty() {
							index.is_empty() or index == "0"
						} else {
							index == id
						}
					},
				)
			},
		)
		ops = SliceUi.selected_rows(data, claim, "blast_ops", "claim_id")
		Engine.state(
			"Claim result",
			|lens| {
				property = claim.lift()
				properties = claims.lift()
				variables = vars.lift()
				options = solutions.lift()
				expressions = formulas.lift()
				operators = ops.lift()
				tabs = ["Claim result", "Solver effort"]
				shown = lens.signal()
				Html.div(
					"suite-discipline",
					[
						SuiteLenses.bar(
							tabs,
							shown,
							lens,
							[
								Engine.when(properties.map(|rs| rs.len() > 1), || SliceUi.pick(properties, "claim_id", "name", "Property", active), || Engine.text("")),
							],
						),
						Engine.switch(
							shown,
							tabs,
							|mode| if mode == "Solver effort" {
								Html.div(
									"suite-lenses",
									[
										Html.div(
											"suite-split-equal",
											[
												Html.div(
													"suite-panel",
													[
														Chart.view("solve-portfolio", "All properties by formula size and solver effort", properties.map(SolveView.portfolio), |id| [active.set(id)]),
														Html.p("● Proved · ■ Found · ◆ Refuted or undefined · ▲ Budget exhausted · ○ Other", "muted"),
													],
												),
												Html.div(
													"suite-panel",
													[
														Html.h2("Solver effort for selected property", ""),
														Html.unsafe_html("div", [], property.map(SolveView.budget)),
														SliceUi.detail(
															"Recorded solver effort",
															property,
															[
																SolveView.col("clauses", "Clauses"),
																SolveView.col("input_bits", "Input bits"),
																SolveView.col("solver_variables", "Solver variables"),
																SolveView.col("decisions", "Decisions"),
																SolveView.col("propagations", "Propagations"),
																SolveView.col("restarts", "Restarts"),
																SolveView.col("wall_ns", "Wall time (ns)"),
																SolveView.col("assumptions_json", "Assumptions"),
															],
														),
													],
												),
											],
										),
										Engine.when(
											operators.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Bit-blast clause costs",
												"suite-panel",
												[
													Engine.each(
														operators.map(|rows| rows.take_first(12)),
														|r| "${Decode.text(r, "op_name")}:${Decode.text(r, "width_bits")}",
														|r| {
															Html.unsafe_html("div", [], r.field(|row| row).map2(property.lift_row(), SolveView.operator))
														},
													),
													ReportTable.named("Clauses by operator", [SolveView.col("op_name", "Operator"), SolveView.col("width_bits", "Width"), SolveView.col("op_count", "Uses"), SolveView.col("clauses_added", "Clauses")], operators),
												],
											),
											|| Engine.text(""),
										),
									],
								)
							} else {
								Engine.when(
									property.map(|c| !Decode.text(c, "verdict").is_empty()),
									|| Html.div(
										"suite-panel suite-proof-result",
										[
											Html.h2_s(property.map(|c| {
															name = Decode.text(c, "name")
															result = Decode.text(c, "verdict")
															if ["Refuted", "Crashes"].contains(result) { "Counterexample for ${name}" } else { "${name} · ${result}" }
														}), [Engine.test_id("solve-verdict")]),
											Html.p_s(property.map(SolveView.verdict), [Engine.class("bench-section-note")]),
											Html.p_s(property.map(|c| Decode.text(c, "error_message")), [Engine.class("muted")]),
											Engine.when(
												variables.map(|rs| !rs.is_empty()),
												|| Html.section(
													"Recorded assignment",
													"suite-panel",
													[
														Html.h3("Recorded assignment", ""),
														Engine.when(options.map(|items| items.len() > 1), || SliceUi.pick(options, "solution_index", "label", "Solution", active_solution), || Engine.text("")),
														Engine.each(
															variables,
															|r| Decode.text(r, "var_order"),
															|r| {
																row = r.field(|v| v)
																Html.div(
																	"suite-bit-row",
																	[
																		Html.p_s(row.map(SolveView.variable_label), [Engine.class("mono suite-variable")]),
																		Html.unsafe_html("div", [], row.map(SolveView.bit_tape)),
																	],
																)
															},
														),
														SolveView.copy_assignment(variables, property),
													],
												),
												|| Engine.text(""),
											),
											Engine.when(
												expressions.map(|ns| !ns.is_empty()),
												|| Html.section(
													"Concrete expression",
													"suite-panel",
													[
														Html.h3("Concrete expression", ""),
														Html.unsafe_html("div", [], expressions.map(SolveView.tree)),
													],
												),
												|| Engine.text(""),
											),
										],
									),
									|| Html.p("No claim result recorded.", "muted"),
								)
							},
						),
					],
				)
			},
		)
	}

	portfolio : List(Decode.Row) -> Chart.Layout
	portfolio = |claims| {
		coords = claims.map(|r| {
			verdict_ = Decode.text(r, "verdict")
			kind = match verdict_ {
				"Proved" => 0
				"Found" => 1
				"Listed" => 1
				"Refuted" => 2
				"Crashes" => 2
				"GaveUp" => 3
				_ => 4
			}
			{
				x: (Decode.number(r, "clauses") ?? 0).max(1),
				y: (Decode.number(r, "conflicts") ?? 0).max(1),
				label: "${Decode.text(r, "name")} · ${verdict_} · ${Decode.text(r, "clauses")} clauses · ${Decode.text(r, "conflicts")} conflicts",
				id: Decode.text(r, "claim_id"),
				series: kind,
			}
		})
		Chart.layout("solve-portfolio", "Clauses, floor 1", "Conflicts, floor 1", Log10, Dots, coords)
	}

	operator : Decode.Row, Decode.Row -> Str
	operator = |op, claim| {
		count = Decode.uint(op, "clauses_added")
		clauses = Decode.uint(claim, "clauses").max(1)
		share = count.to_f64() / clauses.to_f64()
		text = "${Decode.text(op, "op_name")} · ${Decode.text(op, "width_bits")} bits · ${Fmt.grouped(count)} clauses"
		"<svg class=\"suite-meter\" viewBox=\"0 0 360 36\" role=\"img\" aria-label=\"${Fmt.xml(text)}\"><text x=\"0\" y=\"12\" fill=\"var(--ink)\">${Fmt.xml(text)}</text><rect x=\"0\" y=\"19\" width=\"360\" height=\"10\" fill=\"var(--line)\"/><rect x=\"0\" y=\"19\" width=\"${Draw.px(share.min(1) * 360)}\" height=\"10\" fill=\"var(--c0)\"/></svg>"
	}

	copy_assignment : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row) -> Elem(ctx)
	copy_assignment = |vars, claim| {
		snippet = vars.map2(claim, |rows, proof| {
			title = Decode.text(proof, "name").replace_each("\n", " ").replace_each("\r", " ")
			entries = rows.map_with_index(|r, i| {
				label = Decode.text(r, "name").replace_each("\n", " ").replace_each("\r", " ")
				name = "input_${(i + 1).to_str()}"
				value = Decode.uint(r, "value_u64")
				text = if Decode.text(r, "sort") == "flag" {
					if value == 0 { "Bool.False" } else { "Bool.True" }
				} else {
					"${value.to_str()}.U64"
				}
				{ name, definition: "    ${name} = ${text} # ${label}" }
			})
			params = Str.join_with(entries.map(|e| e.name), ", ")
			"# ${title}\nexpect {\n${Str.join_with(entries.map(|e| e.definition), "\n")}\n    claim_under_test(${params})\n}"
		})
		Engine.state(Engine.outbox({}), |store|
			Html.div("suite-proof-template", [
				Html.div("toolbar", [
					Html.p("Use this assignment in a Roc test.", "muted"),
					Html.button("Copy expect template", [], store.update_by(snippet.lift(), |box, text| box.post(text))),
					Engine.on_post(store.signal(), |text| [Clipboard.text(text)], Engine.ignore({})),
				]),
				Html.pre_s(snippet.lift(), [Engine.class("suite-source")]),
			]),
		)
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
			fill = if $max == 0 { "var(--line)" } else if set { "var(--info-bg)" } else { "var(--sel)" }
			hatch = if $max == 0 { "<path fill=\"none\" stroke=\"var(--muted)\" stroke-width=\"0.5\" d=\"M ${x.to_str()} 17 l 10 -13\"/>" } else { "" }
			$rects = $rects.append("<rect x=\"${x.to_str()}\" y=\"3\" width=\"11\" height=\"16\" rx=\"2\" fill=\"${fill}\"${kind}/>${hatch}<text x=\"${(x + 5).to_str()}\" y=\"15\" text-anchor=\"middle\" fill=\"var(--ink)\"><title>b${$i.to_str()}</title>${text}</text>")
			$value = $value // 2
			$other = $other // 2
			$max = $max // 2
			$i = $i + 1
		}
		tape_width = (width * 12 + (width - 1) // 4 * 4).to_str()
		"<svg class=\"suite-tape\" width=\"${tape_width}\" height=\"24\" viewBox=\"0 0 ${tape_width} 24\" role=\"img\" aria-label=\"${width.to_str()}-bit value\">${Str.join_with($rects, "")}</svg>"
	}

	tree : List(Decode.Row) -> Str
	tree = |nodes| {
		ids = Set.from_list(nodes.map(|r| Decode.text(r, "node_id")))
		groups = nodes.fold(Dict.empty(), |map, row| {
			parent = Decode.text(row, "parent_node_id")
			key = if ids.contains(parent) { parent } else { "" }
			map.insert(key, (map.get(key) ?? []).append(row))
		})
		roots = groups.get("") ?? []
		"<ul class=\"suite-expression\">${Str.join_with(roots.map(|r| SolveView.expression(r, groups, 0)), "")}</ul>"
	}

	expression : Decode.Row, Dict(Str, List(Decode.Row)), U64 -> Str
	expression = |node, groups, depth| {
		id = Decode.text(node, "node_id")
		name = Fmt.xml(Decode.text(node, "label"))
		is_fault = Decode.text(node, "is_fault_origin") == "1"
		undefined = Decode.text(node, "defined") == "0"
		status = if undefined { "Undefined" } else if Decode.text(node, "claim_holds") == "1" { "True" } else if Decode.text(node, "claim_holds") == "0" { "False" } else { Fmt.xml(Decode.text(node, "value_u64")) }
		badge = if is_fault { " <strong class=\"suite-removed\">Fault origin</strong>" } else { "" }
		label = "${name} <span class=\"mono\">${status}</span>${badge}"
		children = groups.get(id) ?? []
		if depth >= 64 {
			"<li>${label} · more operands in SQL</li>"
		} else if children.is_empty() {
			"<li>${label}</li>"
		} else {
			expanded = if undefined or depth < 2 { " open" } else { "" }
			"<li><details${expanded}><summary>${label}</summary><ul>${Str.join_with(children.map(|r| SolveView.expression(r, groups, depth + 1)), "")}</ul></details></li>"
		}
	}

	expect SolveView.hex(0, 32) == "0x00000000"
	expect SolveView.hex(18446744073709551615, 64) == "0xffffffffffffffff"
}
