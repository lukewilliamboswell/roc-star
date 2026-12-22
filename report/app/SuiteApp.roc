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
	Entry : { path : Str, token : Str, revision : U64, content : Api.Load, problem : Str }

	## How the reader came to what is shown, which decides where the focus and
	## the scroll position go. `Stay` leaves the focus where it is. `Back` names
	## the element to focus, or nothing for the start of the view; the browser
	## scrolls. `ToRow` is a link to a list: it scrolls to that element too.
	## `ToCell` is Back to a table that scrolls in its own box, which the browser
	## leaves at the top.
	Move : [ToContent, Stay, Back(Str), ToRow(Str), ToCell(Str)]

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
		moves : Engine.Cell(st, { serial : U64, how : SuiteApp.Move }),

		## The link that was just followed. The browser changes the address after
		## the click, and the view moves with it.
		followed : Engine.Cell(st, { to : Str, how : SuiteApp.Move }),

		## The address of a check that the pointer or the focus is on.
		ahead : Engine.Cell(st, Str),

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
	store = |cache, fresh| {
		same = |e| e.path == fresh.path and e.token == fresh.token
		before = cache.find_first(same).map_ok(|e| e.content) ?? Waiting
		entry = match (fresh.content, before) {
			(Failed(why), Loaded(_)) => if Api.can_retry(why) {
				{ ..fresh, content: before, problem: why }
			} else {
				fresh
			}
			_ => fresh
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
		check = |n| { path: "/api/solve/${n.to_str()}", token: "k", revision: 0, content: Loaded([]), problem: "" }
		run = |status| { path: Route.run_api, token: "k", revision: 0, content: Loaded([("run_meta", [[("status", status)]])]), problem: "" }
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
	asks : { loc : Route.Location, cache : List(SuiteApp.Entry), refresh : U64, ahead : Str } -> List(SuiteApp.Ask)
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
		rows = Decode.rows(Api.contents(run), "targets")
		near = SuiteApp.neighbours(rows, SuiteApp.current_target(Api.contents(run), v.loc))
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
		run = |status| { path: Route.run_api, token: "k", revision: 0, content: Loaded([("run_meta", [[("status", status)]]), ("targets", listed)]), problem: "" }
		own = { path: "/api/solve/2", token: "k", revision: 0, content: Loaded([]), problem: "" }
		paths = |cache| SuiteApp.asks({ loc: Route.parse("#/solve/2?token=k"), cache, refresh: 0, ahead: "" }).map(|a| a.path)
		paths([]) == ["/api/solve/2", Route.run_api]
			and paths([run("ok"), own]) == ["/api/solve/2", Route.run_api, "/api/solve/3", "/api/solve/1"]
			and paths([run("running"), own]).len() == 2
	}

	## Go to `location`, and drop every choice that belongs to what was shown.
	clear : SuiteApp.Cells(st), Route.Location -> List(Engine.Write(st))
	clear = |cells, location| [
		cells.cache.update(|cache| SuiteApp.opened(cache, location)),
		cells.location.set(location),
		cells.active.set(Route.selection(location, "case")),
		cells.secondary.set(Route.selection(location, "diff_case")),
		cells.focus.set(""),
		cells.tab.set(Route.selection(location, "tab")),
		cells.menu.set(""),
		cells.ahead.set(""),
		cells.panel.update(|p| { ..p, held: False }),
	]

	go : SuiteApp.Cells(st), Route.Location, SuiteApp.Move -> List(Engine.Write(st))
	go = |cells, location, how| SuiteApp.clear(cells, location).append(cells.moves.update(|m| { serial: m.serial + 1, how }))

	## Remember how a link was followed. The view must not change yet: the
	## browser reads the address of the link after this, and a link that
	## already belongs to the next check would lead one too far.
	follow : SuiteApp.Cells(st), Engine.Click, SuiteApp.Move -> List(Engine.Write(st))
	follow = |cells, click, how| match SuiteApp.destination(click) {
		Ok(to) => [cells.followed.set({ to, how })]
		Err(_) => []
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
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |cells, shortcut| {
		location = cells.location.signal()
		cache = cells.cache.signal()
		page = location.map(|loc| loc.page)
		path = location.map(Route.api)
		run = location.map2(cache, |loc, stored| Api.contents(SuiteApp.held(stored, Route.run_api, loc.token)))
		answer = location.map2(cache, |loc, stored| SuiteApp.held(stored, Route.api(loc), loc.token))
		# The header is right before the check's own answer is there.
		about = answer.map2(
			run,
			|own, whole| match own {
				Loaded(data) => data
				_ => whole
			},
		)
		here = about.map2(location, SuiteApp.current_target)
		stale = location.map2(cache, |loc, stored| [Route.api(loc), Route.run_api].map(|p| SuiteApp.lookup(stored, p, loc.token).map_ok(|entry| entry.problem) ?? "").find_first(|why| !why.is_empty()) ?? "")
		wanted = { loc: location, cache, refresh: cells.refresh.signal(), ahead: cells.ahead.signal() }.Engine.Signal.map(SuiteApp.asks)
		# Ask again only when the last answers are in, so that no tick cuts off a
		# slow one.
		due = { loc: location, cache, refresh: cells.refresh.signal() }.Engine.Signal.map(
			|v| SuiteApp.running(SuiteApp.held(v.cache, Route.run_api, v.loc.token))
				and [Route.api(v.loc), Route.run_api].all(|p| SuiteApp.lookup(v.cache, p, v.loc.token).map_ok(|e| e.revision == v.refresh) ?? False),
		)
		address = { loc: location, active: cells.active.signal(), secondary: cells.secondary.signal(), tab: cells.tab.signal() }.Engine.Signal.map(|v| Route.address(v.loc, [("case", v.active), ("diff_case", v.secondary), ("tab", v.tab)]))
		title = { doc: about, run, target: here, page }.Engine.Signal.map(|v| SuiteApp.title_of(v.doc, v.run, v.target, v.page))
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
				# An address that no link led to is Back, Forward or one the reader
				# typed.
				Engine.watch(
					Engine.const({}),
					|_| [Engine.popstate({})],
					Engine.react_by(
						{ now: location, link: cells.followed.signal(), run, panel: cells.panel.signal(), sql: cells.sql.signal() }.Engine.Signal.map(|v| v),
						|seen, _, response| match response.map_ok(Route.parse) {
							Ok(to) => if to == seen.now {
								[]
							} else if Route.parse(seen.link.to) == to {
								SuiteApp.go(cells, to, seen.link.how).append(cells.followed.set({ to: "", how: Back("") }))
							} else {
								name = SuiteApp.return_to(seen.run, seen.panel, seen.sql, seen.now, to)
								how = if to.page == Sql and !name.is_empty() {
									ToCell(name)
								} else {
									Back(name)
								}
								SuiteApp.go(cells, to, how)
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
							[cells.refresh.update(|n| n + 1), cells.panel.update(|p| { ..p, held: True })]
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
												fresh = { path: a.path, token: a.token, revision: a.revision, content: Api.from(a.path, result), problem: "" }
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
				Engine.remount_on(page.map(Route.path), || Engine.watch_changes(address, |url| [Engine.command(Engine.replace(url))], Engine.ignore({}))),
				Engine.watch_changes(cells.theme.signal(), |theme| [Engine.command(Engine.storage_set(Local, { key: SuiteApp.theme_key, value: theme }))], Engine.ignore({})),
				Engine.watch_changes(cells.shell.signal(), |shell| [Engine.command(Engine.storage_set(Local, { key: SuiteApp.shell_key, value: shell }))], Engine.ignore({})),
				Engine.watch(title, |text| [Engine.command(Engine.title(text))], Engine.ignore({})),
				SuiteApp.navigation(location, run, about, cells),
				SuiteApp.main_area({ location, page, path, answer, about, here, stale, shortcut, cells }),
				# After the menus, which take the focus back when they close.
				Engine.watch_changes(
					cells.moves.signal(),
					|move| {
						top = Engine.command(Engine.scroll_into_view("suite-top", { block: Start, behavior: Instant }))
						match move.how {
							ToContent => [Engine.command(FocusInPlace("suite-main")), top]
							Stay => [top]
							ToRow(name) => [Engine.command(FocusInPlace(name)), Engine.command(Engine.scroll_into_view(name, { block: Center, behavior: Instant }))]
							ToCell(name) => [Engine.command(FocusInPlace(name)), Engine.command(Engine.scroll_into_view(name, { block: Nearest, behavior: Instant }))]
							# The browser puts the scroll position back.
							Back(name) => [
								Engine.command(
									FocusInPlace(
										if name.is_empty() {
											"suite-main"
										} else {
											name
										},
									),
								),
							]
						}
					},
					Engine.ignore({}),
				),
			],
		)
	}

	Area(ctx, st) : {
		location : Signal(ctx, Route.Location),
		page : Signal(ctx, Route.Page),
		path : Signal(ctx, Str),
		answer : Signal(ctx, Api.Load),
		about : Signal(ctx, Decode.Slice),
		here : Signal(ctx, Decode.Row),
		stale : Signal(ctx, Str),
		shortcut : Str,
		cells : SuiteApp.Cells(st),
	}

	## Everything below the top bar. The header of a check stays through every
	## check, and the evidence stays through checks of one kind. Both follow
	## the location and the answers.
	main_area : SuiteApp.Area(ctx, st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	main_area = |p| {
		{ location, page, path, answer, about, here, stale, shortcut, cells } = p
		token = location.map(|loc| loc.token)
		kind = page.map(SuiteApp.view_of)
		failed = answer.map(
			|a| match a {
				Failed(_) => True
				_ => False
			},
		)
		shown = kind.map2(
			answer,
			|name, a| if name == "unknown" {
				name
			} else match a {
				Waiting => "waiting"
				Failed(_) => "error"
				Loaded(_) => name
			},
		)
		document = answer.map(Api.contents)
		Engine.element(
			"main",
			[
				Engine.class("suite-main"),
				Engine.ref("suite-main"),
				Engine.test_id("suite-main"),
				Engine.attr("tabindex", "-1"),
				Engine.attr_s(
					"aria-busy",
					shown.map(
						|s| if s == "waiting" {
							"true"
						} else {
							"false"
						},
					),
				),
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
							answer.map2(
								kind,
								|a, name| match a {
									Loaded(data) => Decode.missing(data, SuiteApp.sections(name))
									_ => []
								},
							),
						),
						Engine.when(here.map2(failed, |r, bad| !r.is_empty() and !bad), || CheckPage.header(about, here), || Engine.text("")),
						Engine.switch(
							shown,
							["waiting", "error", "unknown", "overview", "bench", "fuzz", "model", "solve", "profile", "mutants"],
							|name| {
								kept = { tab: cells.tab, shell: cells.shell, ahead: cells.ahead }
								match name {
									# Said only after a moment, and with the room of a full view.
									"waiting" => Html.div_attrs([Engine.class("suite-waiting"), Engine.test_id("suite-waiting")], [Engine.element("p", [Engine.class("muted"), Engine.attr("role", "status")], [Engine.text("Loading…")])])
									"unknown" => SuiteApp.problem(Engine.const("There is no such view"), Engine.const("The address does not name a view of this report."), token, Engine.const(False), cells)
									"error" => SuiteApp.refused(p, token)
									"overview" => SuiteView.overview(document, location, cells.panel.state(), cells.sql.state(), cells.ahead, shortcut, |loc| SuiteApp.clear(cells, loc))
									"bench" => BenchSuiteView.view(
										document,
										path,
										token,
										cells.active,
										cells.secondary,
										cells.focus,
										kept,
										ProbeView.bench(token, here.map(|r| Decode.uint(r, "target_id")), here.map(|r| Decode.text(r, "kind") == "bench_scenario"), |_| [cells.refresh.update(|n| n + 1)]),
									)
									"fuzz" => FuzzView.view(document, token, cells.active, cells.secondary, kept)
									"model" => ModelView.view(document, token, cells.active, kept)
									"solve" => SolveView.view(document, token, cells.active, cells.secondary, kept)
									"mutants" => MutantsView.view(document, token, cells.active, kept)
									_ => ProfileView.view(document, token, location.map(Route.probe_id), cells.active, cells.secondary, cells.focus, kept)
								}
							},
						),
					],
				),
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
	refused : SuiteApp.Area(ctx, st), Signal(ctx, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	refused = |p, token| {
		why = p.answer.map(
			|a| match a {
				Failed(text) => text
				_ => ""
			},
		)
		heading = p.page.map(
			|page| if SuiteApp.is_check(page) {
				"This target could not be shown"
			} else {
				"This report could not be shown"
			},
		)
		Html.div(
			"",
			[
				SuiteApp.problem(heading, why, token, why.map(Api.can_retry), p.cells),
				# A query may still work when the overview is too large to send.
				Engine.when(why.map2(p.page, |text, page| page == Sql and Api.can_retry(text)), || SqlView.view(token, p.shortcut, Engine.const([]), p.cells.sql.state()), || Engine.text("")),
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
				Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([escape])) }, Engine.handle(|_| [cells.menu.set("")])),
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

	## Follow recorded suite order, including checks from other disciplines.
	neighbours : List(Decode.Row), Decode.Row -> { previous : Decode.Row, next : Decode.Row, position : Str }
	neighbours = |rows, current| {
		id = Decode.text(current, "target_id")
		empty = { previous: [], next: [], position: "" }
		if id.is_empty() or rows.len() < 2 {
			return empty
		}
		match rows.find_first_index(|r| Decode.text(r, "target_id") == id) {
			Err(_) => empty
			Ok(i) => {
				previous: if i == 0 {
					[]
				} else {
					rows.get(i - 1) ?? []
				},
				next: rows.get(i + 1) ?? [],
				position: "${(i + 1).to_str()} of ${rows.len().to_str()}",
			}
		}
	}

	## An arrow of the pager. It is the same element for every check, so the
	## focus stays on it and Enter goes on from check to check. At the end of
	## the list it leads nowhere.
	step_link : { id : Str, symbol : Str, label : Str, row : Signal(ctx, Decode.Row), beyond : Signal(ctx, Bool), token : Signal(ctx, Str), cells : SuiteApp.Cells(st) } -> Elem(ctx)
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
		title = p.row.map(|r| "${p.label} target: ${SuiteApp.target_label(r)}")
		Engine.element(
			"a",
			[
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

	## Previous, the position and Next. Its place and size are the same for
	## every check of a run, so the pointer can rest on an arrow.
	pager : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, Str), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	pager = |entries, current, token, cells| {
		near = entries.map2(current, SuiteApp.neighbours)
		previous = near.map(|n| n.previous)
		next = near.map(|n| n.next)
		beyond = |row, side| entries.map2(row, |rows, r| !side(SuiteApp.neighbours(rows, r)).is_empty())
		Html.div(
			"suite-pager",
			[
				SuiteApp.step_link({ id: "previous", symbol: "←", label: "Previous", row: previous, beyond: beyond(previous, |n| n.previous), token, cells }),
				Engine.element("span", [Engine.class("suite-pager-order")], [Engine.text("Run order")]),
				Html.span_s(
					near.map(|n| n.position),
					[
						Engine.attr_s("style", entries.map(|rows| "min-width:${(rows.len().to_str().count_utf8_bytes() * 2 + 4).to_str()}ch")),
					],
				),
				SuiteApp.step_link({ id: "next", symbol: "→", label: "Next", row: next, beyond: beyond(next, |n| n.next), token, cells }),
			],
		)
	}

	## The top bar is there from the first moment and is never built again. It
	## reads the state of the run and the location. `about` helps only when the
	## answer for the run is missing.
	navigation : Signal(ctx, Route.Location), Signal(ctx, Decode.Slice), Signal(ctx, Decode.Slice), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	navigation = |location, run, about, cells| {
		token = location.map(|loc| loc.token)
		meta = run.map(|doc| Decode.first(doc, "run_meta"))
		entries = run.map(SuiteApp.named_checks)
		current = { run, about, loc: location }.Engine.Signal.map(
			|v| {
				named = |doc| SuiteApp.with_spoken_kind(doc, SuiteApp.current_target(doc, v.loc))
				listed = named(v.run)
				if listed.is_empty() {
					named(v.about)
				} else {
					listed
				}
			},
		)
		Engine.element(
			"nav",
			[Engine.class("suite-navigation"), Engine.attr("aria-label", "Suite navigation")],
			[
				Engine.when(
					location.map(|loc| SuiteApp.is_check(loc.page)),
					|| Html.div(
						"suite-crumb",
						[
							Engine.element(
								"a",
								[
									Engine.class("tab"),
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
													SuiteApp.go(cells, to, how)
												}
												Err(_) => []
											},
										),
									),
								],
								[Engine.text_s(run.map2(cells.panel.signal(), |doc, panel| "← ${SuiteView.way_back(doc, Decode.rows(doc, "targets"), panel)}"))],
							),
							SuiteApp.pager(entries, current, token, cells),
							SuiteApp.menu(
								"checks",
								"suite-target-menu",
								current.map(SuiteApp.target_label),
								cells,
								|| [
									Engine.each(
										entries.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))),
										|entry| {
											row = entry.item()
											href = row.map2(token.lift_row(), SuiteView.target_href)
											Engine.element(
												"a",
												[
													Engine.attr_s("href", href),
													Engine.on("pointerenter", Engine.handle_by(href, |to, _| [cells.ahead.set(to)])),
													Engine.attr_presence(
														"aria-current",
														row.map2(
															current.lift_row(),
															|r, c| if Decode.text(r, "target_id") == Decode.text(c, "target_id") {
																Present("page")
															} else {
																Absent
															},
														),
													),
												],
												[Engine.text_s(row.map(SuiteApp.target_label))],
											)
										},
									),
								],
							),
						],
					),
					|| Html.div(
						"suite-crumb",
						[
							Engine.element("span", [Engine.class("suite-brand")], [Engine.text("roc-star")]),
							Engine.text("/"),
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
								[Engine.class("mono")],
							),
							Html.span_s(meta.map(|r| SuiteView.stamp(Decode.text(r, "started_at_utc"))), [Engine.class("suite-crumb-time")]),
						],
					),
				),
				Html.div(
					"suite-top-controls",
					[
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
						Engine.element(
							"button",
							[
								Engine.attr_s("title", cells.theme.signal().map(|_| "Change between light, dark and the system's theme")),
								Engine.on_click(
									Engine.handle(
										|_| [
											cells.theme.update(
												|theme| match theme {
													"light" => "dark"
													"dark" => "system"
													_ => "light"
												},
											),
										],
									),
								),
							],
							[
								Engine.text_s(
									cells.theme.signal().map(
										|theme| match theme {
											"light" => "Theme: Light"
											"dark" => "Theme: Dark"
											_ => "Theme: System"
										},
									),
								),
							],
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
		branch = Decode.text(r, "git_branch")
		rev = Fmt.clip(Decode.text(r, "git_rev"), 7)
		dirty = if Decode.text(r, "git_dirty") == "1" {
			" (modified)"
		} else {
			""
		}
		rev_part = if rev.is_empty() {
			""
		} else {
			" @ ${rev}"
		}
		git = if branch.is_empty() and rev.is_empty() {
			""
		} else {
			"${branch}${rev_part}${dirty}"
		}
		roc_ver = Decode.text(r, "roc_version")
		roc_part = if roc_ver.is_empty() {
			""
		} else {
			"roc ${roc_ver}"
		}
		debug_txt = if Decode.text(r, "debug_info") == "1" {
			"debug symbols on"
		} else if Decode.text(r, "debug_info") == "0" {
			"no debug symbols"
		} else {
			""
		}
		Str.join_with([git, roc_part, debug_txt].drop_if(Str.is_empty), " · ")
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

	## The checks of the run in order, each with the kind its page shows.
	named_checks : Decode.Slice -> List(Decode.Row)
	named_checks = |doc| Decode.rows(doc, "targets").map(|row| SuiteApp.with_spoken_kind(doc, row))

	## `kind` chooses the address. A trace check has that of a fuzz check, but is
	## called a trace.
	with_spoken_kind : Decode.Slice, Decode.Row -> Decode.Row
	with_spoken_kind = |doc, row| if row.is_empty() {
		row
	} else {
		row.append(("spoken_kind", Outcome.kind_of(doc, row)))
	}

	target_label : Decode.Row -> Str
	target_label = |row| {
		name = Decode.text(row, "name")
		spoken = Decode.text(row, "spoken_kind")
		kind = if spoken.is_empty() {
			Decode.text(row, "kind")
		} else {
			spoken
		}
		if name.is_empty() {
			""
		} else {
			"${name} (${Outcome.kind_name(kind)})"
		}
	}

	expect {
		row = [("target_id", "16"), ("kind", "fuzz"), ("name", "the lock")]
		doc = [("targets", [row]), ("notes", [[("target_id", "16"), ("code", "trace_target")]])]
		SuiteApp.named_checks(doc).map(SuiteApp.target_label) == ["the lock (Trace)"] and SuiteApp.target_label(row) == "the lock (Fuzz)"
	}
}
