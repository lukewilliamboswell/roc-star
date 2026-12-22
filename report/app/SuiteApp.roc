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

	## `problem` says why `content` is older than the last request.
	Entry : { path : Str, token : Str, revision : U64, content : Api.Load, problem : Str }

	Cells(st) : {
		location : Engine.Cell(st, Route.Location),
		cache : Engine.Cell(st, List(SuiteApp.Entry)),
		refresh : Engine.Cell(st, U64),
		panel : Engine.Cell(st, SuiteView.Panel),
		active : Engine.Cell(st, Str),
		secondary : Engine.Cell(st, Str),
		focus : Engine.Cell(st, Str),

		## The open detail tab and the open menu of the top bar.
		tab : Engine.Cell(st, Str),
		menu : Engine.Cell(st, Str),
		theme : Engine.Cell(st, Str),
		welcome_dismissed : Engine.Cell(st, Bool),
	}

	lookup : List(SuiteApp.Entry), Route.Location -> Try(SuiteApp.Entry, [Missing])
	lookup = |cache, location| cache.find_first(|entry| entry.path == Route.api(location) and entry.token == location.token).map_err(|_| Missing)

	## Keep the last good answer when a refresh fails and asking again can help.
	store : List(SuiteApp.Entry), SuiteApp.Entry -> List(SuiteApp.Entry)
	store = |cache, fresh| {
		same = |e| e.path == fresh.path and e.token == fresh.token
		held = cache.find_first(same).map_ok(|e| e.content) ?? Waiting
		entry = match (fresh.content, held) {
			(Failed(why), Loaded(_)) => if Api.can_retry(why) {
				{ ..fresh, content: held, problem: why }
			} else {
				fresh
			}
			_ => fresh
		}
		cache.drop_if(same).append(entry)
	}

	clear : SuiteApp.Cells(st), Route.Location -> List(Engine.Write(st))
	clear = |cells, location| [
		cells.location.set(location),
		cells.active.set(Route.selection(location, "case")),
		cells.secondary.set(Route.selection(location, "diff_case")),
		cells.focus.set(""),
		cells.tab.set(Route.selection(location, "tab")),
		cells.menu.set(""),
	]

	## The browser keeps the theme under this name.
	theme_key = "roc-star-theme"

	theme_of : Str -> Str
	theme_of = |saved| if ["light", "dark"].contains(saved) {
		saved
	} else {
		"system"
	}

	running : Api.Load -> Bool
	running = |content| match content {
		Loaded(data) => {
			meta = Decode.first(data, "run_meta")
			target = Decode.first(data, "target")
			Decode.text(meta, "status") == "running" or ["running", "pending"].contains(Decode.text(target, "status"))
		}
		_ => False
	}

	link : Route.Page, Str, Signal(ctx, Route.Location), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	link = |page, label, current, cells| {
		href = current.map(|loc| Route.link(page, loc.token))
		# Let the browser change the fragment so native history traversal and
		# copied report links use the same route.
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.class_s(
					current.map(
						|loc| if loc.page == page {
							"tab active"
						} else {
							"tab"
						},
					),
				),
				Engine.on_click(
					Engine.handle_by(
						current,
						|loc, click| if click.ctrl or click.meta or click.shift or click.alt {
							[]
						} else {
							SuiteApp.clear(cells, Route.parse(Route.link(page, loc.token)))
						},
					),
				),
			],
			[Engine.text(label)],
		)
	}

	view : SuiteApp.Cells(st), Str -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |cells, shortcut| {
		location = cells.location.signal()
		token = location.map(|loc| loc.token)
		page = location.map(|loc| loc.page)
		path = location.map(Route.api)
		answer = location.map2(cells.cache.signal(), |loc, stored| (SuiteApp.lookup(stored, loc).map_ok(|entry| entry.content)) ?? Waiting)
		stale = location.map2(cells.cache.signal(), |loc, stored| (SuiteApp.lookup(stored, loc).map_ok(|entry| entry.problem)) ?? "")
		request = { loc: location, cache: cells.cache.signal(), refresh: cells.refresh.signal() }.Engine.Signal.map(
			|r| {
				loaded = SuiteApp.lookup(r.cache, r.loc).map_ok(|entry| entry.revision == r.refresh) ?? False
				{ path: Route.api(r.loc), token: r.loc.token, revision: r.refresh, needed: !loaded and r.loc.page != Unknown }
			},
		)
		discipline = page.map(
			|p| match p {
				Suite | Modules => "suite"
				Sql => "sql"
				Bench(_) => "bench"
				Fuzz(_) => "fuzz"
				Model(_) => "model"
				Solve(_) => "solve"
				Profile(_) => "profile"
				Mutants(_) => "mutants"
				Unknown => "unknown"
			},
		)
		document_now = answer.map(Api.contents)
		here = document_now.map2(location, SuiteApp.current_target)
		address = { loc: location, active: cells.active.signal(), secondary: cells.secondary.signal(), tab: cells.tab.signal() }.Engine.Signal.map(|v| Route.address(v.loc, [("case", v.active), ("diff_case", v.secondary), ("tab", v.tab)]))
		title = { doc: document_now, target: here, page }.Engine.Signal.map(|v| SuiteApp.title_of(v.doc, v.target, v.page))
		Html.div_attrs(
			[Engine.class("suite-report"), Engine.attr_s("data-suite-theme", cells.theme.signal())],
			[
				Engine.watch(
					Engine.const({}),
					|_| [Engine.popstate({})],
					Engine.react(
						|_, response| match response {
							Ok(url) => SuiteApp.clear(cells, Route.parse(url))
							Err(_) => []
						},
					),
				),
				Engine.watch(
					Engine.const({}),
					|_| [Engine.interval(2000)],
					Engine.react_by(
						answer,
						|content, _, _| if SuiteApp.running(content) {
							[cells.refresh.update(|n| n + 1)]
						} else {
							[]
						},
					),
				),
				Engine.keep_current(
					request,
					|r| if r.needed {
						[Api.get(r.token, r.path)]
					} else {
						[]
					},
					Engine.react(
						|r, result| {
							entry = { path: r.path, token: r.token, revision: r.revision, content: Api.loaded(result), problem: "" }
							[cells.cache.update(|xs| SuiteApp.store(xs, entry))]
						},
					),
				),
				# A choice replaces the address of its own page. Moving to another page
				# is left to the link, so that the browser keeps a history entry.
				Engine.remount_on(page.map(Route.path), || Engine.watch_changes(address, |url| [Engine.command(Engine.replace(url))], Engine.ignore({}))),
				Engine.watch_changes(cells.theme.signal(), |theme| [Engine.command(Engine.storage_set(Local, { key: SuiteApp.theme_key, value: theme }))], Engine.ignore({})),
				Engine.watch(title, |text| [Engine.command(Engine.title(text))], Engine.ignore({})),
				# A new page starts at its content, not at the top bar.
				Engine.watch_changes(page.map(Route.path), |_| [Engine.command(Focus("suite-main"))], Engine.ignore({})),
				SuiteApp.navigation(location, answer.map(Api.contents), cells),
				Engine.element(
					"main",
					[Engine.class("suite-main"), Engine.ref("suite-main"), Engine.test_id("suite-main"), Engine.attr("tabindex", "-1")],
					[
						Engine.when(
							stale.map(|why| !why.is_empty()),
							|| Html.div_attrs(
								[Engine.class("banner warn"), Engine.attr("role", "status"), Engine.test_id("suite-stale")],
								[
									Html.p_s(stale.map(|why| "This page could not be refreshed, so it shows the last answer. ${Outcome.stop(why)}"), []),
									Html.button("Try again", [Engine.test_id("suite-stale-retry")], Engine.handle(|_| [cells.refresh.update(|n| n + 1)])),
								],
							),
							|| Engine.text(""),
						),
						Engine.when(page.map(|p| p == Suite or p == Modules), || SuiteApp.welcome(cells.welcome_dismissed), || Engine.text("")),
						Engine.remount_on(
							path,
							|| Engine.switch(
								discipline,
								["suite", "sql", "bench", "fuzz", "model", "solve", "profile", "mutants", "unknown"],
								|kind| {
									if kind == "unknown" {
										SuiteApp.problem("There is no such page", Engine.const("The address does not name a page of this report."), token, Engine.const(False), cells)
									} else {
										SuiteApp.display(
											answer,
											kind,
											token,
											shortcut,
											cells,
											|document| {
												target_header = document.map2(location, SuiteApp.current_target)
												detail = match kind {
													"suite" | "sql" => SuiteView.overview(document, location, cells.panel.state(), shortcut, |loc| SuiteApp.clear(cells, loc))
													"bench" => BenchSuiteView.view(
														document,
														path,
														token,
														cells.active,
														cells.secondary,
														cells.focus,
														cells.tab,
														ProbeView.bench(token, target_header.map(|r| Decode.uint(r, "target_id")), target_header.map(|r| Decode.text(r, "kind") == "bench_scenario"), |_| [cells.refresh.update(|n| n + 1)]),
													)
													"fuzz" => FuzzView.view(document, token, cells.active, cells.secondary, cells.tab)
													"model" => ModelView.view(document, token, cells.active, cells.tab)
													"solve" => SolveView.view(document, token, cells.active, cells.secondary, cells.tab)
													"mutants" => MutantsView.view(document, target_header, token, cells.refresh.signal(), cells.active, cells.tab)
													_ => ProfileView.view(document, token, location.map(Route.probe_id), cells.active, cells.secondary, cells.focus, cells.tab)
												}
												Html.div(
													"suite-document",
													[
														SuiteApp.not_sent(document.map(|d| Decode.missing(d, SuiteApp.sections(kind)))),
														Engine.when(target_header.map(|r| !r.is_empty()), || CheckPage.header(document, target_header), || Engine.text("")),
														detail,
													],
												)
											},
										)
									}
								},
							),
						),
					],
				),
			],
		)
	}

	## The check this page is about, from the detail answer or, for mutants,
	## from the list of the whole run.
	current_target : Decode.Slice, Route.Location -> Decode.Row
	current_target = |doc, loc| {
		first = Decode.first(doc, "target")
		if !first.is_empty() {
			return first
		}
		match loc.page {
			Mutants(id) => Decode.rows(doc, "targets").find_first(|r| Decode.uint(r, "target_id") == id) ?? []
			_ => []
		}
	}

	title_of : Decode.Slice, Decode.Row, Route.Page -> Str
	title_of = |doc, row, page| {
		name = Decode.text(row, "name")
		rows = Decode.rows(doc, "targets")
		file = Decode.text(Decode.first(doc, "report_file"), "name")
		subject = match page {
			Suite | Modules | Sql => if rows.is_empty() {
				""
			} else {
				SuiteView.headline(doc, rows)
			}
			_ => if name.is_empty() {
				""
			} else {
				"${name}: ${Outcome.target(doc, row).badge.with_ascii_lowercased()}"
			}
		}
		Str.join_with([subject, file, "roc-star"].drop_if(Str.is_empty), " · ")
	}

	## The sections each page reads. All of them must be in the answer.
	sections : Str -> List(Str)
	sections = |kind| {
		overview = ["run_meta", "targets", "assurance", "notes", "evidence_links"]
		check = |more| ["run_meta", "target", "notes", "assurance", "related_links", "commands"].concat(more)
		match kind {
			"suite" | "sql" | "mutants" => overview
			"model" => check(["run", "rules", "traces", "frontier", "events", "edges", "claims"])
			"fuzz" => check(["progress", "examples", "regions", "goals", "trace_events", "trace_rules", "findings", "frontier"])
			"solve" => check(["claims", "variables", "blast_ops", "eval_nodes"])
			"bench" => ["run_meta", "target", "notes", "commands", "cases", "metrics", "growth", "functions", "frames", "sources"]
			"profile" => ["run_meta", "target", "notes", "commands", "inputs", "weights", "lines", "functions", "stacks", "frames", "sources"]
			_ => ["run_meta", "target", "notes", "commands"]
		}
	}

	not_sent : Signal(ctx, List(Str)) -> Elem(ctx)
	not_sent = |keys| Engine.when(
		keys.map(|ks| !ks.is_empty()),
		|| Html.p_s(
			keys.map(|ks| "This page is incomplete. The report server did not send: ${Str.join_with(ks, ", ")}. Open the recording with the version of roc-star that made it, or a newer one."),
			[Engine.class("banner error"), Engine.attr("role", "alert"), Engine.test_id("suite-not-sent")],
		),
		|| Engine.text(""),
	)

	display : Signal(ctx, Api.Load), Str, Signal(ctx, Str), Str, SuiteApp.Cells(st), (Signal(ctx, Decode.Slice) -> Elem(ctx)) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	display = |state, kind, token, shortcut, cells, view_| {
		why = state.map(
			|s| match s {
				Failed(text) => text
				_ => ""
			},
		)
		Engine.switch(
			state.map(
				|s| match s {
					Waiting => "loading"
					Failed(_) => "error"
					Loaded(_) => "ready"
				},
			),
			["loading", "error", "ready"],
			|status| match status {
				"ready" => view_(state.map(Api.contents))
				"error" => Html.div(
					"",
					[
						SuiteApp.problem("This page could not be shown", why, token, why.map(Api.can_retry), cells),
						# A query may still work when the overview is too large to send.
						if kind == "sql" {
							Engine.when(why.map(Api.can_retry), || Html.div("suite-document", [SqlView.view(token, shortcut)]), || Engine.text(""))
						} else {
							Engine.text("")
						},
					],
				)
				_ => Html.div("suite-document", [Engine.element("p", [Engine.class("muted"), Engine.attr("role", "status")], [Engine.text("Loading…")])])
			},
		)
	}

	problem : Str, Signal(ctx, Str), Signal(ctx, Str), Signal(ctx, Bool), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	problem = |heading, why, token, retry, cells| Html.div(
		"suite-document suite-problem",
		[
			Engine.element("h1", [Engine.test_id("suite-problem")], [Engine.text(heading)]),
			Html.p_s(why, [Engine.attr("role", "alert"), Engine.test_id("suite-problem-reason")]),
			Html.div(
				"toolbar",
				[
					Engine.when(retry, || Html.button("Try again", [Engine.test_id("suite-retry")], Engine.handle(|_| [cells.refresh.update(|n| n + 1)])), || Engine.text("")),
					Engine.when(token.map(|t| !t.is_empty()), || Engine.element("a", [Engine.attr_s("href", token.map(|t| Route.link(Suite, t)))], [Engine.text("All checks")]), || Engine.text("")),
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

	welcome : Engine.Cell(st, Bool) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	welcome = |dismissed| Engine.when(
		dismissed.signal().map(|hidden| !hidden),
		|| Engine.element(
			"aside",
			[Engine.class("suite-welcome"), Engine.attr("aria-label", "About the experimental suite report"), Engine.test_id("suite-welcome")],
			[
				Html.div(
					"suite-welcome-copy",
					[
						Engine.element("strong", [], [Engine.text("This suite report is experimental")]),
						Engine.element("a", [Engine.attr("href", "https://github.com/lukewilliamboswell/roc-star/issues"), Engine.attr("rel", "noreferrer")], [Engine.text("Share feedback on GitHub")]),
					],
				),
				Html.button("Dismiss", [Engine.attr("aria-label", "Dismiss experimental report banner"), Engine.test_id("suite-welcome-dismiss")], Engine.handle(|_| [dismissed.set(True)])),
			],
		),
		|| Engine.text(""),
	)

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

	step_link : Signal(ctx, Decode.Row), Signal(ctx, Str), Str, Str -> Elem(ctx)
	step_link = |row, token, label, symbol| {
		title = row.map(|r| "${label} check: ${SuiteApp.target_label(r)}")
		Engine.when(
			row.map(|r| !r.is_empty()),
			|| Engine.element(
				"a",
				[
					Engine.attr_s("href", row.map2(token, SuiteView.target_href)),
					Engine.attr_s("title", title),
					Engine.attr_s("aria-label", title),
				],
				[Engine.text(symbol)],
			),
			|| Engine.element("span", [Engine.attr("aria-hidden", "true")], [Engine.text(symbol)]),
		)
	}

	navigation : Signal(ctx, Route.Location), Signal(ctx, Decode.Slice), SuiteApp.Cells(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	navigation = |location, data, cells| {
		page = location.map(|loc| loc.page)
		token = location.map(|loc| loc.token)
		meta = data.map(|doc| Decode.first(doc, "run_meta"))
		entries = data.map(
			|doc| {
				nav = Decode.rows(doc, "navigation")
				if !nav.is_empty() {
					nav
				} else {
					Decode.rows(doc, "targets")
				}
			},
		)
		Engine.element(
			"nav",
			[Engine.class("suite-navigation"), Engine.attr("aria-label", "Suite navigation")],
			[
				Html.div(
					"suite-crumb",
					[
						Engine.when(
							page.map(|p| p == Suite or p == Modules or p == Sql or p == Unknown),
							|| Html.div(
								"suite-crumb",
								[
									Engine.element("span", [Engine.class("suite-brand")], [Engine.text("roc-star")]),
									Engine.text("/"),
									Html.span_s(
										data.map(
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
								],
							),
							|| SuiteApp.link(Suite, "← All checks", location, cells),
						),
						Engine.when(
							page.map(|p| p != Suite and p != Modules and p != Sql and p != Unknown),
							|| Engine.remount_on(
								page.map(Route.path),
								|| {
									current = data.map2(location, SuiteApp.current_target)
									label = current.map(SuiteApp.target_label)
									near = entries.map2(current, SuiteApp.neighbours)
									Html.div(
										"suite-crumb",
										[
											Engine.text("/"),
											Engine.when(
												entries.map(|rs| !rs.is_empty()),
												|| SuiteApp.menu(
													"checks",
													"suite-target-menu",
													label,
													cells,
													|| [
														Engine.each(
															entries.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))),
															|entry| {
																row = entry.item()
																Engine.element(
																	"a",
																	[
																		Engine.attr_s("href", row.map2(token.lift_row(), SuiteView.target_href)),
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
												|| Html.span_s(label, [Engine.class("suite-current-target")]),
											),
											Engine.when(
												near.map(|n| !n.position.is_empty()),
												|| Html.div(
													"suite-pager",
													[
														SuiteApp.step_link(near.map(|n| n.previous), token, "Previous", "←"),
														Html.span_s(near.map(|n| n.position), [Engine.attr("title", "Position in the full run")]),
														SuiteApp.step_link(near.map(|n| n.next), token, "Next", "→"),
													],
												),
												|| Engine.text(""),
											),
										],
									)
								},
							),
							|| Engine.text(""),
						),

					],
				),
				Html.div(
					"suite-top-controls",
					[
						Engine.when(
							meta.map(|r| !r.is_empty()),
							|| SuiteApp.menu(
								"machine",
								"suite-environment",
								Engine.const("Machine"),
								cells,
								|| [
									Html.h2("Where this was recorded", ""),
									Html.p_s(meta.map(SuiteView.measurement), [Engine.test_id("suite-measurement")]),
									CheckPage.facts(meta.map(SuiteApp.env_rows)),
									Engine.when(meta.map(|r| Decode.text(r, "instrumented") == "1"), || Html.p("Fuzzing instrumentation was on. Times and CPU figures are higher than normal.", "banner warn"), || Engine.text("")),
									Engine.each(data.map(|doc| Engine.Rows.distinct(Decode.rows(doc, "notes").keep_if(|note| Decode.text(note, "target_id").is_empty()), |note| Decode.text(note, "note_id"))), |note| Html.p_s(note.field(|n| Decode.text(n, "message")), [Engine.class("suite-note")])),
								],
							),
							|| Engine.text(""),
						),
						Engine.element(
							"button",
							[
								Engine.class("suite-theme"),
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

	target_label : Decode.Row -> Str
	target_label = |row| {
		name = Decode.text(row, "name")
		if name.is_empty() {
			""
		} else {
			"${name} (${Outcome.kind_name(Decode.text(row, "kind"))})"
		}
	}
}
