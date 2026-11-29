import Scan
import Profile

## The bench report model (`roc-star-bench/0`) as the report holds it, and
## its decoder. Every key may be absent: a missing number reads as 0, a
## missing list as empty, and `size: null` (a scenario's case) as unsized.
## Unknown keys are skipped, so a later schema adds fields without breaking
## this reader. Indices that point outside `frames` or `stacks` are dropped
## rather than refused: a bench report is still worth reading without its
## flame graphs.
Bench := [].{

	## The run-to-run statistics of one metric of one case, poop-style.
	Stat : { min : F64, median : F64, mean : F64, max : F64, stddev : F64, mad : F64, outliers : U64, values : List(F64) }

	Metric : { key : Str, stat : Bench.Stat }

	Case : {
		label : Str,
		sized : Bool,
		size : U64,
		runs : U64,
		warmup_runs : U64,
		wall_ns : U64,
		metrics : List(Bench.Metric),
		profiles : List(Profile.Series),
		## Why the case failed (its process crashed, an `expect` failed, ..);
		## "" when it ran.
		failed : Str,
		## CPU samples, and how many of their stacks stop short of the entry
		## point (the case's `unwind`); 0 when not reported.
		samples : U64,
		incomplete : U64,
	}

	## A metric's growth. `exponent` is the log-log slope over the sizes.
	## When `model` is set the host also fitted `fixed + scale * g(n)`:
	## `shape` names g, `power` is its exponent when no named shape fits,
	## `class_low`..`class_high` the shapes that fit within the noise, and
	## `fixed_share` the fixed part's share of the cost at the largest size.
	Growth : {
		metric : Str,
		exponent : F64,
		r2 : F64,
		class : Str,
		model : Bool,
		fixed : F64,
		scale : F64,
		shape : Str,
		class_low : Str,
		class_high : Str,
		power : F64,
		power_low : F64,
		power_high : F64,
		fixed_share : F64,
	}

	## One function's inclusive share of each case, fitted against size.
	## `name`, `mod_name` and `decl_line` are the report's own (where the
	## function is declared); empty or 0 when absent, and the frame's are
	## used.
	## `decl_inferred`: the declaration line is the host's guess from the
	## source, not from debug information.
	Function : { frame : U64, name : Str, mod_name : Str, decl_line : U64, decl_inferred : Bool, share_largest : F64, fitted : Bool, exponent : F64, r2 : F64, class : Str, per_case : List(F64) }

	## How much of the worst case's CPU samples (allocations) have stacks
	## that reach the entry point, 0..1, or -1 when not reported; below
	## `caveat_below` function shares are lower bounds, below
	## `withhold_below` the host names no function.
	Stacks : { cpu_complete : F64, alloc_complete : F64, withhold_below : F64, caveat_below : F64 }

	Workload : {
		name : Str,
		kind : Str,
		cases : List(Bench.Case),
		growth : List(Bench.Growth),
		functions : List(Bench.Function),
		findings : List(Str),
		notes : List(Str),
		stacks : Bench.Stacks,
	}

	Source : { mod_name : Str, text : Str }

	## Where a module's source was found (`source_paths`).
	SourcePath : { mod_name : Str, path : Str }

	Model : {
		schema : Str,
		target : Str,
		executable : Str,
		debug_info : Bool,
		instrumented : Bool,
		frames : List(Profile.Frame),
		stacks : List(List(U64)),
		sources : List(Bench.Source),
		source_paths : List(Bench.SourcePath),
		workloads : List(Bench.Workload),
		notes : List(Str),
	}

	empty : Bench.Model
	empty = { schema: "", target: "", executable: "", debug_info: True, instrumented: False, frames: [], stacks: [], sources: [], source_paths: [], workloads: [], notes: [] }

	empty_growth : Bench.Growth
	empty_growth = { metric: "", exponent: 0, r2: 0, class: "", model: False, fixed: 0, scale: 0, shape: "", class_low: "", class_high: "", power: 0, power_low: 0, power_high: 0, fixed_share: 0 }

	empty_stacks : Bench.Stacks
	empty_stacks = { cpu_complete: -1, alloc_complete: -1, withhold_below: 0, caveat_below: 0 }

	empty_stat : Bench.Stat
	empty_stat = { min: 0, median: 0, mean: 0, max: 0, stddev: 0, mad: 0, outliers: 0, values: [] }

	empty_case : Bench.Case
	empty_case = { label: "", sized: False, size: 0, runs: 0, warmup_runs: 0, wall_ns: 0, metrics: [], profiles: [], failed: "", samples: 0, incomplete: 0 }

	empty_function : Bench.Function
	empty_function = { frame: 0, name: "", mod_name: "", decl_line: 0, decl_inferred: False, share_largest: 0, fitted: False, exponent: 0, r2: 0, class: "", per_case: [] }

	empty_workload : Bench.Workload
	empty_workload = { name: "", kind: "", cases: [], growth: [], functions: [], findings: [], notes: [], stacks: Bench.empty_stacks }

	# ------------------------------------------------------------ decoding

	skip_as : a, List(U8), U64 -> Profile.Step(a)
	skip_as = |v, src, at| Scan.skip(src, at).map_ok(|end| { value: v, at: end })

	## A number read as a count: rounded, negatives as 0.
	count : List(U8), U64 -> Profile.Step(U64)
	count = |src, at| Scan.num(src, at).map_ok(|r| { value: if (r.value > 0) (r.value.round_to_u64_try() ?? 0) else 0, at: r.at })

	nums : List(U8), U64 -> Profile.Step(List(F64))
	nums = |src, at| Scan.array(src, at, [], |xs, s, i| if (Scan.is_null(s, i)) Bench.skip_as(xs, s, i) else Scan.num(s, i).map_ok(|r| { value: xs.append(r.value), at: r.at }))

	stat_field : Bench.Stat, Str, List(U8), U64 -> Profile.Step(Bench.Stat)
	stat_field = |st, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(st, src, at)
		} else if key == "min" {
			Scan.num(src, at).map_ok(|r| { value: { ..st, min: r.value }, at: r.at })
		} else if key == "median" {
			Scan.num(src, at).map_ok(|r| { value: { ..st, median: r.value }, at: r.at })
		} else if key == "mean" {
			Scan.num(src, at).map_ok(|r| { value: { ..st, mean: r.value }, at: r.at })
		} else if key == "max" {
			Scan.num(src, at).map_ok(|r| { value: { ..st, max: r.value }, at: r.at })
		} else if key == "stddev" {
			Scan.num(src, at).map_ok(|r| { value: { ..st, stddev: r.value }, at: r.at })
		} else if key == "mad" {
			Scan.num(src, at).map_ok(|r| { value: { ..st, mad: r.value }, at: r.at })
		} else if key == "outliers" {
			Bench.count(src, at).map_ok(|r| { value: { ..st, outliers: r.value }, at: r.at })
		} else if key == "values" {
			Bench.nums(src, at).map_ok(|r| { value: { ..st, values: r.value }, at: r.at })
		} else {
			Bench.skip_as(st, src, at)
		}

	metrics : List(U8), U64 -> Profile.Step(List(Bench.Metric))
	metrics = |src, at| Scan.object(
		src,
		at,
		[],
		|xs, key, s, i|
			if Scan.is_null(s, i) {
				Bench.skip_as(xs, s, i)
			} else {
				Scan.object(s, i, Bench.empty_stat, Bench.stat_field).map_ok(|r| { value: xs.append({ key, stat: r.value }), at: r.at })
			},
	)

	case_field : Bench.Case, Str, List(U8), U64 -> Profile.Step(Bench.Case)
	case_field = |c, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(c, src, at)
		} else if key == "label" {
			Scan.str(src, at).map_ok(|r| { value: { ..c, label: r.value }, at: r.at })
		} else if key == "size" {
			Bench.count(src, at).map_ok(|r| { value: { ..c, size: r.value, sized: True }, at: r.at })
		} else if key == "runs" {
			Bench.count(src, at).map_ok(|r| { value: { ..c, runs: r.value }, at: r.at })
		} else if key == "warmup_runs" {
			Bench.count(src, at).map_ok(|r| { value: { ..c, warmup_runs: r.value }, at: r.at })
		} else if key == "wall_ns" {
			Bench.count(src, at).map_ok(|r| { value: { ..c, wall_ns: r.value }, at: r.at })
		} else if key == "metrics" {
			Bench.metrics(src, at).map_ok(|r| { value: { ..c, metrics: r.value }, at: r.at })
		} else if key == "profiles" {
			Profile.profiles(src, at).map_ok(|r| { value: { ..c, profiles: r.value }, at: r.at })
		} else if key == "failed" {
			Scan.str(src, at).map_ok(|r| { value: { ..c, failed: if (r.value.is_empty()) "failed" else r.value }, at: r.at })
		} else if key == "unwind" {
			Scan.object(
				src,
				at,
				c,
				|x, k, s, i|
					if Scan.is_null(s, i) {
						Bench.skip_as(x, s, i)
					} else if k == "samples" {
						Bench.count(s, i).map_ok(|r| { value: { ..x, samples: r.value }, at: r.at })
					} else if k == "incomplete" {
						Bench.count(s, i).map_ok(|r| { value: { ..x, incomplete: r.value }, at: r.at })
					} else {
						Bench.skip_as(x, s, i)
					},
			)
		} else {
			Bench.skip_as(c, src, at)
		}

	growth_field : Bench.Growth, Str, List(U8), U64 -> Profile.Step(Bench.Growth)
	growth_field = |g, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(g, src, at)
		} else if key == "metric" {
			Scan.str(src, at).map_ok(|r| { value: { ..g, metric: r.value }, at: r.at })
		} else if key == "exponent" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, exponent: r.value }, at: r.at })
		} else if key == "r2" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, r2: r.value }, at: r.at })
		} else if key == "class" {
			Scan.str(src, at).map_ok(|r| { value: { ..g, class: r.value }, at: r.at })
		} else if key == "fixed" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, fixed: r.value, model: True }, at: r.at })
		} else if key == "scale" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, scale: r.value }, at: r.at })
		} else if key == "shape" {
			Scan.str(src, at).map_ok(|r| { value: { ..g, shape: r.value }, at: r.at })
		} else if key == "class_low" {
			Scan.str(src, at).map_ok(|r| { value: { ..g, class_low: r.value }, at: r.at })
		} else if key == "class_high" {
			Scan.str(src, at).map_ok(|r| { value: { ..g, class_high: r.value }, at: r.at })
		} else if key == "power" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, power: r.value }, at: r.at })
		} else if key == "power_low" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, power_low: r.value }, at: r.at })
		} else if key == "power_high" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, power_high: r.value }, at: r.at })
		} else if key == "fixed_share" {
			Scan.num(src, at).map_ok(|r| { value: { ..g, fixed_share: r.value }, at: r.at })
		} else {
			Bench.skip_as(g, src, at)
		}

	function_field : Bench.Function, Str, List(U8), U64 -> Profile.Step(Bench.Function)
	function_field = |f, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(f, src, at)
		} else if key == "frame" {
			Bench.count(src, at).map_ok(|r| { value: { ..f, frame: r.value }, at: r.at })
		} else if key == "name" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, name: r.value }, at: r.at })
		} else if key == "module" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, mod_name: r.value }, at: r.at })
		} else if key == "decl_line" {
			Bench.count(src, at).map_ok(|r| { value: { ..f, decl_line: r.value }, at: r.at })
		} else if key == "decl_line_inferred" {
			Scan.bool(src, at).map_ok(|r| { value: { ..f, decl_inferred: r.value }, at: r.at })
		} else if key == "share_largest" {
			Scan.num(src, at).map_ok(|r| { value: { ..f, share_largest: r.value }, at: r.at })
		} else if key == "exponent" {
			Scan.num(src, at).map_ok(|r| { value: { ..f, exponent: r.value, fitted: True }, at: r.at })
		} else if key == "r2" {
			Scan.num(src, at).map_ok(|r| { value: { ..f, r2: r.value }, at: r.at })
		} else if key == "class" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, class: r.value }, at: r.at })
		} else if key == "per_case" {
			Bench.nums(src, at).map_ok(|r| { value: { ..f, per_case: r.value }, at: r.at })
		} else {
			Bench.skip_as(f, src, at)
		}

	objects : List(U8), U64, a, (a, Str, List(U8), U64 -> Profile.Step(a)) -> Profile.Step(List(a))
	objects = |src, at, init, field| Scan.array(
		src,
		at,
		[],
		|xs, s, i| if (Scan.is_null(s, i)) Bench.skip_as(xs, s, i) else Scan.object(s, i, init, field).map_ok(|r| { value: xs.append(r.value), at: r.at }),
	)

	workload_field : Bench.Workload, Str, List(U8), U64 -> Profile.Step(Bench.Workload)
	workload_field = |w, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(w, src, at)
		} else if key == "name" {
			Scan.str(src, at).map_ok(|r| { value: { ..w, name: r.value }, at: r.at })
		} else if key == "kind" {
			Scan.str(src, at).map_ok(|r| { value: { ..w, kind: r.value }, at: r.at })
		} else if key == "cases" {
			Bench.objects(src, at, Bench.empty_case, Bench.case_field).map_ok(|r| { value: { ..w, cases: r.value }, at: r.at })
		} else if key == "growth" {
			Bench.objects(src, at, Bench.empty_growth, Bench.growth_field).map_ok(|r| { value: { ..w, growth: r.value }, at: r.at })
		} else if key == "functions" {
			Bench.objects(src, at, Bench.empty_function, Bench.function_field).map_ok(|r| { value: { ..w, functions: r.value }, at: r.at })
		} else if key == "findings" {
			Scan.strs(src, at).map_ok(|r| { value: { ..w, findings: r.value }, at: r.at })
		} else if key == "notes" {
			Scan.strs(src, at).map_ok(|r| { value: { ..w, notes: r.value }, at: r.at })
		} else if key == "stacks" {
			Scan.object(src, at, w.stacks, Bench.stacks_field).map_ok(|r| { value: { ..w, stacks: r.value }, at: r.at })
		} else {
			Bench.skip_as(w, src, at)
		}

	stacks_field : Bench.Stacks, Str, List(U8), U64 -> Profile.Step(Bench.Stacks)
	stacks_field = |x, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(x, src, at)
		} else if key == "cpu_complete" {
			Scan.num(src, at).map_ok(|r| { value: { ..x, cpu_complete: r.value }, at: r.at })
		} else if key == "alloc_complete" {
			Scan.num(src, at).map_ok(|r| { value: { ..x, alloc_complete: r.value }, at: r.at })
		} else if key == "withhold_below" {
			Scan.num(src, at).map_ok(|r| { value: { ..x, withhold_below: r.value }, at: r.at })
		} else if key == "caveat_below" {
			Scan.num(src, at).map_ok(|r| { value: { ..x, caveat_below: r.value }, at: r.at })
		} else {
			Bench.skip_as(x, src, at)
		}

	top : Bench.Model, Str, List(U8), U64 -> Profile.Step(Bench.Model)
	top = |m, key, src, at|
		if Scan.is_null(src, at) {
			Bench.skip_as(m, src, at)
		} else if key == "schema" {
			Scan.str(src, at).map_ok(|r| { value: { ..m, schema: r.value }, at: r.at })
		} else if key == "target" {
			Scan.str(src, at).map_ok(|r| { value: { ..m, target: r.value }, at: r.at })
		} else if key == "executable" {
			Scan.str(src, at).map_ok(|r| { value: { ..m, executable: r.value }, at: r.at })
		} else if key == "debug_info" {
			Scan.bool(src, at).map_ok(|r| { value: { ..m, debug_info: r.value }, at: r.at })
		} else if key == "instrumented" {
			Scan.bool(src, at).map_ok(|r| { value: { ..m, instrumented: r.value }, at: r.at })
		} else if key == "frames" {
			Profile.frames(src, at).map_ok(|r| { value: { ..m, frames: r.value }, at: r.at })
		} else if key == "stacks" {
			Profile.stacks(src, at).map_ok(|r| { value: { ..m, stacks: r.value }, at: r.at })
		} else if key == "sources" {
			Scan.object(src, at, [], |xs, k, s, i| if (Scan.is_null(s, i)) Bench.skip_as(xs, s, i) else Scan.str(s, i).map_ok(|r| { value: xs.append({ mod_name: k, text: r.value }), at: r.at }))
			.map_ok(|r| { value: { ..m, sources: r.value }, at: r.at })
		} else if key == "source_paths" {
			Scan.object(src, at, [], |xs, k, s, i| if (Scan.is_null(s, i)) Bench.skip_as(xs, s, i) else Scan.str(s, i).map_ok(|r| { value: xs.append({ mod_name: k, path: r.value }), at: r.at }))
			.map_ok(|r| { value: { ..m, source_paths: r.value }, at: r.at })
		} else if key == "workloads" {
			Bench.objects(src, at, Bench.empty_workload, Bench.workload_field).map_ok(|r| { value: { ..m, workloads: r.value }, at: r.at })
		} else if key == "notes" {
			Scan.strs(src, at).map_ok(|r| { value: { ..m, notes: r.value }, at: r.at })
		} else {
			Bench.skip_as(m, src, at)
		}

	## Decode a bench document. The schema is not checked here: the caller
	## dispatches on it.
	decode : List(U8) -> Try(Bench.Model, Str)
	decode = |src| match Scan.object(src, 0, Bench.empty, Bench.top) {
		Ok({ value: m, .. }) => Ok(Bench.tidy(m))
		Err(Bad(at, why)) => Err("The report is not valid JSON at byte ${at.to_str()}: ${why}.")
	}

	## Drop what points outside the document, and give a workload with no
	## kind one from its cases.
	tidy : Bench.Model -> Bench.Model
	tidy = |m| {
		nf = m.frames.len()
		ns = m.stacks.len()
		stacks = m.stacks.map(|s| s.keep_if(|f| f < nf))
		fix_series = |p| { ..p, weights: p.weights.keep_if(|w| w.stack < ns) }
		workloads = m.workloads.map(
			|w| {
				kind = if (!w.kind.is_empty()) w.kind else if (w.cases.any(|c| c.sized)) "workload" else "scenario"
				{
					..w,
					kind,
					cases: w.cases.map(|c| { ..c, profiles: c.profiles.map(fix_series) }),
					functions: w.functions.keep_if(|f| f.frame < nf),
				}
			},
		)
		{ ..m, stacks, workloads }
	}

	## `fresh`'s workloads in place of `base`'s of the same name (appended
	## when new), with `fresh`'s frames and stacks appended and its indices
	## moved to match; and the workloads that were replaced, as they were.
	## A live report merges each re-run's document into the one it shows.
	merge : Bench.Model, Bench.Model -> { model : Bench.Model, replaced : List(Bench.Workload) }
	merge = |base, fresh| {
		nf = base.frames.len()
		ns = base.stacks.len()
		moved = fresh.workloads.map(
			|w| {
				..w,
				cases: w.cases.map(|c| { ..c, profiles: c.profiles.map(|p| { ..p, weights: p.weights.map(|x| { ..x, stack: x.stack + ns }) }) }),
				functions: w.functions.map(|f| { ..f, frame: f.frame + nf }),
			},
		)
		replaced = base.workloads.keep_if(|w| fresh.workloads.any(|x| x.name == w.name))
		kept = base.workloads.map(|w| moved.find_first(|x| x.name == w.name) ?? w)
		added = moved.keep_if(|x| !base.workloads.any(|w| w.name == x.name))
		sources = base.sources.concat(fresh.sources.keep_if(|s| !base.sources.any(|b| b.mod_name == s.mod_name)))
		source_paths = base.source_paths.concat(fresh.source_paths.keep_if(|s| !base.source_paths.any(|b| b.mod_name == s.mod_name)))
		model = {
			..base,
			frames: base.frames.concat(fresh.frames),
			stacks: base.stacks.concat(fresh.stacks.map(|s| s.map(|f| f + nf))),
			sources,
			source_paths,
			workloads: kept.concat(added),
		}
		{ model, replaced }
	}

	## The statistics of a named metric of a case, if it has them.
	stat : Bench.Case, Str -> Try(Bench.Stat, [Missing])
	stat = |c, key| match c.metrics.find_first(|x| x.key == key) {
		Ok(x) => Ok(x.stat)
		Err(_) => Err(Missing)
	}

	## The metric keys any case of a workload has, in a fixed reading order
	## first and then any others in first-seen order.
	metric_keys : Bench.Workload -> List(Str)
	metric_keys = |w| {
		seen = w.cases.fold([], |ks, c| c.metrics.fold(ks, |acc, x| if (acc.contains(x.key)) acc else acc.append(x.key)))
		known = Bench.metric_order.keep_if(|k| seen.contains(k))
		known.concat(seen.keep_if(|k| !Bench.metric_order.contains(k)))
	}

	metric_order : List(Str)
	metric_order = ["instructions", "ns", "cycles", "allocs", "alloc_bytes", "peak_live_bytes", "realloc_moved_bytes"]

	## A metric as a column or axis names it.
	metric_label : Str -> Str
	metric_label = |k|
		if k == "ns" {
			"time"
		} else if k == "alloc_bytes" {
			"alloc bytes"
		} else if k == "peak_live_bytes" {
			"peak live bytes"
		} else if k == "realloc_moved_bytes" {
			"realloc moved bytes"
		} else {
			k.replace_each("_", " ")
		}

	## Whether the CPU profile's shares apply to a metric (the function
	## costs are CPU-sample shares times the metric).
	is_time_metric : Str -> Bool
	is_time_metric = |k| k == "instructions" or k == "ns" or k == "cycles"

	## The case at the largest size (the last one for a scenario or an
	## unsized workload): where a growth problem is plainest.
	largest : Bench.Workload -> U64
	largest = |w| {
		var $best = 0
		var $size = 0
		var $i = 0
		var $any = False
		for c in w.cases {
			if c.sized and c.failed.is_empty() and (!$any or c.size >= $size) {
				$best = $i
				$size = c.size
				$any = True
			}
			$i = $i + 1
		}
		if ($any) $best else (if (w.cases.is_empty()) 0 else w.cases.len() - 1)
	}

	is_sized : Bench.Workload -> Bool
	is_sized = |w| w.kind == "workload" and w.cases.any(|c| c.sized)

	is_failed : Bench.Case -> Bool
	is_failed = |c| !c.failed.is_empty()

	## The cases that ran.
	measured : Bench.Workload -> List(Bench.Case)
	measured = |w| w.cases.keep_if(|c| !Bench.is_failed(c))

	## Where a module's source is, as the host found it, else its name.
	source_path : Bench.Model, Str -> Str
	source_path = |m, mod_name| match m.source_paths.find_first(|p| p.mod_name == mod_name) {
		Ok(p) => p.path
		Err(_) => mod_name
	}
}

