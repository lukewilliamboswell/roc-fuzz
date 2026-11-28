import Profile

## The pure aggregation behind the flame graph and the hot-function table:
## stacks and their weights become a call tree (a trie of functions, root
## first, or leaf first when inverted), and a tree is laid out as
## rectangles for a zoomed node. Frames are merged by function (name,
## module and kind), so the lines of one function share its node.
Flame := [].{

	Fn : { name : Str, mod_name : Str, kind : Profile.Kind }

	Options : { fold : Bool, inverted : Bool }

	## A call tree as parallel lists, indexed by node; node 0 is the root,
	## which stands for every stack.
	Tree : {
		fns : List(Flame.Fn),
		node_fn : List(U64),
		parent : List(U64),
		depth : List(U64),
		total : List(U64),
		self : List(U64),
		children : List(List(U64)),
		max_depth : U64,
		grand_total : U64,
	}

	Rect : { node : U64, x : F64, w : F64, depth : U64 }

	root_fn : U64
	root_fn = 18446744073709551615

	## The distinct functions of the frames, and each frame's function.
	functions : List(Profile.Frame) -> { fns : List(Flame.Fn), of_frame : List(U64) }
	functions = |frames| {
		var $seen = Dict.empty()
		var $fns = []
		var $of = List.with_capacity(frames.len())
		for f in frames {
			key = "${f.name}|${f.mod_name}|${Profile.kind_name(f.kind)}"
			match $seen.get(key) {
				Ok(i) => {
					$of = $of.append(i)
				}
				Err(_) => {
					i = $fns.len()
					$fns = $fns.append({ name: f.name, mod_name: f.mod_name, kind: f.kind })
					$seen = $seen.insert(key, i)
					$of = $of.append(i)
				}
			}
		}
		{ fns: $fns, of_frame: $of }
	}

	## Whether a function is the app's own code. Without debug info every
	## Roc frame is `Unknown`, so unknown frames are kept too.
	is_app : Profile.Kind -> Bool
	is_app = |k| k == Roc or k == Unknown

	## A stack as function ids in the order the tree is built. Folding
	## drops every frame outside the app's code, so its weight lands on its
	## nearest app caller; a stack with no app frame keeps its root.
	effective : List(U64), List(U64), List(Flame.Fn), Flame.Options -> List(U64)
	effective = |stack, of_frame, fns, opts| {
		ids = stack.map(|f| of_frame.get(f) ?? 0)
		kept =
			if opts.fold {
				own = ids.keep_if(|id| Flame.is_app((fns.get(id) ?? { name: "", mod_name: "", kind: Unknown }).kind))
				if (own.is_empty()) ids.take_first(1) else own
			} else {
				ids
			}
		if (opts.inverted) kept.rev() else kept
	}

	## Build the tree of one profile's weights.
	tree : Profile.Model, Profile.Series, Flame.Options -> Flame.Tree
	tree = |m, series, opts| {
		{ fns, of_frame } = Flame.functions(m.frames)
		var $index = Dict.empty()
		var $node_fn = [Flame.root_fn]
		var $parent = [0]
		var $depth = [0]
		var $total = [0]
		var $self = [0]
		var $max_depth = 0
		var $grand = 0
		for w in series.weights {
			stack = Flame.effective(m.stacks.get(w.stack) ?? [], of_frame, fns, opts)
			$grand = $grand + w.weight
			$total = $total.update(0, |t| t + w.weight) ?? crash "root"
			var $at = 0
			var $d = 0
			for id in stack {
				$d = $d + 1
				key = $at * 1048576 + id
				child = match $index.get(key) {
					Ok(c) => c
					Err(_) => {
						c = $node_fn.len()
						$node_fn = $node_fn.append(id)
						$parent = $parent.append($at)
						$depth = $depth.append($d)
						$total = $total.append(0)
						$self = $self.append(0)
						$index = $index.insert(key, c)
						c
					}
				}
				$total = $total.update(child, |t| t + w.weight) ?? crash "node"
				$at = child
			}
			if $d > $max_depth {
				$max_depth = $d
			}
			$self = $self.update($at, |s| s + w.weight) ?? crash "self"
		}
		n = $node_fn.len()
		var $children = List.repeat([], n)
		var $i = 1
		while $i < n {
			p = $parent.get($i) ?? 0
			$children = $children.update(p, |c| c.append($i)) ?? crash "children"
			$i = $i + 1
		}
		totals = $total
		# Heaviest child first: the widest boxes sit at the left.
		sorted = $children.map(|cs| cs.sort_with(|a, b| Flame.descending(totals.get(a) ?? 0, totals.get(b) ?? 0)))
		{ fns, node_fn: $node_fn, parent: $parent, depth: $depth, total: totals, self: $self, children: sorted, max_depth: $max_depth, grand_total: $grand }
	}

	## Larger first.
	descending : U64, U64 -> [Before, Same, After]
	descending = |a, b| if (a > b) Before else if (a < b) After else Same

	## The function a node stands for.
	fn_of : Flame.Tree, U64 -> Flame.Fn
	fn_of = |t, node| {
		id = t.node_fn.get(node) ?? Flame.root_fn
		if id == Flame.root_fn {
			{ name: "all", mod_name: "", kind: Unknown }
		} else {
			t.fns.get(id) ?? { name: "?", mod_name: "", kind: Unknown }
		}
	}

	## A function's identity as text: name, module and kind.
	fn_key : Flame.Fn -> Str
	fn_key = |f| "${f.name}|${f.mod_name}|${Profile.kind_name(f.kind)}"

	## The weight of the stacks that pass through a function (by `key`),
	## counting a recursive function once: its nodes with no ancestor of
	## the same function.
	focus_total : Flame.Tree, Str -> U64
	focus_total = |t, k| {
		n = t.node_fn.len()
		var $sum = 0
		var $i = 1
		while $i < n {
			if Flame.fn_key(Flame.fn_of(t, $i)) == k {
				var $at = t.parent.get($i) ?? 0
				var $nested = False
				while $at != 0 and !$nested {
					if Flame.fn_key(Flame.fn_of(t, $at)) == k {
						$nested = True
					}
					$at = t.parent.get($at) ?? 0
				}
				if !$nested {
					$sum = $sum + (t.total.get($i) ?? 0)
				}
			}
			$i = $i + 1
		}
		$sum
	}

	## The nodes from the root down to `node`, root first.
	path : Flame.Tree, U64 -> List(U64)
	path = |t, node| {
		var $at = node
		var $out = [node]
		while $at != 0 {
			$at = t.parent.get($at) ?? 0
			$out = $out.append($at)
		}
		$out.rev()
	}

	## Lay out the tree zoomed on `zoom`: its ancestors span the full width
	## above it, and its subtree fills the width below in proportion to the
	## weights. A box narrower than `min_w` (a fraction of the width) is
	## left out with everything under it.
	layout : Flame.Tree, U64, F64 -> List(Flame.Rect)
	layout = |t, zoom, min_w| {
		ancestors = Flame.path(t, zoom).drop_last(1).map(|n| { node: n, x: 0, w: 1, depth: t.depth.get(n) ?? 0 })
		zt = (t.total.get(zoom) ?? 0).to_f64()
		if zt <= 0 {
			return ancestors
		}
		var $out = ancestors
		var $stack = [{ node: zoom, x: 0.0, w: 1.0 }]
		while !$stack.is_empty() {
			top = $stack.last() ?? { node: 0, x: 0, w: 0 }
			$stack = $stack.drop_last(1)
			$out = $out.append({ node: top.node, x: top.x, w: top.w, depth: t.depth.get(top.node) ?? 0 })
			var $x = top.x
			for c in t.children.get(top.node) ?? [] {
				w = (t.total.get(c) ?? 0).to_f64() / zt
				if w >= min_w {
					$stack = $stack.append({ node: c, x: $x, w })
				}
				$x = $x + w
			}
		}
		$out
	}

	## The box under a point: `x` a fraction of the width, `depth` a row.
	hit : List(Flame.Rect), F64, U64 -> Try(Flame.Rect, [Nothing])
	hit = |rects, x, depth| match rects.find_first(|r| r.depth == depth and x >= r.x and x < r.x + r.w) {
		Ok(r) => Ok(r)
		Err(_) => Err(Nothing)
	}

	## Per function: the weight of stacks that end in it (self) and of
	## stacks that contain it at least once (total), heaviest self first.
	Hot : { fn : Flame.Fn, self : U64, total : U64 }

	hot : Profile.Model, Profile.Series, Bool -> List(Flame.Hot)
	hot = |m, series, fold| {
		{ fns, of_frame } = Flame.functions(m.frames)
		opts = { fold, inverted: False }
		var $self = List.repeat(0, fns.len())
		var $total = List.repeat(0, fns.len())
		for w in series.weights {
			stack = Flame.effective(m.stacks.get(w.stack) ?? [], of_frame, fns, opts)
			match stack.last() {
				Ok(leaf) => {
					$self = $self.update(leaf, |s| s + w.weight) ?? crash "hot self"
				}
				Err(_) => {}
			}
			var $counted = []
			for id in stack {
				if !$counted.contains(id) {
					$counted = $counted.append(id)
					$total = $total.update(id, |s| s + w.weight) ?? crash "hot total"
				}
			}
		}
		selfs = $self
		totals = $total
		fns
		.map_with_index(|f, i| { fn: f, self: selfs.get(i) ?? 0, total: totals.get(i) ?? 0 })
		.keep_if(|h| h.total > 0)
		.sort_with(|a, b| Flame.descending(a.self, b.self))
	}
}

