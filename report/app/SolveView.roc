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
														Chart.view("solve-portfolio", "All properties by formula size and solver effort", properties.map2(property, |cs, sel| SolveView.portfolio(cs, Decode.text(sel, "claim_id"))), |id| [active.set(id)]),
														Html.div("suite-plot-legend", [
															Html.p("Proved", "plot-key shape-square accepted"),
															Html.p("Found / listed / UNSAT", "plot-key shape-circle typical"),
															Html.p("Refuted, vacuous, crashes, or invalid", "plot-key shape-cross worst"),
															Html.p("Budget exhausted", "plot-key shape-triangle budget"),
														]),
													],
												),
												Html.div(
													"suite-panel",
													[
														Html.h2("Solver effort for selected property", ""),
														Html.unsafe_html("div", [], property.map(SolveView.budget)),
														SliceUi.detail(
															"Recorded solver effort",
															property.map(|r| {
																grp = |k| if Decode.text(r, k).is_empty() { "—" } else { Fmt.grouped(Decode.uint(r, k)) }
																wall = match Decode.number(r, "wall_ns") { Ok(ns) => Fmt.unit(ns, "ns"), Err(_) => "—" }
																assump = Decode.list_text(Decode.text(r, "assumptions_json"))
																assump_txt = if assump.is_empty() { "None" } else { Str.join_with(assump, ", ") }
																proof_steps_raw = Decode.text(r, "proof_steps")
																proof_fmt = if Decode.text(r, "certified") == "1" {
																	if proof_steps_raw.is_empty() { "Certified (0 steps)" } else { "Certified (${Fmt.grouped(Decode.uint(r, "proof_steps"))} steps)" }
																} else {
																	"Not requested"
																}
																expect_raw = Decode.text(r, "expect_mode")
																expect_fmt = if expect_raw.is_empty() { "Either" } else { expect_raw }
																r.concat([
																	("clauses_fmt", grp("clauses")),
																	("bits_fmt", grp("input_bits")),
																	("vars_fmt", grp("solver_variables")),
																	("dec_fmt", grp("decisions")),
																	("prop_fmt", grp("propagations")),
																	("rest_fmt", grp("restarts")),
																	("wall_fmt", wall),
																	("assump_fmt", assump_txt),
																	("proof_fmt", proof_fmt),
																	("expect_fmt", expect_fmt),
																])
															}),
															[
																SolveView.col("clauses_fmt", "Clauses"),
																SolveView.col("bits_fmt", "Input bits"),
																SolveView.col("vars_fmt", "Solver variables"),
																SolveView.col("dec_fmt", "Decisions"),
																SolveView.col("prop_fmt", "Propagations"),
																SolveView.col("rest_fmt", "Restarts"),
																SolveView.col("wall_fmt", "Wall time"),
																SolveView.col("assump_fmt", "Assumptions"),
																SolveView.col("proof_fmt", "DRUP certificate"),
																SolveView.col("expect_fmt", "Expectation"),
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
											Html.div("suite-title-row", [
												Html.h2_s(property.map(|c| {
																name = Decode.text(c, "name")
																result = Decode.text(c, "verdict")
																if ["Refuted", "Crashes"].contains(result) { "Counterexample for ${name}" } else { "${name} · ${result}" }
															}), [Engine.test_id("solve-verdict")]),
												Engine.when(
													property.map(|c| Decode.text(c, "certified") == "1"),
													|| Html.span_s(property.map(|c| {
														steps = Decode.text(c, "proof_steps")
														if steps.is_empty() { "✓ DRUP-certified" } else { "✓ DRUP-certified · ${Fmt.grouped(Decode.uint(c, "proof_steps"))} steps" }
													}), [Engine.class("suite-badge pass"), Engine.test_id("solve-certified-badge")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| Decode.text(c, "vacuous") == "1" or Decode.text(c, "verdict") == "Vacuous"),
													|| Engine.element("span", [Engine.class("suite-badge problem"), Engine.test_id("solve-vacuous-badge")], [Engine.text("! Vacuous premise")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| ["InvalidProof", "Disagreement"].contains(Decode.text(c, "verdict"))),
													|| Html.span_s(property.map(|c| "× Solver defect (${Decode.text(c, "verdict")})"), [Engine.class("suite-badge problem"), Engine.test_id("solve-defect-badge")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| {
														em = Decode.text(c, "expect_mode")
														!em.is_empty() and em != "Either"
													}),
													|| Html.span_s(property.map(|c| "Expect: ${Decode.text(c, "expect_mode")}"), [Engine.class("suite-badge"), Engine.test_id("solve-expect-badge")]),
													|| Engine.text(""),
												),
											]),
											Html.p_s(property.map(SolveView.verdict), [Engine.class("bench-section-note")]),
											Html.p_s(property.map(|c| Decode.text(c, "error_message")), [Engine.class("muted")]),
											SolveView.json_list_panel("Minimal unsatisfiable core (UNSAT core)", "solve-unsat-core", "bad", property, "unsat_core_json"),
											SolveView.json_list_panel("Unused / dropped hypotheses", "solve-dropped-hypotheses", "warn", property, "dropped_hypotheses_json"),
											SolveView.diagnostic_panel(property),
											Engine.when(
												variables.map(|rs| !rs.is_empty()),
												|| Html.section(
													"Recorded assignment",
													"suite-panel",
													[
														Html.h3("Recorded assignment", ""),
														Html.p("Bit cells are grouped in 4-bit nibbles from the least significant bit (matching hex digits). Red top border = sign/MSB · hatched = fixed 0 by range · amber = differs from target.", "bench-section-note"),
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
																		Html.unsafe_html("div", [], row.map(SolveView.var_grid)),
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

	portfolio : List(Decode.Row), Str -> Chart.Layout
	portfolio = |claims, selected_id| {
		coords = claims.map(|r| {
			verdict_ = Decode.text(r, "verdict")
			kind = match verdict_ {
				"Proved" => 1
				"Found" => 0
				"Listed" => 0
				"None" => if Decode.text(r, "expect_mode") == "Satisfiable" { 4 } else { 0 }
				"Refuted" => 4
				"Crashes" => 4
				"Vacuous" => 4
				"InvalidProof" => 4
				"Disagreement" => 4
				"GaveUp" => 3
				_ => 2
			}
			{
				x: (Decode.number(r, "clauses") ?? 0).max(1),
				y: (Decode.number(r, "conflicts") ?? 0).max(1),
				label: "${Decode.text(r, "name")} · ${verdict_} · ${Fmt.grouped(Decode.uint(r, "clauses"))} clauses · ${Fmt.grouped(Decode.uint(r, "conflicts"))} conflicts",
				id: Decode.text(r, "claim_id"),
				series: kind,
			}
		})
		budget_val = claims.fold(0.F64, |hi, r| hi.max(Decode.number(r, "conflict_budget") ?? 0))
		ceiling = if budget_val > 0 {
			Ok({ y: budget_val, label: "Conflict limit (${Fmt.compact(budget_val)})" })
		} else {
			Err(NoCeiling)
		}
		Chart.layout_ext("solve-portfolio", "Clauses (log scale)", "Conflicts (log scale)", Log10, Dots, coords, selected_id, ceiling)
	}

	operator : Decode.Row, Decode.Row -> Str
	operator = |op, claim| {
		count = Decode.uint(op, "clauses_added")
		uses = Decode.uint(op, "op_count")
		clauses = Decode.uint(claim, "clauses").max(1)
		share = count.to_f64() / clauses.to_f64()
		uses_txt = if uses > 0 { " · ×${Fmt.grouped(uses)}" } else { "" }
		text = "${Decode.text(op, "op_name")} (${Decode.text(op, "width_bits")}-bit${uses_txt}) · ${Fmt.grouped(count)} clauses (${Fmt.share(share)})"
		"<svg class=\"suite-svg\" viewBox=\"0 0 600 36\" role=\"img\" aria-label=\"${Fmt.xml(text)}\"><text x=\"0\" y=\"13\" font-size=\"11\" fill=\"var(--ink)\">${Fmt.xml(text)}</text><rect x=\"0\" y=\"20\" width=\"600\" height=\"10\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"0\" y=\"20\" width=\"${Draw.px(share.min(1) * 600)}\" height=\"10\" rx=\"3\" fill=\"var(--c0)\"/></svg>"
	}

	copy_assignment : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row) -> Elem(ctx)
	copy_assignment = |vars, claim| {
		snippet = vars.map2(claim, |rows, proof| {
			title = Decode.text(proof, "name").replace_each("\n", " ").replace_each("\r", " ")
			entries = rows.map_with_index(|r, i| {
				label = Decode.text(r, "name").replace_each("\n", " ").replace_each("\r", " ")
				name = "input_${(i + 1).to_str()}"
				value = Decode.uint(r, "value_u64")
				width = Decode.uint(r, "width_bits")
				suffix = if width > 0 and width <= 8 { "U8" } else if width > 0 and width <= 16 { "U16" } else if width > 0 and width <= 32 { "U32" } else { "U64" }
				text = if Decode.text(r, "sort") == "flag" {
					if value == 0 { "Bool.False" } else { "Bool.True" }
				} else {
					"${value.to_str()}.${suffix}"
				}
				{ name, definition: "    ${name} = ${text} # ${label}" }
			})
			params = Str.join_with(entries.map(|e| e.name), ", ")
			"# ${title}\nexpect {\n${Str.join_with(entries.map(|e| e.definition), "\n")}\n    claim_under_test(${params})\n}"
		})
		Engine.state({ box: Engine.outbox({}), copied: False }, |store|
			Html.div("suite-proof-template", [
				Html.div("toolbar", [
					Html.p("Use this assignment in a Roc test.", "muted"),
					Html.button("Copy expect template", [], store.update_by(snippet.lift(), |s, text| { box: s.box.post(text), copied: True })),
					Engine.when(store.signal().map(|s| s.copied), || Html.span_s(Engine.const("Copied!"), [Engine.class("muted")]), || Engine.text("")),
					Engine.on_post(store.signal().map(|s| s.box), |text| [Clipboard.text(text)], Engine.ignore({})),
				]),
				Html.pre_s(snippet.lift(), [Engine.class("suite-source")]),
			]),
		)
	}

	verdict : Decode.Row -> Str
	verdict = |r| {
		em = Decode.text(r, "expect_mode")
		match Decode.text(r, "verdict") {
			"Proved" => "The solver found no counterexample in the declared input range."
			"None" => if em == "Satisfiable" {
				"No solution exists in the declared range (unexpected UNSAT against expect: Satisfiable)."
			} else {
				"No solution exists in the declared range."
			}
			"Refuted" => "This assignment makes the claim false."
			"Crashes" => "This assignment makes the claim undefined."
			"Vacuous" => "The preconditions are mutually unsatisfiable; the claim holds vacuously over zero valid inputs."
			"GaveUp" => "The solver stopped at its conflict budget. The claim remains unresolved."
			"InvalidProof" => "The DRUP proof certificate failed independent verification. Treat this result as a solver defect."
			"Disagreement" => "The concrete evaluator rejected the solver’s model. Treat this result as a tool defect."
			"Problem" => "The solver could not construct this query."
			_ => "The solver found a concrete assignment."
		}
	}

	json_list_panel : Str, Str, Str, Signal(ctx, Decode.Row), Str -> Elem(ctx)
	json_list_panel = |heading, tid, tone, claim, field| {
		raw_sig = claim.map(|c| Decode.text(c, field))
		items_sig = raw_sig.map(|raw| Decode.list_text(raw))
		has_content = raw_sig.map(|raw| !raw.is_empty() and !["[]", "null"].contains(raw))
		Engine.when(
			has_content,
			|| Engine.element("section", [Engine.attr("aria-label", heading), Engine.class("suite-panel"), Engine.test_id(tid)], [
				Html.h3(heading, ""),
				Engine.when(
					items_sig.map(|xs| !xs.is_empty()),
					|| Html.div("suite-chip-row", [
						Engine.each(items_sig, |item| item, |item| Html.span_s(item.field(|v| v), [Engine.class("suite-event-chip ${tone}")])),
					]),
					|| Html.pre_s(raw_sig, [Engine.class("suite-source")]),
				),
			]),
			|| Engine.text(""),
		)
	}

	diagnostic_panel : Signal(ctx, Decode.Row) -> Elem(ctx)
	diagnostic_panel = |claim| {
		raw_sig = claim.map(|c| Decode.text(c, "diagnostic_json"))
		has_content = raw_sig.map(|raw| !raw.is_empty() and !["{}", "null"].contains(raw))
		Engine.when(
			has_content,
			|| Engine.element("section", [Engine.attr("aria-label", "Solver diagnostics"), Engine.class("suite-panel"), Engine.test_id("solve-diagnostic")], [
				Html.h3("Solver diagnostics", ""),
				Html.pre_s(raw_sig, [Engine.class("suite-source")]),
			]),
			|| Engine.text(""),
		)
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
		"<svg viewBox=\"0 0 400 46\" class=\"suite-meter\" role=\"img\" aria-label=\"${caption}\"><text x=\"0\" y=\"12\" font-size=\"11\" fill=\"var(--ink)\">${caption}</text><rect x=\"0\" y=\"19\" width=\"400\" height=\"12\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"0\" y=\"19\" width=\"${Fmt.fixed(ratio.min(1) * 400, 1)}\" height=\"12\" rx=\"3\" fill=\"${fill}\"/><line x1=\"300\" x2=\"300\" y1=\"16\" y2=\"34\" stroke=\"var(--ink)\" stroke-dasharray=\"2 2\"/><text x=\"300\" y=\"44\" text-anchor=\"middle\" font-size=\"9.5\" fill=\"var(--muted)\">75% warning</text></svg>${warning}"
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
		if Decode.text(r, "sort") == "flag" {
			"${name} · Bool · ${if u == "1" { "True" } else { "False" }}"
		} else {
			"${name} (${width.to_str()}-bit)"
		}
	}

	var_grid : Decode.Row -> Str
	var_grid = |r| {
		if Decode.text(r, "sort") == "flag" { return "" }
		width = Decode.uint(r, "width_bits").min(64)
		u = Decode.text(r, "value_u64")
		signed = Decode.text(r, "signed_i64")
		hex_val = SolveView.hex(U64.from_str(u) ?? 0, width)
		tag = Decode.text(r, "boundary_tag")
		near = Decode.text(r, "near_proposal_u64")
		rlo = Decode.text(r, "range_lo")
		rhi = Decode.text(r, "range_hi")
		cell = |k, v| if v.is_empty() { "" } else { "<div><span class=\"muted\">${k}</span> <span class=\"mono\">${Fmt.xml(v)}</span></div>" }
		range_txt = if rlo.is_empty() or rhi.is_empty() { "" } else { "${rlo} to ${rhi}" }
		"<div class=\"suite-var-grid\">${cell("Unsigned", u)}${cell("Signed", signed)}${cell("Hex", hex_val)}${cell("Range", range_txt)}${cell("Near target", near)}${cell("Boundary", tag)}</div>"
	}

	bit_tape : Decode.Row -> Str
	bit_tape = |r| {
		n = Decode.uint(r, "value_u64")
		width = Decode.uint(r, "width_bits").min(64)
		if width == 0 or Decode.text(r, "value_u64").is_empty() { return "" }
		compare = Decode.text(r, "near_proposal_u64")
		proposal = U64.from_str(compare) ?? 0
		range_max = U64.from_str(Decode.text(r, "range_hi")) ?? U64.highest
		total_groups = (width - 1) // 4
		var $i = 0
		var $value = n
		var $other = proposal
		var $max = range_max
		var $rects = []
		while $i < width {
			set = $value % 2 == 1
			diff = !compare.is_empty() and $other % 2 != $value % 2
			ord = width - $i - 1
			# Group nibbles from the LSB so each 4-bit block aligns 1:1 with hex digits.
			group_from_msb = total_groups - ($i // 4)
			x = ord * 13 + group_from_msb * 5
			text = if set { "1" } else { "0" }
			stroke = if diff { " stroke=\"var(--warnc)\" stroke-width=\"2\"" } else { "" }
			msb_cap = if ord == 0 and set { "<rect x=\"${x.to_str()}\" y=\"2\" width=\"12\" height=\"3\" rx=\"1\" fill=\"var(--bad)\"/>" } else { "" }
			fill = if $max == 0 { "var(--line)" } else if set { "var(--info-bg)" } else { "var(--sel)" }
			hatch = if $max == 0 { "<path fill=\"none\" stroke=\"var(--muted)\" stroke-width=\"0.6\" d=\"M ${x.to_str()} 19 l 12 -14\"/>" } else { "" }
			tip = "bit ${$i.to_str()} = ${text}${if ord == 0 { " (MSB / sign)" } else { "" }}${if diff { " (differs from target)" } else { "" }}${if $max == 0 { " (fixed 0 by range)" } else { "" }}"
			$rects = $rects.append("<g><title>${tip}</title><rect x=\"${x.to_str()}\" y=\"4\" width=\"12\" height=\"16\" rx=\"2\" fill=\"${fill}\"${stroke}/>${hatch}${msb_cap}<text x=\"${(x + 6).to_str()}\" y=\"16\" text-anchor=\"middle\" font-size=\"10.5\" fill=\"var(--ink)\">${text}</text></g>")
			$value = $value // 2
			$other = $other // 2
			$max = $max // 2
			$i = $i + 1
		}
		tape_width = (width * 13 + total_groups * 5 + 2).to_str()
		"<svg class=\"suite-tape\" width=\"${tape_width}\" height=\"24\" viewBox=\"0 0 ${tape_width} 24\" role=\"img\" aria-label=\"${width.to_str()}-bit value\">${Str.join_with($rects, "")}</svg>"
	}

	tree : List(Decode.Row) -> Str
	tree = |nodes| {
		ids = Set.from_list(nodes.map(|r| Decode.text(r, "node_id")))
		parent_of = Dict.from_list(nodes.map(|r| (Decode.text(r, "node_id"), Decode.text(r, "parent_node_id"))))
		# Auto-expand every ancestor of a fault, undefined, or false node at any depth.
		expand_ids = nodes.fold(Set.empty(), |acc, r| {
			hot = Decode.text(r, "is_fault_origin") == "1" or Decode.text(r, "defined") == "0" or Decode.text(r, "claim_holds") == "0"
			if !hot {
				acc
			} else {
				var $cur = Decode.text(r, "node_id")
				var $out = acc
				var $steps = 0.U64
				while !$cur.is_empty() and $steps < 64 {
					$out = $out.insert($cur)
					$cur = parent_of.get($cur) ?? ""
					$steps = $steps + 1
				}
				$out
			}
		})
		groups = nodes.fold(Dict.empty(), |map, row| {
			parent = Decode.text(row, "parent_node_id")
			key = if ids.contains(parent) { parent } else { "" }
			map.insert(key, (map.get(key) ?? []).append(row))
		})
		roots = groups.get("") ?? []
		"<ul class=\"suite-expression\">${Str.join_with(roots.map(|r| SolveView.expression(r, groups, expand_ids, 0)), "")}</ul>"
	}

	expression : Decode.Row, Dict(Str, List(Decode.Row)), Set(Str), U64 -> Str
	expression = |node, groups, expand_ids, depth| {
		id = Decode.text(node, "node_id")
		name = Fmt.xml(Decode.text(node, "label"))
		op = Decode.text(node, "op_name")
		w_bits = Decode.text(node, "width_bits")
		op_meta = if op.is_empty() and w_bits.is_empty() {
			""
		} else {
			meta_txt = Str.join_with([op, if w_bits.is_empty() { "" } else { "${w_bits}b" }].drop_if(Str.is_empty), " · ")
			" <span class=\"muted mono\">[${Fmt.xml(meta_txt)}]</span>"
		}
		is_fault = Decode.text(node, "is_fault_origin") == "1"
		undefined = Decode.text(node, "defined") == "0"
		u_val = Decode.text(node, "value_u64")
		s_val = Decode.text(node, "signed_i64")
		val_txt = if !s_val.is_empty() and s_val != u_val { "${u_val} (signed ${s_val})" } else { u_val }
		(status_txt, status_cls) = if undefined {
			("Undefined", "suite-removed mono")
		} else if Decode.text(node, "claim_holds") == "1" {
			("True", "suite-added mono")
		} else if Decode.text(node, "claim_holds") == "0" {
			("False", "suite-removed mono")
		} else {
			(val_txt, "mono")
		}
		badge = if is_fault { " <strong class=\"suite-removed\">Fault origin</strong>" } else { "" }
		label = "${name}${op_meta} <span class=\"${status_cls}\">${Fmt.xml(status_txt)}</span>${badge}"
		children = groups.get(id) ?? []
		if depth >= 64 {
			"<li>${label} · more operands in SQL</li>"
		} else if children.is_empty() {
			"<li>${label}</li>"
		} else {
			expanded = if expand_ids.contains(id) or depth < 2 { " open" } else { "" }
			"<li><details${expanded}><summary>${label}</summary><ul>${Str.join_with(children.map(|r| SolveView.expression(r, groups, expand_ids, depth + 1)), "")}</ul></details></li>"
		}
	}

	expect SolveView.hex(0, 32) == "0x00000000"
	expect SolveView.hex(18446744073709551615, 64) == "0xffffffffffffffff"
}