sample : Str
sample =
	\\{"schema":"roc-star-bench/0","target":"t","executable":"/x",
	\\ "frames":[{"name":"main","module":"main","line":3,"kind":"platform"},{"name":"scan","module":"app","line":12,"kind":"roc"}],
	\\ "stacks":[[0],[0,1],[0,7]],
	\\ "sources":{"app":"line one\nline two","gone":null},
	\\ "workloads":[
	\\  {"name":"w","kind":"workload","cases":[
	\\    {"label":"size 4","size":4,"runs":12,"metrics":{"ns":{"min":1,"median":2.5,"max":4,"outliers":1,"values":[1,2,3,4]},"cycles":null},
	\\     "profiles":{"cpu":{"unit":"samples","total":3,"weights":[[1,3],[9,1]]}}},
	\\    {"label":"size 8","size":8,"future":[1,{"x":2}]}],
	\\   "growth":[{"metric":"ns","exponent":2.01,"r2":0.99,"class":"quadratic"}],
	\\   "functions":[{"frame":1,"share_largest":0.9,"exponent":2,"per_case":[0.8,0.9]},{"frame":40}],
	\\   "findings":["scan is quadratic"]},
	\\  {"name":"s","cases":[{"label":"only","size":null}]}],
	\\ "notes":["n"]}

