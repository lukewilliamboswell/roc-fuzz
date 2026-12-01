import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import Decode
import Draw
import Flame
import Fmt
import Profile
import Scan

## Use the existing tree for absolute weights. Scaling changes use the
## signed difference between independently normalized stack shares.
DrawFlame := [].{
	frame : Decode.Row -> Profile.Frame
	frame = |r| {
		name: Decode.text(r, "name"),
		mod_name: Decode.text(r, "module"),
		line: Decode.uint(r, "line"),
		kind: Profile.kind_of(Decode.text(r, "kind")),
		inlined: Decode.text(r, "inlined") == "1",
	}

	frame_key : Decode.Row -> Str
	frame_key = |r| {
		f = DrawFlame.frame(r)
		Flame.fn_key({ name: f.name, mod_name: f.mod_name, kind: f.kind })
	}

	focus_key : Str -> Str
	focus_key = |id| {
		parts = id.split_on("@")
		if parts.len() > 1 and (U64.from_str(parts.first() ?? "")).is_ok() {
			Str.join_with(parts.drop_first(1), "@")
		} else {
			id
		}
	}

	Indexed : { doc : Profile.Model, stack_ids : Dict(U64, U64), samples : List(Decode.Row) }

	indexed : Decode.Slice -> DrawFlame.Indexed
	indexed = |data| {
		frames = Decode.rows(data, "frames")
		stack_rows = Decode.rows(data, "stacks")
		frame_ids = Dict.from_list(frames.map_with_index(|r, i| (Decode.uint(r, "frame_id"), i)))
		stack_ids = Dict.from_list(stack_rows.map_with_index(|r, i| (Decode.uint(r, "stack_id"), i)))
		stacks = stack_rows.map(
			|r| {
				ids = (Scan.uints(Decode.text(r, "frame_ids_json").to_utf8(), 0).map_ok(|result| result.value)) ?? []
				ids.fold(
					[],
					|xs, id| match frame_ids.get(id) {
						Ok(index) => xs.append(index)
						Err(_) => xs
					},
				)
			},
		)
		{ doc: { ..Profile.empty, frames: frames.map(DrawFlame.frame), stacks }, stack_ids, samples: Decode.rows(data, "weights") }
	}

	tree : DrawFlame.Indexed, Str, (Decode.Row -> U64), Flame.Options -> Flame.Tree
	tree = |rows, series, weight_of, opts| {
		weights = rows.samples.fold(
			[],
			|xs, r| {
				key = Decode.text(r, "series")
				if !key.is_empty() and key != series {
					xs
				} else {
					match rows.stack_ids.get(Decode.uint(r, "stack_id")) {
						Ok(stack) => xs.append({ stack, weight: weight_of(r) })
						Err(_) => xs
					}
				}
			},
		)
		total = weights.fold(0.U64, |n, w| n + w.weight)
		Flame.tree(rows.doc, { key: series, unit: "", interval_ns: 0, weights, total }, opts)
	}

	graph : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	graph = |data, series, focus| {
		geometry = data.map2(series, |d, key| DrawFlame.tree(DrawFlame.indexed(d), key, |row| Decode.uint(row, "weight"), { fold: False, inverted: False })).map2(
			focus.signal(),
			|t, chosen| {
				rects = Flame.layout(t, 0, 1 / 900)
				max_depth = rects.fold(0.U64, |m, r| m.max(r.depth))
				hits = rects.map(
					|r| {
						f = Flame.fn_of(t, r.node)
						{ id: f.name, label: "${f.name} · ${f.mod_name}", x: ((r.x + r.w / 2) * 10000).round_to_u64_try() ?? 0, y: (2 * r.depth + 1) * 5000 // (max_depth + 1), half_x: (r.w * 5000).round_to_u64_try() ?? 0, half_y: 5000 // (max_depth + 1) }
					},
				)
				frame_focus = rects.fold(
					"",
					|seen, r| {
						f = Flame.fn_of(t, r.node)
						if seen.is_empty() and chosen == f.name {
							Flame.fn_key(f)
						} else {
							seen
						}
					},
				)
				{
					svg: if rects.is_empty() or t.grand_total == 0 {
						"<p class=\"muted\">No stack weights for this view.</p>"
					} else {
						Draw.flame_focused(t, rects, 900, frame_focus)
					},
					hits,
				}
			},
		)
		Chart.view("suite-flame", "Flame graph", geometry, |name| [focus.set(name)])
	}

	Diff : { left : Flame.Tree, right : Flame.Tree }
	Settings : { search : Str, fold : Bool, inverted : Bool }

	shares : Decode.Slice, Flame.Options -> DrawFlame.Diff
	shares = |data, opts| {
		rows = DrawFlame.indexed(data)
		{
			left: DrawFlame.tree(rows, "", |r| Decode.uint(r, "weight"), opts),
			right: DrawFlame.tree(rows, "", |r| Decode.uint(r, "diff_weight"), opts),
		}
	}

	diff_view : Signal(ctx, Decode.Slice), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	diff_view = |data, selection| DrawFlame.workbench(data, Engine.const(""), selection, True)

	bench_graph : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	bench_graph = |data, series, selection| DrawFlame.workbench(data, series, selection, False)

	workbench : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Bool -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	workbench = |data, series, selection, diff| {
		initial : DrawFlame.Settings
		initial = { search: "", fold: False, inverted: False }
		Engine.state(
			initial,
			|cfg| {
				opts = cfg.signal().map(|s| { fold: s.fold, inverted: s.inverted })
				trees = { data: data.lift(), series: series.lift(), opts }.Engine.Signal.map(
					|d| {
						if diff {
							DrawFlame.shares(d.data, d.opts)
						} else {
							t = DrawFlame.tree(DrawFlame.indexed(d.data), d.series, |r| Decode.uint(r, "weight"), d.opts)
							{ left: t, right: t }
						}
					},
				)
				query = cfg.signal().map(|s| s.search)
				zoom = trees.map2(
					selection.signal(),
					|d, id| {
						node = U64.from_str(id.split_on("@").first() ?? "") ?? 0
						if id.contains("@") and node < d.right.node_fn.len() and Flame.fn_key(Flame.fn_of(d.right, node)) == DrawFlame.focus_key(id) {
							node
						} else {
							0
						}
					},
				)
				focused = data.lift().map2(
					selection.signal(),
					|doc, id| {
						key = DrawFlame.focus_key(id)
						frames = Decode.rows(doc, "frames")
						frames.find_first(|r| Decode.text(r, "frame_id") == key).map_ok(DrawFlame.frame_key) ?? key
					},
				)
				geometry = { trees, query, zoom, focused }.Engine.Signal.map(|d| DrawFlame.layout(d.trees, d.zoom, d.query, d.focused, diff))
				breadcrumb = trees.map2(
					zoom,
					|d, node| Flame.path(d.right, node).map(
						|i| {
							f = Flame.fn_of(d.right, i)
							{ id: node_key(i, f), label: f.name }
						},
					),
				)
				label = if diff {
					"Scaling diff flame graph"
				} else {
					"Flame graph"
				}
				Html.div(
					"suite-lenses",
					[
						Html.div(
							"toolbar",
							[
								Html.text_input(Engine.const("Search stacks"), Search, query, [], cfg.set_value(|s, value| { ..s, search: value })),
								Html.button(
									"App code only",
									[
										Engine.class_s(
											opts.map(
												|o| if o.fold {
													"chip active"
												} else {
													"chip"
												},
											),
										),
									],
									cfg.update(|s| { ..s, fold: !s.fold }),
								),
								Html.button(
									"Inverted",
									[
										Engine.class_s(
											opts.map(
												|o| if o.inverted {
													"chip active"
												} else {
													"chip"
												},
											),
										),
									],
									cfg.update(|s| { ..s, inverted: !s.inverted }),
								),
								Html.p_s(
									trees.map2(
										query,
										|d, text| if text.is_empty() {
											""
										} else {
											"Matched ${Fmt.share(DrawFlame.matched(d.right, text))} of selected weight"
										},
									),
									[Engine.class("muted")],
								),
							],
						),
						Html.div(
							"toolbar suite-flame-crumbs",
							[
								Engine.each(
									breadcrumb,
									|row| row.id,
									|row| {
										Html.action_button(row.field(|r| r.label), Engine.const(False), [Engine.class("suite-crumb-chip")], Engine.handle_by(row.field(|r| r.id), |id, _| [selection.set(id)]))
									},
								),
								Engine.when(
									zoom.map(|z| z > 0),
									|| Html.button("Reset zoom", [Engine.class("chip")], Engine.handle(|_| [selection.set("")])),
									|| Engine.text(""),
								),
							],
						),
						Chart.view(
							if diff {
								"suite-flame-diff"
							} else {
								"bench-flame"
							},
							label,
							geometry,
							|id| [selection.set(id)],
						),
						if diff {
							Html.div("suite-plot-legend", [
								Html.p("Gained share (+)", "plot-key worst"),
								Html.p("Lost share (−)", "plot-key typical"),
								Html.p("Unchanged share", "plot-key"),
								Html.p("Box width shows the selected case's share. Click any frame to zoom.", "muted"),
							])
						} else {
							Html.div("suite-plot-legend", [
								Html.p("Roc code", "plot-key typical"),
								Html.p("Platform", "plot-key kind-platform"),
								Html.p("Builtins", "plot-key kind-builtin"),
								Html.p("Runtime / host", "plot-key budget"),
								Html.p("Click any frame to zoom in.", "muted"),
							])
						},
					],
				)
			},
		)
	}

	matched : Flame.Tree, Str -> F64
	matched = |tree_, query| {
		if query.is_empty() or tree_.grand_total == 0 {
			return 0
		}
		var $weight = 0.U64
		var $node = 1.U64
		while $node < tree_.node_fn.len() {
			if matches(Flame.fn_of(tree_, $node), query) {
				var $parent = tree_.parent.get($node) ?? 0
				while $parent > 0 and !matches(Flame.fn_of(tree_, $parent), query) {
					$parent = tree_.parent.get($parent) ?? 0
				}
				if $parent == 0 {
					$weight = $weight + (tree_.total.get($node) ?? 0)
				}
			}
			$node = $node + 1
		}
		$weight.to_f64() / tree_.grand_total.to_f64()
	}

	layout : DrawFlame.Diff, U64, Str, Str, Bool -> Chart.Layout
	layout = |{ left, right }, zoom, query, selected, diff| {
		if right.grand_total == 0 or (diff and left.grand_total == 0) {
			return {
				svg: if diff {
					"<p class='muted'>A comparison needs recorded stack weights for both cases.</p>"
				} else {
					"<p class='muted'>No stack weights for this view.</p>"
				},
				hits: [],
			}
		}
		rects = Flame.layout(right, zoom, 1 / 900)
		count = rects.fold(1.U64, |h, r| h.max(r.depth + 1))
		row_h = 21.U64
		height = row_h * count
		# Trees use the same stack order, including zero weights, so node
		# indices denote the same path on both sides. Layout uses case B.
		details = rects.map(
			|r| {
				f = Flame.fn_of(right, r.node)
				a = (left.total.get(r.node) ?? 0).to_f64() / left.grand_total.to_f64()
				b = (right.total.get(r.node) ?? 0).to_f64() / right.grand_total.to_f64()
				delta = (b - a) * 100
				sign = if delta > 0.005 {
					"+"
				} else if delta < -0.005 {
					"−"
				} else {
					""
				}
				change = "${sign}${Fmt.fixed(delta.abs(), 2)} pp"
				color = if diff {
					if delta > 0.005 {
						"var(--bad)"
					} else if delta < -0.005 {
						"var(--c0)"
					} else {
						"var(--muted)"
					}
				} else {
					Chart.color(
						match f.kind {
							Roc => 0
							Builtin => 2
							Platform => 1
							Runtime => 3
							Host => 3
							Instrumentation => 4
							Unknown => 6
						},
					)
				}
				opacity = if !query.is_empty() and !matches(f, query) {
					0.18
				} else if diff and !sign.is_empty() {
					0.42 + (delta.abs() / 22).min(0.54)
				} else {
					0.82
				}
				text_fill = if opacity >= 0.42 { "#ffffff" } else { "var(--ink)" }
				stroke = if !selected.is_empty() and (selected == Flame.fn_key(f) or selected == f.name) {
					" stroke='var(--ink)' stroke-width='1.8'"
				} else {
					""
				}
				x = 900 * r.x
				w = 900 * r.w
				y = r.depth * row_h
				name = Fmt.xml(
					Fmt.clip(
						if diff and !sign.is_empty() {
							"${sign} ${f.name}"
						} else {
							f.name
						},
						(w / 7.2).floor_to_u64_try() ?? 0,
					),
				)
				label = if w >= 28 {
					"<text x='${Draw.px(x + 4)}' y='${(y + 14).to_str()}' fill='${text_fill}'>${name}</text>"
				} else {
					""
				}
				{
					svg: "<rect x='${Draw.px(x)}' y='${y.to_str()}' width='${Draw.px(w.max(1) - 1)}' height='19.5' rx='2' fill='${color}' opacity='${Fmt.fixed(opacity, 2)}'${stroke}/>${label}",
					hit: {
						id: node_key(r.node, f),
						label: "${f.name} · ${f.mod_name} · ${
							if diff {
								"${Fmt.share(a)} → ${Fmt.share(b)} (${change})"
							} else {
								Fmt.share(b)
							}
						}",
						x: ((r.x + r.w / 2) * 10000).round_to_u64_try() ?? 0,
						y: (2 * r.depth + 1) * 5000 // count,
						half_x: (r.w * 5000).round_to_u64_try() ?? 0,
						half_y: 5000 // count,
					},
				}
			},
		)
		{ svg: "<svg class='flame-svg' role='img' aria-label='Stack weights' width='900' height='${height.to_str()}' viewBox='0 0 900 ${height.to_str()}'>${Str.join_with(details.map(|d| d.svg), "")}</svg>", hits: details.map(|d| d.hit) }
	}
}

