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
		x_of = |x| 66 + 500 * (x - lx) / (hx - lx)
		y_of = |y| 213 - 194 * (y - ly) / (hy - ly)
		tick = |value| Fmt.compact(if mode == Log10 { F64.pow(10, value) } else { value })
		x_marks = if mode == NormalizedPerX {
			Set.from_list(positions).to_list().sort_with(number_order).take_first(8)
		} else {
			Chart.ticks(lx, hx)
		}
		x_ticks = x_marks.map(|v| {
			x = Draw.px(x_of(v))
			label = if mode == NormalizedPerX { Fmt.compact(F64.pow(10, v)) } else { tick(v) }
			"<path class=\"grid\" d=\"M ${x} 19 V 213\"/><text x=\"${x}\" y=\"231\" text-anchor=\"middle\">${label}</text>"
		})
		y_ticks = Chart.ticks(ly, hy).map(
			|v| {
				y = Draw.px(y_of(v))
				"<path class=\"grid\" d=\"M 66 ${y} H 566\"/><text x=\"59\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${tick(v)}</text>"
			},
		)
		first = cases.find_first(|r| r.x > 0 and Decode.text(r.row, "in_fit") == "1" and Decode.text(r.row, "at_floor") != "1" and Decode.uint(r.row, "probe_seq") == 0 and (Decode.number(r.metric, "median") ?? 0) > 0)
		anchor = first.map_ok(|r| (r.x, Decode.number(r.metric, "median") ?? 0))
		boundary = |x, y| tupled(mode, x, y).map(|(px, py)| (x_of(px), y_of(py)))
		allowed_region = match anchor {
			Ok((ax, ay)) => cases.fold(
				[],
				|ps, r| match BenchPlots.ceiling(Decode.text(fit, "max_growth_declared"), ax, ay, r.x) {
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
			(end, _) = allowed_region.last() ?? (0, 0)
			"<polygon points=\"${coords(allowed_region.concat([(end, 213), (start, 213)]))}\" fill=\"var(--c2)\" opacity=\"0.11\"/><polyline points=\"${coords(allowed_region)}\" fill=\"none\" stroke=\"var(--c2)\" stroke-dasharray=\"5 3\"/>"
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
		} else {
			top = Stats.min(floor_marks.map(|(_, y)| y)).max(19).min(213)
			"<rect x=\"66\" y=\"${Draw.px(top)}\" width=\"500\" height=\"${Draw.px(213 - top)}\" fill=\"url(#bench-scaling-floor)\"/>"
		}
		guides = if mode == Log10 {
			match anchor {
				Ok((a, b)) => ["Linear", "NLogN", "Quadratic"].map(
					|p| {
						ps = cases.fold(
							[],
							|rs, r| if r.x >= a {
								rs.concat(tupled_ceiling(p, a, b, r.x, boundary))
							} else {
								rs
							},
						)
						"<polyline points=\"${coords(ps)}\" fill=\"none\" stroke=\"var(--muted)\" opacity=\"0.45\" stroke-dasharray=\"3 4\"/>"
					},
				)
				Err(_) => []
			}
		} else {
			[]
		}
		cliff_at = Decode.number(fit, "step_to").map_ok(|size| tupled(mode, size, 1).first().map_ok(|(x, _)| x_of(x)) ?? 0) ?? 0
		cliff = if cliff_at > 66 and cliff_at < 566 {
			"<path d=\"M ${Draw.px(cliff_at)} 19 V 213\" stroke=\"var(--warnc)\" stroke-dasharray=\"4 3\"/>"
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
		pre = "<defs><clipPath id=\"bench-scaling-clip\"><rect x=\"66\" y=\"19\" width=\"500\" height=\"194\"/></clipPath><pattern id=\"bench-scaling-floor\" width=\"5\" height=\"5\" patternUnits=\"userSpaceOnUse\"><path d=\"M 0 5 L 5 0\" stroke=\"var(--muted)\" opacity=\"0.3\"/></pattern></defs>"
		drawn = "${pre}${Str.join_with(x_ticks.concat(y_ticks), "")}<g clip-path=\"url(#bench-scaling-clip)\">${floor}${band}${corridor}${Str.join_with(guides, "")}${cliff}${line}${Str.join_with(marks.map(|m| m.svg), "")}</g><text x=\"316\" y=\"254\" text-anchor=\"middle\">${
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
					ci = if Decode.text(c.metric, "ci_low").is_empty() {
						""
					} else {
						" · 95% CI ${Decode.text(c.metric, "ci_low")}–${Decode.text(c.metric, "ci_high")}"
					}
					per = if c.x > 0 {
						" · ${Fmt.fixed(cost / c.x, 2)} per unit"
					} else {
						""
					}
					faults = Decode.text(c.row, "minor_page_faults")
					"${name} · ${metric} ${Fmt.fixed(cost, 2)}${per}${ci} · ${Decode.text(c.row, "runs")} runs${
						if faults.is_empty() {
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
							{ svg: "<circle cx=\"${Draw.px(sx + jitter)}\" cy=\"${Draw.px(y_)}\" r=\"2.3\" fill=\"var(--panel)\" stroke=\"var(--c1)\"/>", hit: hit(case_id, "Seed ${v.seed} · ${metric} ${Fmt.fixed(v.median, 2)}", sx + jitter, y_, 600, 266, 70, 100) }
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
		height = 72 + 28 * y_vals.len()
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
						pip = if failed or halo {
							"<circle cx=\"${Draw.px(x + dx - 5)}\" cy=\"${Draw.px(y + 4)}\" r=\"2.4\" fill=\"var(--${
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
							Fmt.fixed(row.rate, 2)
						} else {
							"—"
						}
						{
							svg: "<rect x=\"${Draw.px(x)}\" y=\"${Draw.px(y)}\" width=\"${Draw.px(dx - 2)}\" height=\"26\" fill=\"var(--c0)\" opacity=\"${Fmt.fixed(opacity, 2)}\"/><text x=\"${Draw.px(x + dx / 2)}\" y=\"${Draw.px(y + 16)}\" text-anchor=\"middle\">${value}</text>${pip}",
							hit: hit(
								row.id,
								"${x_name} ${xv} · ${y_name} ${yv} · ${metric}/size ${value}${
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
				row_label = { svg: "<text x=\"74\" y=\"${Draw.px(y + 16)}\" text-anchor=\"end\">${Fmt.xml(yv)}</text>", hit: hit("@${yv}", "${y_name} = ${yv} · filter scaling", 39, y + 13, 600, height, 600, 130000 // height) }
				[row_label].concat(marks)
			},
		).fold([], |all, row| all.concat(row))
		{ svg: svg(600, height, "Measured parameter combinations", "<text x=\"82\" y=\"19\">${Fmt.xml(x_name)}</text><text x=\"5\" y=\"38\">${Fmt.xml(y_name)}</text>${Str.join_with(x_labels, "")}${Str.join_with(rows.map(|r| r.svg), "")}"), hits: rows.map(|r| r.hit) }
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
		low = case_size(cases.first() ?? [])
		high = case_size(cases.last() ?? [])
		x_at = |i| {
			if high > low {
				size = case_size(cases.get(i) ?? [])
				85 + (size - low) * 473 / (high - low)
			} else {
				72 + (i.to_f64() + 0.5) * 500 / cases.len().to_f64()
			}
		}
		y_at = |v| 192 - 169 * v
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
					"0.73"
				} else {
					"0.33"
				}
				marks = shares.map_with_index(
					|share, i| {
						x = x_at(i)
						y = y_at((next.get(i) ?? 0) - share / 2)
						case_id = Decode.text(cases.get(i) ?? [], "case_id")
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
								"${name} · ${Fmt.share(share)}",
								x,
								y,
								600,
								235,
								3300 // cases.len(),
								((share * 3400).round_to_u64_try() ?? 0).max(100),
							),
						}
					},
				).keep_if(|m| !m.hit.id.is_empty())
				shapes = "<polygon points=\"${coords(upper.concat(lower))}\" fill=\"${color}\" opacity=\"${opacity}\"/>"
				{ cumulative: next, marks: acc.marks.concat([{ svg: shapes, hit: hit("", "", 0, 0, 600, 235, 0, 0) }]).concat(marks), rank: acc.rank + 1 }
			},
		)
		chosen = cases.find_first_index(|r| Decode.text(r, "case_id") == active).map_ok(|i| "<path d=\"M ${Draw.px(x_at(i))} 23 V 192\" stroke=\"var(--ink)\" stroke-dasharray=\"4 3\"/>") ?? ""
		grid_lines = [0, 25, 50, 75, 100].map(
			|percent| {
				y = Draw.px(y_at(percent / 100))
				"<path class=\"grid\" d=\"M 72 ${y} H 572\"/><text x=\"66\" y=\"${y}\" text-anchor=\"end\" dominant-baseline=\"middle\">${Fmt.fixed(percent, 0)}%</text>"
			},
		)
		case_labels = cases.map_with_index(
			|c, i| if cases.len() <= 8 or i == 0 or i + 1 == cases.len() {
				"<text x=\"${Draw.px(x_at(i))}\" y=\"212\" text-anchor=\"middle\">${Fmt.xml(Fmt.clip(Decode.text(c, "label"), 13))}</text>"
			} else {
				""
			},
		)
		{ svg: svg(600, 235, "Function contribution", "${Str.join_with(grid_lines, "")}${Str.join_with(layers.marks.map(|m| m.svg), "")}${chosen}${Str.join_with(case_labels, "")}"), hits: layers.marks.map(|m| m.hit).keep_if(|h| !h.id.is_empty()) }
	}

	allocation : List(Decode.Row) -> Chart.Layout
	allocation = |rows| {
		get = |key| Decode.number(rows.find_first(|r| Decode.text(r, "metric") == key) ?? [], "median") ?? 0
		measures = [
			("Requested", get("requested_bytes").max(get("alloc_bytes"))),
			("Copied by realloc", get("realloc_moved_bytes")),
			("Peak live", get("peak_live_bytes")),
		]
		high = Stats.max(measures.map(|(_, v)| v))
		if high <= 0 {
			return empty("No allocation traffic was recorded for this case.")
		}
		bars = measures.map_with_index(
			|(name, n), i| {
				y = 18 + i * 30
				w = Draw.px(n / high * 310)
				"<text x=\"141\" y=\"${(y + 14).to_str()}\" text-anchor=\"end\">${name}</text><rect x=\"150\" y=\"${y.to_str()}\" width=\"${w}\" height=\"20\" fill=\"${Chart.color(i)}\"/><text x=\"469\" y=\"${(y + 14).to_str()}\">${Fmt.fixed(n, 0)} B</text>"
			},
		)
		{ svg: svg(600, 112, "Allocation traffic and working set", Str.join_with(bars, "")), hits: [] }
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

svg : U64, U64, Str, Str -> Str
svg = |width, height, label, body| "<svg class=\"suite-svg\" role=\"img\" aria-label=\"${Fmt.xml(label)}\" viewBox=\"0 0 ${width.to_str()} ${height.to_str()}\" preserveAspectRatio=\"none\">${body}</svg>"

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