## A tiny model: main -> test! -> List.append, and main -> test! -> parse.
fixture : Profile.Model
fixture = {
	..Profile.empty,
	schema: "roc-fuzz-profile/0",
	frames: [
		{ name: "main", mod_name: "main", line: 1, kind: Platform, inlined: False },
		{ name: "test!", mod_name: "app", line: 2, kind: Roc, inlined: False },
		{ name: "List.append", mod_name: "Builtin", line: 3, kind: Builtin, inlined: False },
		{ name: "parse", mod_name: "app", line: 4, kind: Roc, inlined: False },
		{ name: "test!", mod_name: "app", line: 9, kind: Roc, inlined: False },
	],
	stacks: [[0, 1, 2], [0, 4, 3], [0, 1]],
	profiles: [{ key: "cpu", unit: "samples", total: 10, interval_ns: 1, weights: [{ stack: 0, weight: 5 }, { stack: 1, weight: 3 }, { stack: 2, weight: 2 }] }],
}

series0 : Profile.Series
series0 = fixture.profiles.first() ?? { key: "", unit: "", total: 0, interval_ns: 0, weights: [] }

## Frames of one function at different lines share one node.
expect {
	t = Flame.tree(fixture, series0, { fold: False, inverted: False })
	# root, main, test!, List.append, parse
	t.node_fn.len() == 5 and t.total == [10, 10, 10, 5, 3] and t.self == [0, 0, 2, 5, 3] and t.max_depth == 3
}

