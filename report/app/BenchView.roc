import Bench
import BenchDraw
import Profile
import Flame
import Fmt
import Stats

## What the bench report shows, worked out once per document: a card per
## workload (headline, growth verdict, stability, findings, the ranked
## functions) and the plain-text summary; and, per selection, the chart,
## the statistics rows, the flame series and the source excerpt. Pure: the
## page in `ReportApp` only lays these out.
BenchView := [].{

	## A function of a workload as the growth table shows it.
	Row : {
		key : Str,
		name : Str,
		mod_name : Str,
		kind : Profile.Kind,
		location : Str,
		share : F64,
		fitted : Bool,
		exponent : F64,
		r2 : F64,
		class : Str,
		per_case : List(F64),
		## Its inclusive cost is mostly one listed callee's (`callee`).
		caller : Bool,
		callee : Str,
		strip : Str,
	}

	Card : {
		idx : U64,
		name : Str,
		kind : Str,
		sized : Bool,
		cases_text : Str,
		largest : U64,
		headline : Str,
		verdict : Str,
		## `bad`, `warn`, `ok` or `none`: how the verdict is toned.
		severity : Str,
		stability : Str,
		finding : Str,
		findings : List(Str),
		spark : Str,
		rows : List(BenchView.Row),
		metrics : List(Str),
		## The workload as plain text (`workload_text`).
		text : Str,
		## The page's last re-run of this workload (0: none), and what it
		## changed against the version before it.
		run : U64,
		change : List(Str),
		## The cases that failed, as "label: why".
		failed : List(Str),
		## Why the function shares are uncertain ("" when they are not).
		caveat : Str,
		## The host's notes about this workload.
		notes : List(Str),
	}

	Prepared : { model : Bench.Model, flame : Profile.Model, cards : List(BenchView.Card), text : Str }

	empty_card : BenchView.Card
	empty_card = { idx: 0, name: "", kind: "", sized: False, cases_text: "", largest: 0, headline: "", verdict: "", severity: "none", stability: "", finding: "", findings: [], spark: "", rows: [], metrics: [], text: "", run: 0, change: [], failed: [], caveat: "", notes: [] }

	empty : BenchView.Prepared
	empty = { model: Bench.empty, flame: Profile.empty, cards: [], text: "" }

	## A re-run the page fetched: its id and its document.
	Rerun : { id : U64, model : Bench.Model }

	## The startup document with every re-run merged in, in the order they
	## ran; each re-run workload's card says what changed since the version
	## it replaced.
	prepare_live : Bench.Model, List(BenchView.Rerun) -> BenchView.Prepared
	prepare_live = |base, reruns| {
		ordered = reruns.sort_with(|a, b| if (a.id < b.id) Before else if (a.id > b.id) After else Same)
		start : { model : Bench.Model, before : List({ name : Str, run : U64, w : Bench.Workload }) }
		start = { model: base, before: [] }
		done = ordered.fold(
			start,
			|acc, r| {
				m = Bench.merge(acc.model, r.model)
				names = r.model.workloads.map(|w| w.name)
				kept = acc.before.keep_if(|b| !names.contains(b.name))
				fresh = names.map(|n| { name: n, run: r.id, w: m.replaced.find_first(|w| w.name == n) ?? Bench.empty_workload })
				{ model: m.model, before: kept.concat(fresh) }
			},
		)
		p = BenchView.prepare(done.model)
		cards = p.cards.map(
			|c| match done.before.find_first(|b| b.name == c.name) {
				Ok(b) => {
					after = done.model.workloads.get(c.idx) ?? Bench.empty_workload
					{ ..c, run: b.run, change: BenchView.change_lines(b.w, after) }
				}
				Err(_) => c
			},
		)
		{ ..p, cards }
	}

	## How much a metric may move between runs of unchanged code: time by a
	## few percent, instructions by a fraction of one; the rest are exact.
	noise : Str -> F64
	noise = |k| if (k == "ns" or k == "cycles") 0.03 else if (k == "instructions") 0.005 else 0.001

	## "24.8x less", "1.3x more", or "same" within the metric's noise.
	ratio_words : Str, F64, F64 -> Str
	ratio_words = |k, before, after|
		if before == after {
			"same"
		} else if before <= 0 or after <= 0 {
			"–"
		} else if (after - before).abs() <= BenchView.noise(k) * before {
			"same"
		} else if after < before {
			"${BenchView.times(before / after)} less"
		} else {
			"${BenchView.times(after / before)} more"
		}

	times : F64 -> Str
	times = |r| "${Fmt.fixed(r, if (r >= 10) 0 else if (r < 1.1) 2 else 1)}x"

	## What a re-run changed: per size both runs measured, the headline
	## metrics before and after (sizes where nothing moved beyond noise share
	## one line); the sizes only one of them has; the growth exponents.
	change_lines : Bench.Workload, Bench.Workload -> List(Str)
	change_lines = |before, after| {
		keys = ["instructions", "ns", "alloc_bytes"]
		same_case = |a, b| if (a.sized and b.sized) a.size == b.size else a.label == b.label
		compared = after.cases.keep_oks(
			|c| match before.cases.find_first(|b| same_case(b, c)) {
				Ok(b) => {
					parts = keys.keep_oks(
						|k| match (Bench.stat(b, k), Bench.stat(c, k)) {
							(Ok(x), Ok(y)) => Ok({ text: "${Bench.metric_label(k)} ${Fmt.metric_value(x.median, k)} → ${Fmt.metric_value(y.median, k)} (${BenchView.ratio_words(k, x.median, y.median)})", same: BenchView.ratio_words(k, x.median, y.median) == "same" })
							_ => Err(Missing)
						},
					)
					if (parts.is_empty()) Err(Missing) else Ok({ label: BenchView.case_label(c), same: parts.all(|x| x.same), text: "${BenchView.case_label(c)}: ${Str.join_with(parts.map(|x| x.text), "; ")}" })
				}
				Err(_) => Err(Missing)
			},
		)
		steady = compared.keep_if(|x| x.same).map(|x| x.label)
		per_case = compared.keep_if(|x| !x.same).map(|x| x.text).concat(if (steady.is_empty()) [] else ["unchanged within noise: ${Str.join_with(steady, ", ")}"])
		new_sizes = after.cases.keep_if(|c| !before.cases.any(|b| same_case(b, c))).map(BenchView.case_label)
		dropped = before.cases.keep_if(|b| !after.cases.any(|c| same_case(b, c))).map(BenchView.case_label)
		added = if (new_sizes.is_empty()) [] else ["new: ${Str.join_with(new_sizes, ", ")}"]
		gone = if (dropped.is_empty()) [] else ["not re-run: ${Str.join_with(dropped, ", ")}"]
		growth =
			if Bench.is_sized(after) and Bench.is_sized(before) {
				gs = keys.keep_oks(
					|k| match (BenchView.growth_of(before, k), BenchView.growth_of(after, k)) {
						(Ok(x), Ok(y)) => Ok("${Bench.metric_label(k)} ${BenchView.power(x.exponent)} → ${BenchView.power(y.exponent)}")
						_ => Err(Missing)
					},
				)
				if (gs.is_empty()) [] else ["growth: ${Str.join_with(gs, "; ")}"]
			} else {
				[]
			}
		per_case.concat(added).concat(gone).concat(growth)
	}

	# ------------------------------------------------------------ words

	## A growth exponent's class when the report gives none.
	classify : F64 -> Str
	classify = |k|
		if k < -0.15 {
			"shrinking"
		} else if k < 0.15 {
			"constant"
		} else if k < 0.85 {
			"sub-linear"
		} else if k < 1.08 {
			"linear"
		} else if k < 1.3 {
			"n log n"
		} else if k < 1.7 {
			"super-linear"
		} else if k < 2.4 {
			"quadratic"
		} else if k < 3.4 {
			"cubic"
		} else {
			"worse than cubic"
		}

	power : F64 -> Str
	power = |k| "n^${Fmt.fixed(k, 1)}"

	class_of : Str, F64 -> Str
	class_of = |class, k| if (class.is_empty()) BenchView.classify(k) else class

	severity_of : F64 -> Str
	severity_of = |k| if (k >= 1.5) "bad" else if (k >= 1.15) "warn" else "ok"

	location : Profile.Frame -> Str
	location = |f|
		if f.mod_name.is_empty() {
			Profile.kind_name(f.kind)
		} else if f.line == 0 {
			f.mod_name
		} else {
			"${f.mod_name}:${f.line.to_str()}"
		}

	## A function name as the tables show it: an anonymous function the
	## compiler named `module:line#hash` reads as `lambda at module:line`.
	pretty : Str -> Str
	pretty = |name| match name.split_first("#") {
		Ok({ before, after }) if before.contains(":") and !after.is_empty() and !after.contains(" ") => "lambda at ${before.replace_each("~", "")}"
		_ => name
	}

	fn_key : Str, Str, Profile.Kind -> Str
	fn_key = |name, mod_name, kind| "${name}|${mod_name}|${Profile.kind_name(kind)}"

	## A case's name, from its label or its size.
	case_label : Bench.Case -> Str
	case_label = |c| if (!c.label.is_empty()) c.label else if (c.sized) "size ${c.size.to_str()}" else "the case"

	# ------------------------------------------------------------ growth

	## The metric a workload's verdict is about: instructions (the stable
	## one), else time, else whatever it has.
	primary : Bench.Workload -> Str
	primary = |w| {
		keys = Bench.metric_keys(w)
		if (keys.contains("instructions")) "instructions" else if (keys.contains("ns")) "ns" else keys.first() ?? "instructions"
	}

	## The growth of a metric: the report's fit, or one of the medians when
	## the report has none and there are enough sizes.
	growth_of : Bench.Workload, Str -> Try(Bench.Growth, [NoGrowth])
	growth_of = |w, metric| match w.growth.find_first(|g| g.metric == metric) {
		Ok(g) => Ok({ ..g, class: BenchView.class_of(g.class, g.exponent) })
		Err(_) => {
			pts = Bench.measured(w).keep_oks(|c| if (c.sized) Bench.stat(c, metric).map_ok(|s| { x: c.size.to_f64(), y: s.median }) else Err(Missing))
			match Stats.fit(pts) {
				Ok(f) => Ok({ ..Bench.empty_growth, metric, exponent: f.exponent, r2: f.r2, class: BenchView.classify(f.exponent) })
				Err(_) => Err(NoGrowth)
			}
		}
	}

	verdict : Bench.Workload -> { text : Str, severity : Str }
	verdict = |w|
		if !Bench.is_sized(w) {
			{ text: "a scenario: one fixed case, no size axis", severity: "none" }
		} else {
			n = Bench.measured(w).len()
			match BenchView.growth_of(w, BenchView.primary(w)) {
				Ok(g) => { text: BenchView.growth_words(g), severity: BenchView.growth_severity(g) }
				Err(_) => { text: if (n < 3) "too few sizes to fit growth (${n.to_str()})" else "no growth fit", severity: "none" }
			}
		}

	## A growth in words: the shape the host fitted, with the fixed cost
	## when it is a large part of the largest case; else the log-log slope.
	growth_words : Bench.Growth -> Str
	growth_words = |g|
		if g.model {
			fixed = if (g.fixed_share >= 0.2 and BenchView.has_curve(g)) "; fixed cost ${Fmt.share(g.fixed_share)} of the largest case" else ""
			what = if (g.class.starts_with("a step")) g.class else if (g.class == "irregular") "irregular: no shape fits" else "grows ${g.class}"
			"${what}${fixed}"
		} else {
			"grows as ${BenchView.power(g.exponent)}: ${g.class}"
		}

	## How worrying a growth is: by the simplest shape that fits when the
	## host fitted one (a shape that may be linear is not called quadratic).
	growth_severity : Bench.Growth -> Str
	growth_severity = |g|
		if g.model and !g.class_low.is_empty() {
			lo = g.class_low
			if lo == "quadratic" or lo == "cubic" or lo == "worse than cubic" or lo == "faster than cubic" or lo == "exponential" {
				"bad"
			} else if lo == "super-linear" or lo == "n log n" or lo == "irregular" {
				"warn"
			} else {
				"ok"
			}
		} else {
			BenchView.severity_of(g.exponent)
		}

	## The growing part's term: `n`, `n log n`, `n²`, `n^1.42`.
	term : Bench.Growth -> Str
	term = |g|
		if g.shape == "linear" {
			"n"
		} else if g.shape == "n log n" {
			"n log n"
		} else if g.shape == "quadratic" {
			"n²"
		} else if g.shape == "cubic" {
			"n³"
		} else if g.shape == "log n" {
			"log n"
		} else if g.shape == "constant" {
			""
		} else {
			"n^${Fmt.fixed(g.power, 2)}"
		}

	## Whether the host's model is a curve worth drawing (not "irregular"
	## or a step between two sizes).
	has_curve : Bench.Growth -> Bool
	has_curve = |g| g.model and g.shape != "irregular" and !g.class.starts_with("a step")

	## The fitted cost as a formula: `500 ns + 2.5 ns·n`.
	formula : Bench.Growth, Str -> Str
	formula = |g, metric| {
		t = BenchView.term(g)
		grow = if (t.is_empty()) "" else " + ${Fmt.metric_value(g.scale, metric)}·${t}"
		"${Fmt.metric_value(g.fixed, metric)}${grow}"
	}

	# ------------------------------------------------------------ cards

	headline : Bench.Workload -> Str
	headline = |w| match w.cases.get(Bench.largest(w)) {
		Ok(c) if Bench.is_failed(c) => "no measurements: every case failed"
		Ok(c) => {
			parts = [("instructions", "instructions"), ("ns", "")].keep_oks(
				|(k, word)| Bench.stat(c, k).map_ok(|s| if (word.is_empty()) Fmt.metric_value(s.median, k) else "${Fmt.metric_value(s.median, k)} ${word}"),
			)
			at = if (Bench.is_sized(w)) " at ${BenchView.case_label(c)}" else ""
			if (parts.is_empty()) "no measurements${at}" else "${Str.join_with(parts, " · ")} per run${at}"
		}
		Err(_) => "no cases"
	}

	rel : Bench.Stat -> F64
	rel = |s| if (s.median > 0) s.mad / s.median * 100 else 0

	## How repeatable the largest case's runs are, by their median
	## absolute deviation.
	stability : Bench.Workload -> Str
	stability = |w| match w.cases.get(Bench.largest(w)) {
		Ok(c) if c.runs == 1 => "1 run · dispersion unknown"
		Ok(c) =>
			match Bench.stat(c, "ns") {
				Ok(t) => {
					r = BenchView.rel(t)
					word = if (r < 1) "stable" else if (r < 3) "slightly noisy" else "noisy"
					instr = match Bench.stat(c, "instructions") {
						Ok(i) => ", instructions ±${Fmt.fixed(BenchView.rel(i), 2)}%"
						Err(_) => ""
					}
					out = if (t.outliers > 0) ", ${t.outliers.to_str()} outlier${if (t.outliers == 1) "" else "s"}" else ""
					"${word}: time ±${Fmt.fixed(r, 1)}%${instr} (MAD over ${Fmt.grouped(c.runs)} runs${out})"
				}
				Err(_) => if (c.runs > 0) "${Fmt.grouped(c.runs)} runs, no timings" else "no runs"
			}
		Err(_) => "no runs"
	}

	## The workload's functions, ranked so the one that grows fastest and
	## matters most comes first: those with at least 5% of the largest case
	## before the rest, then by exponent (to 0.1), then functions whose cost
	## is their own before callers that only pass a callee's cost up, then
	## by share.
	rank_rows : Bench.Model, Bench.Workload -> List(BenchView.Row)
	rank_rows = |m, w| {
		{ fns, of_frame } = Flame.functions(m.frames)
		labels = w.cases.map(BenchView.case_label)
		listed = w.functions.map(
			|f| {
				frame = m.frames.get(f.frame) ?? { name: "?", mod_name: "", line: 0, kind: Unknown, inlined: False }
				id = of_frame.get(f.frame) ?? 0
				## What the table shows: the report's declaration when it has one.
				shown = {
					..frame,
					name: if (f.name.is_empty()) frame.name else f.name,
					mod_name: if (f.mod_name.is_empty()) frame.mod_name else f.mod_name,
					line: if (f.decl_line > 0) f.decl_line else frame.line,
				}
				{ f, fr: frame, shown, id }
			},
		)
		ids = listed.map(|x| x.id)
		series = BenchView.series_of(w, One(Bench.largest(w)), "cpu")
		## Pairs (caller, callee) of listed functions seen in one stack.
		pairs = series.weights.fold(
			Dict.empty(),
			|acc, wt| {
				marks = (m.stacks.get(wt.stack) ?? []).map(|fi| of_frame.get(fi) ?? 0).keep_if(|id| ids.contains(id))
				marks.map_with_index(|a, i| { a, i }).fold(acc, |d, p| marks.drop_first(p.i + 1).fold(d, |d2, b| if (b == p.a) d2 else d2.insert(p.a * 1048576 + b, {})))
			},
		)
		sized = Bench.is_sized(w)
		built = listed.map(
			|x| {
				## A caller passes up an app callee's cost; one whose cost is a
				## builtin's or the platform's is where the author would act.
				callees = listed.keep_if(|y| y.id != x.id and Flame.is_app(y.fr.kind) and pairs.contains(x.id * 1048576 + y.id) and y.f.share_largest >= 0.9 * x.f.share_largest)
				callee = callees.fold({ name: "", share: -1.0 }, |best, y| if (y.f.share_largest > best.share) { name: BenchView.pretty(y.shown.name), share: y.f.share_largest } else best)
				fit = sized and x.f.fitted
				_ = fns
				{
					key: BenchView.fn_key(x.fr.name, x.fr.mod_name, x.fr.kind),
					name: BenchView.pretty(x.shown.name),
					mod_name: x.shown.mod_name,
					kind: x.fr.kind,
					location: if (x.f.decl_inferred) "${BenchView.location(x.shown)} (from the source)" else BenchView.location(x.shown),
					share: x.f.share_largest,
					fitted: fit,
					exponent: x.f.exponent,
					r2: x.f.r2,
					class: if (fit) BenchView.class_of(x.f.class, x.f.exponent) else "",
					per_case: x.f.per_case,
					caller: !callees.is_empty(),
					callee: callee.name,
					strip: BenchDraw.shares(x.f.per_case, labels, (x.f.per_case.len() * 12).max(12).min(96), 18),
				}
			},
		)
		built.sort_with(BenchView.ranked)
	}

	band : F64 -> I64
	band = |k| (k * 10).round_to_i64_try() ?? 0

	ranked : BenchView.Row, BenchView.Row -> [Before, Same, After]
	ranked = |a, b| {
		sa = a.share >= 0.05
		sb = b.share >= 0.05
		if sa != sb {
			return if (sa) Before else After
		}
		if a.fitted and b.fitted and BenchView.band(a.exponent) != BenchView.band(b.exponent) {
			return if (BenchView.band(a.exponent) > BenchView.band(b.exponent)) Before else After
		}
		if a.fitted != b.fitted {
			return if (a.fitted) Before else After
		}
		if a.caller != b.caller {
			return if (a.caller) After else Before
		}
		if Flame.is_app(a.kind) != Flame.is_app(b.kind) {
			return if (Flame.is_app(a.kind)) Before else After
		}
		if (a.share > b.share) Before else if (a.share < b.share) After else Same
	}

	## The finding a card leads with when the report gives none.
	computed_findings : Bench.Model, Bench.Workload, List(BenchView.Row) -> List(Str)
	computed_findings = |m, w, rows| {
		own = rows.keep_if(|r| !r.caller)
		if Bench.is_sized(w) {
			first = match own.first() {
				Ok(r) if r.fitted => ["${r.name} (${r.location}) is ${Fmt.share(r.share)} of the largest case and grows as ${BenchView.power(r.exponent)}: ${r.class}"]
				_ => []
			}
			others = own.drop_first(1).keep_if(|r| r.fitted and r.share >= 0.05)
			rest = match others.first() {
				Ok(_) => {
					top = others.fold(-100.0, |mx, r| if (r.exponent > mx) r.exponent else mx)
					["every other function with 5% or more grows as ${BenchView.power(top)} or slower"]
				}
				Err(_) => []
			}
			overall = match BenchView.growth_of(w, BenchView.primary(w)) {
				Ok(g) => ["${Bench.metric_label(g.metric)} grows as ${BenchView.power(g.exponent)} (${g.class}, R² ${Fmt.fixed(g.r2, 2)}) across ${w.cases.len().to_str()} sizes"]
				Err(_) => []
			}
			first.concat(rest).concat(overall)
		} else {
			series = BenchView.series_of(w, One(Bench.largest(w)), "cpu")
			flame = BenchView.flame_model(m)
			hot = Flame.hot(flame, series, False).keep_if(|h| h.fn.kind != Host)
			match hot.first() {
				Ok(h) if series.total > 0 => {
					loc = BenchView.fn_location(m, h.fn)
					["${BenchView.pretty(h.fn.name)} (${loc}) has the most self time: ${Fmt.pct(h.self, series.total)} of CPU samples"]
				}
				_ => []
			}
		}
	}

	## Where a merged function is defined: the lowest line any of its
	## frames gives.
	fn_location : Bench.Model, Flame.Fn -> Str
	fn_location = |m, f| {
		frames = m.frames.keep_if(|x| x.name == f.name and x.mod_name == f.mod_name and x.kind == f.kind)
		line = frames.fold(0, |lo, x| if (x.line > 0 and (lo == 0 or x.line < lo)) x.line else lo)
		BenchView.location({ name: f.name, mod_name: f.mod_name, line, kind: f.kind, inlined: False })
	}

	make_card : Bench.Model, U64, Bench.Workload -> BenchView.Card
	make_card = |m, idx, w| {
		rows = BenchView.rank_rows(m, w)
		v = BenchView.verdict(w)
		findings = if (w.findings.is_empty()) BenchView.computed_findings(m, w, rows) else w.findings
		metric = BenchView.primary(w)
		pts = Bench.measured(w).keep_oks(|c| if (c.sized) Bench.stat(c, metric).map_ok(|s| { x: c.size.to_f64(), y: s.median }) else Err(Missing))
		sizes = w.cases.keep_if(|c| c.sized).map(|c| c.size)
		failed = w.cases.keep_if(Bench.is_failed).map(|c| "${BenchView.case_label(c)}: ${c.failed}")
		failed_text = if (failed.is_empty()) "" else ", ${failed.len().to_str()} failed"
		cases_text =
			if Bench.is_sized(w) {
				if (sizes.len() == 1) "1 size, ${Fmt.compact((sizes.first() ?? 0).to_f64())}${failed_text}" else "${w.cases.len().to_str()} sizes, ${Fmt.compact((sizes.first() ?? 0).to_f64())} to ${Fmt.compact((sizes.last() ?? 0).to_f64())}${failed_text}"
			} else {
				"${w.cases.len().to_str()} case${if (w.cases.len() == 1) "" else "s"}${failed_text}"
			}
		c0 = {
			idx,
			name: if (w.name.is_empty()) "workload ${(idx + 1).to_str()}" else w.name,
			kind: w.kind,
			sized: Bench.is_sized(w),
			cases_text,
			largest: Bench.largest(w),
			headline: BenchView.headline(w),
			verdict: v.text,
			severity: v.severity,
			stability: BenchView.stability(w),
			finding: findings.first() ?? "",
			findings,
			spark: if (Bench.is_sized(w)) BenchDraw.spark(pts, v.severity, 112, 30) else "",
			rows,
			metrics: Bench.metric_keys(w),
			text: "",
			run: 0,
			change: [],
			failed,
			caveat: BenchView.caveat(w),
			notes: w.notes,
		}
		{ ..c0, text: BenchView.workload_text(c0, w) }
	}

	## When the largest case's stacks often stop short of the entry point,
	## a function's share counts only the samples that reached it.
	caveat : Bench.Workload -> Str
	caveat = |w| {
		st = w.stacks
		if st.cpu_complete < 0 or st.caveat_below <= 0 or st.cpu_complete >= st.caveat_below {
			""
		} else if st.cpu_complete < st.withhold_below {
			"Only ${Fmt.share(st.cpu_complete)} of the largest case's CPU samples have complete stacks: too few to say which functions carry the cost, so the report names none. The flame graph still shows where the samples landed."
		} else {
			"${Fmt.share(st.cpu_complete)} of the largest case's CPU samples have complete stacks: a function's share counts only those, so treat the shares as lower bounds."
		}
	}

	flame_model : Bench.Model -> Profile.Model
	flame_model = |m| { ..Profile.empty, schema: "roc-star-profile/0", frames: m.frames, stacks: m.stacks, debug_info: m.debug_info, instrumented: m.instrumented }

	prepare : Bench.Model -> BenchView.Prepared
	prepare = |m| {
		cards = m.workloads.map_with_index(|w, i| BenchView.make_card(m, i, w))
		{ model: m, flame: BenchView.flame_model(m), cards, text: BenchView.summary_text(m, cards) }
	}

	# ------------------------------------------------------------ text

	## The report as plain text, for an agent or a terminal: the same
	## findings the cards lead with, the growth of every metric and the
	## top functions.
	summary_text : Bench.Model, List(BenchView.Card) -> Str
	summary_text = |m, cards| {
		head = "roc-star bench${if (m.target.is_empty()) "" else ": ${m.target}"} (${cards.len().to_str()} workload${if (cards.len() == 1) "" else "s"})"
		build = if (m.instrumented) ["note: a --fuzz build; coverage instrumentation distorts every number"] else []
		body = cards.map(|c| c.text)
		Str.join_with([head].concat(build).concat(body).concat(m.notes.map(|n| "note: ${n}")), "\n\n")
	}

	workload_text : BenchView.Card, Bench.Workload -> Str
	workload_text = |c, w| {
		lines = [
			"${c.name} [${c.kind}, ${c.cases_text}]",
			"  verdict: ${c.verdict}",
			"  largest case: ${c.headline}",
			"  stability: ${c.stability}",
		]
		growth =
			if c.sized {
				gs = c.metrics.keep_oks(|k| BenchView.growth_of(w, k).map_ok(|g| if (g.model) "${Bench.metric_label(k)} ${g.class} (${BenchView.formula(g, k)})" else "${Bench.metric_label(k)} ${BenchView.power(g.exponent)} ${g.class}"))
				if (gs.is_empty()) [] else ["  growth: ${Str.join_with(gs, "; ")}"]
			} else {
				[]
			}
		fns = c.rows.take_first(6).map(
			|r| {
				g = if (r.fitted) "  ${BenchView.power(r.exponent)} ${r.class}" else ""
				via = if (r.caller) "  (caller; its cost is mostly ${r.callee})" else ""
				"    ${r.name} (${r.location})  ${Fmt.share(r.share)}${g}${via}"
			},
		)
		fn_block = if (fns.is_empty()) [] else ["  functions (share of the largest case${if (c.sized) ", growth" else ""}):"].concat(fns)
		finds = if (c.findings.is_empty()) [] else ["  findings:"].concat(c.findings.map(|f| "    - ${f}"))
		fails = if (c.failed.is_empty()) [] else ["  failed cases:"].concat(c.failed.map(|f| "    - ${f}"))
		cav = if (c.caveat.is_empty()) [] else ["  caveat: ${c.caveat}"]
		Str.join_with(lines.concat(growth).concat(fn_block).concat(finds).concat(fails).concat(cav), "\n")
	}

	# ------------------------------------------------------------ selections

	Pick : [Merged, One(U64)]

	## A profile of one case, or of every case with each case weighted
	## equally (scaled to a million) so the large sizes do not drown the
	## small ones.
	series_of : Bench.Workload, BenchView.Pick, Str -> Profile.Series
	series_of = |w, pick, key| {
		none = { key, unit: "", total: 0, interval_ns: 0, weights: [] }
		of_case = |c| c.profiles.find_first(|p| p.key == key) ?? none
		match pick {
			One(i) =>
				match w.cases.get(i) {
					Ok(c) => of_case(c)
					Err(_) => none
				}
			Merged => {
				parts = w.cases.map(of_case).keep_if(|p| p.total > 0)
				weights = parts.fold([], |acc, p| acc.concat(p.weights.map(|x| { stack: x.stack, weight: (x.weight * 1000000) // p.total })))
				{ key, unit: (parts.first() ?? none).unit, total: weights.fold(0, |a, x| a + x.weight), interval_ns: 0, weights }
			}
		}
	}

	## The flame model with the outer frames every weighted stack shares
	## dropped but the last (the measured region's entry stays as the
	## root's only child), and how many were dropped.
	trimmed : Profile.Model, Profile.Series -> { model : Profile.Model, dropped : U64, first : Str, last : Str }
	trimmed = |m, series| {
		used = series.weights.keep_oks(|w| m.stacks.get(w.stack))
		common = match used.first() {
			Ok(s0) => used.fold(s0, |pre, s| BenchView.prefix(pre, s))
			Err(_) => []
		}
		k = if (common.len() > 1) common.len() - 1 else 0
		name = |fi| (m.frames.get(fi) ?? { name: "?", mod_name: "", line: 0, kind: Unknown, inlined: False }).name
		if k == 0 {
			{ model: m, dropped: 0, first: "", last: "" }
		} else {
			{ model: { ..m, stacks: m.stacks.map(|s| if (s.take_first(k) == common.take_first(k)) s.drop_first(k) else s) }, dropped: k, first: name(common.first() ?? 0), last: name(common.get(k - 1) ?? 0) }
		}
	}

	prefix : List(U64), List(U64) -> List(U64)
	prefix = |a, b| {
		var $n = 0
		while $n < a.len() and $n < b.len() and a.get($n) == b.get($n) {
			$n = $n + 1
		}
		a.take_first($n)
	}

	## The profiles some case of a workload has, CPU first.
	series_keys : Bench.Workload -> List(Str)
	series_keys = |w| {
		seen = w.cases.fold([], |ks, c| c.profiles.fold(ks, |acc, p| if (acc.contains(p.key) or p.total == 0) acc else acc.append(p.key)))
		order = ["cpu", "allocs", "alloc_bytes"]
		order.keep_if(|k| seen.contains(k)).concat(seen.keep_if(|k| !order.contains(k)))
	}

	series_label : Str -> Str
	series_label = |k| if (k == "cpu") "CPU time" else if (k == "allocs") "allocations" else if (k == "alloc_bytes") "allocated bytes" else k.replace_each("_", " ")

	## The cost chart of one metric, with the top functions' costs when the
	## metric is one the CPU shares apply to.
	Chart : { svg : Str, sentence : Str, legend : List({ name : Str, cls : Str }) }

	chart : BenchView.Card, Bench.Workload, Str -> BenchView.Chart
	chart = |cd, w, metric| {
		cases = Bench.measured(w).keep_if(|c| c.sized)
		points = cases.map(
			|c| {
				s = Bench.stat(c, metric) ?? Bench.empty_stat
				{ x: c.size.to_f64(), y: s.median, lo: s.min, hi: s.max, label: BenchView.case_label(c) }
			},
		)
		growth = BenchView.growth_of(w, metric)
		exponent = match growth {
			Ok(g) if BenchView.has_curve(g) => Model({ fixed: g.fixed, scale: g.scale, shape: g.shape, power: g.power })
			Ok(g) if g.model => NoFit
			Ok(g) => Fitted(g.exponent)
			Err(_) => NoFit
		}
		top = if (Bench.is_time_metric(metric)) cd.rows.keep_if(|r| !r.caller and r.share >= 0.05).take_first(3) else []
		lines = top.map_with_index(
			|r, i| {
				ys = List.map2(r.per_case, w.cases, |s, c| if (c.sized and !Bench.is_failed(c)) s * (Bench.stat(c, metric) ?? Bench.empty_stat).median else -1).keep_if(|y| y != -1)
				{ name: r.name, ys, cls: "fn${i.to_str()}" }
			},
		)
		svg = BenchDraw.cost({ uid: "workload-${cd.idx.to_str()}", points, exponent, lines, metric, width: 640, height: 320 })
		sentence = match growth {
			Ok(g) if g.model and !BenchView.has_curve(g) => "${Bench.metric_label(metric)}: ${g.class} (log-log slope ${BenchView.power(g.exponent)})."
			Ok(g) if g.model => "${Bench.metric_label(metric)} ≈ ${BenchView.formula(g, metric)} per run: ${g.class}${if (g.fixed_share >= 0.05) ", the fixed part ${Fmt.share(g.fixed_share)} of the largest case" else ""} (log-log slope ${BenchView.power(g.exponent)})."
			Ok(g) => "${Bench.metric_label(metric)} grows as ${BenchView.power(g.exponent)}: ${g.class} (R² ${Fmt.fixed(g.r2, 2)})."
			Err(_) => "Too few sizes with ${Bench.metric_label(metric)} to fit its growth."
		}
		{ svg, sentence, legend: lines.map(|l| { name: l.name, cls: l.cls }) }
	}

	## A line of the statistics table, as text.
	StatRow : { label : Str, runs : Str, min : Str, median : Str, mean : Str, max : Str, stddev : Str, mad : Str, outliers : Str, hist : Str }

	stat_row : Str, U64, Bench.Stat, Str -> BenchView.StatRow
	stat_row = |label, runs, s, metric| {
		v = |x| Fmt.metric_value(x, metric)
		pct = |x| if (s.mean > 0) " ±${Fmt.fixed(x / s.mean * 100, 1)}%" else ""
		{
			label,
			runs: Fmt.grouped(runs),
			min: v(s.min),
			median: v(s.median),
			mean: v(s.mean),
			max: v(s.max),
			stddev: if runs > 1 { "${v(s.stddev)}${pct(s.stddev)}" } else { "—" },
			mad: if runs > 1 { v(s.mad) } else { "—" },
			outliers: s.outliers.to_str(),
			hist: BenchDraw.histogram(s.values, s.median, s.mad, 144, 22),
		}
	}

	## One row per case for a metric.
	case_rows : Bench.Workload, Str -> List(BenchView.StatRow)
	case_rows = |w, metric| w.cases.keep_oks(|c| Bench.stat(c, metric).map_ok(|s| BenchView.stat_row(BenchView.case_label(c), c.runs, s, metric)))

	## One row per metric for a case: the scenario's table.
	metric_rows : Bench.Case -> List(BenchView.StatRow)
	metric_rows = |c| Bench.metric_order.concat(c.metrics.map(|x| x.key).keep_if(|k| !Bench.metric_order.contains(k))).keep_oks(|k| Bench.stat(c, k).map_ok(|s| BenchView.stat_row(Bench.metric_label(k), c.runs, s, k)))

	## The hottest functions of a series, by self weight.
	HotRow : { name : Str, location : Str, kind : Str, key : Str, self : Str, total : Str }

	hot_rows : BenchView.Prepared, Profile.Series -> List(BenchView.HotRow)
	hot_rows = |p, series|
		Flame.hot(p.flame, series, False)
		.take_first(15)
		.map(|h| { name: BenchView.pretty(h.fn.name), location: BenchView.fn_location(p.model, h.fn), kind: Profile.kind_name(h.fn.kind), key: BenchView.fn_key(h.fn.name, h.fn.mod_name, h.fn.kind), self: Fmt.pct(h.self, series.total), total: Fmt.pct(h.total, series.total) })

	## The source of a focused function with each line's inclusive share of
	## the series in the gutter, as HTML; "" when the report has no source
	## for its module.
	source : BenchView.Prepared, Str, Profile.Series -> { title : Str, html : Str }
	source = |p, key, series| {
		m = p.model
		frames = m.frames.keep_if(|f| BenchView.fn_key(f.name, f.mod_name, f.kind) == key)
		first = frames.first() ?? { name: "", mod_name: "", line: 0, kind: Unknown, inlined: False }
		def_line = frames.fold(0, |lo, f| if (f.line > 0 and (lo == 0 or f.line < lo)) f.line else lo)
		match m.sources.find_first(|s| s.mod_name == first.mod_name) {
			Ok(src) if def_line > 0 => {
				lines = src.text.split_on("\n")
				heat = BenchView.line_heat(m, first.mod_name, series)
				start = if (def_line > 3) def_line - 3 else 1
				stop = (def_line + 18).min(lines.len())
				body = lines.drop_first(start - 1).take_first(stop - start + 1).map_with_index(
					|text, i| {
						n = start + i
						w = heat.find_first(|h| h.line == n).map_ok(|h| h.weight) ?? 0
						cls = if (n == def_line) "src-line def" else if (w > 0) "src-line hot" else "src-line"
						gutter = if (w > 0) Fmt.pct(w, series.total) else ""
						"<div class=\"${cls}\"><span class=\"ln\">${n.to_str()}</span><span class=\"heat\">${gutter}</span><code>${Fmt.xml(text)}</code></div>"
					},
				)
				{ title: "${first.name} in ${Bench.source_path(m, first.mod_name)}, lines ${start.to_str()}–${stop.to_str()}", html: Str.join_with(body, "") }
			}
			_ => { title: if (first.name.is_empty()) "" else "No source for ${first.name} (${BenchView.location(first)}) in this report.", html: "" }
		}
	}

	## Per line of a module: the weight of the stacks that pass through it,
	## each stack counted once per line.
	line_heat : Bench.Model, Str, Profile.Series -> List({ line : U64, weight : U64 })
	line_heat = |m, mod_name, series|
		series.weights.fold(
			[],
			|acc, wt| {
				lines = (m.stacks.get(wt.stack) ?? []).fold(
					[],
					|ls, fi| match m.frames.get(fi) {
						Ok(f) if f.mod_name == mod_name and f.line > 0 and !ls.contains(f.line) => ls.append(f.line)
						_ => ls
					},
				)
				lines.fold(
					acc,
					|a, l| match a.find_first_index(|h| h.line == l) {
						Ok(i) => a.update(i, |h| { ..h, weight: h.weight + wt.weight }) ?? a
						Err(_) => a.append({ line: l, weight: wt.weight })
					},
				)
			},
		)
}

fixture_doc : Str
fixture_doc =
	\\{"schema":"roc-star-bench/0","target":"t",
	\\ "frames":[{"name":"main","module":"main","line":1,"kind":"platform"},{"name":"scan","module":"app","line":5,"kind":"roc"},{"name":"slow","module":"app","line":2,"kind":"roc"},{"name":"quick","module":"app","line":9,"kind":"roc"}],
	\\ "stacks":[[0,1,2],[0,1,3]],
	\\ "sources":{"app":"a\nslow = |x|\n  x\nb\nscan = 1"},
	\\ "workloads":[{"name":"w","kind":"workload","cases":[
	\\   {"label":"size 10","size":10,"runs":50,"metrics":{"instructions":{"median":100,"mad":0},"ns":{"median":1000,"mad":5,"values":[990,1000,1010]}},"profiles":{"cpu":{"total":10,"weights":[[0,5],[1,5]]}}},
	\\   {"label":"size 100","size":100,"runs":40,"metrics":{"instructions":{"median":10000},"ns":{"median":100000,"mad":500}},"profiles":{"cpu":{"total":100,"weights":[[0,95],[1,5]]}}},
	\\   {"label":"size 1000","size":1000,"runs":10,"metrics":{"instructions":{"median":1000000},"ns":{"median":10000000,"mad":20000}},"profiles":{"cpu":{"total":1000,"weights":[[0,995],[1,5]]}}}],
	\\  "functions":[
	\\   {"frame":0,"share_largest":1.0,"exponent":2.0,"per_case":[1,1,1]},
	\\   {"frame":1,"share_largest":1.0,"exponent":2.0,"per_case":[1,1,1]},
	\\   {"frame":2,"share_largest":0.995,"exponent":2.1,"per_case":[0.5,0.95,0.995]},
	\\   {"frame":3,"share_largest":0.005,"exponent":1.0,"per_case":[0.5,0.05,0.005]}]},
	\\  {"name":"s","kind":"scenario","cases":[{"label":"doc","size":null,"runs":9,"metrics":{"ns":{"median":5}},"profiles":{"cpu":{"total":10,"weights":[[0,7],[1,3]]}}}]}]}

prepared : BenchView.Prepared
prepared = BenchView.prepare(Bench.decode(fixture_doc.to_utf8()) ?? Bench.empty)

## The quadratic leaf leads; its callers pass its cost up and follow.
expect {
	c = prepared.cards.first() ?? BenchView.empty_card
	c.rows.map(|r| "${r.name}${if (r.caller) "*" else ""}") == ["slow", "scan*", "main*", "quick"]
}

expect {
	c = prepared.cards.first() ?? BenchView.empty_card
	c.verdict == "grows as n^2.0: quadratic" and c.severity == "bad" and c.headline == "1.00M instructions · 10.00 ms per run at size 1000"
}

expect {
	c = prepared.cards.first() ?? BenchView.empty_card
	c.finding == "slow (app:2) is 99.5% of the largest case and grows as n^2.1: quadratic"
}

expect {
	c = prepared.cards.first() ?? BenchView.empty_card
	c.stability == "stable: time ±0.2%, instructions ±0.00% (MAD over 10 runs)"
}

expect {
	s = prepared.cards.get(1) ?? BenchView.empty_card
	s.verdict == "a scenario: one fixed case, no size axis" and s.finding == "slow (app:2) has the most self time: 70.0% of CPU samples"
}

expect {
	src = BenchView.source(prepared, "slow|app|roc", BenchView.series_of(prepared.model.workloads.first() ?? Bench.empty_workload, One(2), "cpu"))
	src.html.contains("<span class=\"ln\">2</span><span class=\"heat\">99.5%</span>") and src.title == "slow in app, lines 1–5"
}

expect {
	w = prepared.model.workloads.first() ?? Bench.empty_workload
	merged = BenchView.series_of(w, Merged, "cpu")
	merged.total == 3000000
}

expect {
	m = { ..Profile.empty, frames: [{ name: "a", mod_name: "", line: 0, kind: Host, inlined: False }, { name: "b", mod_name: "", line: 0, kind: Host, inlined: False }, { name: "c", mod_name: "", line: 0, kind: Roc, inlined: False }, { name: "d", mod_name: "", line: 0, kind: Roc, inlined: False }], stacks: [[0, 1, 2], [0, 1, 2, 3], [0, 3]] }
	t = BenchView.trimmed(m, { key: "cpu", unit: "", total: 2, interval_ns: 0, weights: [{ stack: 0, weight: 1 }, { stack: 1, weight: 1 }] })
	t.dropped == 2 and t.model.stacks == [[2], [2, 3], [0, 3]] and t.first == "a" and t.last == "b"
}

expect prepared.text.contains("slow (app:2)  99.5%  n^2.1 quadratic")

## A re-run at a new size: the shared sizes are compared, the others named.
expect {
	base = Bench.decode(fixture_doc.to_utf8()) ?? Bench.empty
	rerun = "{\"schema\":\"roc-star-bench/0\",\"frames\":[{\"name\":\"main\",\"module\":\"main\",\"line\":1,\"kind\":\"platform\"}],\"stacks\":[[0]],\"workloads\":[{\"name\":\"w\",\"kind\":\"workload\",\"cases\":[{\"label\":\"size 1000\",\"size\":1000,\"runs\":10,\"metrics\":{\"instructions\":{\"median\":10000},\"ns\":{\"median\":100000}}},{\"label\":\"size 2000\",\"size\":2000,\"metrics\":{\"instructions\":{\"median\":20000}}}]}]}"
	p = BenchView.prepare_live(base, [{ id: 4, model: Bench.decode(rerun.to_utf8()) ?? Bench.empty }])
	c = p.cards.first() ?? BenchView.empty_card
	c.run == 4
	and c.change.first() == Ok("size 1000: instructions 1.00M → 10.0k (100x less); time 10.00 ms → 100.0 µs (100x less)")
	and c.change.contains("new: size 2000")
	and c.change.contains("not re-run: size 10, size 100")
	and (p.cards.get(1) ?? BenchView.empty_card).run == 0
}

expect {
	row = BenchView.stat_row("single", 1, Bench.empty_stat, "ns")
	row.mad == "—" and row.stddev == "—"
}
