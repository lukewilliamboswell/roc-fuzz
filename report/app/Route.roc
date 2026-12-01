## Report routes live in the fragment alongside the local API token.
Route := [].{
	Page : [Suite, Sql, Bench(U64), Fuzz(U64), Model(U64), Solve(U64), Profile(U64), Mutants(U64), Unknown]
	Location : { page : Page, token : Str, query : List((Str, Str)) }

	parse : Str -> Route.Location
	parse = |url| {
		fragment = (url.split_first("#").map_ok(|parts| parts.after)) ?? ""
		parts = fragment.split_first("?") ?? { before: fragment, after: "" }
		query = parts.after.split_on("&").fold([], |acc, item| match item.split_first("=") {
			Ok({ before, after }) => acc.append((before, after))
			Err(_) => acc
		})
		page = match parts.before.split_on("/") {
			["", "suite"] => Suite
			["", "sql"] => Sql
			["", discipline, id_text] => {
				id = U64.from_str(id_text) ?? 0
				if id == 0 {
					Unknown
				} else {
					match discipline {
						"bench" => Bench(id)
						"fuzz" => Fuzz(id)
						"model" => Model(id)
						"solve" => Solve(id)
						"profile" => Profile(id)
						"mutants" => Mutants(id)
						_ => Unknown
					}
				}
			}
			_ => Unknown
		}
		token = query.find_first(|(key, _)| key == "token").map_ok(|(_, value)| value) ?? ""
		{ page, token, query }
	}

	path : Route.Page -> Str
	path = |page| match page {
		Suite => "/suite"
		Sql => "/sql"
		Bench(id) => "/bench/${id.to_str()}"
		Fuzz(id) => "/fuzz/${id.to_str()}"
		Model(id) => "/model/${id.to_str()}"
		Solve(id) => "/solve/${id.to_str()}"
		Profile(id) => "/profile/${id.to_str()}"
		Mutants(id) => "/mutants/${id.to_str()}"
		Unknown => "/suite"
	}

	link : Route.Page, Str -> Str
	link = |page, token| "#${Route.path(page)}?token=${token}"

	profile_probe : U64, U64, Str -> Str
	profile_probe = |target_id, id, token| "${Route.link(Profile(target_id), token)}&probe=${id.to_str()}"

	probe_id : Route.Location -> U64
	probe_id = |loc| match loc.page {
		Profile(_) => U64.from_str((loc.query.find_first(|(key, _)| key == "probe").map_ok(|(_, value)| value)) ?? "") ?? 0
		_ => 0
	}

	api : Route.Location -> Str
	api = |loc| match loc.page {
		Mutants(_) => "/api/suite"
		_ => {
			id = Route.probe_id(loc)
			path_ = "/api${Route.path(loc.page)}"
			if id == 0 { path_ } else { "${path_}?probe=${id.to_str()}" }
		}
	}

	is_suite : Str -> Bool
	is_suite = |url| Route.parse(url).page != Unknown

	target : Str, U64 -> Route.Page
	target = |kind, id| match kind {
		"bench_workload" => Bench(id)
		"bench_scenario" => Bench(id)
		"fuzz" => Fuzz(id)
		"model_explore" => Model(id)
		"solve" => Solve(id)
		"profile" => Profile(id)
		"model_mutants" => Mutants(id)
		"fuzz_mutants" => Mutants(id)
		_ => Unknown
	}

	expect Route.parse("http://localhost/#/bench/24?metric=ns&token=abc") == { page: Bench(24), token: "abc", query: [("metric", "ns"), ("token", "abc")] }
	expect Route.parse(Route.link(Model(42), "123")).page == Model(42)
	expect Route.parse(Route.link(Mutants(7), "123")).page == Mutants(7)
	expect Route.target("model_mutants", 7) == Mutants(7)
	expect Route.target("fuzz_mutants", 8) == Mutants(8)
	expect !Route.is_suite("http://localhost/#token=abc")
}
