import Profile
import Scan

## What the running target answers about itself (`GET /api/info`) and
## about one input (`GET /api/input`), and how the report holds those
## answers. Pure: the effect sites that ask are in `ReportApp`.
Detail := [].{

	Shown : { name : Str, size : U64, show : Str, hex : Str, metrics : List(Profile.Metric), note : Str }

	State : [Idle, Fetching(Str), Shown(Detail.Shown), Failed(Str, Str)]

	## What the running target says about itself (`GET /api/info`): `kind`
	## is `profile` or `bench`, the command it serves.
	Info : { target : Str, kind : Str, reprofile_seconds : F64 }

	## Whether a target is answering: a saved report (or a stopped target)
	## answers 503 or not at all, and the page then hides what needs it.
	Live : [Checking, Live(Detail.Info), Offline(Str)]

	## The name of the input the panel is about, or "".
	showing : Detail.State -> Str
	showing = |d| match d {
		Idle => ""
		Fetching(n) => n
		Shown(s) => s.name
		Failed(n, _) => n
	}

	shown_field : Detail.Shown, Str, List(U8), U64 -> Try({ value : Detail.Shown, at : U64 }, Scan.Problem)
	shown_field = |d, key, src, at|
		if key == "name" {
			Scan.str(src, at).map_ok(|r| { value: { ..d, name: r.value }, at: r.at })
		} else if key == "size" {
			Scan.uint(src, at).map_ok(|r| { value: { ..d, size: r.value }, at: r.at })
		} else if key == "show" {
			Scan.raw(src, at).map_ok(|r| { value: { ..d, show: r.value }, at: r.at })
		} else if key == "hex" {
			Scan.str(src, at).map_ok(|r| { value: { ..d, hex: r.value }, at: r.at })
		} else if key == "note" {
			Scan.str(src, at).map_ok(|r| { value: { ..d, note: r.value }, at: r.at })
		} else if key == "metrics" {
			Scan.object(src, at, [], |ms, k, s, i| Scan.num(s, i).map_ok(|r| { value: ms.append({ key: k, value: r.value }), at: r.at }))
			.map_ok(|r| { value: { ..d, metrics: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: d, at: end })
		}

	## `{ "name", "size", "show", "hex", "metrics": {..}, "note" }`.
	decode_input : Str -> Try(Detail.Shown, Str)
	decode_input = |body| match Scan.object(body.to_utf8(), 0, { name: "", size: 0, show: "", hex: "", metrics: [], note: "" }, Detail.shown_field) {
		Ok(r) => Ok(r.value)
		Err(Bad(at, why)) => Err("The input answer is not valid JSON at byte ${at.to_str()}: ${why}.")
	}

	## Hex bytes as rows of 16 with offsets: `0000  7b 22 61 …`.
	hex_rows : Str -> Str
	hex_rows = |hex| {
		bytes = hex.to_utf8()
		pairs = bytes.chunks_of(2).map(Str.from_utf8_lossy)
		rows = pairs.chunks_of(16).map_with_index(|row, i| "${Detail.offset(i * 16)}  ${Str.join_with(row, " ")}")
		Str.join_with(rows, "\n")
	}

	offset : U64 -> Str
	offset = |n| {
		h = Detail.hex_of(n)
		"${Str.repeat("0", if (h.to_utf8().len() < 4) 4 - h.to_utf8().len() else 0)}${h}"
	}

	hex_of : U64 -> Str
	hex_of = |n| {
		digits = "0123456789abcdef".to_utf8()
		var $v = n
		var $out = []
		while $v > 0 or $out.is_empty() {
			$out = $out.prepend(digits.get($v % 16) ?? '0')
			$v = $v // 16
		}
		Str.from_utf8_lossy($out)
	}

	info_field : Detail.Info, Str, List(U8), U64 -> Try({ value : Detail.Info, at : U64 }, Scan.Problem)
	info_field = |x, key, src, at|
		if key == "target" {
			Scan.str(src, at).map_ok(|r| { value: { ..x, target: r.value }, at: r.at })
		} else if key == "kind" {
			Scan.str(src, at).map_ok(|r| { value: { ..x, kind: r.value }, at: r.at })
		} else if key == "reprofile_seconds" {
			Scan.num(src, at).map_ok(|r| { value: { ..x, reprofile_seconds: r.value }, at: r.at })
		} else {
			Scan.skip(src, at).map_ok(|end| { value: x, at: end })
		}

	## `{ "live": true, "kind", "target", "reprofile_seconds", .. }`.
	decode_info : Str -> Try(Detail.Info, Str)
	decode_info = |body| match Scan.object(body.to_utf8(), 0, { target: "", kind: "profile", reprofile_seconds: 0 }, Detail.info_field) {
		Ok(r) => Ok(r.value)
		Err(Bad(at, why)) => Err("The target's info is not valid JSON at byte ${at.to_str()}: ${why}.")
	}

	is_live : Detail.Live -> Bool
	is_live = |l| match l {
		Live(_) => True
		_ => False
	}

	## A target serving `bench --serve` answers.
	is_bench : Detail.Live -> Bool
	is_bench = |l| match l {
		Live(i) => i.kind == "bench"
		_ => False
	}

	## A JSON string literal.
	quote : Str -> Str
	quote = |s| "\"${s.replace_each("\\", "\\\\").replace_each("\"", "\\\"").replace_each("\n", "\\n")}\""
}

expect Detail.hex_rows("7b2261") == "0000  7b 22 61"

expect Detail.hex_of(255) == "ff" and Detail.offset(16) == "0010"

expect {
	d = Detail.decode_input("{\"name\":\"corpus/x\",\"size\":3,\"show\":\"[1, 2]\",\"hex\":\"5b315d\",\"metrics\":{\"ns\":480,\"allocs\":2}}")
	match d {
		Ok(s) => s.name == "corpus/x" and s.show == "[1, 2]" and s.metrics.len() == 2
		Err(_) => False
	}
}

expect {
	i = Detail.decode_info("{\"live\":true,\"kind\":\"bench\",\"target\":\"queue\",\"reprofile_seconds\":1.5}")
	match i {
		Ok(x) => x.target == "queue" and Detail.is_bench(Live(x)) and !Detail.is_bench(Offline("x")) and Detail.is_live(Live(x))
		Err(_) => False
	}
}

expect Detail.quote("a\"b") == "\"a\\\"b\""
