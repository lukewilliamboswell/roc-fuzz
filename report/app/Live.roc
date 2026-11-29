import Scan
import Fmt

## The running target's side of the report (`TARGET bench --serve`,
## `TARGET profile --serve`): the access token the page was opened with,
## the bench runs the page asked for and how they went, and the size lists
## the probing buttons propose. Pure: the effect sites are in `ReportApp`.
Live := [].{

	## A bench run as the target reports it (`GET /api/bench/runs`).
	## `state` is `queued`, `running`, `done`, `failed` or `cancelled`.
	Run : {
		id : U64,
		workload : Str,
		sizes : List(U64),
		state : Str,
		message : Str,
		elapsed_ms : U64,
		case_index : U64,
		case_count : U64,
		case_label : Str,
		failed_cases : U64,
		log : Str,
	}

	empty_run : Live.Run
	empty_run = { id: 0, workload: "", sizes: [], state: "", message: "", elapsed_ms: 0, case_index: 0, case_count: 0, case_label: "", failed_cases: 0, log: "" }

	## The header that carries the token on every API call.
	token_header : Str
	token_header = "x-roc-star-token"

	## The access token from the page's URL: `/#token=HEX` (or `?token=`).
	token_of : Str -> Str
	token_of = |url| {
		after = match url.split_first("token=") {
			Ok({ after: a, .. }) => a
			Err(_) => ""
		}
		bytes = after.to_utf8()
		var $n = 0
		while $n < bytes.len() and Live.is_token_byte(bytes.get($n) ?? 0) {
			$n = $n + 1
		}
		Str.from_utf8_lossy(bytes.take_first($n))
	}

	is_token_byte : U8 -> Bool
	is_token_byte = |b| (b >= '0' and b <= '9') or (b >= 'a' and b <= 'f') or (b >= 'A' and b <= 'F')

	# ------------------------------------------------------------ runs

	run_field : Live.Run, Str, List(U8), U64 -> Try({ value : Live.Run, at : U64 }, Scan.Problem)
	run_field = |r, key, src, at|
		if Scan.is_null(src, at) {
			Scan.skip(src, at).map_ok(|end| { value: r, at: end })
		} else if key == "id" {
			Scan.uint(src, at).map_ok(|x| { value: { ..r, id: x.value }, at: x.at })
		} else if key == "workload" {
			Scan.str(src, at).map_ok(|x| { value: { ..r, workload: x.value }, at: x.at })
		} else if key == "sizes" {
			Scan.uints(src, at).map_ok(|x| { value: { ..r, sizes: x.value }, at: x.at })
		} else if key == "state" {
			Scan.str(src, at).map_ok(|x| { value: { ..r, state: x.value }, at: x.at })
		} else if key == "message" {
			Scan.str(src, at).map_ok(|x| { value: { ..r, message: x.value }, at: x.at })
		} else if key == "elapsed_ms" {
			Scan.uint(src, at).map_ok(|x| { value: { ..r, elapsed_ms: x.value }, at: x.at })
		} else if key == "case_index" {
			Scan.uint(src, at).map_ok(|x| { value: { ..r, case_index: x.value }, at: x.at })
		} else if key == "case_count" {
			Scan.uint(src, at).map_ok(|x| { value: { ..r, case_count: x.value }, at: x.at })
		} else if key == "case_label" {
			Scan.str(src, at).map_ok(|x| { value: { ..r, case_label: x.value }, at: x.at })
		} else if key == "failed_cases" {
			Scan.uint(src, at).map_ok(|x| { value: { ..r, failed_cases: x.value }, at: x.at })
		} else if key == "log" {
			Scan.str(src, at).map_ok(|x| { value: { ..r, log: x.value }, at: x.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: r, at: end })
		}

	## `{ "runs": [ {id, workload, sizes, state, ..}, .. ] }`, oldest first.
	decode_runs : Str -> Try(List(Live.Run), Str)
	decode_runs = |body| {
		top = |rs, key, src, at|
			if key == "runs" {
				Scan.array(src, at, rs, |xs, s, i| Scan.object(s, i, Live.empty_run, Live.run_field).map_ok(|x| { value: xs.append(x.value), at: x.at }))
			} else {
				Scan.skip(src, at).map_ok(|end| { value: rs, at: end })
			}
		match Scan.object(body.to_utf8(), 0, [], top) {
			Ok(r) => Ok(r.value)
			Err(Bad(at, why)) => Err("The runs answer is not valid JSON at byte ${at.to_str()}: ${why}.")
		}
	}

	newest_first : List(Live.Run) -> List(Live.Run)
	newest_first = |rs| rs.sort_with(|a, b| if (a.id > b.id) Before else if (a.id < b.id) After else Same)

	is_active : Live.Run -> Bool
	is_active = |r| r.state == "queued" or r.state == "running"

	any_active : List(Live.Run) -> Bool
	any_active = |rs| rs.any(Live.is_active)

	## The runs whose results the page has still to fetch.
	to_fetch : List(Live.Run), List(U64) -> List(U64)
	to_fetch = |rs, asked| rs.keep_if(|r| r.state == "done" and !asked.contains(r.id)).map(|r| r.id)

	sizes_words : List(U64) -> Str
	sizes_words = |sizes| if (sizes.is_empty()) "its declared sizes" else "sizes ${Live.sizes_text(sizes)}"

	## A run in one line, as the status bar shows it.
	run_text : Live.Run -> Str
	run_text = |r| {
		secs = Fmt.fixed(r.elapsed_ms.to_f64() / 1000, 1)
		what = "${r.workload} at ${Live.sizes_words(r.sizes)}"
		failed = if (r.failed_cases == 0) "" else "; ${r.failed_cases.to_str()} case${if (r.failed_cases == 1) "" else "s"} failed"
		if r.state == "queued" {
			"Waiting: ${what}."
		} else if r.state == "running" {
			at = if (r.case_count == 0) "starting" else "case ${(r.case_index + 1).min(r.case_count).to_str()} of ${r.case_count.to_str()}${if (r.case_label.is_empty()) "" else " (${r.case_label})"}"
			"Measuring ${what}: ${at}, ${secs} s${failed}."
		} else if r.state == "done" {
			"Measured ${what} in ${secs} s${failed}."
		} else if r.state == "cancelled" {
			"Cancelled ${what} after ${secs} s."
		} else {
			"Failed: ${what} after ${secs} s: ${r.message}"
		}
	}

	## How far a running run is, 0 to 100, for its bar.
	percent : Live.Run -> U64
	percent = |r|
		if r.state == "done" {
			100
		} else if r.case_count == 0 {
			0
		} else {
			(r.case_index.min(r.case_count) * 100) // r.case_count
		}

	# ------------------------------------------------------------ sizes

	## A size list from text: numbers separated by commas or spaces, with
	## `k` and `M` suffixes, sorted and without repeats.
	parse_sizes : Str -> Try(List(U64), Str)
	parse_sizes = |text| {
		words = text.replace_each(",", " ").split_on(" ").keep_if(|w| !w.is_empty())
		parsed = words.map(Live.parse_size)
		bad = parsed.keep_if(|p| p.is_err())
		if words.is_empty() {
			Err("Give at least one size.")
		} else if !bad.is_empty() {
			Err("Sizes are whole numbers such as 1000, 4k or 2M, separated by commas.")
		} else {
			sizes = parsed.keep_oks(|p| p)
			Ok(Live.tidy(sizes))
		}
	}

	parse_size : Str -> Try(U64, [Bad])
	parse_size = |w| {
		lower = w.replace_each("K", "k")
		(digits, scale) =
			if lower.ends_with("k") {
				(lower.drop_suffix("k"), 1000)
			} else if lower.ends_with("M") {
				(lower.drop_suffix("M"), 1000000)
			} else {
				(lower, 1)
			}
		match U64.from_str(digits) {
			Ok(n) if n > 0 => Ok(n * scale)
			_ => Err(Bad)
		}
	}

	## Sorted, without repeats.
	tidy : List(U64) -> List(U64)
	tidy = |sizes| sizes.sort_with(|a, b| if (a < b) Before else if (a > b) After else Same).fold([], |acc, n| if (acc.last() == Ok(n)) acc else acc.append(n))

	sizes_text : List(U64) -> Str
	sizes_text = |sizes| Str.join_with(sizes.map(|n| n.to_str()), ", ")

	largest : List(U64) -> U64
	largest = |sizes| sizes.fold(0, |m, n| if (n > m) n else m)

	## The sizes with one more, twice the largest.
	with_larger : List(U64) -> List(U64)
	with_larger = |sizes| Live.tidy(sizes.append(Live.largest(sizes) * 2))

	## Every size doubled: the same shape of sweep one step up.
	doubled : List(U64) -> List(U64)
	doubled = |sizes| sizes.map(|n| n * 2)

	## A JSON string literal.
	quote : Str -> Str
	quote = |s| "\"${s.replace_each("\\", "\\\\").replace_each("\"", "\\\"").replace_each("\n", "\\n")}\""

	## The body of `POST /api/bench/runs`: no sizes means the declared ones.
	run_body : Str, List(U64) -> Str
	run_body = |workload, sizes|
		if sizes.is_empty() {
			"{\"workload\":${Live.quote(workload)}}"
		} else {
			"{\"workload\":${Live.quote(workload)},\"sizes\":[${Live.sizes_text(sizes).replace_each(" ", "")}]}"
		}
}