ascii_lower : Str -> Str
ascii_lower = |s| Str.from_utf8_lossy(s.to_utf8().map(|b| if b >= 65 and b <= 90 { b + 32 } else { b }))

matches : Flame.Fn, Str -> Bool
matches = |f, query| {
	q = ascii_lower(query)
	ascii_lower(f.name).contains(q) or ascii_lower(f.mod_name).contains(q)
}

node_key : U64, Flame.Fn -> Str
node_key = |id, f| "${id.to_str()}@${Flame.fn_key(f)}"

expect {
	fixture = [
		(
			"frames",
			[
				[("frame_id", "10"), ("name", "scan"), ("kind", "roc")],
				[("frame_id", "20"), ("name", "decode"), ("kind", "roc")],
			],
		),
		(
			"stacks",
			[
				[("stack_id", "1"), ("frame_ids_json", "[10]")],
				[("stack_id", "2"), ("frame_ids_json", "[20]")],
			],
		),
		(
			"weights",
			[
				[("stack_id", "1"), ("weight", "10"), ("diff_weight", "900")],
				[("stack_id", "2"), ("weight", "90"), ("diff_weight", "100")],
			],
		),
	]
	diff = DrawFlame.shares(fixture, { fold: False, inverted: False })
	l = DrawFlame.layout(diff, 0, "", "", True)
	scan = l.hits.find_first(|h| h.label.starts_with("scan ·"))
	scan.map_ok(|h| h.half_x) == Ok(4500) and scan.map_ok(|h| h.label.contains("+80")) == Ok(True) and DrawFlame.matched(diff.right, "scan") == 0.9
}
