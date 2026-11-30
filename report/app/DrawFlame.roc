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

	tree : Decode.Slice, Str -> Flame.Tree
	tree = |data, series| {
		frames = Decode.rows(data, "frames")
		stack_rows = Decode.rows(data, "stacks")
		frame_ids = Dict.from_list(frames.map_with_index(|r, i| (Decode.uint(r, "frame_id"), i)))
		stack_ids = Dict.from_list(stack_rows.map_with_index(|r, i| (Decode.uint(r, "stack_id"), i)))
		stacks = stack_rows.map(|r| {
			ids = (Scan.uints(Decode.text(r, "frame_ids_json").to_utf8(), 0).map_ok(|result| result.value)) ?? []
			ids.fold([], |xs, id| match frame_ids.get(id) { Ok(index) => xs.append(index), Err(_) => xs })
		})
		weights = Decode.rows(data, "weights").fold([], |xs, r| {
			key = Decode.text(r, "series")
			if !key.is_empty() and key != series {
				xs
			} else {
				match stack_ids.get(Decode.uint(r, "stack_id")) {
					Ok(stack) => xs.append({ stack, weight: Decode.uint(r, "weight") })
					Err(_) => xs
				}
			}
		})
		total = weights.fold(0.U64, |n, w| n + w.weight)
		doc = { ..Profile.empty, frames: frames.map(DrawFlame.frame), stacks }
		Flame.tree(doc, { key: series, unit: "", interval_ns: 0, weights, total }, { fold: False, inverted: False })
	}

	graph : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	graph = |data, series, focus| {
		geometry = data.map2(series, |d, key| DrawFlame.tree(d, key)).map2(focus.signal(), |t, chosen| {
			rects = Flame.layout(t, 0, 1 / 900)
			max_depth = rects.fold(0.U64, |m, r| m.max(r.depth))
			hits = rects.map(|r| {
				f = Flame.fn_of(t, r.node)
				{ id: f.name, label: "${f.name} · ${f.mod_name}", x: ((r.x + r.w / 2) * 10000).round_to_u64_try() ?? 0, y: (2 * r.depth + 1) * 5000 // (max_depth + 1), half_x: (r.w * 5000).round_to_u64_try() ?? 0, half_y: 5000 // (max_depth + 1) }
			})
			frame_key = rects.fold("", |seen, r| {
				f = Flame.fn_of(t, r.node)
				if seen.is_empty() and chosen == f.name { Flame.fn_key(f) } else { seen }
			})
			{ svg: if rects.is_empty() or t.grand_total == 0 { "<p class=\"muted\">No stack weights for this view.</p>" } else { Draw.flame_focused(t, rects, 900, frame_key) }, hits }
		})
		Chart.view("suite-flame", "Flame graph", geometry, |name| [focus.set(name)])
	}

	diff : Decode.Slice -> Chart.Layout
	diff = |data| {
		weights = Decode.rows(data, "weights")
		frames = Dict.from_list(Decode.rows(data, "frames").map(|r| (Decode.uint(r, "frame_id"), Decode.text(r, "name"))))
		stacks = Dict.from_list(Decode.rows(data, "stacks").map(|r| {
			ids = (Scan.uints(Decode.text(r, "frame_ids_json").to_utf8(), 0).map_ok(|read| read.value)) ?? []
			name = Str.join_with(ids.map(|id| frames.get(id) ?? "?"), " → ")
			(Decode.text(r, "stack_id"), name)
		}))
		sorted = weights.keep_if(|w| !(Decode.text(w, "delta_pp").is_empty())).sort_with(|a, b| {
			x = (Decode.number(a, "delta_pp") ?? 0).abs()
			y = (Decode.number(b, "delta_pp") ?? 0).abs()
			if x > y { Before } else if x < y { After } else { Same }
		}).take_first(30)
		points = sorted.map_with_index(|w, i| {
			id = Decode.text(w, "stack_id")
			delta = Decode.number(w, "delta_pp") ?? 0
			name = stacks.get(id) ?? id
			{ x: delta, y: (i + 1).to_f64(), id, series: if delta > 0 { 4 } else { 0 }, label: "${name} · ${if delta > 0 { "+" } else { "" }}${Fmt.fixed(delta, 2)} pp" }
		})
		Chart.layout("suite-flame-diff", "Change in stack share (percentage points)", "Stack share change", Linear, Dots, points)
	}
}