expect Live.token_of("/#token=00ffAB12") == "00ffAB12"

expect Live.token_of("/?token=abc&x=1") == "abc"

expect Live.token_of("/index.html") == ""

expect Live.parse_sizes("8000, 250 1k,250") == Ok([250, 1000, 8000])

expect Live.parse_sizes("2M") == Ok([2000000])

expect Live.parse_sizes("ten").is_err() and Live.parse_sizes(" ").is_err() and Live.parse_sizes("0").is_err()

expect Live.with_larger([250, 1000]) == [250, 1000, 2000] and Live.doubled([250, 1000]) == [500, 2000]

expect Live.run_body("a \"b\"", [1, 2]) == "{\"workload\":\"a \\\"b\\\"\",\"sizes\":[1,2]}"

expect {
	runs = Live.decode_runs("{\"runs\":[{\"id\":3,\"workload\":\"w\",\"sizes\":[1,2],\"state\":\"running\",\"elapsed_ms\":1500,\"case_index\":1,\"case_count\":2,\"case_label\":\"2\",\"future\":{\"x\":1}}]}") ?? []
	r = runs.first() ?? Live.empty_run
	r.id == 3 and r.sizes == [1, 2] and Live.any_active(runs) and Live.run_text(r) == "Measuring w at sizes 1, 2: case 2 of 2 (2), 1.5 s." and Live.percent(r) == 50
}

expect Live.to_fetch([{ ..Live.empty_run, id: 1, state: "done" }, { ..Live.empty_run, id: 2, state: "failed" }, { ..Live.empty_run, id: 3, state: "done" }], [1]) == [3]
