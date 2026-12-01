app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	sat: "https://github.com/lukewilliamboswell/rocsat/releases/download/0.0.2/3vAUWAXKSUvBxELd63BG4FjmGjgrJoHscu2GVFQTHhu.tar.zst",
	solver: "../../../platform/solver.roc",
}

import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import solver.Term
import solver.Engine
import SmtValidate

main! = |raw_args| {
	args = raw_args.map(
		|a| match OsStr.to_raw(a) {
			Utf8(s) => s
			UnixBytes(bs) => Str.from_utf8_lossy(bs)
			WindowsU16s(_) => ""
		},
	)
	per_width = parse_u64_flag(args, "--per-width", 15)
	match parse_str_flag(args, "--eval") {
		Ok(path_str) => run_eval!(path_str, per_width)
		Err(_) => run_dump!(per_width)
	}
}

parse_str_flag : List(Str), Str -> Try(Str, [NotFound])
parse_str_flag = |args, flag| {
	var $i = 0.U64
	while $i + 1 < args.len() {
		if (args.get($i) ?? "") == flag {
			return Ok(args.get($i + 1) ?? "")
		}
		$i = $i + 1
	}
	Err(NotFound)
}

parse_u64_flag : List(Str), Str, U64 -> U64
parse_u64_flag = |args, flag, default_val| {
	var $i = 0.U64
	while $i + 1 < args.len() {
		if (args.get($i) ?? "") == flag {
			match U64.from_str(args.get($i + 1) ?? "") {
				Ok(n) => return n
				Err(_) => {}
			}
		}
		$i = $i + 1
	}
	default_val
}

run_dump! = |per_width| {
	cases = SmtValidate.full_corpus(per_width)
	var $idx = 0.U64
	for c in cases {
		compiled = match Engine.compile(c.decls, c.term) {
			Ok(comp) => comp
			Err(fault) => {
				Stderr.line!("compile error on case ${c.name}: ${Str.inspect(fault)}")?
				return Err(Exit(1))
			}
		}
		failing_ans = match Engine.one_within(compiled, Failing, [], c.budget) {
			Ok(a) => a
			Err(fault) => {
				Stderr.line!("failing engine error on case ${c.name}: ${Str.inspect(fault)}")?
				return Err(Exit(1))
			}
		}
		holding_ans = match Engine.one_within(compiled, Holding, [], c.budget) {
			Ok(a) => a
			Err(fault) => {
				Stderr.line!("holding engine error on case ${c.name}: ${Str.inspect(fault)}")?
				return Err(Exit(1))
			}
		}
		smt_failing = match SmtValidate.to_smt2(c.decls, c.term, Failing) {
			Ok(s) => s
			Err(fault) => {
				Stderr.line!("smt_failing error on case ${c.name}: ${Str.inspect(fault)}")?
				return Err(Exit(1))
			}
		}
		smt_holding = match SmtValidate.to_smt2(c.decls, c.term, Holding) {
			Ok(s) => s
			Err(fault) => {
				Stderr.line!("smt_holding error on case ${c.name}: ${Str.inspect(fault)}")?
				return Err(Exit(1))
			}
		}
		(f_status, f_vals) = match failing_ans {
			Nothing => ("Proved", [])
			GaveUp(_) => ("GaveUp", [])
			Values(vs) => match Term.holds(compiled.term, vs) {
				Ok(_) => ("Refuted", vs)
				Err(_) => ("Crashes", vs)
			}
		}
		(h_status, h_vals) = match holding_ans {
			Nothing => ("None", [])
			GaveUp(_) => ("GaveUp", [])
			Values(vs) => ("Found", vs)
		}
		decls_json = "[${Str.join_with(c.decls.map(decl_json), ",")}]"
		line =
			"{"
				.concat("\"id\":${$idx.to_str()},")
				.concat("\"name\":${json_str(c.name)},")
				.concat("\"width\":${c.width.to_str()},")
				.concat("\"allow_gave_up\":${bool_json(c.allow_gave_up)},")
				.concat("\"decls\":${decls_json},")
				.concat("\"roc_failing\":{\"status\":${json_str(f_status)},\"values\":${u64_list_json(f_vals)}},")
				.concat("\"roc_holding\":{\"status\":${json_str(h_status)},\"values\":${u64_list_json(h_vals)}},")
				.concat("\"smt_failing\":${json_str(smt_failing)},")
				.concat("\"smt_holding\":${json_str(smt_holding)}")
				.concat("}")
		Stdout.line!(line)?
		$idx = $idx + 1
	}
	Ok({})
}

run_eval! = |path_str, per_width| {
	cases = SmtValidate.full_corpus(per_width)
	contents = Path.read_utf8!(Path.utf8(path_str))?
	for raw_line in Str.split_on(contents, "\n") {
		line = Str.trim(raw_line)
		if !line.is_empty() {
			parts = Str.split_on(line, "|")
			res_line = match parts {
				[id_str, mode_str, vals_str] => {
					case_id = U64.from_str(id_str) ?? U64.highest
					match cases.get(case_id) {
						Err(_) => "${id_str}|${mode_str}|FAIL:bad_case_id"
						Ok(c) => {
							vals = if vals_str.is_empty() {
								[]
							} else {
								Str.split_on(vals_str, ",").map(|s| U64.from_str(s) ?? 0)
							}
							inside = Engine.inside(c.decls, vals)
							match Term.elaborate(c.term) {
								Err(fault) => "${id_str}|${mode_str}|FAIL:elaborate:${Str.inspect(fault)}"
								Ok(elab) => match (mode_str, inside, Term.holds(elab, vals)) {
									(_, Bool.False, _) => "${id_str}|${mode_str}|FAIL:outside_domain"
									("H", Bool.True, Ok(Bool.True)) => "${id_str}|${mode_str}|OK"
									("H", Bool.True, other) => "${id_str}|${mode_str}|FAIL:holding_got_${Str.inspect(other)}"
									("F", Bool.True, Ok(Bool.False)) => "${id_str}|${mode_str}|OK"
									("F", Bool.True, Err(Overflow)) => "${id_str}|${mode_str}|OK"
									("F", Bool.True, Err(DivByZero)) => "${id_str}|${mode_str}|OK"
									("F", Bool.True, Err(OutOfBounds)) => "${id_str}|${mode_str}|OK"
									("F", Bool.True, other) => "${id_str}|${mode_str}|FAIL:failing_got_${Str.inspect(other)}"
									_ => "${id_str}|${mode_str}|FAIL:bad_mode"
								}
							}
						}
					}
				}
				_ => "0|?|FAIL:malformed_line"
			}
			Stdout.line!(res_line)?
		}
	}
	Ok({})
}

bool_json : Bool -> Str
bool_json = |b| if b {
	"true"
} else {
	"false"
}

u64_list_json : List(U64) -> Str
u64_list_json = |items| "[${Str.join_with(items.map(U64.to_str), ",")}]"

decl_json : Engine.Decl -> Str
decl_json = |d| match d.sort {
	Flag => "{\"sort\":\"flag\",\"width\":1}"
	Number(w) => "{\"sort\":\"bv\",\"width\":${w.to_str()}}"
}

json_str : Str -> Str
json_str = |s| {
	var $out = "\""
	for b in Str.to_utf8(s) {
		ch = if b == 34 {
			"\\\""
		} else if b == 92 {
			"\\\\"
		} else if b == 10 {
			"\\n"
		} else if b == 13 {
			"\\r"
		} else if b == 9 {
			"\\t"
		} else {
			Str.from_utf8_lossy([b])
		}
		$out = $out.concat(ch)
	}
	$out.concat("\"")
}