expect {
	m = Bench.decode(sample.to_utf8()) ?? Bench.empty
	w = m.workloads.first() ?? Bench.empty_workload
	s = m.workloads.get(1) ?? Bench.empty_workload
	c = w.cases.first() ?? Bench.empty_case
	ns = Bench.stat(c, "ns") ?? Bench.empty_stat
	cpu = c.profiles.first() ?? { key: "", unit: "", total: 0, interval_ns: 0, weights: [] }
	m.schema == "roc-star-bench/0"
	and m.stacks == [[0], [0, 1], [0]]
	and m.sources.len() == 1
	and w.cases.len() == 2
	and c.sized
	and c.size == 4
	and ns.median == 2.5
	and ns.values.len() == 4
	and c.metrics.len() == 1
	and cpu.weights.len() == 1
	and w.functions.len() == 1
	and (w.functions.first() ?? Bench.empty_function).fitted
	and s.kind == "scenario"
	and !((s.cases.first() ?? Bench.empty_case).sized)
	and Bench.largest(w) == 1
	and Bench.is_sized(w)
	and !Bench.is_sized(s)
}

expect Bench.decode("{\"schema\":\"roc-star-bench/0\"}".to_utf8()).map_ok(|m| m.workloads.len()) == Ok(0)

## The fields a later host adds: the growth model, failed cases, stack
## completeness, inferred declarations and source paths.
expect {
	doc = "{\"schema\":\"roc-star-bench/0\",\"source_paths\":{\"app\":\"src/app.roc\"},\"frames\":[{\"name\":\"f\",\"module\":\"app\",\"line\":3,\"kind\":\"roc\"}],\"stacks\":[[0]],\"workloads\":[{\"name\":\"w\",\"kind\":\"workload\",\"cases\":[{\"label\":\"1\",\"size\":1,\"failed\":null,\"unwind\":{\"samples\":200,\"incomplete\":20}},{\"label\":\"2\",\"size\":2,\"failed\":\"[roc crashed] boom\"}],\"growth\":[{\"metric\":\"ns\",\"exponent\":0.8,\"r2\":0.99,\"class\":\"linear\",\"fixed\":500,\"scale\":2.5,\"shape\":\"linear\",\"class_low\":\"linear\",\"class_high\":\"linear\",\"power\":1.0,\"power_low\":0.9,\"power_high\":1.1,\"fixed_share\":0.4}],\"functions\":[{\"frame\":0,\"decl_line\":3,\"decl_line_inferred\":true}],\"notes\":[\"n\"],\"stacks\":{\"cpu_complete\":0.62,\"alloc_complete\":null,\"withhold_below\":0.3,\"caveat_below\":0.9}}]}"
	m = Bench.decode(doc.to_utf8()) ?? Bench.empty
	w = m.workloads.first() ?? Bench.empty_workload
	g = w.growth.first() ?? Bench.empty_growth
	c0 = w.cases.first() ?? Bench.empty_case
	c1 = w.cases.get(1) ?? Bench.empty_case
	g.model and g.fixed == 500 and g.shape == "linear" and g.fixed_share == 0.4
	and !Bench.is_failed(c0) and c0.samples == 200 and c0.incomplete == 20
	and c1.failed == "[roc crashed] boom"
	and Bench.measured(w).len() == 1
	and w.stacks.cpu_complete == 0.62 and w.stacks.alloc_complete == -1 and w.stacks.caveat_below == 0.9
	and (w.functions.first() ?? Bench.empty_function).decl_inferred
	and Bench.source_path(m, "app") == "src/app.roc"
	and w.notes == ["n"]
}

