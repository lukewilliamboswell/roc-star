import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Route
import Decode
import Fmt
import SuiteView
import CheckPage
import Outcome
import BenchSuiteView
import FuzzView
import ModelView
import MutantsView
import SolveView
import ProfileView
import SqlView
import ProbeView

SuiteApp := [].{

	## One answer of the server. `problem` says why `content` is older than the
	## last request. The answer for the run is one entry, and each check has its
	## own: the state of the run is never read out of the answer for a check.
	Entry : { path : Str, token : Str, revision : U64, content : Api.Load, problem : Str, version : U64 }

	## How the reader came to what is shown, which decides where the focus and
	## the scroll position go. `Stay` leaves the focus where it is. `Back` names
	## the element to focus, or nothing for the start of the view; the browser
	## scrolls. `ToRow` is a link to a list: it scrolls to that element too.
	## `ToCell` is Back to a table that scrolls in its own box, which the browser
	## leaves at the top.
	Move : [ToContent, Stay, Back(Str), ToRow(Str), ToCell(Str)]

	## What the window shows: the list with a target beside it, a target with all
	## the room there is, or one of the two where there is no room for both.
	Frame : [Split, Full, Narrow]

	Cells(st) : {
		location : Engine.Cell(st, Route.Location),
		cache : Engine.Cell(st, List(SuiteApp.Entry)),
		refresh : Engine.Cell(st, U64),
		panel : Engine.Cell(st, SuiteView.Panel),

		## The SQL draft and the last result, for as long as the report is open.
		sql : Engine.Cell(st, SqlView.State),
		active : Engine.Cell(st, Str),
		secondary : Engine.Cell(st, Str),
		focus : Engine.Cell(st, Str),
		moves : Engine.Cell(st, { serial : U64, how : SuiteApp.Move, frame : SuiteApp.Frame, to : Route.Location }),

		## The link that was just followed. The browser changes the address after
		## the click, and the view moves with it.
		followed : Engine.Cell(st, { to : Str, how : SuiteApp.Move }),

		## The address of a check that the pointer or the focus is on.
		ahead : Engine.Cell(st, Str),

		## Whether there is room for the list and a target beside each other, and
		## whether the reader gave the target all of it.
		wide : Engine.Cell(st, Bool),
		expanded : Engine.Cell(st, Bool),

		## The target that was shown last, for an address that names none.
		picked : Engine.Cell(st, U64),
		strip : Engine.Cell(st, SuiteView.Strip),
		leap : Engine.Cell(st, SuiteView.Leap),

		## The open detail tab and the open menu of the top bar.
		tab : Engine.Cell(st, Str),
		menu : Engine.Cell(st, Str),
		theme : Engine.Cell(st, Str),

		## The shell whose commands the reader wants. The browser keeps it.
		shell : Engine.Cell(st, Str),
	}

	lookup : List(SuiteApp.Entry), Str, Str -> Try(SuiteApp.Entry, [Missing])
	lookup = |cache, path, token| cache.find_first(|entry| entry.path == path and entry.token == token).map_err(|_| Missing)

	held : List(SuiteApp.Entry), Str, Str -> Api.Load
	held = |cache, path, token| SuiteApp.lookup(cache, path, token).map_ok(|entry| entry.content) ?? Waiting

	## Checks to keep. A large profile takes megabytes.
	kept_checks = 8

	## Keep the last good answer when a refresh fails and asking again can help.
	store : List(SuiteApp.Entry), SuiteApp.Entry -> List(SuiteApp.Entry)
	store = |cache, asked| {
		# The list reads each result many times: on its row, its mark, and in
		# every count of the filters.
		fresh = match asked.content {
			Loaded(data) if asked.path == Route.run_api => { ..asked, content: Loaded(Outcome.prepared(data)) }
			_ => asked
		}
		same = |e| e.path == fresh.path and e.token == fresh.token
		held_before = cache.find_first(same)
		before = held_before.map_ok(|e| e.content) ?? Waiting
		filled = match (fresh.content, before) {
			(Failed(why), Loaded(_)) => if Api.can_retry(why) {
				{ ..fresh, content: before, problem: why }
			} else {
				fresh
			}
			_ => fresh
		}
		number = held_before.map_ok(|e| e.version) ?? 0
		entry = {
			..filled,
			version: if number > 0 and filled.content == before {
				number
			} else {
				number + 1
			},
		}
		# An answer that is already there keeps its place: the first is the oldest.
		if cache.any(same) {
			cache.map(
				|e| if same(e) {
					entry
				} else {
					e
				},
			)
		} else {
			all = cache.append(entry)
			checks = all.keep_if(|e| e.path != Route.run_api)
			match checks.first() {
				Ok(oldest) => if checks.len() > SuiteApp.kept_checks {
					all.drop_if(|e| e.path == oldest.path and e.token == oldest.token)
				} else {
					all
				}
				Err(_) => all
			}
		}
	}

	## What to keep when the reader opens `location`. Nothing about a check is
	## kept while the suite runs, because it may have ended since. A failed
	## answer is asked for again. The check that opens becomes the newest.
	opened : List(SuiteApp.Entry), Route.Location -> List(SuiteApp.Entry)
	opened = |cache, location| {
		live = SuiteApp.running(SuiteApp.held(cache, Route.run_api, location.token))
		path = Route.api(location)
		usable = cache.keep_if(
			|e| match e.content {
				Loaded(_) => !live or e.path == Route.run_api
				_ => False
			},
		)
		usable.drop_if(|e| e.path == path).concat(usable.keep_if(|e| e.path == path))
	}

	expect {
		check = |n| { path: "/api/solve/${n.to_str()}", token: "k", revision: 0, content: Loaded([]), problem: "", version: 0 }
		run = |status| { path: Route.run_api, token: "k", revision: 0, content: Loaded([("run_meta", [[("status", status)]])]), problem: "", version: 0 }
		names = |cache| cache.map(|e| e.path)
		full = [run("ok")].concat([1.U64, 2, 3, 4, 5, 6, 7, 8].map(check))
		first = Route.parse("#/solve/1?token=k")
		# The check on screen is not the one that makes room for its neighbours.
		later = SuiteApp.store(SuiteApp.opened(full, first), check(9))
		names(later).contains("/api/solve/1") and !names(later).contains("/api/solve/2") and later.len() == 9
			and names(SuiteApp.opened([run("running"), check(1)], first)) == [Route.run_api]
	}

	Ask : { path : Str, token : Str, revision : U64, needed : Bool }

	## Everything to have at hand: what is shown, the state of the run, and
	## the checks the reader is likely to open next.
	asks : { loc : Route.Location, cache : List(SuiteApp.Entry), refresh : U64, ahead : Str, all : List(Decode.Row), shown : List(Decode.Row) } -> List(SuiteApp.Ask)
	asks = |v| {
		token = v.loc.token
		own = Route.api(v.loc)
		current = |path| {
			fresh = SuiteApp.lookup(v.cache, path, token).map_ok(|e| e.revision == v.refresh) ?? False
			{ path, token, revision: v.refresh, needed: !fresh }
		}
		shown = if own == Route.run_api {
			[current(own)]
		} else {
			[current(own), current(Route.run_api)]
		}
		# Loading ahead must not slow a suite that still runs, nor what is shown.
		ready = |path| match SuiteApp.held(v.cache, path, token) {
			Loaded(_) => True
			_ => False
		}
		run = SuiteApp.held(v.cache, Route.run_api, token)
		if SuiteApp.running(run) or !ready(own) {
			return shown
		}
		near = SuiteApp.neighbours(v.all, v.shown, Route.id_of(v.loc.page))
		likely = [near.next, near.previous].keep_if(|r| !r.is_empty()).map(|r| SuiteView.target_href(r, token)).append(v.ahead).drop_if(Str.is_empty)
		wanted = likely.fold(
			[],
			|paths, href| {
				path = Route.api(Route.parse(href))
				if path == own or path == Route.run_api or paths.contains(path) {
					paths
				} else {
					paths.append(path)
				}
			},
		)
		shown.concat(wanted.map(|path| { path, token, revision: v.refresh, needed: SuiteApp.lookup(v.cache, path, token).is_err() }))
	}

	expect {
		listed = [1.U64, 2, 3].map(|n| [("target_id", n.to_str()), ("kind", "solve"), ("name", "c")])
		run = |status| { path: Route.run_api, token: "k", revision: 0, content: Loaded([("run_meta", [[("status", status)]]), ("targets", listed)]), problem: "", version: 0 }
		own = { path: "/api/solve/2", token: "k", revision: 0, content: Loaded([]), problem: "", version: 0 }
		paths = |cache| SuiteApp.asks({ loc: Route.parse("#/solve/2?token=k"), cache, refresh: 0, ahead: "", all: listed, shown: listed }).map(|a| a.path)
		paths([]) == ["/api/solve/2", Route.run_api]
			and paths([run("ok"), own]) == ["/api/solve/2", Route.run_api, "/api/solve/3", "/api/solve/1"]
			and paths([run("running"), own]).len() == 2
	}

	## Go to `location`, and drop every choice that belongs to what was shown.
	clear : SuiteApp.Cells(st), Route.Location -> List(Engine.Write(st))
	clear = |cells, location| {
		id = Route.id_of(location.page)
		[
			cells.cache.update(|cache| SuiteApp.opened(cache, location)),
			cells.location.set(location),
			cells.active.set(Route.selection(location, "case")),
			cells.secondary.set(Route.selection(location, "diff_case")),
			cells.focus.set(""),
			cells.tab.set(Route.selection(location, "tab")),
			cells.menu.set(""),
			cells.ahead.set(""),
			cells.panel.update(|p| { ..p, asked: id }),
			cells.picked.update(
				|before| if id == 0 {
					before
				} else {
					id
				},
			),
		]
	}

	go : SuiteApp.Cells(st), Route.Location, SuiteApp.Move, SuiteApp.Frame -> List(Engine.Write(st))
	go = |cells, location, how, frame| SuiteApp.clear(cells, location).append(cells.moves.update(|m| { serial: m.serial + 1, how, frame, to: location }))

	## The room that a target needs beside the list. The style sheet uses the
	## same width.
	wide_query = "(min-width: 1000px)"

	is_full : Route.Location -> Bool
	is_full = |location| Route.selection(location, "view") == "full"

	Place : { loc : Route.Location, run : Decode.Slice, all : List(Decode.Row), shown : List(Decode.Row), panel : SuiteView.Panel, wide : Bool, picked : U64 }

	## The target on screen. Beside the list it is always one that the filters
	## leave: the one of the address, the last one, or the first. The address
	## keeps its target, so that it comes back with the filters. A target that a
	## link led to is shown whatever the filters say.
	place : SuiteApp.Place -> Route.Location
	place = |v| {
		page_of = |r| Route.target(Decode.text(r, "kind"), SuiteView.id_of(r))
		listed = |id| v.shown.find_first(|r| SuiteView.id_of(r) == id)
		at = |page| { page, token: v.loc.token, query: [] }
		id = Route.id_of(v.loc.page)
		if !v.wide or v.all.is_empty() or (id == 0 and v.loc.page != Suite) or (id != 0 and (v.panel.asked == id or listed(id).is_ok())) {
			return v.loc
		}
		first = [v.picked, SuiteView.first_choice(v.run, v.shown)].map(listed).find_first(|found| found.is_ok()) ?? Err(NotFound)
		match first {
			Ok(row) => at(page_of(row))
			Err(_) => at(Suite)
		}
	}

	expect {
		row = |id, status| [("target_id", id), ("kind", "solve"), ("status", status), ("trust_level", "full"), ("name", "c")]
		all = [row("1", "verified"), row("2", "finding"), row("3", "finding")]
		run = [("targets", all)]
		page = |url, panel, wide, picked| SuiteApp.place({ loc: Route.parse(url), run, all, shown: SuiteView.shown_rows(run, all, panel), panel, wide, picked }).page
		failed = { ..SuiteView.initial, outcome: "Failed" }
		page("#/suite?token=k", SuiteView.initial, True, 0) == Solve(2)
			and page("#/suite?token=k", SuiteView.initial, True, 3) == Solve(3)
			and page("#/suite?token=k", SuiteView.initial, False, 3) == Suite
			and page("#/solve/1?token=k", SuiteView.initial, True, 1) == Solve(1)
			and page("#/solve/1?token=k", failed, True, 1) == Solve(2)
			and page("#/solve/1?token=k", { ..failed, asked: 1 }, True, 1) == Solve(1)
			and page("#/solve/1?token=k", failed, False, 1) == Solve(1)
			and page("#/solve/1?token=k", { ..failed, query: "zzz" }, True, 1) == Suite
			and page("#/sql?token=k", failed, True, 1) == Sql
	}

	## Remember how a link was followed. The view must not change yet: the
	## browser reads the address of the link after this, and a link that
	## already belongs to the next check would lead one too far.
	follow : SuiteApp.Cells(st), Engine.Click, SuiteApp.Move -> List(Engine.Write(st))
	follow = |cells, click, how| match SuiteApp.destination(click) {
		Ok(to) => [cells.followed.set({ to, how })]
		Err(_) => []
	}

	## A row or a mark: beside the list the reader stays where they are. The
	## address may already be that of the target, when a filter chose it. Then
	## the browser has nothing to do, and the choice becomes the reader's.
	pick : SuiteApp.Cells(st), { split : Bool, now : Route.Location, at : Route.Location }, Engine.Click -> List(Engine.Write(st))
	pick = |cells, seen, click| {
		how = if seen.split {
			Stay
		} else {
			ToContent
		}
		own = match SuiteApp.destination(click) {
			Ok(to) => if seen.now.page != Suite and seen.now.page != seen.at.page and Route.parse(to).page == seen.at.page {
				[cells.location.set({ ..seen.at, query: [("token", seen.at.token)] }), cells.picked.set(Route.id_of(seen.at.page))]
			} else {
				[]
			}
			Err(_) => []
		}
		SuiteApp.follow(cells, click, how).concat(own)
	}

	## Where a click leads inside this report. Every other click is left to
	## the browser, such as one that opens a new tab.
	destination : Engine.Click -> Try(Str, [Elsewhere])
	destination = |click| match click.link {
		Link(link_) => if click.ctrl or click.meta or click.shift or click.alt or link_.download or !["", "_self"].contains(link_.target) or !link_.href.starts_with("#/") {
			Err(Elsewhere)
		} else {
			Ok(link_.href)
		}
		NoLink => Err(Elsewhere)
	}

	## The browser keeps the theme under this name.
	theme_key = "roc-star-theme"

	shell_key = "roc-star-shell"

	theme_of : Str -> Str
	theme_of = |saved| if ["light", "dark"].contains(saved) {
		saved
	} else {
		"system"
	}

	running : Api.Load -> Bool
	running = |content| match content {
		# A run whose process is gone adds nothing, whatever it recorded last.
		Loaded(data) => Decode.text(Decode.first(data, "run_meta"), "status") == "running" and Outcome.run_of(data) != Ended
		_ => False
	}

	## Where the focus goes when the reader comes back from the check `from` to
	## a list: the link of that check, or the count of the matches when a
	## filter or a change of the run took it out.
	return_to : Decode.Slice, SuiteView.Panel, SqlView.State, Route.Location, Route.Location -> Str
	return_to = |run, panel, sql, from, to| {
		id = Decode.text(SuiteApp.current_target(run, from), "target_id")
		rows = Decode.rows(run, "targets")
		if id.is_empty() {
			""
		} else match to.page {
			Suite => if SuiteView.shown_rows(run, rows, panel).any(|r| Decode.text(r, "target_id") == id) {
				SuiteView.row_ref(id)
			} else if SuiteView.is_filtered(panel) {
				SuiteView.count_ref
			} else {
				""
			}
			Modules => if SuiteView.module_names(rows).is_empty() {
				""
			} else {
				SuiteView.row_ref(id)
			}
			Sql => SqlView.return_ref(sql)
			_ => ""
		}
	}

	expect {
		rows = [("7", "count"), ("8", "other")].map(|(id, name)| [("target_id", id), ("kind", "solve"), ("name", name)])
		run = [("targets", rows)]
		(check, list) = (Route.parse("#/solve/7?token=k"), Route.parse("#/suite?token=k"))
		back = |query| SuiteApp.return_to(run, { ..SuiteView.initial, query }, SqlView.initial, check, list)
		back("") == SuiteView.row_ref("7") and back("count") == SuiteView.row_ref("7") and back("other") == SuiteView.count_ref
			and SuiteApp.return_to(run, SuiteView.initial, SqlView.initial, list, list).is_empty()
			and SuiteApp.return_to(run, SuiteView.initial, SqlView.initial, check, Route.parse("#/solve/8?token=k")).is_empty()
	}

	view : SuiteApp.Cells(st), Str -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st), ctx.outside_rows : () -> Engine.OutsideRows(ctx)]
	view = |cells, shortcut| {
		kept = |path_of| |loc, cache| SuiteApp.keep(cache, path_of(loc), loc.token)
		# Each value here is read in many places, and a signal alone is worked out
		# again for every reader. `derive` does it once, and only for a change.
		Engine.derive(
			cells.location.signal().map2(cells.cache.signal(), kept(|_| Route.run_api)),
			|whole| Engine.derive(
				cells.panel.signal().map(|s| { ..s, asked: 0 }),
				|filters| Engine.derive(
					whole.lift().map2(filters, SuiteApp.lists_of),
					|lists| Engine.derive(
						{ loc: cells.location.signal(), run: whole.lift().lift().map(|k| Api.contents(k.load)), lists, panel: cells.panel.signal(), wide: cells.wide.signal(), picked: cells.picked.signal() }.Engine.Signal.map(
							|v| SuiteApp.place({ loc: v.loc, run: v.run, all: v.lists.all, shown: v.lists.shown, panel: v.panel, wide: v.wide, picked: v.picked }),
						),
						|at| Engine.derive(
							at.map2(cells.cache.signal(), kept(Route.api)),
							|own| {
								run = whole.lift().lift().lift().lift()
								Engine.derive(
									{ at: at.lift(), own, run }.Engine.Signal.map(|v| SuiteApp.with_peers(v.own.load, Api.contents(v.run.load), v.at)),
									|here| SuiteApp.report(cells, shortcut, { run_answer: run.lift().map(|k| k.load), token: run.lift().map(|k| k.token), lists: lists.lift().lift().lift(), at: at.lift().lift(), answer: own.lift().map(|k| k.load), here }),
								)
							},
						),
					),
				),
			),
		)
	}

	## An answer and which one it is. Two of them are the same when nothing new
	## was stored, so nobody compares the rows of a large run to find that out.
	Kept := { path : Str, token : Str, version : U64, load : Api.Load }.{
		is_eq : SuiteApp.Kept, SuiteApp.Kept -> Bool
		is_eq = |a, b| a.version == b.version and a.path == b.path and a.token == b.token
	}

	keep : List(SuiteApp.Entry), Str, Str -> SuiteApp.Kept
	keep = |cache, path, token| match SuiteApp.lookup(cache, path, token) {
		Ok(e) => { path, token, version: e.version, load: e.content }
		Err(_) => { path, token, version: 0, load: Waiting }
	}

	Lists : { inventory : List(Decode.Row), all : List(Decode.Row), shown : List(Decode.Row) }

	## The target on screen with the others that its page can lead to.
	Shown : { row : Decode.Row, peers : List(Decode.Row) }

	with_peers : Api.Load, Decode.Slice, Route.Location -> SuiteApp.Shown
	with_peers = |own, run, at| {
		row = SuiteApp.current_target(SuiteApp.nearest(own, run), at)
		(id, name) = (Decode.text(row, "target_id"), Decode.text(row, "name"))
		linked = Decode.related_links(Api.contents(own)).map(|l| l.peer_target_id.to_str())
		peers = if row.is_empty() {
			[]
		} else {
			Decode.rows(run, "targets").keep_if(
				|r| {
					other = Decode.text(r, "target_id")
					other != id and (linked.contains(other) or Decode.text(r, "name") == name)
				},
			)
		}
		{ row, peers }
	}

	lists_of : SuiteApp.Kept, SuiteView.Panel -> SuiteApp.Lists
	lists_of = |whole, s| {
		run = Api.contents(whole.load)
		inventory = Decode.rows(run, "targets")
		all = SuiteView.in_order(run, inventory, s)
		{ inventory, all, shown: SuiteView.visible(run, all, s.filter, s.outcome, s.query) }
	}

	## The header is right before the target's own answer is there.
	nearest : Api.Load, Decode.Slice -> Decode.Slice
	nearest = |own, run| match own {
		Loaded(data) => data
		_ => run
	}

	Seen(ctx) : { run_answer : Signal(ctx, Api.Load), token : Signal(ctx, Str), lists : Signal(ctx, SuiteApp.Lists), at : Signal(ctx, Route.Location), answer : Signal(ctx, Api.Load), here : Signal(ctx, SuiteApp.Shown) }

	report : SuiteApp.Cells(st), Str, SuiteApp.Seen(ctx) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st), ctx.outside_rows : () -> Engine.OutsideRows(ctx)]
	report = |cells, shortcut, seen_by_all| {
		{ run_answer, token, lists, at, answer, .. } = seen_by_all
		here = seen_by_all.here.map(|s| s.row)
		peers = seen_by_all.here.map(|s| s.peers)
		location = cells.location.signal()
		cache = cells.cache.signal()
		panel = cells.panel.signal()
		wide = cells.wide.signal()
		run = run_answer.map(Api.contents)
		inventory = lists.map(|l| l.inventory)
		all = lists.map(|l| l.all)
		shown = lists.map(|l| l.shown)
		about = answer.map2(run, SuiteApp.nearest)
		mode = { loc: location, at, run: run_answer, all, wide, expanded: cells.expanded.signal() }.Engine.Signal.map(SuiteApp.mode_of)
		frame = mode.map(SuiteApp.frame_of)
		stale = at.map2(cache, |loc, stored| [Route.api(loc), Route.run_api].map(|p| SuiteApp.lookup(stored, p, loc.token).map_ok(|entry| entry.problem) ?? "").find_first(|why| !why.is_empty()) ?? "")
		wanted = { loc: at, cache, refresh: cells.refresh.signal(), ahead: cells.ahead.signal(), all, shown }.Engine.Signal.map(SuiteApp.asks)
		# Ask again only when the last answers are in, so that no tick cuts off a
		# slow one.
		due = { loc: at, cache, refresh: cells.refresh.signal() }.Engine.Signal.map(
			|v| SuiteApp.running(SuiteApp.held(v.cache, Route.run_api, v.loc.token))
				and [Route.api(v.loc), Route.run_api].all(|p| SuiteApp.lookup(v.cache, p, v.loc.token).map_ok(|e| e.revision == v.refresh) ?? False),
		)
		choices = { active: cells.active.signal(), secondary: cells.secondary.signal(), tab: cells.tab.signal(), full: mode.map(|m| m == "full") }.Engine.Signal.map(
			|v| [
				("case", v.active),
				("diff_case", v.secondary),
				("tab", v.tab),
				(
					"view",
					if v.full {
						"full"
					} else {
						""
					},
				),
			],
		)
		# The address names the target on screen once the reader chose something
		# in it.
		address = { loc: location, at, choices }.Engine.Signal.map(
			|v| if v.loc.page == Suite and v.choices.all(|(_, value)| value.is_empty()) {
				Route.address(v.loc, [])
			} else {
				Route.address(v.at, v.choices)
			},
		)
		title = { doc: about, run, target: here, loc: location, at }.Engine.Signal.map(
			|v| SuiteApp.title_of(
				v.doc,
				v.run,
				v.target,
				if v.loc.page == Suite {
					Suite
				} else {
					v.at.page
				},
			),
		)
		Html.div_attrs(
			[
				Engine.class("suite-report"),
				Engine.ref("suite-top"),
				Engine.attr_s("data-suite-theme", cells.theme.signal()),
				# Links change the address themselves, so that the browser keeps its
				# history and can open them in a new tab.
				Engine.on_click(Engine.handle(|click| SuiteApp.follow(cells, click, ToContent))),
			],
			[
				Engine.watch(
					Engine.const({}),
					|_| [Engine.media_changes(SuiteApp.wide_query)],
					Engine.react(
						|_, response| match response {
							Ok(matches) => [cells.wide.set(matches)]
							Err(_) => []
						},
					),
				),
				# The target of an address that names none stays the same while a run
				# goes on, also when another one fails first.
				Engine.watch(
					{ loc: location, at, panel }.Engine.Signal.map(
						|v| if v.loc.page == Suite and !SuiteView.is_filtered(v.panel) {
							Route.id_of(v.at.page)
						} else {
							0
						},
					),
					|_| [Engine.again({})],
					Engine.react(
						|id, _| if id == 0 {
							[]
						} else {
							[cells.picked.set(id)]
						},
					),
				),
				# A choice inside a target does not go on to the one that a filter puts
				# in its place.
				Engine.remount_on(
					location,
					|| Engine.watch_changes(at.map(|loc| loc.page), |_| [Engine.again({})], Engine.react(|_, _| [cells.active.set(""), cells.secondary.set(""), cells.focus.set(""), cells.tab.set("")])),
				),
				# An address that no link led to is Back, Forward or one the reader
				# typed.
				Engine.watch(
					Engine.const({}),
					|_| [Engine.popstate({})],
					Engine.react_by(
						{ now: location, at, link: cells.followed.signal(), run, panel, sql: cells.sql.signal(), frame }.Engine.Signal.map(|v| v),
						|seen, _, response| match response.map_ok(Route.parse) {
							Ok(to) => if to == seen.now {
								[]
							} else if Route.parse(seen.link.to) == to {
								SuiteApp.go(cells, to, seen.link.how, seen.frame).append(cells.followed.set({ to: "", how: Back("") }))
							} else {
								name = SuiteApp.return_to(seen.run, seen.panel, seen.sql, seen.at, to)
								how = if to.page == Sql and !name.is_empty() {
									ToCell(name)
								} else {
									Back(name)
								}
								SuiteApp.go(cells, to, how, seen.frame).append(cells.expanded.set(SuiteApp.is_full(to)))
							}
							Err(_) => []
						},
					),
				),
				Engine.watch(
					Engine.const({}),
					|_| [Engine.interval(2000)],
					Engine.react_by(
						due,
						|ready, _, _| if ready {
							[cells.refresh.update(|n| n + 1)]
						} else {
							[]
						},
					),
				),
				# A request belongs to its address, so opening a check that is on its
				# way does not ask for it twice.
				Html.div_attrs(
					[Engine.attr("hidden", "")],
					[
						Engine.each(
							wanted.map(|xs| Engine.Rows.distinct(xs, |a| "${a.token} ${a.path}")),
							|entry| Html.div(
								"",
								[
									Engine.keep_current(
										entry.item(),
										|a| if a.needed {
											[Api.get(a.token, a.path)]
										} else {
											[]
										},
										Engine.react(
											|a, result| {
												fresh = { path: a.path, token: a.token, revision: a.revision, content: Api.from(a.path, result), problem: "", version: 0 }
												[cells.cache.update(|xs| SuiteApp.store(xs, fresh))]
											},
										),
									),
								],
							),
						),
					],
				),
				# A choice replaces the address of its own check. Moving to another one
				# is left to the link, so that the browser keeps a history entry.
				Engine.remount_on(location.map(|loc| Route.path(loc.page)), || Engine.watch_changes(address, |url| [Engine.command(Engine.replace(url))], Engine.ignore({}))),
				Engine.watch_changes(cells.theme.signal(), |theme| [Engine.command(Engine.storage_set(Local, { key: SuiteApp.theme_key, value: theme }))], Engine.ignore({})),
				Engine.watch_changes(cells.shell.signal(), |shell| [Engine.command(Engine.storage_set(Local, { key: SuiteApp.shell_key, value: shell }))], Engine.ignore({})),
				Engine.watch(title, |text| [Engine.command(Engine.title(text))], Engine.ignore({})),
				SuiteApp.navigation(location, run, mode, cells),
				SuiteApp.main_area({ token, location, at, run_answer, run, inventory, all, shown, answer, about, here, peers, stale, mode, shortcut, cells }),
				# After the menus, which take the focus back when they close.
				Engine.watch_changes(cells.moves.signal(), SuiteApp.arrival, Engine.ignore({})),
				Engine.watch_changes(cells.leap.signal(), SuiteApp.landing, Engine.ignore({})),
				Engine.watch_changes(
					mode,
					|m| match m {
						"full" => [Engine.command(Engine.scroll_into_view("suite-pane", { block: Start, behavior: Instant }))]
						_ => []
					},
					Engine.ignore({}),
				),
			],
		)
	}

	## Where a jump between a row and its target leads. The first name is where
	## the focus stays while the evidence is on its way, or when the filters
	## leave the row out.
	landing : { serial : U64, to : [ToEvidence, ToList], id : U64 } -> List(Engine.Ask({}, error))
	landing = |leap| {
		focus = |name| Engine.command(FocusInPlace(name))
		scroll = |name| Engine.command(Engine.scroll_into_view(name, { behavior: Instant }))
		row = SuiteView.row_ref(leap.id.to_str())
		match leap.to {
			ToEvidence => [focus("suite-pane"), focus("check-evidence"), scroll("suite-pane-top")]
			ToList => [focus(SuiteView.count_ref), focus(row), scroll(row)]
		}
	}

	## Where the focus and the scroll position go after a move. Beside the list
	## only the target scrolls, and the list goes no further than its own row.
	arrival : { serial : U64, how : SuiteApp.Move, frame : SuiteApp.Frame, to : Route.Location } -> List(Engine.Ask({}, error))
	arrival = |move| {
		id = Route.id_of(move.to.page)
		row = SuiteView.row_ref(id.to_str())
		scroll = |name, props| Engine.command(Engine.scroll_into_view(name, props))
		content = if id == 0 {
			"suite-main"
		} else {
			"suite-pane"
		}
		top = scroll("suite-top", { block: Start, behavior: Instant })
		focus = |name| Engine.command(FocusInPlace(name))
		to_row = |name| [focus(name), scroll(name, { block: Center, behavior: Instant })]
		if id != 0 and move.frame == Split {
			beside = [scroll("suite-pane-top", { behavior: Instant }), scroll(row, { behavior: Instant })]
			match move.how {
				Stay => beside
				ToContent => beside.prepend(focus(content))
				ToRow(name) | ToCell(name) => to_row(name)
				Back(_) => beside.prepend(focus(row))
			}
		} else if id != 0 and move.frame == Full {
			start = [Engine.command(Engine.replace(Route.address(move.to, [("case", Route.selection(move.to, "case")), ("diff_case", Route.selection(move.to, "diff_case")), ("tab", Route.selection(move.to, "tab")), ("view", "full")]))), scroll("suite-pane", { block: Start, behavior: Instant })]
			match move.how {
				Stay => start
				_ => start.prepend(focus(content))
			}
		} else {
			match move.how {
				ToContent => [focus(content), top]
				Stay => [top]
				ToRow(name) => to_row(name)
				ToCell(name) => [focus(name), scroll(name, { block: Nearest, behavior: Instant })]
				# The browser puts the scroll position back.
				Back(name) => [
					focus(
						if name.is_empty() {
							content
						} else {
							name
						},
					),
				]
			}
		}
	}

	## "split" and "full" are for a wide window, "list" and "page" for a narrow
	## one. While the list is on its way a wide window keeps its room.
	mode_of : { loc : Route.Location, at : Route.Location, run : Api.Load, all : List(Decode.Row), wide : Bool, expanded : Bool } -> Str
	mode_of = |v| {
		coming = match v.run {
			Waiting => True
			_ => !v.all.is_empty()
		}
		one = Route.id_of(v.at.page) != 0
		match v.loc.page {
			Unknown => "unknown"
			Modules => "modules"
			Sql => "sql"
			_ => if v.wide and coming {
				if v.expanded and one {
					"full"
				} else {
					"split"
				}
			} else if Route.id_of(v.loc.page) != 0 {
				"page"
			} else {
				"list"
			}
		}
	}

	frame_of : Str -> SuiteApp.Frame
	frame_of = |mode| match mode {
		"split" => Split
		"full" => Full
		_ => Narrow
	}

	Area(ctx, st) : {
		# The token of the run's answer. Each row reads it, so it must not change
		# with the address.
		token : Signal(ctx, Str),
		location : Signal(ctx, Route.Location),
		at : Signal(ctx, Route.Location),
		run_answer : Signal(ctx, Api.Load),
		run : Signal(ctx, Decode.Slice),
		inventory : Signal(ctx, List(Decode.Row)),
		all : Signal(ctx, List(Decode.Row)),
		shown : Signal(ctx, List(Decode.Row)),
		answer : Signal(ctx, Api.Load),
		about : Signal(ctx, Decode.Slice),
		here : Signal(ctx, Decode.Row),
		peers : Signal(ctx, List(Decode.Row)),
		stale : Signal(ctx, Str),
		mode : Signal(ctx, Str),
		shortcut : Str,
		cells : SuiteApp.Cells(st),
	}

	loaded : Api.Load -> Bool
	loaded = |a| match a {
		Loaded(_) => True
		_ => False
	}

	missing_from : Api.Load, Str -> List(Str)
	missing_from = |a, name| match a {
		Loaded(data) => Decode.missing(data, SuiteApp.sections(name))
		_ => []
	}

	## Said only after a moment, and with the room of a full view.
	waiting : {} -> Elem(ctx)
	waiting = |{}| Html.div_attrs([Engine.class("suite-waiting"), Engine.test_id("suite-waiting")], [Engine.element("p", [Engine.class("muted"), Engine.attr("role", "status")], [Engine.text("Loading…")])])

	## Everything below the top bar.
	main_area : SuiteApp.Area(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st), ctx.outside_rows : () -> Engine.OutsideRows(ctx)]
	main_area = |p| {
		{ token, location, at, run_answer, run, inventory, shown, stale, mode, shortcut, cells, .. } = p
		is_in = |names| mode.map(|m| names.contains(m))
		front = mode.map2(
			run_answer,
			|m, a| if m == "unknown" {
				m
			} else match a {
				Waiting => "waiting"
				_ if m == "page" => "none"
				Loaded(_) if m == "full" => "none"
				Failed(_) => "error"
				Loaded(_) => if m == "list" or m == "split" {
					"none"
				} else {
					m
				}
			},
		)
		# The headline, the filters and the strip stand above a target. Shown
		# before them, it would be pushed down when they come.
		framed = run_answer.map(
			|a| match a {
				Waiting => False
				_ => True
			},
		)
		listing = mode.map2(run_answer, |m, a| (m == "list" or m == "split") and SuiteApp.loaded(a))
		over = mode.map2(run_answer, |m, a| ["list", "split", "full"].contains(m) and SuiteApp.loaded(a))
		current = at.map(|loc| Route.id_of(loc.page))
		picking = { split: mode.map(|m| m == "split"), now: location, at }.Engine.Signal.map(|v| v)
		Engine.element(
			"main",
			[
				Engine.class_s(mode.map(|m| "suite-main in-${m}")),
				Engine.ref("suite-main"),
				Engine.test_id("suite-main"),
				Engine.attr("tabindex", "-1"),
				Engine.attr_s("aria-busy", front.map(|s| SuiteView.pressed(s == "waiting"))),
			],
			[
				Html.div(
					"suite-document",
					[
						Engine.when(
							stale.map(|why| !why.is_empty()),
							|| Html.div_attrs(
								[Engine.class("banner warn"), Engine.attr("role", "status"), Engine.test_id("suite-stale")],
								[
									Html.p_s(stale.map(|why| "The report could not be refreshed, so this is the last answer. ${Outcome.stop(why)}"), []),
									Html.button("Try again", [Engine.test_id("suite-stale-retry")], Engine.handle(|_| [cells.refresh.update(|n| n + 1)])),
								],
							),
							|| Engine.text(""),
						),
						SuiteApp.not_sent(
							run_answer.map2(
								mode,
								|a, m| if m == "page" {
									[]
								} else {
									SuiteApp.missing_from(a, "overview")
								},
							),
						),
						Engine.when(over, || SuiteView.summary(run, inventory, cells.panel.state()), || Engine.text("")),
						Engine.when(over.map2(inventory, |yes, rows| yes and rows.len() > 1), || SuiteView.tools(run, inventory, cells.panel.state()), || Engine.text("")),
						Engine.when(is_in(["list", "split", "full", "page"]).map2(inventory, |yes, rows| yes and rows.len() > 1), || SuiteView.strip(run, inventory, shown, current, token, mode.map(|m| m == "split"), cells.leap, cells.strip, cells.ahead, picking, |seen, click| SuiteApp.pick(cells, seen, click)), || Engine.text("")),
						Engine.switch(
							front,
							["none", "waiting", "error", "unknown", "modules", "sql"],
							|name| match name {
								"waiting" => SuiteApp.waiting({})
								"error" => SuiteApp.refused(run_answer, token, "This report could not be shown", mode.map(|m| m == "sql"), shortcut, cells)
								"unknown" => SuiteApp.problem(Engine.const("There is no such view"), Engine.const("The address does not name a view of this report."), token, Engine.const(False), cells)
								"modules" => Html.div("suite-checks", [SuiteView.matrix(run, inventory, token), SuiteView.experimental({})])
								"sql" => Html.div("", [Engine.element("h1", [], [Engine.text("Query with SQL")]), SqlView.view(token, shortcut, run, cells.sql.state())])
								_ => Engine.text("")
							},
						),
						Html.div(
							"suite-layout",
							[
								Engine.when(listing, || SuiteView.ledger(run, inventory, shown, current, token, cells.panel.state(), cells.leap, cells.ahead, picking, |seen, click| SuiteApp.pick(cells, seen, click)), || Engine.text("")),
								Engine.when({ in_mode: is_in(["page", "split", "full"]), current, framed }.Engine.Signal.map(|v| v.in_mode and v.current != 0 and v.framed), || SuiteApp.pane(p), || Engine.text("")),
							],
						),
						Engine.when(listing, || SuiteView.about(run, inventory, token), || Engine.text("")),
					],
				),
				# One key takes away one thing: first the name above the page, then
				# the full view.
				Engine.when(
					mode.map2(cells.strip.signal(), |m, s| m == "full" or s.tip != 0),
					|| Engine.element(
						"div",
						[
							Engine.attr("hidden", ""),
							Engine.on_document_key(
								{ keymap: Engine.const(Engine.Keymap.prevent([Engine.Chord.plain("Escape")])) },
								Engine.handle_by(cells.strip.signal(), |s, _| if (s.tip != 0) [cells.strip.set({ ..s, tip: 0 })] else [cells.expanded.set(False)]),
							),
						],
						[],
					),
					|| Engine.text(""),
				),
			],
		)
	}

	## One target: its own page, or the pane beside the list. The header stays
	## through every target, and the evidence stays through targets of one kind.
	pane : SuiteApp.Area(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pane = |p| {
		{ at, answer, about, here, mode, shortcut, cells, .. } = p
		token = at.map(|loc| loc.token)
		path = at.map(Route.api)
		kind = at.map(|loc| SuiteApp.view_of(loc.page))
		shown = kind.map2(
			answer,
			|name, a| match a {
				Waiting => "waiting"
				Failed(_) => "error"
				Loaded(_) => name
			},
		)
		document = answer.map2(
			p.peers,
			|a, others| match a {
				Loaded(data) => data.append(("peers", others))
				_ => []
			},
		)
		beside = mode.map(|m| m == "split")
		Engine.element(
			"section",
			[
				Engine.class("suite-pane"),
				Engine.ref("suite-pane"),
				Engine.test_id("suite-pane"),
				Engine.attr("aria-label", "Selected target"),
				Engine.attr("tabindex", "-1"),
				Engine.attr_s("aria-busy", shown.map(|s| SuiteView.pressed(s == "waiting"))),
			],
			[
				SuiteApp.pane_bar(p),
				SuiteApp.not_sent(answer.map2(kind, SuiteApp.missing_from)),
				Engine.when(here.map2(shown, |r, s| !r.is_empty() and s != "error"), || CheckPage.header(about, here, beside), || Engine.text("")),
				Engine.switch(
					shown,
					["waiting", "error", "bench", "fuzz", "model", "solve", "profile", "mutants"],
					|name| {
						kept = { tab: cells.tab, shell: cells.shell, ahead: cells.ahead }
						match name {
							"waiting" => SuiteApp.waiting({})
							"error" => SuiteApp.refused(answer, token, "This target could not be shown", Engine.const(False), shortcut, cells)
							"bench" => BenchSuiteView.view(
								document,
								path,
								token,
								cells.active,
								cells.secondary,
								cells.focus,
								cells.sql,
								kept,
								ProbeView.bench(token, here.map(|r| Decode.uint(r, "target_id")), here.map(|r| Decode.text(r, "kind") == "bench_scenario"), |_| [cells.refresh.update(|n| n + 1)]),
							)
							"fuzz" => FuzzView.view(document, token, cells.active, cells.secondary, kept)
							"model" => ModelView.view(document, token, cells.active, kept)
							"solve" => SolveView.view(document, token, cells.active, cells.secondary, kept)
							"mutants" => MutantsView.view(document, token, cells.active, kept)
							_ => ProfileView.view(document, token, at.map(Route.probe_id), cells.active, cells.secondary, cells.focus, kept)
						}
					},
				),
			],
		)
	}

	## The way back, the number of the target, and the arrows.
	pane_bar : SuiteApp.Area(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pane_bar = |p| {
		{ location, at, run, all, shown, here, mode, cells, .. } = p
		token = at.map(|loc| loc.token)
		Html.div_attrs(
			[Engine.class("suite-pane-bar"), Engine.ref("suite-pane-top")],
			[
				Engine.when(
					mode.map(|m| m == "page"),
					|| Engine.element(
						"a",
						[
							Engine.class("suite-button"),
							Engine.test_id("suite-back"),
							Engine.attr_s("href", token.map(|key| Route.link(Suite, key))),
							Engine.on_click(
								Engine.handle_by(
									{ run, now: location, panel: cells.panel.signal(), sql: cells.sql.signal() }.Engine.Signal.map(|v| v),
									|seen, click| match SuiteApp.destination(click) {
										# Its address is always the same.
										Ok(href) => {
											to = Route.parse(href)
											row = SuiteApp.return_to(seen.run, seen.panel, seen.sql, seen.now, to)
											how = if row.is_empty() {
												ToContent
											} else {
												ToRow(row)
											}
											SuiteApp.go(cells, to, how, Narrow)
										}
										Err(_) => []
									},
								),
							),
						],
						[Engine.text("← Targets")],
					),
					|| Engine.text(""),
				),
				Html.span_s(
					here.map(
						|r| if r.is_empty() {
							""
						} else {
							Outcome.numbered(r)
						},
					),
					[Engine.class("suite-pane-number"), Engine.test_id("suite-target-number")],
				),
				Engine.when(
					mode.map(|m| m != "page"),
					|| Engine.element(
						"button",
						[Engine.attr("type", "button"), Engine.test_id("suite-expand"), Engine.on_click(Engine.handle(|_| [cells.expanded.update(|open| !open)]))],
						[
							Engine.text_s(
								mode.map(
									|m| if m == "full" {
										"Show list"
									} else {
										"Expand"
									},
								),
							),
						],
					),
					|| Engine.text(""),
				),
				SuiteApp.pager({ all, shown, current: at.map(|loc| Route.id_of(loc.page)), run, token, cells }),
				Engine.when(mode.map(|m| m == "split"), || SuiteView.leap_button(at.map(|loc| Route.id_of(loc.page)), cells.leap, ToList), || Engine.text("")),
			],
		)
	}

	view_of : Route.Page -> Str
	view_of = |page| match page {
		Suite | Modules | Sql => "overview"
		Bench(_) => "bench"
		Fuzz(_) => "fuzz"
		Model(_) => "model"
		Solve(_) => "solve"
		Profile(_) => "profile"
		Mutants(_) => "mutants"
		Unknown => "unknown"
	}

	is_check : Route.Page -> Bool
	is_check = |page| !["overview", "unknown"].contains(SuiteApp.view_of(page))

	## What an answer that did not come leaves on screen.
	refused : Signal(ctx, Api.Load), Signal(ctx, Str), Str, Signal(ctx, Bool), Str, SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	refused = |answer, token, heading, querying, shortcut, cells| {
		why = answer.map(
			|a| match a {
				Failed(text) => text
				_ => ""
			},
		)
		Html.div(
			"",
			[
				SuiteApp.problem(Engine.const(heading), why, token, why.map(Api.can_retry), cells),
				# A query may still work when the overview is too large to send.
				Engine.when(why.map2(querying, |text, sql| sql and Api.can_retry(text)), || SqlView.view(token, shortcut, Engine.const([]), cells.sql.state()), || Engine.text("")),
			],
		)
	}

	## The check the location names, from its own answer or from the list of
	## the whole run.
	current_target : Decode.Slice, Route.Location -> Decode.Row
	current_target = |doc, loc| {
		names = |r| Route.target(Decode.text(r, "kind"), Decode.uint(r, "target_id")) == loc.page
		first = Decode.first(doc, "target")
		if !SuiteApp.is_check(loc.page) {
			[]
		} else if !first.is_empty() {
			first
		} else {
			Decode.rows(doc, "targets").find_first(names) ?? []
		}
	}

	title_of : Decode.Slice, Decode.Slice, Decode.Row, Route.Page -> Str
	title_of = |doc, run, row, page| {
		name = Decode.text(row, "name")
		rows = Decode.rows(doc, "targets")
		file = [run, doc].map(|d| Decode.text(Decode.first(d, "report_file"), "name")).find_first(|text| !text.is_empty()) ?? ""
		subject = match page {
			Suite | Modules | Sql => if rows.is_empty() {
				""
			} else {
				SuiteView.short_headline(doc, rows)
			}
			_ => if name.is_empty() {
				""
			} else {
				"${name}: ${Outcome.target(doc, row).badge.with_ascii_lowercased()}"
			}
		}
		Str.join_with([subject, file, "roc-star"].drop_if(Str.is_empty), " · ")
	}

	## The sections each view reads. All of them must be in the answer.
	sections : Str -> List(Str)
	sections = |kind| {
		overview = ["run_meta", "targets", "assurance", "notes", "evidence_links"]
		check = |more| ["run_meta", "target", "notes", "assurance", "related_links", "commands"].concat(more)
		match kind {
			"overview" => overview
			"mutants" => check(["mutants"])
			"model" => check(["run", "rules", "traces", "frontier", "events", "edges", "claims"])
			"fuzz" => check(["progress", "examples", "regions", "goals", "trace_events", "trace_rules", "findings", "frontier"])
			"solve" => check(["claims", "variables", "blast_ops", "eval_nodes"])
			"bench" => ["run_meta", "target", "notes", "related_links", "commands", "cases", "metrics", "growth", "functions", "frames", "sources"]
			"profile" => ["run_meta", "target", "notes", "related_links", "commands", "inputs", "weights", "lines", "functions", "stacks", "frames", "sources"]
			_ => ["run_meta", "target", "notes", "commands"]
		}
	}

	not_sent : Signal(ctx, List(Str)) -> Elem(ctx)
	not_sent = |keys| Engine.when(
		keys.map(|ks| !ks.is_empty()),
		|| Html.p_s(
			keys.map(|ks| "Something is missing here. The report server did not send: ${Str.join_with(ks, ", ")}. Open the recording with the version of roc-star that made it, or a newer one."),
			[Engine.class("banner error"), Engine.attr("role", "alert"), Engine.test_id("suite-not-sent")],
		),
		|| Engine.text(""),
	)

	problem : Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Bool), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	problem = |heading, why, token, retry, cells| Html.div(
		"suite-problem",
		[
			Engine.element("h1", [Engine.test_id("suite-problem")], [Engine.text_s(heading)]),
			Html.p_s(why, [Engine.attr("role", "alert"), Engine.test_id("suite-problem-reason")]),
			Html.div(
				"toolbar",
				[
					Engine.when(retry, || Html.button("Try again", [Engine.test_id("suite-retry")], Engine.handle(|_| [cells.refresh.update(|n| n + 1)])), || Engine.text("")),
					Engine.when(token.map(|t| !t.is_empty()), || Engine.element("a", [Engine.attr_s("href", token.map(|t| Route.link(Suite, t)))], [Engine.text("All targets")]), || Engine.text("")),
				],
			),
		],
	)

	## A menu of the top bar. Escape or a click elsewhere closes it.
	menu : Str, Str, Signal(ctx, Str), SuiteApp.Cells(st), (() -> List(Elem(ctx))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	menu = |id, class, label, cells, body| {
		open = cells.menu.signal().map(|name| name == id)
		escape = Engine.Chord.plain("Escape")
		Html.div_attrs(
			[
				Engine.class_s(
					open.map(
						|o| "suite-nav-menu ${class}${
							if o {
								" open"
							} else {
								""
							}
						}",
					),
				),
				# A closed menu leaves Escape to the page.
				Engine.on_key(
					{
						keymap: open.map(
							|o| Engine.Keymap.prevent(
								if o {
									[escape]
								} else {
									[]
								},
							),
						),
					},
					Engine.handle(|_| [cells.menu.set("")]),
				),
			],
			[
				Engine.watch_changes(
					open,
					|o| if o {
						[]
					} else {
						[Engine.command(Focus("menu-${id}"))]
					},
					Engine.ignore({}),
				),
				Engine.element(
					"button",
					[
						Engine.class("suite-nav-button"),
						Engine.attr("type", "button"),
						Engine.ref("menu-${id}"),
						Engine.test_id("menu-${id}"),
						Engine.attr_s(
							"aria-expanded",
							open.map(
								|o| if o {
									"true"
								} else {
									"false"
								},
							),
						),
						Engine.on_click(
							Engine.handle_by(
								open,
								|o, _| [
									cells.menu.set(
										if o {
											""
										} else {
											id
										},
									),
								],
							),
						),
					],
					[Engine.text_s(label)],
				),
				Engine.when(
					open,
					|| Html.div(
						"",
						[
							Engine.element("div", [Engine.class("suite-nav-backdrop"), Engine.attr("aria-hidden", "true"), Engine.test_id("menu-backdrop"), Engine.on_click(Engine.handle(|_| [cells.menu.set("")]))], []),
							Html.div("suite-nav-popover ${class}-card", body()),
						],
					),
					|| Engine.text(""),
				),
			],
		)
	}

	## The targets before and after one in the list. A target that the filters
	## leave out still has a place in the order.
	neighbours : List(Decode.Row), List(Decode.Row), U64 -> { previous : Decode.Row, next : Decode.Row }
	neighbours = |all, shown, id| {
		ids = shown.map(SuiteView.id_of)
		listed = |rows| rows.keep_if(|r| ids.contains(SuiteView.id_of(r)))
		match all.find_first_index(|r| SuiteView.id_of(r) == id) {
			Err(_) => { previous: [], next: [] }
			Ok(i) => { previous: listed(all.take_first(i)).last() ?? [], next: listed(all.drop_first(i + 1)).first() ?? [] }
		}
	}

	expect {
		rows : List(U64) -> List(Decode.Row)
		rows = |ids| ids.map(|n| [("target_id", n.to_str())])
		near = |shown, id| {
			found = SuiteApp.neighbours(rows([2, 5, 1, 3]), rows(shown), id)
			(SuiteView.id_of(found.previous), SuiteView.id_of(found.next))
		}
		near([2, 5, 1, 3], 5) == (2, 1) and near([2, 3], 5) == (2, 3) and near([2, 5, 1, 3], 2) == (0, 5) and near([], 5) == (0, 0) and near([2], 9) == (0, 0)
	}

	Pager(ctx, st) : { all : Signal(ctx, List(Decode.Row)), shown : Signal(ctx, List(Decode.Row)), current : Signal(ctx, U64), run : Signal(ctx, Decode.Slice), token : Signal(ctx, Str), cells : SuiteApp.Cells(st) }

	## Previous and Next follow the list as it is on screen.
	pager : SuiteApp.Pager(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pager = |p| {
		near = { all: p.all, shown: p.shown, current: p.current }.Engine.Signal.map(
			|v| {
				{ previous, next } = SuiteApp.neighbours(v.all, v.shown, v.current)
				{
					previous,
					next,
					before: !SuiteApp.neighbours(v.all, v.shown, SuiteView.id_of(previous)).previous.is_empty(),
					after: !SuiteApp.neighbours(v.all, v.shown, SuiteView.id_of(next)).next.is_empty(),
				}
			},
		)
		Engine.derive(
			near,
			|n| Html.div(
				"suite-pager",
				[
					SuiteApp.step_link({ id: "previous", symbol: "←", label: "Previous", row: n.map(|x| x.previous), beyond: n.map(|x| x.before), run: p.run.lift(), token: p.token.lift(), cells: p.cells }),
					SuiteApp.step_link({ id: "next", symbol: "→", label: "Next", row: n.map(|x| x.next), beyond: n.map(|x| x.after), run: p.run.lift(), token: p.token.lift(), cells: p.cells }),
				],
			),
		)
	}

	## An arrow of the pager. It is the same element for every target, so the
	## focus stays on it and Enter goes on from target to target. At the end of
	## the list it leads nowhere.
	step_link : { id : Str, symbol : Str, label : Str, row : Signal(ctx, Decode.Row), beyond : Signal(ctx, Bool), run : Signal(ctx, Decode.Slice), token : Signal(ctx, Str), cells : SuiteApp.Cells(st) } -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	step_link = |p| {
		present = |text| p.row.map2(
			text,
			|r, value| if r.is_empty() {
				Absent
			} else {
				Present(value)
			},
		)
		title = p.run.map2(p.row, |doc, r| "${p.label} target: ${SuiteView.mark_label(doc, r)}")
		Engine.element(
			"a",
			[
				Engine.class("suite-button"),
				Engine.test_id("pager-${p.id}"),
				Engine.attr_presence("href", present(p.row.map2(p.token, SuiteView.target_href))),
				Engine.attr_presence("title", present(title)),
				Engine.attr_s(
					"aria-label",
					p.row.map2(
						title,
						|r, text| if r.is_empty() {
							"No ${p.label.with_ascii_lowercased()} target"
						} else {
							text
						},
					),
				),
				# At an end it stays in its place, as a link that leads nowhere.
				Engine.attr("role", "link"),
				Engine.attr_presence(
					"aria-disabled",
					p.row.map(
						|r| if r.is_empty() {
							Present("true")
						} else {
							Absent
						},
					),
				),
				Engine.on_click(
					Engine.handle_by(
						p.beyond,
						|more, click| SuiteApp.follow(
							p.cells,
							click,
							if more {
								Stay
							} else {
								ToContent
							},
						),
					),
				),
			],
			[Engine.text(p.symbol)],
		)
	}

	## The folded star. Its colours follow the theme.
	star = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 -3 102 102\" aria-hidden=\"true\"><path fill=\"var(--fold-mid)\" d=\"M51 0 66 35H102L74 60 83 96 51 76 19 96 28 60 0 35H37.58Z\"/><path fill=\"var(--fold-turn)\" d=\"M51 0 66 35 28 60Z M51 76 74 60 83 96Z\"/><path fill=\"var(--fold-light)\" d=\"M51 0 52 44.21 28 60Z\"/><path fill=\"var(--fold-back)\" d=\"M19 96 28 60 51 76Z\"/><path fill=\"var(--fold-face)\" d=\"M28 60 66 35 51 76Z\"/></svg>"

	## The top bar is there from the first moment and is never built again.
	navigation : Signal(ctx, Route.Location), Signal(ctx, Decode.Slice), Signal(ctx, Str), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	navigation = |location, run, mode, cells| {
		token = location.map(|loc| loc.token)
		meta = run.map(|doc| Decode.first(doc, "run_meta"))
		view_link = |page, label| {
			own = mode.map(
				|m| match page {
					Modules => m == "modules"
					Sql => m == "sql"
					_ => ["list", "page", "split", "full"].contains(m)
				},
			)
			Engine.element(
				"a",
				[
					Engine.class("suite-view-link"),
					Engine.attr_s("href", token.map(|key| Route.link(page, key))),
					Engine.attr_presence(
						"aria-current",
						own.map(
							|yes| if yes {
								Present("page")
							} else {
								Absent
							},
						),
					),
					Engine.on_click(
						Engine.handle(
							|click| match SuiteApp.destination(click) {
								Ok(href) => SuiteApp.clear(cells, Route.parse(href))
								Err(_) => []
							},
						),
					),
				],
				[Engine.text(label)],
			)
		}
		Engine.element(
			"header",
			[Engine.class_s(mode.map(|m| "suite-navigation in-${m}"))],
			[
				Html.div(
					"suite-identity",
					[
						Html.div("suite-brand", [Html.unsafe_html("span", [Engine.class("suite-star")], Engine.const(SuiteApp.star)), Engine.text("roc-star")]),
						Html.span_s(
							run.map(
								|doc| {
									name = Decode.text(Decode.first(doc, "report_file"), "name")
									if name.is_empty() {
										"Suite report"
									} else {
										name
									}
								},
							),
							[Engine.class("mono suite-recording"), Engine.test_id("suite-recording")],
						),
						Html.span_s(meta.map(|r| SuiteView.stamp(Decode.text(r, "started_at_utc"))), [Engine.class("suite-recorded")]),
					],
				),
				Engine.element(
					"nav",
					[Engine.class("suite-views"), Engine.attr("aria-label", "Report views")],
					[
						view_link(Suite, "Targets"),
						view_link(Modules, "By module"),
						view_link(Sql, "Query with SQL"),
						Engine.when(
							meta.map(|r| !r.is_empty()),
							|| SuiteApp.menu(
								"machine",
								"suite-environment",
								Engine.const("Run details"),
								cells,
								|| [
									Html.h2("Run details", ""),
									CheckPage.facts(run.map(SuiteApp.run_rows)),
									Html.p_s(meta.map(SuiteView.measurement), [Engine.test_id("suite-measurement")]),
									Engine.when(meta.map(|r| Decode.text(r, "instrumented") == "1"), || Html.p("Fuzzing instrumentation was on. Times and CPU figures are higher than normal.", "banner warn"), || Engine.text("")),
									Engine.each(run.map(|doc| Engine.Rows.distinct(Decode.rows(doc, "notes").keep_if(|note| Decode.text(note, "target_id").is_empty()), |note| Decode.text(note, "note_id"))), |note| Html.p_s(note.field(|n| Decode.text(n, "message")), [])),
								],
							),
							|| Engine.text(""),
						),
					],
				),
				Engine.element(
					"label",
					[Engine.class("suite-theme")],
					[
						Engine.element("span", [Engine.attr("aria-hidden", "true")], [Engine.text("Theme")]),
						Html.select(
							Engine.const("Theme"),
							cells.theme.signal(),
							Engine.const(Engine.Rows.distinct(["system", "light", "dark"], |theme| theme)),
							{
								key: |theme| theme,
								label: |theme| match theme {
									"light" => "Light"
									"dark" => "Dark"
									_ => "System"
								},
							},
							[Engine.class("suite-quiet"), Engine.test_id("suite-theme")],
							Engine.handle(
								|event| match event {
									Chose(theme) => [cells.theme.set(theme)]
									NotOffered => []
								},
							),
						),
					],
				),
			],
		)
	}

	os_name : Str -> Str
	os_name = |raw| match raw {
		"macos" => "macOS"
		"linux" => "Linux"
		"windows" => "Windows"
		_ => raw
	}

	## Which recording this is, then how and where it was made.
	run_rows : Decode.Slice -> List((Str, Str))
	run_rows = |run| {
		meta = Decode.first(run, "run_meta")
		[("Recording", Decode.text(Decode.first(run, "report_file"), "name"))]
			.concat(SuiteView.run_facts(run))
			.concat(SuiteApp.env_rows(meta))
			.keep_if(|(_, value)| !value.is_empty())
	}

	expect SuiteApp.run_rows([("report_file", [[("name", "night.sqlite")]]), ("run_meta", [[("started_at_utc", "2026-07-01T09:10:11Z"), ("git_rev", "abcdef0123")]])]).take_first(2) == [("Recording", "night.sqlite"), ("Recorded", "2026-07-01 09:10 UTC")]

	env_rows : Decode.Row -> List((Str, Str))
	env_rows = |r| [
		("Machine", SuiteApp.machine_desc(r)),
		("Operating system", SuiteApp.os_desc(r)),
		("Code", SuiteApp.build_desc(r)),
		("Clock", SuiteApp.clock_desc(r)),
		("Allocator", SuiteApp.alloc_desc(r)),
	].keep_if(|(_, value)| !value.is_empty())

	machine_desc : Decode.Row -> Str
	machine_desc = |r| {
		cpu = Decode.text(r, "cpu_model")
		p = Decode.uint(r, "p_cores")
		e = Decode.uint(r, "e_cores")
		logical = Decode.uint(r, "logical_cores")
		cores = if p > 0 or e > 0 {
			"${p.to_str()}P+${e.to_str()}E cores"
		} else if logical > 0 {
			"${logical.to_str()} cores"
		} else {
			""
		}
		ram = Decode.number(r, "ram_bytes") ?? 0
		ram_txt = if ram > 0 {
			"${Fmt.fixed(ram / 1073741824, 0)} GiB RAM"
		} else {
			""
		}
		Str.join_with([cpu, cores, ram_txt].drop_if(Str.is_empty), " · ")
	}

	os_desc : Decode.Row -> Str
	os_desc = |r| {
		os = SuiteApp.os_name(Decode.text(r, "os"))
		ver = Decode.text(r, "os_version")
		abi = Decode.text(r, "abi")
		arch = Decode.text(r, "arch")
		pg = Decode.uint(r, "page_size")
		pg_txt = if pg > 0 {
			"${pg.to_str()} B pages"
		} else {
			""
		}
		Str.join_with(
			[
				Str.join_with([os, ver].drop_if(Str.is_empty), " "),
				if abi.is_empty() {
					arch
				} else {
					abi
				},
				pg_txt,
			].drop_if(Str.is_empty),
			" · ",
		)
	}

	build_desc : Decode.Row -> Str
	build_desc = |r| {
		if Decode.text(r, "debug_info") == "1" {
			"debug symbols on"
		} else if Decode.text(r, "debug_info") == "0" {
			"no debug symbols"
		} else {
			""
		}
	}

	clock_desc : Decode.Row -> Str
	clock_desc = |r| {
		clk = Decode.text(r, "clock_source")
		tick = Decode.number(r, "clock_tick_ns") ?? 0
		tick_txt = if tick > 0 {
			"${Fmt.fixed(tick, 1)} ns tick"
		} else {
			""
		}
		fl = Decode.number(r, "floor_insns") ?? 0
		fl_txt = if fl > 0 {
			"floor ${Fmt.compact(fl)} insns"
		} else {
			""
		}
		Str.join_with([clk, tick_txt, fl_txt].drop_if(Str.is_empty), " · ")
	}

	alloc_desc : Decode.Row -> Str
	alloc_desc = |r| {
		lb = if Decode.text(r, "large_blocks_enabled") == "1" {
			"large-block reuse on"
		} else {
			""
		}
		rc = if Decode.text(r, "realloc_always_copies") == "1" {
			"realloc copies to new block"
		} else {
			""
		}
		Str.join_with([lb, rc].drop_if(Str.is_empty), " · ")
	}
}