## Folding moves List.append's weight onto test! and drops main.
expect {
	t = Flame.tree(fixture, series0, { fold: True, inverted: False })
	names = t.node_fn.map_with_index(|_, i| Flame.fn_of(t, i).name)
	names == ["all", "test!", "parse"] and t.self == [0, 7, 3]
}

## Inverted, the leaves are the roots.
expect {
	t = Flame.tree(fixture, series0, { fold: False, inverted: True })
	roots = (t.children.get(0) ?? []).map(|c| Flame.fn_of(t, c).name)
	roots == ["List.append", "parse", "test!"]
}

## The layout of the root spans the width, children in proportion and
## heaviest first; zooming keeps the ancestors full width.
expect {
	t = Flame.tree(fixture, series0, { fold: False, inverted: False })
	rects = Flame.layout(t, 0, 0.0)
	append = rects.find_first(|r| Flame.fn_of(t, r.node).name == "List.append") ?? { node: 0, x: 9, w: 9, depth: 9 }
	parse = rects.find_first(|r| Flame.fn_of(t, r.node).name == "parse") ?? { node: 0, x: 9, w: 9, depth: 9 }
	zoomed = Flame.layout(t, 4, 0.0)
	rects.len() == 5 and append.x == 0 and append.w == 0.5 and parse.x == 0.5 and parse.depth == 3 and zoomed.len() == 4 and zoomed.all(|r| r.w == 1)
}

## A narrow box is left out.
expect {
	t = Flame.tree(fixture, series0, { fold: False, inverted: False })
	Flame.layout(t, 0, 0.4).len() == 4
}

## Hit testing finds the box under a point.
expect {
	t = Flame.tree(fixture, series0, { fold: False, inverted: False })
	rects = Flame.layout(t, 0, 0.0)
	match Flame.hit(rects, 0.7, 3) {
		Ok(r) => Flame.fn_of(t, r.node).name == "parse"
		Err(_) => False
	}
}

## A focused function's weight counts each stack once.
expect {
	t = Flame.tree(fixture, series0, { fold: False, inverted: False })
	Flame.focus_total(t, "test!|app|roc") == 10 and Flame.focus_total(t, "parse|app|roc") == 3 and Flame.focus_total(t, "nope") == 0
}

## Hot functions: self is leaf weight, total counts a stack once.
expect {
	hot = Flame.hot(fixture, series0, False)
	hot.map(|h| "${h.fn.name}:${h.self.to_str()}/${h.total.to_str()}") == ["List.append:5/5", "parse:3/3", "test!:2/10", "main:0/10"]
}
