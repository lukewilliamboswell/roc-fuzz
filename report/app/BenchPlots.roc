import Chart
import Decode
import Draw
import DrawFlame
import Fmt
import Stats

BenchPlots := [].{
	extent : List(F64) -> (F64, F64)
	extent = |values| {
		lo = Stats.min(values)
		hi = Stats.max(values)
		pad = if hi > lo {
			(hi - lo) * 0.08
		} else {
			1
		}
		(lo - pad, hi + pad)
	}

	transform : Chart.Scale, F64, F64 -> Try((F64, F64), [Missing])
	transform = |mode, x, y| match mode {
		Linear => Ok((x, y))
		NormalizedPerX => if x > 0 {
			Ok((log(x), y / x))
		} else {
			Err(Missing)
		}
		Log10 => if x > 0 and y > 0 {
			Ok((log(x), log(y)))
		} else {
			Err(Missing)
		}
	}

	log : F64 -> F64
	log = |value| Stats.ln(value) / Stats.ln(10)

	Case : { row : Decode.Row, metric : Decode.Row, x : F64, seeds : List({ seed : Str, median : F64 }) }

	case_rows : Decode.Slice, Str, List(Str) -> List(BenchPlots.Case)
	case_rows = |data, metric, allowed| {
		measures = Dict.from_list(Decode.rows(data, "metrics").keep_if(|r| Decode.text(r, "metric") == metric).map(|r| (Decode.text(r, "case_id"), r)))
		Decode.rows(data, "cases").fold(
			[],
			|cases, row| {
				id = Decode.text(row, "case_id")
				x = Decode.number(row, "x_value") ?? (Decode.number(row, "size_value") ?? 0)
				if !allowed.is_empty() and !allowed.contains(id) {
					cases
				} else {
					cases.append({ row, metric: measures.get(id) ?? [], x, seeds: BenchPlots.seed_values(Decode.text(row, "seed_spread_json"), metric) })
				}
			},
		).sort_with(|a, b| number_order(a.x, b.x))
	}

	seed_values : Str, Str -> List({ seed : Str, median : F64 })
	seed_values = |json, metric| {
		decoded = Decode.slice(
			"{\"instances\":${
				if json.is_empty() {
					"[]"
				} else {
					json
				}
			}}",
		) ?? []
		Decode.rows(decoded, "instances").fold(
			[],
			|seeds, inst| {
				stored = Decode.slice("{\"metrics\":[${Decode.text(inst, "metrics")}]}") ?? []
				metric_json = Decode.text(Decode.first(stored, "metrics"), metric)
				wrapped = Decode.slice("{\"m\":[${metric_json}]}") ?? []
				match Decode.number(Decode.first(wrapped, "m"), "median") {
					Ok(median) => if Decode.text(inst, "failed").is_empty() {
						seeds.append({ seed: Decode.text(inst, "seed"), median })
					} else {
						seeds
					}
					Err(_) => seeds
				}
			},
		)
	}

	growth_for : Decode.Slice, Str -> Decode.Row
	growth_for = |data, metric| Decode.rows(data, "growth").find_first(|r| Decode.text(r, "metric") == metric) ?? []

	power : Str -> Try(F64, [Missing])
	power = |name| match name {
		"Constant" | "constant" => Ok(0)
		"Linear" | "linear" => Ok(1)
		"Quadratic" | "quadratic" => Ok(2)
		"Cubic" | "cubic" => Ok(3)
		_ => F64.from_str(name).map_err(|_| Missing)
	}

	ceiling : Str, F64, F64, F64 -> Try(F64, [Missing])
	ceiling = |class, anchor_x, anchor_y, x| {
		if x < anchor_x or anchor_x <= 0 {
			return Err(Missing)
		}
		ratio = match class {
			"Logarithmic" | "logarithmic" | "log" => Ok(Stats.ln(x.max(2)) / Stats.ln(anchor_x.max(2)))
			"NLogN" | "nlogn" | "n log n" => Ok(x * Stats.ln(x.max(2)) / (anchor_x * Stats.ln(anchor_x.max(2))))
			_ => BenchPlots.power(class).map_ok(|p| F64.pow(x / anchor_x, p))
		}?
		Ok(anchor_y * ratio)
	}

	scaling : Decode.Slice, Str, Chart.Scale, List(Str), Str -> Chart.Layout
	scaling = |data, metric, mode, allowed, selected| {
		cases = BenchPlots.case_rows(data, metric, allowed)
		fit = BenchPlots.growth_for(data, metric)
		measures = cases.fold(
			[],
			|values, row| {
				observed = ["p5", "q1", "median", "q3", "p95"].fold(
					[],
					|ps, key| match Decode.number(row.metric, key) {
						Ok(n) => ps.concat(tupled(mode, row.x, n))
						Err(_) => ps
					},
				)
				values.concat(observed).concat(row.seeds.fold([], |ps, seed| ps.concat(tupled(mode, row.x, seed.median))))
			},
		)
		positions = cases.fold([], |xs, r| xs.concat(tupled(mode, r.x, 1).map(|(x, _)| x)))
		if positions.is_empty() {
			return empty("No sized measurements for this view.")
		}
		(lx, hx) = BenchPlots.extent(positions)
		(ly, hy) = BenchPlots.extent(measures.map(|(_, y)| y))
		x_of = |x| 74 + 492 * (x - lx) / (hx - lx)
		y_of = |y| 213 - 194 * (y - ly) / (hy - ly)
		y_tick_text = |value| {
			raw = if mode == Log10 { F64.pow(10, value) } else { value }
			if mode == NormalizedPerX {
				Fmt.compact(raw)
			} else {
				Fmt.metric_value(raw, metric)
			}
		}
		x_tick_text = |value| Fmt.compact(if mode == Log10 or mode == NormalizedPerX { F64.pow(10, value) } else { value })
		x_marks = if mode == NormalizedPerX {
			sorted_xs = Set.from_list(positions).to_list().sort_with(number_order)
			stride_sample(sorted_xs, 8)
		} else {
			Chart.ticks(lx, hx)
		}
		x_ticks = x_marks.map(|v| {
			x = Draw.px(x_of(v))
			"<path class=\"grid\" d=\"M ${x} 19 V 213\"/><text x=\"${x}\" y=\"231\" text-anchor=\"middle\">${x_tick_text(v)}</text>"
		})
		y_ticks = Chart.ticks(ly, hy).map(
			|v| {
				y = Draw.px(y_of(v))
				"<path class=\"grid\" d=\"M 74 ${y} H 566\"/><text x=\"67\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${Fmt.xml(y_tick_text(v))}</text>"
			},
		)
		first = cases.find_first(|r| r.x > 0 and Decode.text(r.row, "in_fit") == "1" and Decode.text(r.row, "at_floor") != "1" and Decode.uint(r.row, "probe_seq") == 0 and (Decode.number(r.metric, "median") ?? 0) > 0)
		anchor = first.map_ok(|r| (r.x, Decode.number(r.metric, "median") ?? 0))
		boundary = |x, y| tupled(mode, x, y).map(|(px, py)| (x_of(px), y_of(py)))
		declared_max = Decode.text(fit, "max_growth_declared")
		allowed_region = match anchor {
			Ok((ax, ay)) => cases.fold(
				[],
				|ps, r| match BenchPlots.ceiling(declared_max, ax, ay, r.x) {
					Ok(maximum) => ps.concat(boundary(r.x, maximum))
					Err(_) => ps
				},
			)
			Err(_) => []
		}
		powers = |key| cases.fold(
			[],
			|ps, r| match (anchor, Decode.number(fit, key)) {
				(Ok((ax, ay)), Ok(p)) => if r.x >= ax {
					ps.concat(boundary(r.x, ay * F64.pow(r.x / ax, p)))
				} else {
					ps
				}
				_ => ps
			},
		)
		confidence = powers("power_low").concat(powers("power_high").rev())
		corridor = if allowed_region.len() > 1 {
			(start, _) = allowed_region.first() ?? (0, 0)
			(end_x, end_y) = allowed_region.last() ?? (0, 0)
			clamped_y = end_y.max(30).min(206)
			label_svg = if declared_max.is_empty() {
				""
			} else {
				"<text x=\"${Draw.px((end_x - 4).min(562))}\" y=\"${Draw.px(clamped_y - 5)}\" text-anchor=\"end\" fill=\"var(--c2)\" font-size=\"10\">Max: ${Fmt.xml(declared_max)}</text>"
			}
			"<polygon points=\"${coords(allowed_region.concat([(end_x, 213), (start, 213)]))}\" fill=\"var(--c2)\" opacity=\"0.11\"/><polyline points=\"${coords(allowed_region)}\" fill=\"none\" stroke=\"var(--c2)\" stroke-dasharray=\"5 3\"/>${label_svg}"
		} else {
			""
		}
		band = if confidence.len() >= 4 {
			"<polygon points=\"${coords(confidence)}\" fill=\"var(--c0)\" opacity=\"0.15\"/>"
		} else {
			""
		}
		floor_marks = cases.keep_if(|r| Decode.text(r.row, "at_floor") == "1").fold([], |ps, r| ps.concat(boundary(r.x, Decode.number(r.metric, "median") ?? 0)))
		floor = if floor_marks.is_empty() {
			""
		} else if mode == NormalizedPerX {
			right = Stats.max(floor_marks.map(|(x, _)| x)).max(74).min(566)
			w = (right - 74 + 6).min(492)
			"<rect x=\"74\" y=\"19\" width=\"${Draw.px(w)}\" height=\"194\" fill=\"url(#bench-scaling-floor)\"/>"
		} else {
			top = Stats.min(floor_marks.map(|(_, y)| y)).max(19).min(213)
			"<rect x=\"74\" y=\"${Draw.px(top)}\" width=\"492\" height=\"${Draw.px(213 - top)}\" fill=\"url(#bench-scaling-floor)\"/>"
		}
		guides = if mode == Log10 {
			match anchor {
				Ok((a, b)) => [("Linear", "O(n)"), ("NLogN", "O(n log n)"), ("Quadratic", "O(n²)")].map(
					|(p, tag)| {
						ps = cases.fold(
							[],
							|rs, r| if r.x >= a {
								rs.concat(tupled_ceiling(p, a, b, r.x, boundary))
							} else {
								rs
							},
						)
						tag_svg = match ps.last() {
							Ok((gx, gy)) => if gy >= 22 and gy <= 210 {
								"<text x=\"${Draw.px((gx - 4).min(562))}\" y=\"${Draw.px(gy - 4)}\" text-anchor=\"end\" fill=\"var(--muted)\" font-size=\"9.5\">${tag}</text>"
							} else {
								""
							}
							Err(_) => ""
						}
						"<polyline points=\"${coords(ps)}\" fill=\"none\" stroke=\"var(--muted)\" opacity=\"0.45\" stroke-dasharray=\"3 4\"/>${tag_svg}"
					},
				)
				Err(_) => []
			}
		} else {
			[]
		}
		cliff_at = Decode.number(fit, "step_to").map_ok(|size| tupled(mode, size, 1).first().map_ok(|(x, _)| x_of(x)) ?? 0) ?? 0
		cliff = if cliff_at > 74 and cliff_at < 566 {
			"<path d=\"M ${Draw.px(cliff_at)} 19 V 213\" stroke=\"var(--warnc)\" stroke-dasharray=\"4 3\"/><text x=\"${Draw.px((cliff_at + 4).min(520))}\" y=\"30\" fill=\"var(--warnc)\" font-size=\"10\">Step up</text>"
		} else {
			""
		}
		fitted_cases = cases.keep_if(|c| Decode.text(c.row, "in_fit") == "1" and Decode.uint(c.row, "probe_seq") == 0 and Decode.text(c.row, "failed_reason").is_empty())
		path = fitted_cases.fold([], |points, c| match Decode.number(c.metric, "median") {
			Ok(value) => points.concat(boundary(c.x, value))
			Err(_) => points
		})
		line = if path.len() > 1 and Set.from_list(fitted_cases.map(|c| c.x)).len() == fitted_cases.len() {
			"<polyline points=\"${coords(path)}\" fill=\"none\" stroke=\"var(--c0)\" stroke-width=\"1.8\"/>"
		} else {
			""
		}
		marks = cases.fold([], |rs, r| rs.concat(BenchPlots.case_mark(r, metric, boundary, selected)))
		axis = Decode.text((cases.first().map_ok(|r| r.row)) ?? [], "axis_name")
		y_title = "${metric.replace_each("_", " ")}${if mode == NormalizedPerX { " / unit" } else { "" }}"
		pre = "<defs><clipPath id=\"bench-scaling-clip\"><rect x=\"74\" y=\"19\" width=\"492\" height=\"194\"/></clipPath><pattern id=\"bench-scaling-floor\" width=\"5\" height=\"5\" patternUnits=\"userSpaceOnUse\"><path d=\"M 0 5 L 5 0\" stroke=\"var(--muted)\" opacity=\"0.3\"/></pattern></defs>"
		frame = "<path d=\"M 74 19 V 213 H 566\" fill=\"none\" stroke=\"var(--line)\"/>"
		y_axis_lbl = "<text x=\"14\" y=\"116\" text-anchor=\"middle\" transform=\"rotate(-90 14 116)\" font-size=\"10.5\">${Fmt.xml(y_title)}</text>"
		drawn = "${pre}${Str.join_with(x_ticks.concat(y_ticks), "")}${frame}<g clip-path=\"url(#bench-scaling-clip)\">${floor}${band}${corridor}${Str.join_with(guides, "")}${cliff}${line}${Str.join_with(marks.map(|m| m.svg), "")}</g>${y_axis_lbl}<text x=\"320\" y=\"254\" text-anchor=\"middle\">${
			Fmt.xml(
				if axis.is_empty() {
					"Size"
				} else {
					axis
				},
			)
		}</text>"
		{ svg: svg(600, 266, metric, drawn), hits: marks.map(|m| m.hit) }
	}

	case_mark : BenchPlots.Case, Str, (F64, F64 -> List((F64, F64))), Str -> List({ svg : Str, hit : Chart.Hit })
	case_mark = |c, metric, convert, selected| {
		case_id = Decode.text(c.row, "case_id")
		name = Decode.text(c.row, "label")
		failed = Decode.text(c.row, "failed_reason")
		cost = Decode.number(c.metric, "median") ?? 0
		median = if failed.is_empty() {
			convert(c.x, cost)
		} else {
			convert(c.x, 1).map(|(x, _)| (x, 26))
		}
		median.map(
			|(x, y)| {
				is_floor = Decode.text(c.row, "at_floor") == "1"
				in_fit = Decode.text(c.row, "in_fit") == "1"
				spread = |low, high, stroke| match (Decode.number(c.metric, low), Decode.number(c.metric, high)) {
					(Ok(lo), Ok(hi)) => match (convert(c.x, lo).first(), convert(c.x, hi).first()) {
						(Ok((_, a)), Ok((_, b))) => "<path d=\"M ${Draw.px(x)} ${Draw.px(a)} V ${Draw.px(b)}\" stroke=\"var(--c0)\" stroke-width=\"${stroke}\"/>"
						_ => ""
					}
					_ => ""
				}
				halo = if Decode.text(c.metric, "bimodal") == "1" or (Decode.number(c.metric, "drift_score") ?? 0).abs() > 0.05 {
					"<circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"8\" fill=\"none\" stroke=\"var(--warnc)\"/>"
				} else {
					""
				}
				outline = if selected == case_id {
					"<circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"11\" fill=\"none\" stroke=\"var(--ink)\"/>"
				} else {
					""
				}
				center = if !failed.is_empty() {
					"<path d=\"M ${Draw.px(x - 4)} ${Draw.px(y - 4)} l 8 8 m -8 0 l 8 -8\" stroke=\"var(--bad)\" stroke-width=\"2\"/>"
				} else if is_floor {
					"<circle cx=\"${Draw.px(x)}\" cy=\"${Draw.px(y)}\" r=\"4\" fill=\"var(--panel)\" stroke=\"var(--c0)\" stroke-width=\"2\"/>"
				} else {
					Chart.marker(
						x,
						y,
						if in_fit {
							0
						} else {
							2
						},
					)
				}
				label = if !failed.is_empty() {
					"${name} · ${failed}"
				} else {
					ci = match (Decode.number(c.metric, "ci_low"), Decode.number(c.metric, "ci_high")) {
						(Ok(lo), Ok(hi)) => " · 95% CI ${Fmt.metric_value(lo, metric)} to ${Fmt.metric_value(hi, metric)}"
						_ => ""
					}
					per = if c.x > 0 {
						" · ${Fmt.metric_value(cost / c.x, metric)} per unit"
					} else {
						""
					}
					faults = Decode.text(c.row, "minor_page_faults")
					"${name} · ${metric.replace_each("_", " ")} ${Fmt.metric_value(cost, metric)}${per}${ci} · ${Decode.text(c.row, "runs")} runs${
						if faults.is_empty() or faults == "0" {
							""
						} else {
							" · ${faults} minor faults"
						}
					}"
				}
				seeds = c.seeds.map_with_index(
					|v, i| convert(c.x, v.median).map(
						|(sx, sy)| {
							jitter = ((i % 9).to_f64() - 4) * 1.7
							y_ = sy.max(20).min(212)
							{ svg: "<circle cx=\"${Draw.px(sx + jitter)}\" cy=\"${Draw.px(y_)}\" r=\"2.3\" fill=\"var(--panel)\" stroke=\"var(--c1)\"/>", hit: hit(case_id, "Seed ${v.seed} · ${metric.replace_each("_", " ")} ${Fmt.metric_value(v.median, metric)}", sx + jitter, y_, 600, 266, 70, 100) }
						},
					),
				).fold([], |all, markers| all.concat(markers))
				mark = { svg: "${spread("p5", "p95", "1")}${spread("q1", "q3", "4")}${halo}${center}${outline}", hit: hit(case_id, label, x, y.max(19).min(213), 600, 266, 220, 400) }
				[mark].concat(seeds)
			},
		).fold([], |xs, marks| xs.concat(marks))
	}

	param_axes : List(Decode.Row) -> List(Str)
	param_axes = |rows| {
		by_name = rows.fold(
			Dict.empty(),
			|axes, row| {
				key = Decode.text(row, "param_name")
				value = Decode.text(row, "param_value")
				axes.insert(key, (axes.get(key) ?? Set.empty()).insert(value))
			},
		)
		by_name.to_list().keep_if(|(_, values)| values.len() > 1).map(|(key, _)| key)
	}

	cases_for : List(Decode.Row), (Str, Str) -> List(Str)
	cases_for = |params, (axis, value)| params.keep_if(|r| Decode.text(r, "param_name") == axis and Decode.text(r, "param_value") == value).map(|r| Decode.text(r, "case_id"))

	grid : Decode.Slice, Str, Str, Str, Str -> Chart.Layout
	grid = |data, x_name, y_name, metric, selected| {
		params = Decode.rows(data, "params")
		xs = param_vals(params, x_name)
		ys = param_vals(params, y_name)
		if x_name == y_name or xs.is_empty() or ys.is_empty() {
			return empty("Choose two varying parameters to compare.")
		}
		case_params = params.fold(
			Dict.empty(),
			|by_case, row| {
				id = Decode.text(row, "case_id")
				name = Decode.text(row, "param_name")
				by_case.insert(id, (by_case.get(id) ?? []).append((name, Decode.text(row, "param_value"))))
			},
		)
		cells = BenchPlots.case_rows(data, metric, []).fold(
			Dict.empty(),
			|items, c| {
				id = Decode.text(c.row, "case_id")
				p = case_params.get(id) ?? []
				k = (Decode.text(p, x_name), Decode.text(p, y_name))
				rate = if c.x > 0 {
					(Decode.number(c.metric, "median") ?? 0) / c.x
				} else {
					0
				}
				current = items.get(k) ?? []
				if !xs.contains(k.0) or !ys.contains(k.1) {
					items
				} else {
					items.insert(k, current.append({ c, rate, id }))
				}
			},
		)
		fills = cells.to_list().fold([], |values, (_, entries)| values.concat(entries.keep_if(|e| e.rate > 0).map(|e| log(e.rate))))
		lo = Stats.min(fills)
		hi = Stats.max(fills)
		x_vals = xs.take_first(20)
		y_vals = ys.take_first(20)
		dx = (500 / x_vals.len().to_f64()).min(100)
		dy = 28.F64
		height = 96 + 28 * y_vals.len()
		x_labels = x_vals.map_with_index(|value, i| "<text x=\"${Draw.px(82 + (i.to_f64() + 0.5) * dx)}\" y=\"38\" text-anchor=\"middle\">${Fmt.xml(value)}</text>")
		rows = y_vals.map_with_index(
			|yv, yi| {
				y = 44 + yi.to_f64() * dy
				marks = x_vals.map_with_index(
					|xv, xi| {
						x = 82 + xi.to_f64() * dx
						options = cells.get((xv, yv)) ?? []
						row = options.find_first(|candidate| candidate.id == selected) ?? (options.first() ?? { c: { row: [], metric: [], x: 0, seeds: [] }, rate: 0, id: "" })
						opacity = if row.rate <= 0 {
							0.07
						} else if hi > lo {
							0.18 + 0.75 * (log(row.rate) - lo) / (hi - lo)
						} else {
							0.55
						}
						failed = !Decode.text(row.c.row, "failed_reason").is_empty()
						halo = Decode.text(row.c.metric, "bimodal") == "1"
						is_selected = !row.id.is_empty() and row.id == selected
						border = if is_selected { " stroke=\"var(--ink)\" stroke-width=\"2\"" } else { "" }
						text_fill = if opacity >= 0.48 { "#ffffff" } else { "var(--ink)" }
						pip = if failed or halo {
							"<circle cx=\"${Draw.px(x + dx - 6)}\" cy=\"${Draw.px(y + 5)}\" r=\"2.6\" fill=\"var(--${
								if failed {
									"bad"
								} else {
									"warnc"
								}
							})\"/>"
						} else {
							""
						}
						value = if failed {
							"×"
						} else if row.rate > 0 {
							Fmt.compact(row.rate)
						} else {
							"—"
						}
						{
							svg: "<rect x=\"${Draw.px(x)}\" y=\"${Draw.px(y)}\" width=\"${Draw.px(dx - 2)}\" height=\"26\" rx=\"3\" fill=\"var(--c0)\" opacity=\"${Fmt.fixed(opacity, 2)}\"${border}/><text x=\"${Draw.px(x + dx / 2)}\" y=\"${Draw.px(y + 16)}\" text-anchor=\"middle\" fill=\"${text_fill}\">${value}</text>${pip}",
							hit: hit(
								row.id,
								"${x_name} ${xv} · ${y_name} ${yv} · ${metric.replace_each("_", " ")}/unit ${value}${
									if options.len() > 1 {
										" · ${options.len().to_str()} cases share this cell"
									} else {
										""
									}
								}",
								x + dx / 2,
								y + 13,
								600,
								height,
								(dx * 8).round_to_u64_try() ?? 100,
								130000 // height,
							),
						}
					},
				)
				row_label = { svg: "<text x=\"74\" y=\"${Draw.px(y + 16)}\" text-anchor=\"end\">${Fmt.xml(yv)}</text>", hit: hit("@${yv}", "${y_name} = ${yv}", 39, y + 13, 600, height, 600, 130000 // height) }
				[row_label].concat(marks)
			},
		).fold([], |all, row| all.concat(row))
		ly_leg = (56 + 28 * y_vals.len()).to_f64()
		swatches = [0.18, 0.36, 0.55, 0.74, 0.93].map_with_index(|op, i| "<rect x=\"${Draw.px(116 + i.to_f64() * 14)}\" y=\"${Draw.px(ly_leg)}\" width=\"12\" height=\"10\" rx=\"2\" fill=\"var(--c0)\" opacity=\"${Fmt.fixed(op, 2)}\"/>")
		legend = "<text x=\"82\" y=\"${Draw.px(ly_leg + 9)}\" font-size=\"10\" fill=\"var(--muted)\">Lower</text>${Str.join_with(swatches, "")}<text x=\"190\" y=\"${Draw.px(ly_leg + 9)}\" font-size=\"10\" fill=\"var(--muted)\">Higher cost/unit</text>"
		{ svg: svg(600, height, "Measured parameter combinations", "<text x=\"${Draw.px(82 + x_vals.len().to_f64() * dx / 2)}\" y=\"18\" text-anchor=\"middle\" font-weight=\"600\">${Fmt.xml(x_name)}</text><text x=\"74\" y=\"24\" text-anchor=\"end\" font-weight=\"600\">${Fmt.xml(y_name)}</text>${Str.join_with(x_labels, "")}${Str.join_with(rows.map(|r| r.svg), "")}${legend}"), hits: rows.map(|r| r.hit) }
	}

	function_rows : Decode.Slice, Str -> List(Decode.Row)
	function_rows = |data, series| {
		known = Decode.rows(data, "functions").keep_if(|r| Decode.text(r, "series") == series)
		estimates = Dict.from_list(known.map(|r| (Decode.text(r, "frame_id"), r)))
		frames = Decode.rows(data, "frames")
		cases = Decode.rows(data, "cases").keep_if(|r| Decode.uint(r, "probe_seq") == 0)
		biggest = cases.fold(
			[],
			|best, r| if best.is_empty() or case_size(r) > case_size(best) {
				r
			} else {
				best
			},
		)
		big_id = Decode.text(biggest, "case_id")
		measured = Decode.rows(data, "function_cases").keep_if(|r| Decode.text(r, "series") == series)
		shares = Dict.from_list(measured.keep_if(|r| Decode.text(r, "case_id") == big_id).map(|r| (Decode.text(r, "frame_id"), Decode.text(r, "share"))))
		measured_ids = Set.from_list(measured.map(|r| Decode.text(r, "frame_id")))
		other = frames.keep_if(
			|r| {
				id = Decode.text(r, "frame_id")
				measured_ids.contains(id) and !estimates.contains(id)
			},
		).map(|r| r.append(("share_largest", shares.get(Decode.text(r, "frame_id")) ?? "0")).append(("series", series)))
		known.concat(other).sort_with(|a, b| number_order(Decode.number(b, "share_largest") ?? 0, Decode.number(a, "share_largest") ?? 0))
	}

	contribution : Decode.Slice, Str, Str, Str, List(Str) -> Chart.Layout
	contribution = |data, series, active, focus, allowed| {
		fns = BenchPlots.function_rows(data, series).take_first(7)
		cases = Decode.rows(data, "cases").keep_if(|r| Decode.uint(r, "probe_seq") == 0 and (allowed.is_empty() or allowed.contains(Decode.text(r, "case_id")))).sort_with(|a, b| number_order(case_size(a), case_size(b)))
		by_trace = Dict.from_list(Decode.rows(data, "function_cases").keep_if(|r| Decode.text(r, "series") == series).map(|r| ((Decode.text(r, "case_id"), Decode.text(r, "frame_id")), Decode.number(r, "share") ?? 0)))
		if fns.is_empty() or cases.is_empty() or by_trace.len() == 0 {
			return empty("No function shares by case were recorded for this series.")
		}
		x_at = |i| {
			if cases.len() > 1 {
				85 + i.to_f64() * 473 / (cases.len() - 1).to_f64()
			} else {
				320.F64
			}
		}
		y_at = |v| 192 - 169 * v
		svg_h = 264.U64
		layers = fns.fold(
			{ cumulative: List.repeat(0.F64, cases.len()), marks: [], rank: 0.U64 },
			|acc, r| {
				id = Decode.text(r, "frame_id")
				name = Decode.text(r, "name")
				shares = cases.map(|c| by_trace.get((Decode.text(c, "case_id"), id)) ?? 0)
				next = shares.map_with_index(|share, i| ((acc.cumulative.get(i) ?? 0) + share).min(1))
				upper = next.map_with_index(|v, i| (x_at(i), y_at(v)))
				lower = acc.cumulative.map_with_index(|v, i| (x_at(i), y_at(v))).rev()
				color = Chart.color(acc.rank)
				opacity = if focus.is_empty() or focus == id or focus == name or focus == DrawFlame.frame_key(r) {
					"0.78"
				} else {
					"0.28"
				}
				marks = shares.map_with_index(
					|share, i| {
						x = x_at(i)
						y = y_at((next.get(i) ?? 0) - share / 2)
						case_row = cases.get(i) ?? []
						case_id = Decode.text(case_row, "case_id")
						case_lbl = Decode.text(case_row, "label")
						marker = if cases.len() == 1 and share > 0 {
							"<rect x=\"${Draw.px(x - 85)}\" y=\"${Draw.px(y_at(next.get(i) ?? 0))}\" width=\"170\" height=\"${Draw.px(share * 169)}\" fill=\"${color}\" opacity=\"${opacity}\"/>"
						} else {
							""
						}
						{
							svg: marker,
							hit: hit(
								if share > 0 {
									"${id}|${case_id}"
								} else {
									""
								},
								"${case_lbl} · ${name} · ${Fmt.share(share)}",
								x,
								y,
								600,
								svg_h,
								3300 // cases.len(),
								((share * 3400).round_to_u64_try() ?? 0).max(100),
							),
						}
					},
				).keep_if(|m| !m.hit.id.is_empty())
				shapes = if cases.len() > 1 {
					"<polygon points=\"${coords(upper.concat(lower))}\" fill=\"${color}\" opacity=\"${opacity}\"/>"
				} else {
					""
				}
				{ cumulative: next, marks: acc.marks.concat([{ svg: shapes, hit: hit("", "", 0, 0, 600, svg_h, 0, 0) }]).concat(marks), rank: acc.rank + 1 }
			},
		)
		has_other = layers.cumulative.any(|v| 1 - v > 0.005)
		other_poly = if has_other and cases.len() > 1 {
			top_edge = cases.map_with_index(|_, i| (x_at(i), y_at(1)))
			bot_edge = layers.cumulative.map_with_index(|v, i| (x_at(i), y_at(v))).rev()
			"<polygon points=\"${coords(top_edge.concat(bot_edge))}\" fill=\"var(--sel)\" opacity=\"0.65\"/>"
		} else if has_other and cases.len() == 1 {
			rem = (1 - (layers.cumulative.first() ?? 0)).max(0)
			"<rect x=\"${Draw.px(x_at(0) - 85)}\" y=\"${Draw.px(y_at(1))}\" width=\"170\" height=\"${Draw.px(rem * 169)}\" fill=\"var(--sel)\" opacity=\"0.65\"/>"
		} else {
			""
		}
		chosen = cases.find_first_index(|r| Decode.text(r, "case_id") == active).map_ok(|i| "<path d=\"M ${Draw.px(x_at(i))} 23 V 192\" stroke=\"var(--ink)\" stroke-width=\"1.5\" stroke-dasharray=\"4 3\"/>") ?? ""
		grid_lines = [0, 25, 50, 75, 100].map(
			|percent| {
				y = Draw.px(y_at(percent / 100))
				"<path class=\"grid\" d=\"M 72 ${y} H 572\"/><text x=\"66\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${Fmt.fixed(percent, 0)}%</text>"
			},
		)
		label_stride = if cases.len() <= 7 { 1 } else { (cases.len() + 5) // 6 }
		case_labels = cases.map_with_index(
			|c, i| if i % label_stride == 0 or i + 1 == cases.len() {
				"<text x=\"${Draw.px(x_at(i))}\" y=\"210\" text-anchor=\"middle\">${Fmt.xml(Fmt.clip(Decode.text(c, "label"), 11))}</text>"
			} else {
				""
			},
		)
		legend_items = fns.take_first(5).map_with_index(|r, idx| {
			lx_ = 72 + (idx % 3).to_f64() * 170
			ly_ = 228 + (idx // 3).to_f64() * 16
			"<rect x=\"${Draw.px(lx_)}\" y=\"${Draw.px(ly_ - 8)}\" width=\"9\" height=\"9\" rx=\"2\" fill=\"${Chart.color(idx)}\" opacity=\"0.85\"/><text x=\"${Draw.px(lx_ + 13)}\" y=\"${Draw.px(ly_)}\" font-size=\"10\">${Fmt.xml(Fmt.clip(Decode.text(r, "name"), 20))}</text>"
		})
		other_leg = if has_other {
			idx = fns.take_first(5).len()
			lx_ = 72 + (idx % 3).to_f64() * 170
			ly_ = 228 + (idx // 3).to_f64() * 16
			"<rect x=\"${Draw.px(lx_)}\" y=\"${Draw.px(ly_ - 8)}\" width=\"9\" height=\"9\" rx=\"2\" fill=\"var(--sel)\" stroke=\"var(--line)\"/><text x=\"${Draw.px(lx_ + 13)}\" y=\"${Draw.px(ly_)}\" font-size=\"10\">Other functions</text>"
		} else {
			""
		}
		{ svg: svg(600, svg_h, "Function contribution", "${Str.join_with(grid_lines, "")}${other_poly}${Str.join_with(layers.marks.map(|m| m.svg), "")}${chosen}${Str.join_with(case_labels, "")}${Str.join_with(legend_items, "")}${other_leg}"), hits: layers.marks.map(|m| m.hit).keep_if(|h| !h.id.is_empty()) }
	}

}

tupled_ceiling : Str, F64, F64, F64, (F64, F64 -> List((F64, F64))) -> List((F64, F64))
tupled_ceiling = |kind, ax, ay, x, boundary| match BenchPlots.ceiling(kind, ax, ay, x) {
	Ok(cost) => boundary(x, cost)
	Err(_) => []
}

case_size : Decode.Row -> F64
case_size = |r| Decode.number(r, "x_value") ?? (Decode.number(r, "size_value") ?? 0)

number_order : F64, F64 -> [Before, Same, After]
number_order = |a, b| if a < b {
	Before
} else if a > b {
	After
} else {
	Same
}

param_vals : List(Decode.Row), Str -> List(Str)
param_vals = |params, name| params.fold(
	[],
	|values, r| {
		v = Decode.text(r, "param_value")
		if Decode.text(r, "param_name") != name or values.contains(v) {
			values
		} else {
			values.append(v)
		}
	},
).sort_with(|a, b| number_order(F64.from_str(a) ?? 0, F64.from_str(b) ?? 0))

tupled : Chart.Scale, F64, F64 -> List((F64, F64))
tupled = |mode, x, y| match BenchPlots.transform(mode, x, y) {
	Ok(p) => [p]
	Err(_) => []
}

coords : List((F64, F64)) -> Str
coords = |ps| Str.join_with(ps.map(|(x, y)| "${Draw.px(x)},${Draw.px(y)}"), " ")

empty : Str -> Chart.Layout
empty = |message| { svg: "<p class=\"muted\">${Fmt.xml(message)}</p>", hits: [] }

stride_sample : List(F64), U64 -> List(F64)
stride_sample = |xs, limit| {
	n = xs.len()
	if n <= limit or limit < 2 {
		xs
	} else {
		(0.U64).until(limit).fold([], |out, i| {
			idx = i * (n - 1) // (limit - 1)
			match xs.get(idx) {
				Ok(v) => out.append(v)
				Err(_) => out
			}
		})
	}
}

svg : U64, U64, Str, Str -> Str
svg = |width, height, label, body| "<svg class=\"suite-svg\" role=\"img\" aria-label=\"${Fmt.xml(label)}\" viewBox=\"0 0 ${width.to_str()} ${height.to_str()}\">${body}</svg>"

hit : Str, Str, F64, F64, U64, U64, U64, U64 -> Chart.Hit
hit = |id, label, x, y, width, height, half_x, half_y| {
	id,
	label,
	half_x,
	half_y,
	x: (x * 10000 / width.to_f64()).round_to_u64_try() ?? 0,
	y: (y * 10000 / height.to_f64()).round_to_u64_try() ?? 0,
}

expect BenchPlots.transform(NormalizedPerX, 100, 300).map_ok(|(x, y)| (Fmt.fixed(x, 2), y)) == Ok(("2.00", 3))
expect BenchPlots.transform(Log10, 0, 96) == Err(Missing)
expect BenchPlots.ceiling("Quadratic", 16, 5, 32) == Ok(20)
expect BenchPlots.seed_values("[{\"seed\":33,\"failed\":null,\"metrics\":{\"ns\":{\"median\":123}}}]", "ns") == [{ seed: "33", median: 123 }]
