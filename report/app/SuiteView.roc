import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import SqlView
import Fmt
import Outcome
import CheckPage
import ProfileView

SuiteView := [].{
	measurement : Decode.Row -> Str
	measurement = |meta| {
		metric = Decode.text(meta, "headline_metric")
		if metric == "instructions" and Decode.text(meta, "counter_verified") == "1" {
			scope = match Decode.text(meta, "counter_scope") {
				"process_user_kernel" => "process user + kernel"
				"thread_user_only" => "thread user space"
				_ => "scope unavailable"
			}
			"Hardware counter · ${Decode.text(meta, "counter_backend")} · ${scope}"
		} else {
			"Clock · no instructions were counted"
		}
	}

	filters = [("", "All"), ("solve", "Proofs"), ("model", "Models"), ("fuzz", "Fuzzing"), ("trace_replay", "Traces"), ("bench", "Benchmarks"), ("profile", "Profiles")]

	target_href : Decode.Row, Str -> Str
	target_href = |row, key| Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), key)

	color : Outcome.Tone -> Str
	color = |tone| match tone {
		Good => "var(--ok)"
		Caution => "var(--warnc)"
		Bad => "var(--bad)"
		Neutral => "var(--muted)"
	}

	group_of : Decode.Slice, Decode.Row -> Outcome.Group
	group_of = |data, row| Outcome.target(data, row).is

	## `title` is the choice in the filter and the word on the row. `one` and
	## `many` go on after a count.
	groups : List({ id : Outcome.Group, title : Str, one : Str, many : Str })
	groups = [
		{ id: Failed, title: "Failed", one: "failed", many: "failed" },
		{ id: Inconclusive, title: "Inconclusive", one: "was inconclusive", many: "were inconclusive" },
		{ id: Stopped, title: "Stopped early", one: "stopped early", many: "stopped early" },
		{ id: Partial, title: "Evidence incomplete", one: "has incomplete evidence", many: "have incomplete evidence" },
		{ id: Passed, title: "Passed", one: "passed", many: "passed" },
		{ id: Measured, title: "Measured", one: "was measured", many: "were measured" },
		{ id: Limited, title: "With limits", one: "had limits", many: "had limits" },
		{ id: Running, title: "Running", one: "is running", many: "are running" },
		{ id: Pending, title: "Pending", one: "has not started", many: "have not started" },
		{ id: NoResult, title: "No result", one: "has no result", many: "have no result" },
		{ id: NotRun, title: "Not run", one: "was not run", many: "were not run" },
		{ id: NoRecording, title: "No recording to replay", one: "had no recording to replay", many: "had no recording to replay" },
		{ id: Nil, title: "NIL targets to check", one: "had nothing to check", many: "had nothing to check" },
		{ id: Unrecorded, title: "Not recorded", one: "has no recorded result", many: "have no recorded result" },
	]

	attention = "Needs attention"

	needs_attention : List(Outcome.Group)
	needs_attention = [Failed, Inconclusive, Stopped, Partial]

	Count : { id : Outcome.Group, title : Str, count : U64, text : Str }

	tally : Decode.Slice, List(Decode.Row) -> List(SuiteView.Count)
	tally = |data, rows| {
		found = rows.map(|r| SuiteView.group_of(data, r))
		SuiteView.groups.map(
			|g| {
				count = found.keep_if(|x| x == g.id).len()
				{
					id: g.id,
					title: g.title,
					count,
					text: if count == 1 {
						g.one
					} else {
						g.many
					},
				}
			},
		).keep_if(|g| g.count > 0)
	}

	## "7 checks failed, 2 were inconclusive and 1 stopped early".
	said : List(SuiteView.Count), Str -> Str
	said = |counted, noun| {
		phrases = counted.map_with_index(
			|c, i| if i == 0 and !noun.is_empty() {
				"${Fmt.plural(c.count, noun, "${noun}s")} ${c.text}"
			} else {
				"${Fmt.grouped(c.count)} ${c.text}"
			},
		)
		match phrases.last() {
			Err(_) => ""
			Ok(final) => if phrases.len() == 1 {
				final
			} else {
				"${Str.join_with(phrases.take_first(phrases.len() - 1), ", ")} and ${final}"
			}
		}
	}

	## The results that the headline is about: the first of these that there are.
	leading : List(SuiteView.Count) -> List(SuiteView.Count)
	leading = |counted| [SuiteView.needs_attention, [Running, Pending, NoResult], [NotRun], [NoRecording], [Nil], [Unrecorded], [Limited]]
		.map(|ids| counted.keep_if(|c| ids.contains(c.id)))
		.find_first(|some| !some.is_empty()) ?? []

	open_count : List(SuiteView.Count) -> U64
	open_count = |counted| counted.keep_if(|c| SuiteView.needs_attention.contains(c.id)).fold(0.U64, |n, c| n + c.count)

	## The first line of the report. It says "passed" only when every target did.
	headline : Decode.Slice, List(Decode.Row) -> Str
	headline = |data, rows| {
		all = SuiteView.tally(data, rows)
		lead = SuiteView.leading(all)
		open = SuiteView.open_count(all)
		if rows.is_empty() {
			"No targets were recorded"
		} else if open > 0 {
			"${Fmt.plural(open, "target needs", "targets need")} attention"
		} else if lead.is_empty() {
			match all.map(|c| c.id) {
				[Passed] => "Every target passed"
				[Measured] => "Every target was measured"
				_ => "Every target passed or was measured"
			}
		} else if lead.any(|c| c.id == Limited) {
			"Nothing failed, but ${SuiteView.said(lead, "target")}"
		} else {
			SuiteView.said(lead, "target")
		}
	}

	## The headline where there is room for a few words, such as a browser tab.
	short_headline : Decode.Slice, List(Decode.Row) -> Str
	short_headline = |data, rows| {
		open = SuiteView.open_count(SuiteView.tally(data, rows))
		if open == 0 {
			SuiteView.headline(data, rows)
		} else {
			"${Fmt.grouped(open)} of ${Fmt.plural(rows.len(), "target", "targets")} ${
				if open == 1 {
					"needs"
				} else {
					"need"
				}
			} attention"
		}
	}

	## Every filter finds the rows with its own word, "Needs attention" finds
	## the rows of its parts, and the headline and the counts hold every check.
	expect {
		row = |id, status| [("target_id", id), ("kind", "model_explore"), ("status", status), ("trust_level", "full"), ("name", status)]
		statuses = ["finding", "finding", "inconclusive", "error", "nothing_to_check", "passed_bounded", "from_the_future", "pending"]
		rows = statuses.map_with_index(|status, i| row(i.to_str(), status))
		data = [("run_meta", [[("status", "ok")]]), ("targets", rows)]
		found = |outcome| SuiteView.visible(data, rows, "", outcome, "").len()
		SuiteView.choices(data, rows, "All results") == ["All results", "Needs attention (4)", "Failed (2)", "Inconclusive (1)", "Stopped early (1)", "With limits (1)", "Not run (1)", "NIL targets to check (1)", "Not recorded (1)"]
			and found("Inconclusive") == 1
			and found("Needs attention") == found("Failed") + found("Inconclusive") + found("Stopped early")
			and ["Failed", "Inconclusive", "Stopped early", "Not run", "NIL targets to check", "Not recorded"].all(|word| SuiteView.visible(data, rows, "", word, "").all(|r| Outcome.target(data, r).badge == word))
			and SuiteView.headline(data, rows) == "4 targets need attention"
			and SuiteView.outcomes(data, rows) == [{ word: "Failed", label: "2 failed", sign: "is-failed bad" }, { word: "Inconclusive", label: "1 inconclusive", sign: "is-unclear limited" }, { word: "Stopped early", label: "1 stopped early", sign: "is-stopped bad" }]
			and SuiteView.short_headline(data, rows) == "4 of 8 targets need attention"
	}

	expect {
		row = |id, status, trust| [("target_id", id), ("kind", "profile"), ("status", status), ("trust_level", trust)]
		words = |rows| [SuiteView.headline([("targets", rows)], rows), SuiteView.short_headline([("targets", rows)], rows)]
		words([row("1", "passed_bounded", "full")]) == ["Nothing failed, but 1 target had limits", "Nothing failed, but 1 target had limits"]
			and words([row("1", "from_the_future", "full")]).first() == Ok("1 target has no recorded result")
			and words([row("1", "verified", "full"), row("2", "verified", "full")]) == ["Every target was measured", "Every target was measured"]
			and words([row("1", "finding", "full")]) == ["1 target needs attention", "1 of 1 target needs attention"]
	}

	## The results behind the headline, each with its count. They add up to it.
	outcomes : Decode.Slice, List(Decode.Row) -> List({ word : Str, label : Str, sign : Str })
	outcomes = |data, rows| SuiteView.tally(data, rows).keep_if(|c| SuiteView.needs_attention.contains(c.id)).map(
		|c| {
			tone = match c.id {
				Failed | Stopped => "bad"
				_ => "limited"
			}
			{ word: c.title, label: "${Fmt.grouped(c.count)} ${Outcome.lower_first(c.title)}", sign: "${Outcome.sign(c.id)} ${tone}" }
		},
	)

	## The choices of the kind filter that the run has, each with what it finds
	## together with the other filters.
	kind_choices : Decode.Slice, List(Decode.Row), SuiteView.Panel -> List(Str)
	kind_choices = |data, rows, s| {
		found = SuiteView.visible(data, rows, "", s.outcome, s.query)
		of = |list, prefix| list.keep_if(|r| Outcome.kind_of(data, r).starts_with(prefix)).len()
		SuiteView.filters.keep_if(|(prefix, _)| prefix.is_empty() or of(rows, prefix) > 0).map(
			|(prefix, label)| if prefix.is_empty() {
				SuiteView.every_kind
			} else {
				"${label} (${Fmt.grouped(of(found, prefix))})"
			},
		)
	}

	every_kind = "All kinds"

	## The kind that a choice stands for.
	kind_of_choice : Str -> Str
	kind_of_choice = |label| SuiteView.filters.find_first(|(_, name)| name == SuiteView.choice(label)).map_ok(|(prefix, _)| prefix) ?? ""

	## The choices of the result filter: the work to do, then each result that
	## `rows` have. Those are the rows that the other filters leave. The one that
	## is chosen stays, also with nothing left in it.
	choices : Decode.Slice, List(Decode.Row), Str -> List(Str)
	choices = |data, rows, chosen| {
		counted = SuiteView.tally(data, rows)
		open = SuiteView.open_count(counted)
		all = [{ key: SuiteView.attention, count: open }].concat(
			SuiteView.groups.map(|g| { key: g.title, count: counted.find_first(|c| c.id == g.id).map_ok(|c| c.count) ?? 0 }),
		)
		offered = all.keep_if(|c| c.count > 0 or c.key == chosen).map(|c| "${c.key} (${Fmt.grouped(c.count)})")
		offered.prepend(SuiteView.every_result)
	}

	## A choice without its count, which can change while the run goes on.
	choice : Str -> Str
	choice = |label| (label.split_first(" (").map_ok(|p| p.before)) ?? label

	every_result = "All results"

	## What to know about the run itself before reading any result.
	run_state : Decode.Slice, List(Decode.Row) -> Str
	run_state = |data, rows| {
		left = rows.any(|r| Outcome.status_of(data, r) == "not_run")
		match Outcome.run_of(data) {
			Going => "The run is still going. New results appear here."
			Open => if Decode.text(Decode.first(data, "run_meta"), "status").is_empty() {
				""
			} else {
				Outcome.open_run
			}
			Stopped => if left {
				"The run was stopped before every target ran."
			} else {
				"The run was stopped early."
			}
			Ended => if left {
				"The run ended before every target ran."
			} else if Decode.text(Decode.first(data, "run_meta"), "status") == "running" {
				"The run ended before it was complete."
			} else {
				""
			}
		}
	}

	## When, with what and how the recording was made.
	run_facts : Decode.Slice -> List((Str, Str))
	run_facts = |data| {
		meta = Decode.first(data, "run_meta")
		[
			("Recorded", SuiteView.stamp(Decode.recorded(meta, "started_at_utc"))),
			("roc-star", Decode.recorded(meta, "platform_release")),
			("Roc", Decode.recorded(meta, "roc_version")),
			("Revision", SuiteView.revision(meta)),
		]
	}

	## The commit of the program that ran, and whether it had changes.
	revision : Decode.Row -> Str
	revision = |r| {
		branch = Decode.text(r, "git_branch")
		rev = Str.from_utf8_lossy(Decode.text(r, "git_rev").to_utf8().take_first(12))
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
		if branch.is_empty() and rev.is_empty() {
			"Not recorded"
		} else {
			"${branch}${rev_part}${dirty}"
		}
	}

	expect SuiteView.revision([]) == "Not recorded" and SuiteView.revision([("git_branch", "main"), ("git_rev", "abcdef0123456789"), ("git_dirty", "1")]) == "main @ abcdef012345 (modified)"

	## "2026-07-01T09:10:11.123Z" as "2026-07-01 09:10 UTC".
	stamp : Str -> Str
	stamp = |raw| {
		bytes = raw.to_utf8()
		if bytes.len() >= 16 and bytes.get(10) == Ok('T') and raw.ends_with("Z") {
			"${Str.from_utf8_lossy(bytes.take_first(10))} ${Str.from_utf8_lossy(bytes.sublist({ start: 11, len: 5 }))} UTC"
		} else {
			raw
		}
	}

	expect SuiteView.stamp("2026-07-01T09:10:11.123Z") == "2026-07-01 09:10 UTC" and SuiteView.stamp("Not recorded") == "Not recorded"

	## Recordings before 0.12 lack roc-star's version. Say so.
	expect {
		facts = SuiteView.run_facts([("run_meta", [[("started_at_utc", "2026-07-01T09:10:11Z"), ("roc_version", "0.1.0"), ("status", "interrupted")]])])
		facts.contains(("roc-star", "Not recorded"))
	}

	## Without `writer_gone` nobody can say that a run is still going. A run
	## that is over has no check that is still running.
	expect {
		page = |status, first| {
			rows = [[("target_id", "1"), ("kind", "fuzz"), ("status", first)], [("target_id", "2"), ("kind", "profile"), ("status", "pending")]]
			data = [("run_meta", [[("status", status)]]), ("targets", rows)]
			(SuiteView.headline(data, rows), SuiteView.run_state(data, rows))
		}
		page("running", "running") == ("2 targets have no result", "The run did not finish, or is still going.")
			and page("interrupted", "error") == ("1 target needs attention", "The run was stopped before every target ran.")
			and page("error", "running") == ("2 targets were not run", "The run ended before every target ran.")
			and page("ok", "finding").1 == "The run ended before every target ran."
	}
	expect {
		page = |gone| {
			rows = [[("target_id", "1"), ("kind", "fuzz"), ("status", "running")], [("target_id", "2"), ("kind", "profile"), ("status", "pending")]]
			data = [("report_file", [[("writer_gone", gone)]]), ("run_meta", [[("status", "running")]]), ("targets", rows)]
			(SuiteView.headline(data, rows), SuiteView.run_state(data, rows), rows.map(|r| Outcome.target(data, r).sentence))
		}
		page("0") == ("1 target is running and 1 has not started", "The run is still going. New results appear here.", ["This target is running now.", "This target has not started yet."])
			and page("1") == ("2 targets were not run", "The run ended before every target ran.", ["The run ended before this target did, so it has no result.", "The run ended before this target did, so it has no result."])
	}

	row_time : Decode.Row -> Str
	row_time = |row| {
		if ["pending", "running"].contains(Decode.text(row, "status")) {
			return ""
		}
		match Decode.number(row, "duration_ms") {
			Ok(ms) => CheckPage.duration(ms)
			Err(_) => ""
		}
	}

	Timed : { row : Decode.Row, ms : F64 }

	## The checks that took longest, the slowest first, and the time of all.
	slowest : List(Decode.Row) -> { shown : List(SuiteView.Timed), total : F64, count : U64 }
	slowest = |rows| {
		timed = rows.fold(
			[],
			|acc, row| match Decode.number(row, "duration_ms") {
				Ok(ms) => acc.append({ row, ms })
				Err(_) => acc
			},
		)
		ranked = timed.sort_with(
			|a, b| if a.ms > b.ms {
				Before
			} else if a.ms < b.ms {
				After
			} else {
				Same
			},
		)
		{ shown: ranked.take_first(5), total: timed.fold(0.F64, |sum, t| sum + t.ms), count: timed.len() }
	}

	## A bar's length is its share of the longest, so a tenth of the time is a
	## tenth of the length.
	bar_width : F64, F64 -> Str
	bar_width = |ms, longest| if longest > 0 {
		"width:${Fmt.fixed(ms / longest * 100, 2)}%"
	} else {
		"width:0"
	}

	expect {
		timed = |id, ms| [("target_id", id), ("duration_ms", ms)]
		found = SuiteView.slowest([timed("1", "15"), timed("2", "34300"), timed("3", "145"), [("target_id", "4")]])
		found.shown.map(|t| Decode.text(t.row, "target_id")) == ["2", "3", "1"]
			and found.count == 3
			and SuiteView.bar_width(3430, 34300) == "width:10.00%"
	}

	## A link outside the list. Names repeat, so the number and the kind are in it.
	target_link : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str) -> Elem(ctx)
	target_link = |data, row, token| Engine.element(
		"a",
		[Engine.attr_s("href", row.map2(token, SuiteView.target_href))],
		[
			Engine.element("span", [Engine.class("visually-hidden")], [Engine.text("Target ")]),
			Engine.text_s(data.map2(row, |d, r| "${Outcome.number(r)} · ${Decode.text(r, "name")} (${Outcome.kind_name(Outcome.kind_of(d, r))})")),
		],
	)

	run_times : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	run_times = |data, inventory, token| {
		found = inventory.map(SuiteView.slowest)
		longest = found.map(|f| f.shown.first().map_ok(|t| t.ms) ?? 0)
		Engine.when(
			found.map(|f| f.count > 1),
			|| Html.div_attrs(
				[Engine.class("suite-times"), Engine.test_id("suite-times")],
				[
					Html.h3("Slowest targets", ""),
					Html.p_s(found.map(|f| "The ${Fmt.plural(f.count, "target", "targets")} took ${CheckPage.duration(f.total)} together."), [Engine.class("check-note")]),
					Engine.element(
						"ol",
						[],
						[
							Engine.each(
								found.map(|f| Engine.Rows.distinct(f.shown, |t| Decode.text(t.row, "target_id"))),
								|entry| {
									row = entry.item().map(|t| t.row)
									Engine.element(
										"li",
										[],
										[
											Engine.element(
												"span",
												[],
												[
													SuiteView.target_link(data.lift_row(), row, token.lift_row()),
												],
											),
											Html.span_s(entry.item().map(|t| CheckPage.duration(t.ms)), [Engine.class("suite-duration")]),
											Engine.element("div", [Engine.class("suite-time-track"), Engine.attr("aria-hidden", "true")], [Engine.element("i", [Engine.attr_s("style", entry.item().map2(longest.lift_row(), |t, most| SuiteView.bar_width(t.ms, most)))], [])]),
										],
									)
								},
							),
						],
					),
				],
			),
			|| Engine.text(""),
		)
	}

	## The limits of the whole run. They matter only if something was measured.
	run_gaps : Decode.Slice, List(Decode.Row) -> List(Str)
	run_gaps = |data, rows| if rows.any(|r| Outcome.measures(Decode.text(r, "kind"))) {
		Outcome.run_limits(data).map(|l| l.text)
	} else {
		[]
	}

	## The one place that lists what this run left out.
	not_checked : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	not_checked = |data, inventory, token| {
		limits = data.map2(inventory, Outcome.shared_limits)
		run_wide = data.map2(inventory, SuiteView.run_gaps)
		Engine.element(
			"section",
			[Engine.class("suite-gaps"), Engine.test_id("suite-unchecked")],
			[
				Html.h2_s(
					inventory.map(
						|rows| if rows.len() > 1 {
							"Limits across all ${Fmt.grouped(rows.len())} targets"
						} else {
							"What was not checked"
						},
					),
					[],
				),
				Engine.when(
					limits.map2(run_wide, |gs, run| gs.is_empty() and run.is_empty()),
					|| Html.p("The recording lists nothing that was left out.", ""),
					|| Engine.element(
						"ul",
						[],
						[
							Engine.each(
								run_wide.map(|run| Engine.Rows.by_position(run)),
								|gap| Engine.element("li", [], [CheckPage.rich(gap.item()), Html.p("Every benchmark and profile", "suite-gap-checks")]),
							),
							Engine.each(
								limits.map(|gs| Engine.Rows.by_position(gs)),
								|entry| Engine.element(
									"li",
									[],
									[
										CheckPage.rich(entry.item().map(|g| g.limit.text)),
										Html.div(
											"suite-gap-checks",
											[
												Engine.each(
													entry.item().map(|g| Engine.Rows.by_position(g.checks)),
													|check| {
														row = check.item().map(|c| c.row)
														Engine.element(
															"span",
															[],
															[
																SuiteView.target_link(data.lift_row().lift_row(), row, token.lift_row().lift_row()),
																Engine.text_s(check.item().map(|c| if (c.figure.is_empty()) "" else " ${c.figure}")),
															],
														)
													},
												),
											],
										),
									],
								),
							),
						],
					),
				),
			],
		)
	}

	about_run : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	about_run = |data, inventory, token| Engine.element(
		"section",
		[Engine.class("suite-about"), Engine.test_id("suite-about")],
		[
			Html.h2("About this run", ""),
			CheckPage.facts(data.map(SuiteView.run_facts)),
			SuiteView.command_line(data.map(|d| Decode.text(Decode.first(d, "run_meta"), "command"))),
			SuiteView.run_times(data, inventory, token),
		],
	)

	experimental : {} -> Elem(ctx)
	experimental = |{}| Engine.element(
		"p",
		[Engine.class("suite-experimental"), Engine.test_id("suite-experimental")],
		[
			Engine.text("This suite report is experimental. "),
			Engine.element("a", [Engine.attr("href", "https://github.com/lukewilliamboswell/roc-star/issues"), Engine.attr("rel", "noreferrer")], [Engine.text("Share feedback on GitHub")]),
			Engine.text("."),
		],
	)

	## The kinds that have a column, as the filter names them. Traces have one
	## only where there are any, and a kind this report does not know has "Other".
	columns : Decode.Slice, List(Decode.Row) -> List((Str, Str))
	columns = |data, rows| {
		known = SuiteView.filters.drop_first(1)
		seen = rows.map(|r| Outcome.kind_of(data, r))
		other = if seen.any(|kind| !known.any(|(prefix, _)| kind.starts_with(prefix))) {
			[(SuiteView.other_kind, "Other")]
		} else {
			[]
		}
		known.keep_if(|(prefix, _)| prefix != "trace_replay" or seen.contains(prefix)).concat(other)
	}

	other_kind = "other"

	in_column : Decode.Slice, Decode.Row, Str -> Bool
	in_column = |data, row, column| {
		kind = Outcome.kind_of(data, row)
		if column == SuiteView.other_kind {
			!SuiteView.filters.drop_first(1).any(|(prefix, _)| kind.starts_with(prefix))
		} else {
			kind.starts_with(column)
		}
	}

	## Every check is in one column, and a trace is not in that of fuzzing.
	expect {
		kinds = ["solve", "model_explore", "model_mutants", "fuzz", "fuzz", "fuzz_mutants", "bench_workload", "bench_scenario", "profile", "brand_new"]
		rows = kinds.map_with_index(|kind, i| [("target_id", i.to_str()), ("kind", kind)])
		data = [("notes", [[("target_id", "4"), ("code", "trace_target")]])]
		names = SuiteView.columns(data, rows)
		names.map(|(_, label)| label) == ["Proofs", "Models", "Fuzzing", "Traces", "Benchmarks", "Profiles", "Other"]
			and rows.all(|row| names.keep_if(|(column, _)| SuiteView.in_column(data, row, column)).len() == 1)
			and names.keep_if(|(column, _)| SuiteView.in_column(data, rows.get(4) ?? [], column)) == [("trace_replay", "Traces")]
			and !SuiteView.columns([], rows).any(|(_, label)| label == "Traces")
	}

	## The recorded modules in order, and an empty name for the checks without one.
	module_names : List(Decode.Row) -> List(Str)
	module_names = |rows| {
		named = rows.fold(
			[],
			|seen, row| {
				name = Decode.text(row, "module_hint")
				if name.is_empty() or seen.contains(name) {
					seen
				} else {
					seen.append(name)
				}
			},
		)
		if !named.is_empty() and rows.any(|r| Decode.text(r, "module_hint").is_empty()) {
			named.append("")
		} else {
			named
		}
	}

	module_title : Str, U64 -> Str
	module_title = |name, count| if name.is_empty() {
		"Module not recorded (${count.to_str()})"
	} else {
		name
	}

	matrix : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	matrix = |data, inventory, token| {
		modules = inventory.map(SuiteView.module_names)
		kinds = data.map2(inventory, SuiteView.columns)
		debug_off = data.map(|d| Decode.text(Decode.first(d, "run_meta"), "debug_info") == "0")
		Html.div(
			"",
			[
				Engine.element("h1", [], [Engine.text("What each module is checked with")]),
				Engine.when(
					modules.map(|names| names.is_empty()),
					|| Html.p_s(
						debug_off.map(
							|off| if off {
								"No Roc module names were captured because debug symbols were off. Rebuild with --debug to map targets to modules."
							} else {
								"This run has no recorded module associations."
							},
						),
						[Engine.class("muted")],
					),
					|| Html.div(
						"suite-table-wrap",
						[
							Engine.element(
								"table",
								[Engine.class("suite-table suite-matrix")],
								[
									Engine.element(
										"thead",
										[],
										[
											Engine.element(
												"tr",
												[],
												[
													Engine.element("th", [Engine.attr("scope", "col")], [Engine.text("Module")]),
													Engine.each(kinds.map(|ks| Engine.Rows.distinct(ks, |(kind, _)| kind)), |kind| Engine.element("th", [Engine.attr("scope", "col")], [Engine.text_s(kind.field(|(_, label)| label))])),
												],
											),
										],
									),
									Engine.element(
										"tbody",
										[],
										[Engine.each(modules.map(|xs| Engine.Rows.distinct(xs, |name| name)), |name| SuiteView.matrix_row(data.lift_row(), inventory.lift_row(), kinds.lift_row(), token.lift_row(), name.item()))],
									),
								],
							),
						],
					),
				),
			],
		)
	}

	matrix_row : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, List((Str, Str))), Signal(ctx, Str), Signal(ctx, Str) -> Elem(ctx)
	matrix_row = |data, inventory, kinds, token, name| {
		entries = inventory.map2(name, |rows, current| rows.keep_if(|r| Decode.text(r, "module_hint") == current))
		absent = { data, entries, kinds }.Engine.Signal.map(|v| v.kinds.drop_if(|(kind, _)| v.entries.any(|r| SuiteView.in_column(v.data, r, kind))).map(|(_, label)| label))
		Engine.element(
			"tr",
			[],
			[
				Engine.element("th", [Engine.attr("scope", "row")], [Engine.element("h2", [], [Engine.text_s(name.map2(entries, |current, rows| SuiteView.module_title(current, rows.len())))])]),
				Engine.each(
					kinds.map(|ks| Engine.Rows.distinct(ks, |(kind, _)| kind)),
					|column| {
						document = data.lift_row()
						matching = { document, rows: entries.lift_row(), kind: column.item() }.Engine.Signal.map(|v| v.rows.keep_if(|r| SuiteView.in_column(v.document, r, v.kind.0)))
						Engine.element(
							"td",
							[
								Engine.class_s(
									matching.map(
										|rows| if rows.is_empty() {
											"suite-matrix-empty"
										} else {
											""
										},
									),
								),
							],
							[
								# Shown where the table has no columns to head.
								Html.span_s(column.field(|(_, label)| label), [Engine.class("suite-matrix-kind")]),
								Engine.when(
									matching.map(|rows| rows.is_empty()),
									|| Engine.element("span", [Engine.class("muted")], [Engine.element("span", [Engine.attr("aria-hidden", "true")], [Engine.text("–")]), Engine.element("span", [Engine.class("visually-hidden")], [Engine.text("No linked targets")])]),
									|| Engine.text(""),
								),
								Engine.each(
									matching.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))),
									|target| {
										item = target.item()
										doc = document.lift_row()
										Engine.element(
											"a",
											[
												Engine.class("suite-matrix-check"),
												Engine.ref_s(item.map(|r| SuiteView.row_ref(Decode.text(r, "target_id")))),
												Engine.attr_s("href", item.map2(token.lift_row().lift_row(), SuiteView.target_href)),
												Engine.attr_s("aria-label", doc.map2(item, SuiteView.mark_label)),
											],
											[
												Engine.element(
													"span",
													[
														Engine.class_s(
															doc.map2(
																item,
																|d, r| {
																	reading = Outcome.target(d, r)
																	"suite-dot ${Outcome.tone_class(reading.tone)} ${Outcome.sign(reading.is)}"
																},
															),
														),
														Engine.attr("aria-hidden", "true"),
													],
													[],
												),
												Engine.text_s(item.map(|r| "${Outcome.number(r)} · ${Decode.text(r, "name")}")),
												Html.span_s(doc.map2(item, |d, r| Outcome.target(d, r).badge), [Engine.class("suite-kind")]),
											],
										)
									},
								),
							],
						)
					},
				),
				Engine.element(
					"td",
					[Engine.class("suite-matrix-absent")],
					[
						Engine.text_s(
							absent.map(
								|labels| if labels.is_empty() {
									""
								} else {
									"No linked targets: ${Str.join_with(labels, ", ")}"
								},
							),
						),
					],
				),
			],
		)
	}

	fold_case : Str -> Str
	fold_case = |s| Str.from_utf8_lossy(
		s.to_utf8().map(
			|b| if b >= 'A' and b <= 'Z' {
				b + 32
			} else {
				b
			},
		),
	)

	## The results that a choice of the filter stands for.
	members : Str -> List(Outcome.Group)
	members = |wanted| if wanted == SuiteView.attention {
		SuiteView.needs_attention
	} else {
		SuiteView.groups.keep_if(|g| g.title == wanted).map(|g| g.id)
	}

	## What the words of a search ask for. `Numbered` is "#07" or "Target 7". A
	## number by itself may also be part of a name. A word of the result filter
	## finds what that choice does, and part of a word finds all that has it.
	asked : Str -> [All, Numbered(Str), Results(List(Outcome.Group)), Words({ text : Str, id : Str })]
	asked = |query| {
		text = Str.join_with(SuiteView.fold_case(query).split_on(" ").drop_if(Str.is_empty), " ")
		digits = |s| if !s.is_empty() and s.to_utf8().all(|b| b >= '0' and b <= '9') {
			U64.from_str(s).map_ok(|n| n.to_str()) ?? ""
		} else {
			""
		}
		label = ["#", "target ", "target #"].fold(
			"",
			|found, prefix| if text.starts_with(prefix) and !digits(text.drop_prefix(prefix)).is_empty() {
				digits(text.drop_prefix(prefix))
			} else {
				found
			},
		)
		word = [SuiteView.attention].concat(SuiteView.groups.map(|g| g.title)).find_first(|title| SuiteView.fold_case(title) == text)
		if text.is_empty() {
			All
		} else if !label.is_empty() {
			Numbered(label)
		} else match word {
			Ok(title) => Results(SuiteView.members(title))
			Err(_) => Words({ text, id: digits(text) })
		}
	}

	expect SuiteView.asked("  #07 ") == Numbered("7") and SuiteView.asked("Target  12") == Numbered("12") and SuiteView.asked("target practice") == Words({ text: "target practice", id: "" })
	expect SuiteView.asked("PASSED") == Results([Passed]) and SuiteView.asked("200") == Words({ text: "200", id: "200" })

	## Every word that finds a row: its name, module, kind and result, and the
	## choices of both filters that hold it.
	words_of : Decode.Slice, Decode.Row -> List(Str)
	words_of = |data, row| {
		kind = Outcome.kind_of(data, row)
		reading = Outcome.target(data, row)
		[Decode.text(row, "name"), Decode.text(row, "module_hint"), Outcome.kind_name(kind), reading.badge]
			.concat(SuiteView.filters.drop_first(1).keep_if(|(prefix, _)| kind.starts_with(prefix)).map(|(_, label)| label))
			.concat(SuiteView.groups.keep_if(|g| g.id == reading.is).map(|g| g.title))
			.concat(
				if SuiteView.needs_attention.contains(reading.is) {
					[SuiteView.attention]
				} else {
					[]
				},
			)
	}

	visible : Decode.Slice, List(Decode.Row), Str, Str, Str -> List(Decode.Row)
	visible = |data, rows, kind, outcome, query| {
		wanted = SuiteView.asked(query)
		rows.keep_if(
			|r|
				(kind.is_empty() or Outcome.kind_of(data, r).starts_with(kind))
					and (outcome == SuiteView.every_result or SuiteView.members(outcome).contains(SuiteView.group_of(data, r)))
					and (
						match wanted {
							All => True
							Numbered(id) => Decode.text(r, "target_id") == id
							Results(ids) => ids.contains(SuiteView.group_of(data, r))
							Words({ text, id }) => Decode.text(r, "target_id") == id or SuiteView.words_of(data, r).any(|word| SuiteView.fold_case(word).contains(text))
						}
					),
		)
	}

	## A word of the result filter finds the same targets in the search, and a
	## count beside a choice is what that choice shows with the other filters.
	expect {
		row = |id, kind, status, name| [("target_id", id), ("kind", kind), ("status", status), ("trust_level", "full"), ("name", name)]
		rows = [
			row("1", "solve", "verified", "half"),
			row("2", "profile", "verified", "half"),
			row("3", "model_explore", "passed_bounded", "count to 7"),
			row("4", "model_explore", "inconclusive", "count"),
			row("5", "fuzz", "finding", "half"),
			row("6", "fuzz", "nothing_to_check", "lock"),
			row("7", "fuzz", "error", "crash"),
		]
		data = [("targets", rows), ("notes", [[("target_id", "6"), ("code", "trace_target")]]), ("assurance", [[("target_id", "1"), ("claim_count", "1"), ("evidence_summary", "1/1 proved")]])]
		ids = |found| found.map(|r| Decode.text(r, "target_id"))
		by = |kind, outcome, query| ids(SuiteView.visible(data, rows, kind, outcome, query))
		every = SuiteView.every_result
		scope = SuiteView.visible(data, rows, "trace_replay", every, "")
		SuiteView.choices(data, rows, every).drop_first(1).map(SuiteView.choice).all(|word| by("", every, word) == by("", word, ""))
			and by("", every, "Passed") == ["1"] and by("", every, "Proved") == ["1"] and by("", every, "measured") == ["2"]
			and by("", every, "7") == ["3", "7"] and by("", every, "#07") == ["7"] and by("", every, "Target 07") == ["7"]
			and by("", every, "traces") == ["6"] and by("", "Inconclusive", "count") == ["4"]
			and SuiteView.choices(data, scope, "Failed") == ["All results", "Failed (0)", "No recording to replay (1)"]
	}

	command_line : Signal(ctx, Str) -> Elem(ctx)
	command_line = |command| Html.div(
		"suite-command",
		[
			Engine.element("span", [Engine.class("suite-kind")], [Engine.text("Command")]),
			Engine.when(
				command.map(|c| c.is_empty()),
				|| Engine.text("Not recorded"),
				|| Engine.element("code", [Engine.test_id("suite-command")], [Engine.text_s(command)]),
			),
		],
	)

	## The filters, the order and `asked`: the target a link led to, which is
	## shown also when the filters leave it out, until one of them changes.
	Panel : { filter : Str, outcome : Str, query : Str, order : [ByNumber, AttentionFirst], asked : U64, resets : U64 }

	initial : SuiteView.Panel
	initial = { filter: "", outcome: SuiteView.every_result, query: "", order: ByNumber, asked: 0, resets: 0 }

	is_filtered : SuiteView.Panel -> Bool
	is_filtered = |s| !s.filter.is_empty() or s.outcome != SuiteView.every_result or !s.query.is_empty()

	without_filters : SuiteView.Panel -> SuiteView.Panel
	without_filters = |s| { ..SuiteView.initial, order: s.order, resets: s.resets + 1 }

	## A click on an outcome chooses it, and a second click takes it back. The
	## kind and the search stay.
	toggled : SuiteView.Panel, Str -> SuiteView.Panel
	toggled = |s, word| {
		..s,
		outcome: if s.outcome == word {
			SuiteView.every_result
		} else {
			word
		},
		asked: 0,
	}

	id_of : Decode.Row -> U64
	id_of = |row| Decode.uint(row, "target_id")

	by_number : List(Decode.Row) -> List(Decode.Row)
	by_number = |rows| rows.sort_with(
		|a, b| if SuiteView.id_of(a) < SuiteView.id_of(b) {
			Before
		} else if SuiteView.id_of(a) > SuiteView.id_of(b) {
			After
		} else {
			Same
		},
	)

	## Every target in the order of the list. A number stays with its target.
	in_order : Decode.Slice, List(Decode.Row), SuiteView.Panel -> List(Decode.Row)
	in_order = |data, rows, s| {
		numbered = SuiteView.by_number(rows)
		match s.order {
			ByNumber => numbered
			AttentionFirst => {
				open = |r| SuiteView.needs_attention.contains(SuiteView.group_of(data, r))
				numbered.keep_if(open).concat(numbered.drop_if(open))
			}
		}
	}

	shown_rows : Decode.Slice, List(Decode.Row), SuiteView.Panel -> List(Decode.Row)
	shown_rows = |data, rows, s| SuiteView.visible(data, SuiteView.in_order(data, rows, s), s.filter, s.outcome, s.query)

	## The target to show before the reader chooses one: the first in number
	## order that needs attention, or the first.
	first_choice : Decode.Slice, List(Decode.Row) -> U64
	first_choice = |data, rows| SuiteView.in_order(data, rows, { ..SuiteView.initial, order: AttentionFirst }).first().map_ok(SuiteView.id_of) ?? 0

	expect {
		row = |id, status| [("target_id", id), ("kind", "solve"), ("status", status), ("trust_level", "full"), ("name", "c")]
		rows = [row("10", "finding"), row("2", "error"), row("1", "verified")]
		data = [("targets", rows)]
		ids = |s| SuiteView.shown_rows(data, rows, s).map(SuiteView.id_of)
		failed = SuiteView.toggled(SuiteView.initial, "Failed")
		ids(SuiteView.initial) == [1, 2, 10]
			and ids({ ..SuiteView.initial, order: AttentionFirst }) == [2, 10, 1]
			and ids(failed) == [10] and SuiteView.toggled(failed, "Failed") == SuiteView.initial
			and SuiteView.first_choice(data, rows) == 2
	}

	## The names of elements that take the focus when the reader comes back.
	row_ref : Str -> Str
	row_ref = |id| "check-${id}"

	mark_ref : Str -> Str
	mark_ref = |id| "mark-${id}"

	count_ref = "suite-match-count"

	## How many targets the filters leave.
	count_line : U64, U64 -> Str
	count_line = |shown, all| if shown == all {
		Fmt.plural(all, "target", "targets")
	} else {
		"${Fmt.grouped(shown)} of ${Fmt.plural(all, "target", "targets")}"
	}

	pressed : Bool -> Str
	pressed = |yes| if yes {
		"true"
	} else {
		"false"
	}

	## The state of the whole suite. Each result behind the headline is a filter.
	summary : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Engine.State(ctx, SuiteView.Panel) -> Elem(ctx)
	summary = |data, inventory, panel| {
		state = panel.signal()
		Engine.element(
			"header",
			[Engine.class("suite-run-heading")],
			[
				Html.div(
					"",
					[
						Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(data.map2(inventory, SuiteView.headline))]),
						Html.p_s(data.map2(inventory, SuiteView.run_state), [Engine.test_id("suite-run-state")]),
					],
				),
				Html.div_attrs(
					[Engine.class("suite-outcomes"), Engine.test_id("suite-outcomes"), Engine.attr("role", "group"), Engine.attr("aria-label", "Filter the targets by result")],
					[
						Engine.each(
							data.map2(inventory, |d, rows| Engine.Rows.distinct(SuiteView.outcomes(d, rows), |o| o.word)),
							|entry| {
								chosen = state.lift_row().map2(entry.item(), |s, o| s.outcome == o.word)
								Engine.element(
									"button",
									[
										Engine.attr("type", "button"),
										Engine.class_s(entry.item().map(|o| "suite-sign ${o.sign}")),
										Engine.attr_s("aria-pressed", chosen.map(SuiteView.pressed)),
										Engine.on_click(panel.lift_row().update_by(entry.item(), |s, o| SuiteView.toggled(s, o.word))),
									],
									[Html.span_s(entry.item().map(|o| o.label), [])],
								)
							},
						),
					],
				),
			],
		)
	}

	tools : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Engine.State(ctx, SuiteView.Panel) -> Elem(ctx)
	tools = |data, inventory, panel| Engine.derive(
		# Another target changes nothing here.
		panel.signal().map(|s| { ..s, asked: 0 }),
		|chosen| SuiteView.filter_bar(data.lift(), inventory.lift(), chosen, panel.lift()),
	)

	filter_bar : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, SuiteView.Panel), Engine.State(ctx, SuiteView.Panel) -> Elem(ctx)
	filter_bar = |data, inventory, state, panel| {
		Html.div(
			"suite-check-tools",
			[
				# The button that was pressed goes away.
				Engine.watch_changes(state.map(|s| s.resets), |_| [Engine.command(FocusInPlace("suite-search"))], Engine.ignore({})),
				Html.select(
					Engine.const("Filter by kind"),
					state.map(|s| s.filter),
					{ data, inventory, state }.Engine.Signal.map(|v| Engine.Rows.distinct(SuiteView.kind_choices(v.data, v.inventory, v.state), SuiteView.kind_of_choice)),
					{ key: SuiteView.kind_of_choice, label: |v| v },
					[Engine.test_id("suite-kind-pick")],
					panel.set_value(
						|s, event| match event {
							Chose(kind) => { ..s, filter: SuiteView.kind_of_choice(kind), asked: 0 }
							NotOffered => s
						},
					),
				),
				Html.select(
					Engine.const("Filter by result"),
					state.map(|s| s.outcome),
					{ data, inventory, state }.Engine.Signal.map(|v| Engine.Rows.distinct(SuiteView.choices(v.data, SuiteView.visible(v.data, v.inventory, v.state.filter, SuiteView.every_result, v.state.query), v.state.outcome), SuiteView.choice)),
					{ key: SuiteView.choice, label: |v| v },
					[Engine.test_id("suite-outcome")],
					panel.set_value(
						|s, event| match event {
							Chose(label) => { ..s, outcome: SuiteView.choice(label), asked: 0 }
							NotOffered => s
						},
					),
				),
				Html.text_input(
					Engine.const("Search targets by name, module or result"),
					"search",
					state.map(|s| s.query),
					[
						Engine.class("suite-search"),
						Engine.test_id("suite-search"),
						Engine.ref("suite-search"),
						Engine.attr("placeholder", "Name, module or result"),
					],
					panel.set_value(|s, query| { ..s, query, asked: 0 }),
				),
				# Always there, so that the controls beside it stay in place.
				Html.button(
					"Reset filters",
					[
						Engine.test_id("suite-reset"),
						Engine.class_s(
							state.map(
								|s| if SuiteView.is_filtered(s) {
									"suite-quiet"
								} else {
									"suite-quiet suite-idle"
								},
							),
						),
					],
					panel.update(SuiteView.without_filters),
				),
				Engine.element(
					"label",
					[Engine.class("suite-order")],
					[
						Engine.element("span", [Engine.attr("aria-hidden", "true")], [Engine.text("Order")]),
						Html.select(
							Engine.const("Order"),
							state.map(
								|s| match s.order {
									ByNumber => "Target number"
									AttentionFirst => "Needs attention first"
								},
							),
							Engine.const(Engine.Rows.distinct(["Target number", "Needs attention first"], |v| v)),
							{ key: |v| v, label: |v| v },
							[Engine.class("suite-quiet"), Engine.test_id("suite-order")],
							panel.set_value(
								|s, event| match event {
									Chose("Needs attention first") => { ..s, order: AttentionFirst }
									Chose(_) => { ..s, order: ByNumber }
									NotOffered => s
								},
							),
						),
					],
				),
			],
		)
	}

	## Where the keyboard is in the strip, and the mark whose name is shown.
	Strip : { on : U64, tip : U64 }

	## Where a key of the strip leads. It visits only the marks that the filters
	## leave.
	strip_key : List(U64), U64, Engine.Chord -> U64
	strip_key = |ids, on, chord| {
		is = |name| chord == Engine.Chord.plain(name)
		at = ids.find_first_index(|id| id == on) ?? 0
		found = if is("Home") {
			ids.first()
		} else if is("End") {
			ids.last()
		} else if is("ArrowLeft") {
			if at == 0 {
				ids.first()
			} else {
				ids.get(at - 1)
			}
		} else {
			ids.get(at + 1)
		}
		found ?? on
	}

	expect ["ArrowLeft", "ArrowRight", "Home", "End"].map(|name| SuiteView.strip_key([2, 5, 9], 5, Engine.Chord.plain(name))) == [2, 9, 2, 9]
	expect SuiteView.strip_key([2, 5, 9], 9, Engine.Chord.plain("ArrowRight")) == 9 and SuiteView.strip_key([], 9, Engine.Chord.plain("End")) == 9

	## One mark for each target, always in number order. It stays in sight while
	## the page scrolls.
	strip : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Signal(ctx, U64), Signal(ctx, Str), Signal(ctx, Bool), Engine.Cell(st, SuiteView.Leap), Engine.Cell(st, SuiteView.Strip), Engine.Cell(st, Str), Signal(ctx, p), (p, Engine.Click -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	strip = |data, inventory, shown, current, token, beside, leap, place, ahead, seen, follow| {
		Engine.derive(
			inventory.map2(shown, SuiteView.marks_of),
			|marks| Engine.derive(
				# One mark is in the tab order: where the keyboard was, or the one shown.
				{ marks, current: current.lift(), place: place.signal() }.Engine.Signal.map(
					|v| {
						ids = SuiteView.open_ids(v.marks)
						[v.place.on, v.current].find_first(|id| ids.contains(id)) ?? (ids.first() ?? 0)
					},
				),
				|stop| SuiteView.strip_marks(
					{ data: data.lift().lift(), inventory: inventory.lift().lift(), shown: shown.lift().lift(), current: current.lift().lift(), token: token.lift().lift(), marks: marks.lift(), stop, beside: beside.lift().lift() },
					leap,
					place,
					ahead,
					seen.lift().lift(),
					follow,
				),
			),
		)
	}

	## A target in the strip, and whether the filters leave it.
	Mark : { row : Decode.Row, id : U64, open : Bool }

	marks_of : List(Decode.Row), List(Decode.Row) -> List(SuiteView.Mark)
	marks_of = |all, shown| {
		first = { left: SuiteView.by_number(shown).map(SuiteView.id_of), marks: List.with_capacity(all.len()) }
		SuiteView.by_number(all).fold(
			first,
			|acc, row| {
				id = SuiteView.id_of(row)
				open = acc.left.first() == Ok(id)
				left = if open {
					acc.left.drop_first(1)
				} else {
					acc.left
				}
				{ left, marks: acc.marks.append({ row, id, open }) }
			},
		).marks
	}

	open_ids : List(SuiteView.Mark) -> List(U64)
	open_ids = |marks| marks.keep_if(|m| m.open).map(|m| m.id)

	expect {
		rows = |ids| ids.map(|id| [("target_id", id)])
		marks = SuiteView.marks_of(rows(["10", "2", "7", "1"]), rows(["7", "1"]))
		marks.map(|m| m.id) == [1, 2, 7, 10] and SuiteView.open_ids(marks) == [1, 7]
	}

	Marked(ctx) : { data : Signal(ctx, Decode.Slice), inventory : Signal(ctx, List(Decode.Row)), shown : Signal(ctx, List(Decode.Row)), current : Signal(ctx, U64), token : Signal(ctx, Str), marks : Signal(ctx, List(SuiteView.Mark)), stop : Signal(ctx, U64), beside : Signal(ctx, Bool) }

	strip_marks : SuiteView.Marked(ctx), Engine.Cell(st, SuiteView.Leap), Engine.Cell(st, SuiteView.Strip), Engine.Cell(st, Str), Signal(ctx, p), (p, Engine.Click -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	strip_marks = |v, leap, place, ahead, seen, follow| {
		{ data, inventory, shown, current, token, marks, stop, beside } = v
		# Only the mark that the reader leaves and the one they reach change.
		tab_stop = Engine.keyed(stop.map(|id| id.to_str()), "0", "-1")
		on_screen = Engine.keyed(current.map(|id| id.to_str()), Present("true"), Absent)
		tip = { data, marks, place: place.signal() }.Engine.Signal.map(
			|w| match w.marks.find_first_index(|m| m.id == w.place.tip) {
				Err(_) => { text: "", part: 0.U64 }
				Ok(i) => { text: SuiteView.mark_label(w.data, w.marks.get(i).map_ok(|m| m.row) ?? []), part: (i * 100) // w.marks.len() }
			},
		)
		Engine.element(
			"nav",
			[Engine.class("suite-strip"), Engine.test_id("suite-strip"), Engine.attr("aria-label", "Targets by number")],
			[
				Engine.watch_changes(place.signal().map(|p| p.on), |id| [Engine.command(Focus(SuiteView.mark_ref(id.to_str())))], Engine.ignore({})),
				Engine.watch(
					current,
					|id| if id == 0 {
						[]
					} else {
						[Engine.command(Engine.scroll_into_view(SuiteView.mark_ref(id.to_str()), { inline: Center, behavior: Instant }))]
					},
					Engine.ignore({}),
				),
				Html.span_s(
					shown.map2(inventory, |xs, all| SuiteView.count_line(xs.len(), all.len())),
					[
						Engine.class("suite-match-count"),
						Engine.test_id("suite-match-count"),
						Engine.ref(SuiteView.count_ref),
						Engine.attr("tabindex", "-1"),
						Engine.attr("role", "status"),
					],
				),
				Html.div_attrs(
					[
						Engine.class("suite-marks"),
						Engine.attr_s("style", inventory.map(|all| "--marks:${all.len().to_str()}")),
						Engine.on("pointerleave", Engine.handle(|_| [place.update(|p| { ..p, tip: 0 })])),
						Engine.on_key(
							{ keymap: Engine.const(Engine.Keymap.prevent(["ArrowLeft", "ArrowRight", "Home", "End"].map(Engine.Chord.plain))) },
							Engine.handle_by(marks.map2(stop, |xs, on| (SuiteView.open_ids(xs), on)), |(xs, on), key| [place.update(|p| { ..p, on: SuiteView.strip_key(xs, on, key.heard) })]),
						),
					],
					[
						Engine.each(
							marks.map(|xs| Engine.Rows.distinct(xs, |m| m.id.to_str())),
							|entry| {
								row = entry.item().map(|m| m.row)
								id = entry.item().map(|m| m.id)
								open = entry.item().map(|m| m.open)
								href = row.map2(token.lift_row(), SuiteView.target_href)
								reading = data.lift_row().map2(row, Outcome.target)
								when_ = |cond, value| cond.map(
									|yes| if yes {
										Present(value)
									} else {
										Absent
									},
								)
								Engine.element(
									"a",
									[
										Engine.class_s(reading.map(|r| "suite-mark ${Outcome.sign(r.is)} ${Outcome.tone_class(r.tone)}")),
										Engine.ref_s(row.map(|r| SuiteView.mark_ref(Decode.text(r, "target_id")))),
										Engine.test_id("suite-mark"),
										Engine.attr("role", "link"),
										Engine.attr_presence(
											"href",
											open.map2(
												href,
												|yes, to| if yes {
													Present(to)
												} else {
													Absent
												},
											),
										),
										Engine.attr_presence("aria-disabled", when_(open.map(|yes| !yes), "true")),
										Engine.attr_presence("aria-current", on_screen.select()),
										Engine.attr_s("aria-label", data.lift_row().map2(row, SuiteView.mark_label)),
										Engine.attr_s("tabindex", tab_stop.select()),
										Engine.on("pointerenter", Engine.handle_by(id.map2(href, |n, to| (n, to)), |(n, to), _| [place.update(|p| { ..p, tip: n }), ahead.set(to)])),
										Engine.on("focus", Engine.handle_by(id, |n, _| [place.set({ on: n, tip: n })])),
										Engine.on("blur", Engine.handle(|_| [place.update(|p| { ..p, tip: 0 })])),
										Engine.on_click(Engine.handle_by(seen.lift_row(), follow)),
									],
									[
										Engine.element("i", [Engine.attr("aria-hidden", "true")], []),
										Engine.text_s(row.map(Outcome.number)),
									],
								)
							},
						),
					],
				),
				# The list stands between the strip and the target beside it.
				Engine.when(beside, || SuiteView.leap_button(current, leap, ToEvidence), || Engine.text("")),
				# The name is also that of the mark, so a screen reader has it already.
				Engine.when(
					tip.map(|t| !t.text.is_empty()),
					|| Html.div_attrs(
						[Engine.class("suite-tip"), Engine.test_id("suite-tip"), Engine.attr("aria-hidden", "true"), Engine.attr_s("style", tip.map(|t| "left:${t.part.to_str()}%;transform:translateX(-${t.part.to_str()}%)"))],
						[Engine.text_s(tip.map(|t| t.text))],
					),
					|| Engine.text(""),
				),
			],
		)
	}

	## A jump between a row and its target, past all that stands between them.
	Leap : { serial : U64, to : [ToEvidence, ToList], id : U64 }

	name_of : U64 -> Str
	name_of = |id| Outcome.numbered([("target_id", id.to_str())])

	## Seen only while it has the focus. In its row, in the strip and in the bar
	## of the target it lies over what is there, so that nothing moves.
	leap_button : Signal(ctx, U64), Engine.Cell(st, SuiteView.Leap), [ToEvidence, ToList] -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	leap_button = |id, leap, to| Engine.element(
		"button",
		[
			Engine.attr("type", "button"),
			Engine.class("suite-leap"),
			Engine.test_id(if (to == ToEvidence) "leap-evidence" else "leap-list"),
			Engine.on_click(Engine.handle_by(id, |n, _| [leap.update(|l| { serial: l.serial + 1, to, id: n })])),
		],
		[Engine.text_s(id.map(|n| if (to == ToEvidence) "Go to ${SuiteView.name_of(n)} evidence" else "Back to ${SuiteView.name_of(n)} in the list"))],
	)

	mark_label : Decode.Slice, Decode.Row -> Str
	mark_label = |data, row| "${Outcome.numbered(row)} · ${Decode.text(row, "name")} (${Outcome.kind_name(Outcome.kind_of(data, row))}) · ${Outcome.target(data, row).badge}"

	## One row for each target that the filters leave.
	ledger : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Signal(ctx, U64), Signal(ctx, Str), Engine.State(ctx, SuiteView.Panel), Engine.Cell(st, SuiteView.Leap), Engine.Cell(st, Str), Signal(ctx, p), (p, Engine.Click -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	ledger = |data, inventory, shown, current, token, panel, leap, ahead, seen, follow| Engine.element(
		"section",
		[Engine.class("suite-ledger"), Engine.attr("aria-label", "Targets")],
		[
			Engine.when(
				shown.map2(inventory, |rows, all| rows.is_empty() and !all.is_empty()),
				|| Html.div(
					"suite-nothing",
					[
						Html.h2("No targets found", ""),
						Html.p_s(inventory.map(|all| "Try another name, or reset the filters to see all ${Fmt.plural(all.len(), "target", "targets")}."), []),
						Html.button("Reset filters", [Engine.test_id("suite-reset-empty")], panel.update(SuiteView.without_filters)),
					],
				),
				|| Html.div_attrs(
					[Engine.class("suite-target suite-target-head"), Engine.attr("aria-hidden", "true")],
					["#", "Name", "Result", "Time"].map(|word| Engine.element("span", [], [Engine.text(word)])),
				),
			),
			{
				on_screen = Engine.keyed(current.map(|id| id.to_str()), Present("true"), Absent)
				Engine.each(
					shown.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))),
					|entry| SuiteView.check_row(data.lift_row(), entry.item(), on_screen.select(), token.lift_row(), leap, ahead, seen.lift_row(), follow),
				)
			},
		],
	)

	check_row : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, [Present(Str), Absent]), Signal(ctx, Str), Engine.Cell(st, SuiteView.Leap), Engine.Cell(st, Str), Signal(ctx, p), (p, Engine.Click -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	check_row = |data, item, current, token, leap, ahead, seen, follow| Html.div(
		"suite-row",
		[
			SuiteView.row_link(data, item, current, token, ahead, seen, follow),
			# The other rows stand between the selected one and its target. Every row
			# has the button, and the style sheet leaves out all but that of the
			# selected one: a condition or a name here is work in each row.
			Engine.element(
				"button",
				[
					Engine.attr("type", "button"),
					Engine.class("suite-leap"),
					Engine.test_id("leap-evidence"),
					Engine.on_click(Engine.handle(|_| [leap.update(|l| { ..l, serial: l.serial + 1, to: ToEvidence })])),
				],
				[Engine.text("Go to the evidence of this target")],
			),
		],
	)

	row_link : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, [Present(Str), Absent]), Signal(ctx, Str), Engine.Cell(st, Str), Signal(ctx, p), (p, Engine.Click -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	row_link = |data, item, current, token, ahead, seen, follow| {
		href = item.map2(token, SuiteView.target_href)
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.class("suite-target"),
				Engine.ref_s(item.map(|r| SuiteView.row_ref(Decode.text(r, "target_id")))),
				Engine.test_id("suite-target"),
				Engine.attr_presence("aria-current", current),
				Engine.on("pointerenter", Engine.handle_by(href, |to, _| [ahead.set(to)])),
				Engine.on("focus", Engine.handle_by(href, |to, _| [ahead.set(to)])),
				Engine.on_click(Engine.handle_by(seen, follow)),
			],
			[
				Engine.element("span", [Engine.class("suite-number")], [Engine.element("span", [Engine.class("visually-hidden")], [Engine.text("Target ")]), Engine.text_s(item.map(Outcome.number))]),
				Engine.element(
					"span",
					[Engine.class("suite-target-identity")],
					[
						Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
						Html.span_s(
							data.map2(item, |doc, row| Str.join_with([Outcome.kind_name(Outcome.kind_of(doc, row)), Decode.text(row, "module_hint")].drop_if(Str.is_empty), " · ")),
							[Engine.class("suite-kind")],
						),
					],
				),
				CheckPage.badge(data.map2(item, Outcome.target)),
				Html.span_s(item.map(SuiteView.row_time), [Engine.class("suite-duration")]),
			],
		)
	}

	## What is about the whole run, below the list.
	about : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	about = |data, inventory, token| Html.div("suite-checks", [SuiteView.not_checked(data, inventory, token), SuiteView.about_run(data, inventory, token), SuiteView.experimental({})])
}
