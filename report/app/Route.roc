## Report routes live in the fragment alongside the local API token.
Route := [].{
	Page : [Suite, Modules, Sql, Bench(U64), Fuzz(U64), Model(U64), Solve(U64), Profile(U64), Mutants(U64), Unknown]
	Location : { page : Page, token : Str, query : List((Str, Str)) }

	parse : Str -> Route.Location
	parse = |url| {
		fragment = (url.split_first("#").map_ok(|parts| parts.after)) ?? ""
		parts = fragment.split_first("?") ?? { before: fragment, after: "" }
		query = parts.after.split_on("&").fold(
			[],
			|acc, item| match item.split_first("=") {
				Ok({ before, after }) => acc.append((before, after))
				Err(_) => acc
			},
		)
		page = match parts.before.split_on("/") {
			["", "suite"] => Suite
			["", "modules"] => Modules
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

	selection : Route.Location, Str -> Str
	selection = |loc, key| loc.query.find_first(|(k, _)| k == key).map_ok(|(_, value)| value) ?? ""

	path : Route.Page -> Str
	path = |page| match page {
		Suite => "/suite"
		Modules => "/modules"
		Sql => "/sql"
		Bench(id) => "/bench/${id.to_str()}"
		Fuzz(id) => "/fuzz/${id.to_str()}"
		Model(id) => "/model/${id.to_str()}"
		Solve(id) => "/solve/${id.to_str()}"
		Profile(id) => "/profile/${id.to_str()}"
		Mutants(id) => "/mutants/${id.to_str()}"
		Unknown => "/suite"
	}

	## The number of the target that a page is about, or 0.
	id_of : Route.Page -> U64
	id_of = |page| match page {
		Bench(id) | Fuzz(id) | Model(id) | Solve(id) | Profile(id) | Mutants(id) => id
		Suite | Modules | Sql | Unknown => 0
	}

	link : Route.Page, Str -> Str
	link = |page, token| "#${Route.path(page)}?token=${token}"

	profile_probe : U64, U64, Str -> Str
	profile_probe = |target_id, id, token| "${Route.link(Profile(target_id), token)}&probe=${id.to_str()}"

	probe_id : Route.Location -> U64
	probe_id = |loc| match loc.page {
		Profile(_) => U64.from_str(Route.selection(loc, "probe")) ?? 0
		_ => 0
	}

	## The address of what is on screen, so that a reload or a copied link
	## opens the same tab and the same item.
	address : Route.Location, List((Str, Str)) -> Str
	address = |loc, choices| {
		kept = if Route.probe_id(loc) == 0 {
			choices
		} else {
			choices.prepend(("probe", Route.probe_id(loc).to_str()))
		}
		shown = kept.drop_if(|(_, value)| value.is_empty() or !value.to_utf8().all(|b| (b >= '0' and b <= '9') or (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or b == '-' or b == '_'))
		"${Route.link(loc.page, loc.token)}${Str.join_with(shown.map(|(key, value)| "&${key}=${value}"), "")}"
	}

	expect {
		loc = Route.parse("#/profile/3?token=k&probe=9&tab=old")
		url = Route.address(loc, [("case", "4"), ("tab", "search"), ("diff_case", "")])
		url == "#/profile/3?token=k&probe=9&case=4&tab=search" and Route.selection(Route.parse(url), "tab") == "search"
	}

	## The state of the whole run and the list of its checks.
	run_api = "/api/suite"

	api : Route.Location -> Str
	api = |loc| match loc.page {
		Suite | Modules | Sql | Unknown => Route.run_api
		_ => {
			id = Route.probe_id(loc)
			path_ = "/api${Route.path(loc.page)}"
			if id == 0 {
				path_
			} else {
				"${path_}?probe=${id.to_str()}"
			}
		}
	}

	## The single-target report has no page in its address.
	is_suite : Str -> Bool
	is_suite = |url| {
		loc = Route.parse(url)
		fragment = (url.split_first("#").map_ok(|parts| parts.after)) ?? ""
		loc.page != Unknown or fragment.starts_with("/")
	}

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
	expect Route.parse(Route.link(Modules, "123")).page == Modules
	expect Route.api(Route.parse(Route.link(Modules, "123"))) == "/api/suite"
	expect Route.parse(Route.link(Mutants(7), "123")).page == Mutants(7)
	expect Route.target("model_mutants", 7) == Mutants(7)
	expect Route.target("fuzz_mutants", 8) == Mutants(8)
	expect Route.selection(Route.parse("#/bench/3?token=key&case=24&diff_case=1"), "case") == "24"
	expect Route.selection(Route.parse("#/bench/3?token=key"), "diff_case") == ""
	expect !Route.is_suite("http://localhost/#token=abc") and !Route.is_suite("http://localhost/")
	# A mistyped page is answered by this report, not by the single-target one.
	expect Route.is_suite("http://localhost/#/nowhere/3?token=abc")
}
