import Scan

## The profile model (`roc-fuzz-profile/0`) as the report holds it, and its
## decoder. Every top-level key except `schema`, `frames`, `stacks` and
## `profiles` may be absent; unknown keys are skipped. Profiles under
## `profiles` and numeric fields of an input are open-ended: they are kept
## as named lists, so a new one renders with no change here.
Profile := [].{

	Kind : [Roc, Platform, Builtin, Runtime, Host, Instrumentation, Unknown]

	Frame : { name : Str, mod_name : Str, line : U64, kind : Profile.Kind, inlined : Bool }

	Weight : { stack : U64, weight : U64 }

	## One profile under `profiles`: what its weights count, and the weight
	## of each stack.
	Series : { key : Str, unit : Str, total : U64, interval_ns : U64, weights : List(Profile.Weight) }

	Metric : { key : Str, value : F64 }

	## One input: its name, size, whether the target accepted it, and every
	## other numeric field it carries, in document order.
	Input : { name : Str, size : U64, accepted : Bool, metrics : List(Profile.Metric) }

	FnCoverage : { name : Str, mod_name : Str, line : U64, edges : U64, edges_hit : U64 }

	Coverage : { edges_total : U64, edges_hit : U64, lines : U64, lines_hit : U64, functions : List(Profile.FnCoverage) }

	Fit : { metric : Str, exponent : F64, r2 : F64, points : U64 }

	Field : { key : Str, value : Str }

	Model : {
		schema : Str,
		target : Str,
		executable : Str,
		debug_info : Bool,
		## Built with `--fuzz`: coverage instrumentation inflates CPU time.
		instrumented : Bool,
		workload : List(Profile.Field),
		frames : List(Profile.Frame),
		stacks : List(List(U64)),
		profiles : List(Profile.Series),
		inputs : List(Profile.Input),
		coverage : [NoCoverage, Covered(Profile.Coverage)],
		scaling : List(Profile.Fit),
		notes : List(Str),
	}

	empty : Profile.Model
	empty = {
		schema: "",
		target: "",
		executable: "",
		debug_info: True,
		instrumented: False,
		workload: [],
		frames: [],
		stacks: [],
		profiles: [],
		inputs: [],
		coverage: NoCoverage,
		scaling: [],
		notes: [],
	}

	kind_of : Str -> Profile.Kind
	kind_of = |s|
		if s == "roc" {
			Roc
		} else if s == "platform" {
			Platform
		} else if s == "builtin" {
			Builtin
		} else if s == "runtime" {
			Runtime
		} else if s == "host" {
			Host
		} else if s == "instrumentation" {
			Instrumentation
		} else {
			Unknown
		}

	kind_name : Profile.Kind -> Str
	kind_name = |k| match k {
		Roc => "roc"
		Platform => "platform"
		Builtin => "builtin"
		Runtime => "runtime"
		Host => "host"
		Instrumentation => "instrumentation"
		Unknown => "unknown"
	}

	Step(a) : Try({ value : a, at : U64 }, Scan.Problem)

	frame : Profile.Frame, Str, List(U8), U64 -> Profile.Step(Profile.Frame)
	frame = |f, key, src, at|
		if key == "name" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, name: r.value }, at: r.at })
		} else if key == "module" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, mod_name: r.value }, at: r.at })
		} else if key == "line" {
			Scan.uint(src, at).map_ok(|r| { value: { ..f, line: r.value }, at: r.at })
		} else if key == "kind" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, kind: Profile.kind_of(r.value) }, at: r.at })
		} else if key == "inlined" {
			Scan.bool(src, at).map_ok(|r| { value: { ..f, inlined: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: f, at: end })
		}

	frames : List(U8), U64 -> Profile.Step(List(Profile.Frame))
	frames = |src, at| Scan.array(
		src,
		at,
		[],
		|xs, s, i| Scan.object(s, i, { name: "?", mod_name: "", line: 0, kind: Unknown, inlined: False }, Profile.frame).map_ok(|r| { value: xs.append(r.value), at: r.at }),
	)

	stacks : List(U8), U64 -> Profile.Step(List(List(U64)))
	stacks = |src, at| Scan.array(src, at, [], |xs, s, i| Scan.uints(s, i).map_ok(|r| { value: xs.append(r.value), at: r.at }))

	## `[[stack, weight], ...]`.
	weights : List(U8), U64 -> Profile.Step(List(Profile.Weight))
	weights = |src, at| Scan.array(
		src,
		at,
		[],
		|xs, s, i| {
			a = Scan.byte(s, i, '[')?
			st = Scan.uint(s, a)?
			c = Scan.byte(s, st.at, ',')?
			w = Scan.uint(s, c)?
			end = Scan.byte(s, w.at, ']')?
			Ok({ value: xs.append({ stack: st.value, weight: w.value }), at: end })
		},
	)

	series : Profile.Series, Str, List(U8), U64 -> Profile.Step(Profile.Series)
	series = |p, key, src, at|
		if key == "unit" {
			Scan.str(src, at).map_ok(|r| { value: { ..p, unit: r.value }, at: r.at })
		} else if key == "total" {
			Scan.uint(src, at).map_ok(|r| { value: { ..p, total: r.value }, at: r.at })
		} else if key == "interval_ns" {
			Scan.uint(src, at).map_ok(|r| { value: { ..p, interval_ns: r.value }, at: r.at })
		} else if key == "weights" {
			Profile.weights(src, at).map_ok(|r| { value: { ..p, weights: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: p, at: end })
		}

	profiles : List(U8), U64 -> Profile.Step(List(Profile.Series))
	profiles = |src, at| Scan.object(
		src,
		at,
		[],
		|xs, key, s, i| Scan.object(s, i, { key, unit: "", total: 0, interval_ns: 0, weights: [] }, Profile.series).map_ok(|r| { value: xs.append(r.value), at: r.at }),
	)

	input : Profile.Input, Str, List(U8), U64 -> Profile.Step(Profile.Input)
	input = |x, key, src, at|
		if key == "name" {
			Scan.str(src, at).map_ok(|r| { value: { ..x, name: r.value }, at: r.at })
		} else if key == "accepted" {
			Scan.bool(src, at).map_ok(|r| { value: { ..x, accepted: r.value }, at: r.at })
		} else {
			b = Scan.peek(src, at)
			if (b >= '0' and b <= '9') or b == '-' {
				r = Scan.num(src, at)?
				size = if (key == "size") (r.value.round_to_u64_try() ?? 0) else x.size
				Ok({ value: { ..x, size, metrics: x.metrics.append({ key, value: r.value }) }, at: r.at })
			} else {
				Scan.skip(src, at).map_ok(|end| { value: x, at: end })
			}
		}

	inputs : List(U8), U64 -> Profile.Step(List(Profile.Input))
	inputs = |src, at| Scan.array(
		src,
		at,
		[],
		|xs, s, i| Scan.object(s, i, { name: "", size: 0, accepted: True, metrics: [] }, Profile.input).map_ok(|r| { value: xs.append(r.value), at: r.at }),
	)

	fn_coverage : Profile.FnCoverage, Str, List(U8), U64 -> Profile.Step(Profile.FnCoverage)
	fn_coverage = |f, key, src, at|
		if key == "name" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, name: r.value }, at: r.at })
		} else if key == "module" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, mod_name: r.value }, at: r.at })
		} else if key == "line" {
			Scan.uint(src, at).map_ok(|r| { value: { ..f, line: r.value }, at: r.at })
		} else if key == "edges" {
			Scan.uint(src, at).map_ok(|r| { value: { ..f, edges: r.value }, at: r.at })
		} else if key == "edges_hit" {
			Scan.uint(src, at).map_ok(|r| { value: { ..f, edges_hit: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: f, at: end })
		}

	## A line record counts towards `lines`, and towards `lines_hit` when
	## its `hits` is positive.
	line_hit : List(U8), U64 -> Profile.Step(Bool)
	line_hit = |src, at| Scan.object(
		src,
		at,
		False,
		|hit, key, s, i| if (key == "hits") Scan.uint(s, i).map_ok(|r| { value: r.value > 0, at: r.at }) else Scan.skip(s, i).map_ok(|end| { value: hit, at: end }),
	)

	coverage_field : Profile.Coverage, Str, List(U8), U64 -> Profile.Step(Profile.Coverage)
	coverage_field = |c, key, src, at|
		if key == "edges_total" {
			Scan.uint(src, at).map_ok(|r| { value: { ..c, edges_total: r.value }, at: r.at })
		} else if key == "edges_hit" {
			Scan.uint(src, at).map_ok(|r| { value: { ..c, edges_hit: r.value }, at: r.at })
		} else if key == "functions" {
			Scan.array(
				src,
				at,
				[],
				|xs, s, i| Scan.object(s, i, { name: "?", mod_name: "", line: 0, edges: 0, edges_hit: 0 }, Profile.fn_coverage).map_ok(|r| { value: xs.append(r.value), at: r.at }),
			)
			.map_ok(|r| { value: { ..c, functions: r.value }, at: r.at })
		} else if key == "lines" {
			Scan.array(
				src,
				at,
				c,
				|acc, s, i| Profile.line_hit(s, i).map_ok(|r| { value: { ..acc, lines: acc.lines + 1, lines_hit: acc.lines_hit + (if (r.value) 1 else 0) }, at: r.at }),
			)
		} else {
			Scan.skip(src, at).map_ok(|end| { value: c, at: end })
		}

	fit_field : Profile.Fit, Str, List(U8), U64 -> Profile.Step(Profile.Fit)
	fit_field = |f, key, src, at|
		if key == "metric" {
			Scan.str(src, at).map_ok(|r| { value: { ..f, metric: r.value }, at: r.at })
		} else if key == "exponent" {
			Scan.num(src, at).map_ok(|r| { value: { ..f, exponent: r.value }, at: r.at })
		} else if key == "r2" {
			Scan.num(src, at).map_ok(|r| { value: { ..f, r2: r.value }, at: r.at })
		} else if key == "points" {
			Scan.uint(src, at).map_ok(|r| { value: { ..f, points: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: f, at: end })
		}

	top : Profile.Model, Str, List(U8), U64 -> Profile.Step(Profile.Model)
	top = |m, key, src, at|
		if Scan.is_null(src, at) {
			Scan.skip(src, at).map_ok(|end| { value: m, at: end })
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
		} else if key == "workload" {
			Scan.object(src, at, [], |xs, k, s, i| Scan.raw(s, i).map_ok(|r| { value: xs.append({ key: k, value: r.value }), at: r.at }))
			.map_ok(|r| { value: { ..m, workload: r.value }, at: r.at })
		} else if key == "frames" {
			Profile.frames(src, at).map_ok(|r| { value: { ..m, frames: r.value }, at: r.at })
		} else if key == "stacks" {
			Profile.stacks(src, at).map_ok(|r| { value: { ..m, stacks: r.value }, at: r.at })
		} else if key == "profiles" {
			Profile.profiles(src, at).map_ok(|r| { value: { ..m, profiles: r.value }, at: r.at })
		} else if key == "inputs" {
			Profile.inputs(src, at).map_ok(|r| { value: { ..m, inputs: r.value }, at: r.at })
		} else if key == "coverage" {
			Scan.object(src, at, { edges_total: 0, edges_hit: 0, lines: 0, lines_hit: 0, functions: [] }, Profile.coverage_field)
			.map_ok(|r| { value: { ..m, coverage: Covered(r.value) }, at: r.at })
		} else if key == "scaling" {
			Scan.array(src, at, [], |xs, s, i| Scan.object(s, i, { metric: "", exponent: 0, r2: 0, points: 0 }, Profile.fit_field).map_ok(|r| { value: xs.append(r.value), at: r.at }))
			.map_ok(|r| { value: { ..m, scaling: r.value }, at: r.at })
		} else if key == "notes" {
			Scan.strs(src, at).map_ok(|r| { value: { ..m, notes: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: m, at: end })
		}

	## Decode a profile document. A stack or weight that names a frame or
	## stack the document does not have is refused here, so the views can
	## index without checks.
	decode : List(U8) -> Try(Profile.Model, Str)
	decode = |src| match Scan.object(src, 0, Profile.empty, Profile.top) {
		Ok({ value: m, .. }) => Profile.check(m)
		Err(Bad(at, why)) => Err("The profile is not valid JSON at byte ${at.to_str()}: ${why}.")
	}

	check : Profile.Model -> Try(Profile.Model, Str)
	check = |m| {
		if !m.schema.starts_with("roc-fuzz-profile/") {
			return Err("This is not a roc-fuzz profile or bench report (schema \"${m.schema}\").")
		}
		nf = m.frames.len()
		ns = m.stacks.len()
		if m.stacks.any(|s| s.any(|f| f >= nf)) {
			return Err("A stack names a frame the profile does not list.")
		}
		if m.profiles.any(|p| p.weights.any(|w| w.stack >= ns)) {
			return Err("A weight names a stack the profile does not list.")
		}
		Ok(m)
	}

	## The value of a named metric of an input, if it has one.
	metric : Profile.Input, Str -> Try(F64, [Missing])
	metric = |x, key| match x.metrics.find_first(|m| m.key == key) {
		Ok(m) => Ok(m.value)
		Err(_) => Err(Missing)
	}

	## Every numeric field any input has, in first-seen order.
	metric_keys : List(Profile.Input) -> List(Str)
	metric_keys = |xs| xs.fold([], |keys, x| x.metrics.fold(keys, |ks, m| if (ks.contains(m.key)) ks else ks.append(m.key)))
}

sample : Str
sample =
	\\{"schema":"roc-fuzz-profile/0","target":"t","debug_info":false,
	\\ "workload":{"inputs":2,"source":".roc-fuzz/corpus","wall_ns":5000000000},
	\\ "frames":[{"name":"main","module":"main","line":3,"kind":"platform","inlined":false},{"name":"test!","module":"app","line":12,"kind":"roc"}],
	\\ "stacks":[[0],[0,1]],
	\\ "profiles":{"cpu":{"unit":"samples","interval_ns":250000,"total":5,"weights":[[0,2],[1,3]]},"allocs":{"unit":"allocations","total":0,"weights":[]}},
	\\ "inputs":[{"name":"a","size":3,"accepted":true,"ns":480,"cycles":1.5e3,"extra":null}],
	\\ "coverage":{"edges_total":10,"edges_hit":4,"lines":[{"module":"app","line":1,"hits":0},{"module":"app","line":2,"hits":7}],"functions":[{"name":"test!","module":"app","line":12,"edges":9,"edges_hit":7}]},
	\\ "scaling":[{"metric":"ns","exponent":1.02,"r2":0.93,"points":2}],
	\\ "future":{"anything":[1,2,{"x":null}]},
	\\ "notes":["hello"]}

expect {
	m = Profile.decode(sample.to_utf8()) ?? Profile.empty
	cov = match m.coverage {
		Covered(c) => "${c.lines.to_str()}/${c.lines_hit.to_str()}/${c.functions.len().to_str()}"
		NoCoverage => "none"
	}
	actual = "${m.target} ${Str.inspect(m.debug_info)} ${m.frames.len().to_str()} ${m.stacks.len().to_str()} ${Str.join_with(m.profiles.map(|p| p.key), ",")} ${(m.profiles.first() ?? { key: "", unit: "", total: 0, interval_ns: 0, weights: [] }).weights.len().to_str()} ${Str.join_with(Profile.metric_keys(m.inputs), ",")} ${cov} ${Str.join_with(m.workload.map(|f| "${f.key}=${f.value}"), ";")} ${Str.join_with(m.notes, "")}"
	actual == "t False 2 2 cpu,allocs 2 size,ns,cycles 2/1/1 inputs=2;source=.roc-fuzz/corpus;wall_ns=5000000000 hello"
}

expect Profile.decode("{\"schema\":\"x\"}".to_utf8()).is_err()

expect Profile.decode("{\"schema\":\"roc-fuzz-profile/0\",\"frames\":[],\"stacks\":[[0]],\"profiles\":{}}".to_utf8()).is_err()
