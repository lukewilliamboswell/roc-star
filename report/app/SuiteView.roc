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

	## The parts of the list, in order. The first is the work to do.
	parts : List({ title : Str, of : List(Outcome.Group) })
	parts = [
		{ title: SuiteView.attention, of: SuiteView.needs_attention },
		{ title: "Running", of: [Running] },
		{ title: "Pending", of: [Pending] },
		{ title: "No result", of: [NoResult] },
		{ title: "Not run", of: [NotRun] },
		{ title: "No recording to replay", of: [NoRecording] },
		{ title: "NIL targets to check", of: [Nil] },
		{ title: "With limits", of: [Limited] },
		{ title: "Not recorded", of: [Unrecorded] },
		{ title: "Passed", of: [Passed] },
		{ title: "Measured", of: [Measured] },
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

	## Every result that there is, so that each target is counted once.
	counts : Decode.Slice, List(Decode.Row) -> Str
	counts = |data, rows| {
		all = SuiteView.tally(data, rows)
		if all.len() < 2 {
			""
		} else {
			"Of ${Fmt.plural(rows.len(), "target", "targets")}, ${SuiteView.said(all, "")}."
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
			and SuiteView.counts(data, rows) == "Of 8 targets, 2 failed, 1 was inconclusive, 1 stopped early, 1 had limits, 1 was not run, 1 had nothing to check and 1 has no recorded result."
			and SuiteView.short_headline(data, rows) == "4 of 8 targets need attention"
	}

	expect {
		row = |id, status, trust| [("target_id", id), ("kind", "profile"), ("status", status), ("trust_level", trust)]
		words = |rows| [SuiteView.headline([("targets", rows)], rows), SuiteView.counts([("targets", rows)], rows), SuiteView.short_headline([("targets", rows)], rows)]
		words([row("1", "passed_bounded", "full")]) == ["Nothing failed, but 1 target had limits", "", "Nothing failed, but 1 target had limits"]
			and words([row("1", "from_the_future", "full")]).first() == Ok("1 target has no recorded result")
			and words([row("1", "verified", "full"), row("2", "verified", "full")]) == ["Every target was measured", "", "Every target was measured"]
			and words([row("1", "finding", "full")]) == ["1 target needs attention", "", "1 of 1 target needs attention"]
			and words([row("1", "finding", "full"), row("2", "verified", "full")]).get(1) == Ok("Of 2 targets, 1 failed and 1 was measured.")
	}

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
		]
	}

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
			(SuiteView.headline(data, rows), SuiteView.counts(data, rows), SuiteView.run_state(data, rows))
		}
		page("running", "running") == ("2 targets have no result", "", "The run did not finish, or is still going.")
			and page("interrupted", "error") == ("1 target needs attention", "Of 2 targets, 1 stopped early and 1 was not run.", "The run was stopped before every target ran.")
			and page("error", "running") == ("2 targets were not run", "", "The run ended before every target ran.")
			and page("ok", "finding").2 == "The run ended before every target ran."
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

	## A control that keeps its room while it has nothing to do.
	shown_when : Signal(ctx, Bool) -> Engine.Attr(ctx)
	shown_when = |useful| Engine.class_s(
		useful.map(
			|yes| if yes {
				""
			} else {
				"suite-idle"
			},
		),
	)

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
													Engine.element("a", [Engine.attr_s("href", row.map2(token.lift_row(), SuiteView.target_href))], [Engine.text_s(row.map(|r| Decode.text(r, "name")))]),
													Engine.text_s(data.lift_row().map2(row, |d, r| " (${Outcome.kind_name(Outcome.kind_of(d, r))})")),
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

	## The rows of one part of the list. `said` is a cause that several of them
	## have in common. It is said once, above them.
	Part : { said : Str, rows : List(Decode.Row) }

	split_shared : Decode.Slice, List(Decode.Row) -> { apart : SuiteView.Part, together : SuiteView.Part }
	split_shared = |data, rows| {
		causes = Outcome.run_limits(data).keep_if(|l| l.weight != Scope).map(|l| l.says)
		shares = |row| {
			reading = Outcome.target(data, row)
			reading.is == Limited and causes.contains(reading.sentence)
		}
		alike = rows.keep_if(shares)
		cause = alike.first().map_ok(|r| Outcome.target(data, r).sentence) ?? ""
		if alike.len() > 1 and alike.all(|r| Outcome.target(data, r).sentence == cause) {
			{ apart: { said: "", rows: rows.drop_if(shares) }, together: { said: cause, rows: alike } }
		} else {
			{ apart: { said: "", rows }, together: { said: "", rows: [] } }
		}
	}

	## What a row says below its result. What is said above the row is left
	## out, and a limit that only this check has takes its place.
	row_reason : Decode.Slice, Decode.Row, Str -> Str
	row_reason = |data, row, told| {
		sentence = Outcome.target(data, row).sentence
		if told.is_empty() or sentence != told {
			sentence
		} else {
			Str.join_with(Outcome.own_limits(data, row).keep_if(|l| l.weight != Scope).map(|l| l.says), " ")
		}
	}

	## One cause is said once for the rows that share it, and on the row when
	## there is only one. A limit of the row's own is never left out.
	expect {
		row = |id| [("target_id", id), ("kind", "profile"), ("status", "verified"), ("trust_level", "full")]
		note = [("target_id", "2"), ("severity", "caveat"), ("code", "stacks_incomplete"), ("message", "Only 58% of the CPU samples have a stack.")]
		data = [("run_meta", [[("instrumented", "1")]]), ("notes", [note])]
		both = SuiteView.split_shared(data, [row("1"), row("2")]).together
		alone = SuiteView.split_shared(data, [row("2")])
		both.said.starts_with("Fuzzing instrumentation was on")
			and both.rows.map(|r| SuiteView.row_reason(data, r, both.said)) == ["", "Only 58% of the CPU samples have a stack."]
			and alone.together.rows.is_empty()
			and alone.apart.rows.map(|r| SuiteView.row_reason(data, r, alone.apart.said).starts_with("Fuzzing instrumentation was on")) == [True]
	}

	check_row : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str), Engine.Cell(st, Str), Signal(ctx, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	check_row = |data, item, token, ahead, told| {
		href = item.map2(token, SuiteView.target_href)
		reading = data.map2(item, Outcome.target)
		limit = data.map2(item, Outcome.limit_beside_failure)
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.class("suite-target"),
				Engine.ref_s(item.map(|r| SuiteView.row_ref(Decode.text(r, "target_id")))),
				Engine.test_id("suite-target"),
				Engine.on("pointerenter", Engine.handle_by(href, |to, _| [ahead.set(to)])),
				Engine.on("focus", Engine.handle_by(href, |to, _| [ahead.set(to)])),
			],
			[
				Html.div(
					"suite-target-identity",
					[
						Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
						Html.span_s(
							data.map2(
								item,
								|doc, row| {
									kind = Outcome.kind_name(Outcome.kind_of(doc, row))
									module_ = Decode.text(row, "module_hint")
									measured = ProfileView.overview_line(doc, Decode.text(row, "target_id"))
									Str.join_with([kind, module_, measured].drop_if(Str.is_empty), " · ")
								},
							),
							[Engine.class("suite-kind")],
						),
					],
				),
				CheckPage.badge(reading),
				Engine.element(
					"span",
					[Engine.class("suite-summary"), Engine.test_id("suite-reason")],
					[
						CheckPage.rich({ data, item, told }.Engine.Signal.map(|v| SuiteView.row_reason(v.data, v.item, v.told))),
						Engine.when(limit.map(|text| !text.is_empty()), || Engine.element("span", [Engine.class("check-limit")], [CheckPage.rich(limit)]), || Engine.text("")),
					],
				),
				Html.span_s(item.map(SuiteView.row_time), [Engine.class("suite-duration")]),
			],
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
																Engine.element("a", [Engine.attr_s("href", row.map2(token.lift_row().lift_row(), SuiteView.target_href))], [Engine.text_s(row.map(|r| Decode.text(r, "name")))]),
																Engine.text_s(
																	check.item().map2(
																		data.lift_row().lift_row(),
																		|c, d| {
																			kind = Outcome.kind_name(Outcome.kind_of(d, c.row))
																			if c.figure.is_empty() {
																				" (${kind})"
																			} else {
																				" (${kind}, ${c.figure})"
																			}
																		},
																	),
																),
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
				Html.h2("What each module is checked with", ""),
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
				Engine.element("th", [Engine.attr("scope", "row")], [Engine.text_s(name.map2(entries, |current, rows| SuiteView.module_title(current, rows.len())))]),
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
								Html.span_s(column.field(|(_, label)| label), [Engine.class("suite-matrix-kind"), Engine.attr("aria-hidden", "true")]),
								Engine.when(
									matching.map(|rows| rows.is_empty()),
									|| Engine.element("span", [Engine.class("muted")], [Engine.element("span", [Engine.attr("aria-hidden", "true")], [Engine.text("–")]), Engine.element("span", [Engine.class("visually-hidden")], [Engine.text("No target recorded")])]),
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
												Engine.attr_s("aria-label", doc.map2(item, |d, r| "${Decode.text(r, "name")} (${Outcome.kind_name(Outcome.kind_of(d, r))}): ${Outcome.target(d, r).badge}")),
											],
											[
												Engine.element("span", [Engine.class_s(doc.map2(item, |d, r| "suite-dot ${Outcome.tone_class(Outcome.target(d, r).tone)}")), Engine.attr("aria-hidden", "true")], []),
												Engine.text_s(item.map(|r| Decode.text(r, "name"))),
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
					[Engine.class("suite-matrix-absent"), Engine.attr("aria-hidden", "true")],
					[
						Engine.text_s(
							absent.map(
								|labels| if labels.is_empty() {
									""
								} else {
									"No target recorded: ${Str.join_with(labels, ", ")}"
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

	## `held` keeps the order of the run after a run that the reader watched, so
	## that no row moves until they ask for it.
	Panel : { filter : Str, outcome : Str, query : Str, held : Bool }

	initial : SuiteView.Panel
	initial = { filter: "", outcome: SuiteView.every_result, query: "", held: False }

	is_filtered : SuiteView.Panel -> Bool
	is_filtered = |s| { ..s, held: False } != SuiteView.initial

	shown_rows : Decode.Slice, List(Decode.Row), SuiteView.Panel -> List(Decode.Row)
	shown_rows = |data, rows, s| SuiteView.visible(data, rows, s.filter, s.outcome, s.query)

	## The names of elements that take the focus when the reader comes back.
	row_ref : Str -> Str
	row_ref = |id| "check-${id}"

	count_ref = "suite-match-count"

	## What the way back from a check leads to.
	way_back : Decode.Slice, List(Decode.Row), SuiteView.Panel -> Str
	way_back = |data, rows, s| if SuiteView.is_filtered(s) and !rows.is_empty() {
		"Back to ${Fmt.plural(SuiteView.shown_rows(data, rows, s).len(), "match", "matches")}"
	} else {
		"All targets"
	}

	expect {
		rows = ["count to six", "count four", "sort"].map_with_index(|name, i| [("target_id", i.to_str()), ("kind", "fuzz"), ("name", name)])
		["count", "sort", ""].map(|query| SuiteView.way_back([], rows, { ..SuiteView.initial, query })) == ["Back to 2 matches", "Back to 1 match", "All targets"]
	}

	without_filters : SuiteView.Panel -> SuiteView.Panel
	without_filters = |s| { ..SuiteView.initial, held: s.held }

	reset : Engine.State(ctx, SuiteView.Panel) -> Elem(ctx)
	reset = |panel| Html.button("Reset filters", [Engine.test_id("suite-reset-empty")], panel.update(SuiteView.without_filters))

	overview_tab : Route.Page -> Str
	overview_tab = |page| match page {
		Modules => "coverage"
		Sql => "sql"
		_ => "checks"
	}

	overview_tab_link : Route.Page, Str, Signal(ctx, Str), Signal(ctx, Str), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview_tab_link = |page, id, active_tab, token, label, go| {
		href = token.map(|tok| Route.link(page, tok))
		Engine.element(
			"a",
			[
				Engine.attr_s("href", href),
				Engine.attr_presence(
					"aria-current",
					active_tab.map(
						|t| if t == id {
							Present("page")
						} else {
							Absent
						},
					),
				),
				Engine.class_s(
					active_tab.map(
						|t| if t == id {
							"tab active"
						} else {
							"tab"
						},
					),
				),
				Engine.on_click(
					Engine.handle_by(
						href,
						|url, click| if click.ctrl or click.meta or click.shift or click.alt {
							[]
						} else {
							go(Route.parse(url))
						},
					),
				),
			],
			[Engine.text(label)],
		)
	}

	rows_of : Signal(ctx, Decode.Slice), Signal(ctx, SuiteView.Part), Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	rows_of = |data, part, token, ahead| Html.div(
		"",
		[
			Engine.when(part.map(|p| !p.said.is_empty()), || Engine.element("p", [Engine.class("suite-shared"), Engine.test_id("suite-shared")], [CheckPage.rich(part.map(|p| "The next ${Fmt.plural(p.rows.len(), "target", "targets")}: ${Outcome.lower_first(p.said)}"))]), || Engine.text("")),
			Engine.each(part.map(|p| Engine.Rows.distinct(p.rows, |r| Decode.text(r, "target_id"))), |r| SuiteView.check_row(data.lift_row(), r.item(), token.lift_row(), ahead, part.lift_row().map(|p| p.said))),
		],
	)

	overview : Signal(ctx, Decode.Slice), Signal(ctx, Route.Location), Engine.State(ctx, SuiteView.Panel), Engine.State(ctx, SqlView.State), Engine.Cell(st, Str), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview = |data, location, panel, sql, ahead, shortcut, go| {
		inventory = data.map(|d| Decode.rows(d, "targets"))
		token = location.map(|loc| loc.token)
		active_tab = location.map(|loc| SuiteView.overview_tab(loc.page))
		state = panel.signal()
		open = data.map(|d| Outcome.run_of(d) == Going)
		in_order = open.map2(state, |going, s| going or s.held)
		shown = { data, inventory, state }.Engine.Signal.map(|v| SuiteView.shown_rows(v.data, v.inventory, v.state))
		Html.div(
			"",
			[
				Engine.element(
					"header",
					[
						Engine.class_s(
							in_order.map(
								|live| if live {
									"suite-run-heading suite-live"
								} else {
									"suite-run-heading"
								},
							),
						),
					],
					[
						Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(data.map2(inventory, SuiteView.headline))]),
						Html.p_s(data.map2(inventory, SuiteView.run_state), [Engine.test_id("suite-run-state")]),
						Html.p_s(data.map2(inventory, SuiteView.counts), [Engine.test_id("suite-counts")]),
					],
				),
				Engine.element(
					"nav",
					[Engine.class("tabs suite-lens-tabs"), Engine.attr("aria-label", "Report views")],
					[
						SuiteView.overview_tab_link(Suite, "checks", active_tab, token, "Targets", go),
						SuiteView.overview_tab_link(Modules, "coverage", active_tab, token, "By module", go),
						SuiteView.overview_tab_link(Sql, "sql", active_tab, token, "Query with SQL", go),
					],
				),
				Engine.switch(
					active_tab,
					["checks", "coverage", "sql"],
					|tab| if tab == "sql" {
						SqlView.view(token, shortcut, data, sql)
					} else if tab == "coverage" {
						Html.div("suite-checks", [SuiteView.matrix(data, inventory, token), SuiteView.experimental({})])
					} else {
						Html.div(
							"suite-checks",
							[
								Engine.when(
									inventory.map(|all| all.len() > 2),
									|| Html.div(
										"suite-check-tools",
										[
											Html.div(
												"suite-filters",
												SuiteView.filters.map(
													|(kind, label)| Engine.when(
														data.map2(inventory, |d, all| kind.is_empty() or all.any(|r| Outcome.kind_of(d, r).starts_with(kind))),
														|| Html.button(
															label,
															[
																Engine.class_s(
																	state.map(
																		|s| if s.filter == kind {
																			"active"
																		} else {
																			""
																		},
																	),
																),
																Engine.attr_s(
																	"aria-pressed",
																	state.map(
																		|s| if s.filter == kind {
																			"true"
																		} else {
																			"false"
																		},
																	),
																),
															],
															panel.update(|s| { ..s, filter: kind }),
														),
														|| Engine.text(""),
													),
												),
											),
											# The same choice as the buttons, where they would take several rows.
											Html.div(
												"suite-kind-pick",
												[
													Html.select(
														Engine.const("Filter by kind"),
														state.map(|s| s.filter),
														data.map2(inventory, |d, all| Engine.Rows.distinct(SuiteView.filters.keep_if(|(kind, _)| kind.is_empty() or all.any(|r| Outcome.kind_of(d, r).starts_with(kind))).map(|(kind, _)| kind), |v| v)),
														{ key: |v| v, label: |v| (SuiteView.filters.find_first(|(kind, _)| kind == v and !v.is_empty()).map_ok(|(_, label)| label)) ?? "All kinds" },
														[Engine.test_id("suite-kind-pick")],
														panel.set_value(
															|s, event| match event {
																Chose(filter) => { ..s, filter }
																NotOffered => s
															},
														),
													),
												],
											),
											Html.select(
												Engine.const("Filter by result"),
												state.map(|s| s.outcome),
												{ data, inventory, state }.Engine.Signal.map(|v| Engine.Rows.distinct(SuiteView.choices(v.data, SuiteView.visible(v.data, v.inventory, v.state.filter, SuiteView.every_result, v.state.query), v.state.outcome), SuiteView.choice)),
												{ key: SuiteView.choice, label: |v| v },
												[Engine.test_id("suite-outcome")],
												panel.set_value(
													|s, event| match event {
														Chose(label) => { ..s, outcome: SuiteView.choice(label) }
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
													Engine.attr("placeholder", "Name, module or result"),
												],
												panel.set_value(|s, query| { ..s, query }),
											),
											Html.span_s(
												shown.map2(inventory, |rows, all| "${rows.len().to_str()} of ${Fmt.plural(all.len(), "target", "targets")} shown"),
												[
													Engine.class("suite-match-count"),
													Engine.test_id("suite-match-count"),
													Engine.ref(SuiteView.count_ref),
													Engine.attr("tabindex", "-1"),
													Engine.attr("role", "status"),
													Engine.attr_s("style", inventory.map(|all| "min-width:${(all.len().to_str().count_utf8_bytes() * 2 + 17).to_str()}ch")),
												],
											),
											# Always there, so that the controls beside it stay in place.
											Html.button(
												"Reset filters",
												[
													Engine.test_id("suite-reset"),
													SuiteView.shown_when(state.map2(shown, |s, rows| SuiteView.is_filtered(s) and !rows.is_empty())),
												],
												panel.update(SuiteView.without_filters),
											),
										],
									),
									|| Engine.text(""),
								),
								Engine.when(
									shown.map2(inventory, |rows, all| rows.is_empty() and !all.is_empty()),
									|| Html.div("toolbar", [Html.p("No targets match these filters.", "muted"), SuiteView.reset(panel)]),
									|| Engine.text(""),
								),
								Engine.when(
									in_order,
									|| Html.div(
										"suite-group suite-live",
										[
											Html.div(
												"suite-live-head",
												[
													Html.h2("In the order of the run", ""),
													Html.button("Group by result", [Engine.test_id("suite-group"), SuiteView.shown_when(open.map(|going| !going))], panel.update(|s| { ..s, held: False })),
												],
											),
											Html.div("", [Engine.each(shown.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))), |r| SuiteView.check_row(data.lift_row(), r.item(), token.lift_row(), ahead, Engine.const("")))]),
										],
									),
									|| Html.div(
										"",
										SuiteView.parts.map(
											|g| {
												rows = data.map2(shown, |d, all| all.keep_if(|row| g.of.contains(SuiteView.group_of(d, row))))
												Engine.when(
													rows.map(|rs| !rs.is_empty()),
													|| Html.div(
														"suite-group",
														[
															Html.div(
																"suite-group-head",
																[
																	Engine.element("h2", [], [Engine.text_s(rows.map(|rs| "${g.title} (${rs.len().to_str()})"))]),
																	Engine.element("span", [Engine.class("suite-kind")], [Engine.text("Target time")]),
																],
															),
															SuiteView.rows_of(data, data.map2(rows, |d, rs| SuiteView.split_shared(d, rs).apart), token, ahead),
															SuiteView.rows_of(data, data.map2(rows, |d, rs| SuiteView.split_shared(d, rs).together), token, ahead),
														],
													),
													|| Engine.text(""),
												)
											},
										),
									),
								),
								SuiteView.not_checked(data, inventory, token),
								SuiteView.about_run(data, inventory, token),
								SuiteView.experimental({}),
							],
						)
					},
				),

			],
		)
	}
}