expect Bench.decode("{\"schema\":".to_utf8()).is_err()

## A re-run of `w` replaces it, and its indices follow the appended frames.
expect {
	base = Bench.decode(sample.to_utf8()) ?? Bench.empty
	fresh_doc = "{\"schema\":\"roc-star-bench/0\",\"frames\":[{\"name\":\"other\",\"module\":\"app\",\"line\":1,\"kind\":\"roc\"}],\"stacks\":[[0]],\"workloads\":[{\"name\":\"w\",\"kind\":\"workload\",\"cases\":[{\"label\":\"16\",\"size\":16,\"profiles\":{\"cpu\":{\"total\":2,\"weights\":[[0,2]]}}}],\"functions\":[{\"frame\":0,\"share_largest\":1}]}]}"
	fresh = Bench.decode(fresh_doc.to_utf8()) ?? Bench.empty
	r = Bench.merge(base, fresh)
	w = r.model.workloads.first() ?? Bench.empty_workload
	c = w.cases.first() ?? Bench.empty_case
	cpu = c.profiles.first() ?? { key: "", unit: "", total: 0, interval_ns: 0, weights: [] }
	r.model.frames.len() == 3
	and r.model.stacks.get(3) == Ok([2])
	and r.model.workloads.len() == 2
	and c.size == 16
	and cpu.weights.map(|x| x.stack) == [3]
	and w.functions.map(|f| f.frame) == [2]
	and r.replaced.map(|x| x.cases.len()) == [2]
}
