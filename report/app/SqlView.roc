import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Fmt
import Outcome
import ReportTable
import Route

SqlView := [].{

	## `query` is the text in the editor and `execute` the statement that was
	## run last, with its name. Both outlive the view, so that a look at another
	## part of the report loses nothing.
	##
	## `written` holds every text that the report put in the editor, exactly as
	## it did. Any other text is the reader's, and goes into `drafts` when
	## something replaces it. The newest is the first.
	##
	## `page` is the page of the result that is shown, and `opened` the link in
	## it that was followed last, with the run of the query it belongs to.
	##
	## `editing` keeps the editor open where a small screen folds it away.
	State : {
		query : Str,
		execute : Str,
		label : Str,
		serial : U64,
		result : [Idle, Running, Failed(Str), Done(Decode.SqlResult(Decode.SqlCell))],
		written : List(Str),
		drafts : List(Str),
		case : Str,
		as_lists : Bool,
		editing : Bool,
		page : U64,
		opened : { serial : U64, place : ReportTable.Place, id : Str },
	}

	initial : SqlView.State
	initial = { query: SqlView.overview, execute: "", label: "", serial: 0, result: Idle, written: [SqlView.overview], drafts: [], case: "", as_lists: False, editing: False, page: 0, opened: { serial: 0, place: { row: 0, column: 0 }, id: "" } }

	Preset : { label : Str, sql : Str, note : Str }

	overview = "SELECT o.target_id, o.name, ${SqlView.kinds("o")},\n  o.status, o.trust_level, o.duration_ms, o.summary_line\nFROM v_suite_overview AS o ORDER BY o.seq_order"

	## The recorded kind, which `WHERE` can use, and the word for it on every
	## page, for a table alias that has `target_id` and `kind`. A trace is
	## recorded as a fuzz target with a note.
	kinds : Str -> Str
	kinds = |table| {
		whens = |stored| Str.join_with(stored.map(|kind| "WHEN '${kind}' THEN '${Outcome.kind_name(kind)}'"), " ")
		checks = whens(["solve", "model_explore", "model_mutants", "fuzz_mutants"])
		costs = whens(["bench_workload", "bench_scenario", "profile"])
		is_trace = "EXISTS (SELECT 1 FROM notes AS n WHERE n.target_id = ${table}.target_id AND n.code = 'trace_target')"
		"${table}.kind AS stored_kind,\n  CASE ${table}.kind ${checks}\n    ${costs}\n    ELSE CASE WHEN ${is_trace} THEN '${Outcome.kind_name("trace_replay")}' ELSE '${Outcome.kind_name("fuzz")}' END END AS display_kind"
	}

	## Every required goal that no passing input or state reached, and why, in
	## the words of the target's own page. A goal that nothing tried has no
	## count: a trace without a recording evaluates none, and an interrupted
	## target may not get to them. The goals of a model come with the limit
	## that ended its search.
	goals =
		\\SELECT g.target_id, t.name AS target_name, ${SqlView.kinds("t")},
		\\  g.goal_name, g.evaluation, g.hits, g.search_limit, t.status
		\\FROM (
		\\  SELECT target_id, name AS goal_name, NULL AS search_limit,
		\\    CASE WHEN tried THEN hit_inputs END AS hits,
		\\    CASE
		\\      WHEN hit_inputs > 0 THEN 'Reached only by a failing input'
		\\      WHEN NOT tried AND status IN ('pending', 'running', 'error') THEN 'Not checked'
		\\      WHEN NOT tried THEN 'Not evaluated'
		\\      WHEN status = 'running' THEN 'Not reached yet'
		\\      WHEN status = 'error' THEN 'Not reached before the target stopped'
		\\      ELSE 'Not reached'
		\\    END AS evaluation
		\\  FROM (
		\\    SELECT f.target_id, f.name, f.hit_inputs, a.status,
		\\      f.hit_inputs > 0 OR a.fuzz_attempted > 0 OR a.fuzz_examples_total > 0 AS tried
		\\    FROM fuzz_goals AS f JOIN v_assurance_summary AS a ON a.target_id = f.target_id
		\\    WHERE f.required = 1 AND f.reached = 0
		\\  )
		\\  UNION ALL
		\\  SELECT r.target_id, r.name, m.bounded_reason, r.hit_count,
		\\    CASE
		\\      WHEN r.verdict = 'unreached' AND m.extent = 'Exhausted' THEN 'Never reached'
		\\      WHEN r.verdict IN ('unreached', 'unreached_bounded') THEN 'Not reached in the part checked'
		\\      WHEN r.verdict = 'unchecked' THEN 'Not checked'
		\\      ELSE r.verdict
		\\    END
		\\  FROM model_rules AS r LEFT JOIN model_runs AS m ON m.target_id = r.target_id
		\\  WHERE r.rule_kind IN ('sometimes', 'step_sometimes') AND r.verdict <> 'reached'
		\\) AS g JOIN targets AS t ON t.target_id = g.target_id
		\\ORDER BY t.seq_order, g.goal_name

	## The saved queries that fit this recording. One without speed readings
	## is not offered any, and one of roc-star 0.11 has no failure reasons.
	presets : Decode.Slice -> List(SqlView.Preset)
	presets = |data| {
		reason = if Decode.rows(data, "targets").any(|r| !Decode.text(r, "failure_reason").is_empty()) {
			"COALESCE(q.failure_reason, q.summary_line) AS reason"
		} else {
			"q.summary_line AS reason"
		}
		by_case = |figures| "SELECT target_id, case_id, min(label) AS label, count(*) AS runs, ${figures}\nFROM v_bench_run_health GROUP BY target_id, case_id\nORDER BY target_id, case_id"
		runs_by_case = if SqlView.counts_speed(data) {
			{ label: "CPU speed by case", sql: by_case("count(effective_ghz) AS speed_readings,\n  min(effective_ghz) AS slowest_ghz, max(effective_ghz) AS fastest_ghz, min(ns) AS fastest_ns, max(ns) AS slowest_ns"), note: "" }
		} else {
			{ label: "Run times by case", sql: by_case("min(ns) AS fastest_ns, round(avg(ns), 1) AS mean_ns, max(ns) AS slowest_ns"), note: "Hardware counters were unavailable. This recording contains elapsed times." }
		}
		[
			{ label: "Suite overview", sql: SqlView.overview, note: "" },
			{ label: "Evidence summary", sql: "SELECT target_id, name, status, trust_level, evidence_summary\nFROM v_assurance_summary ORDER BY seq_order", note: "" },
			{ label: "Targets needing attention", sql: "SELECT q.target_id, q.target_name, ${SqlView.kinds("q")},\n  q.status, ${reason}, q.repair_class, q.failure_mode\nFROM v_repair_queue AS q\nWHERE q.status IN ('finding', 'error', 'inconclusive')\nORDER BY q.priority, q.seq_order", note: "" },
			{ label: "Mutation scores", sql: "SELECT target_id, target_name, baseline_ok, total_mutants, killed_mutants, survived_mutants, mutation_score_pct\nFROM v_spec_mutation_score ORDER BY mutation_score_pct, target_id", note: "" },
			runs_by_case,
			{ label: "Bench case summary", sql: "SELECT target_id, case_id, label, x_value, runs, metric, median, iqr, ci_low, ci_high\nFROM v_bench_case_summary ORDER BY case_id, metric", note: "" },
			{ label: "Unreached and unevaluated goals", sql: SqlView.goals, note: "Goals of fuzz targets, traces and models." },
			{ label: "Proof solver usage", sql: "SELECT target_id, target_name, claim_name, verdict, clauses, conflicts, conflict_budget, budget_pct\nFROM v_solve_pressure ORDER BY budget_pct DESC, claim_id", note: "" },
			{ label: "List all tables", sql: "SELECT type, name FROM sqlite_schema WHERE type IN ('table', 'view') ORDER BY type, name", note: "" },
		]
	}

	## Whether the machine gave the counters that a speed is worked out from.
	counts_speed : Decode.Slice -> Bool
	counts_speed = |data| {
		backend = Decode.text(Decode.first(data, "run_meta"), "counter_backend")
		!["", "none"].contains(backend) and !Decode.rows(data, "notes").any(|n| Decode.text(n, "code") == "no_pmu")
	}

	expect {
		names = |backend| SqlView.presets([("run_meta", [[("counter_backend", backend)]])]).map(|p| p.label)
		names("none").contains("Run times by case") and !names("none").contains("CPU speed by case") and names("perf").contains("CPU speed by case")
	}

	## The runs of one case. The slowest come first, so that a run which a chart
	## leaves out is found.
	runs_of : Str -> SqlView.Preset
	runs_of = |id| { label: "Runs of case ${id}, the slowest first", sql: "SELECT target_id, case_id, run_idx, ns, instructions, cycles, effective_ghz\nFROM v_bench_run_health WHERE case_id = ${id}\nORDER BY ns DESC, run_idx", note: "" }

	run : SqlView.State, Str -> SqlView.State
	run = |s, label| if s.query.trim().is_empty() {
		s
	} else {
		{ ..s, execute: s.query, label, page: 0, serial: s.serial + 1, result: Running }
	}

	## The name of a statement that the reader runs as it is in the editor.
	name_of : List(SqlView.Preset), Str -> Str
	name_of = |saved, sql| saved.find_first(|p| p.sql == sql).map_ok(|p| p.label) ?? "custom query"

	## Whether the reader wrote the text in the editor.
	is_own : SqlView.State -> Bool
	is_own = |s| !s.query.trim().is_empty() and !s.written.contains(s.query)

	## Put `text` in the editor, and keep the reader's own text that was there.
	put : SqlView.State, Str -> SqlView.State
	put = |s, text| {
		others = s.drafts.drop_if(|draft| draft == text or draft == s.query)
		{
			..s,
			query: text,
			drafts: if SqlView.is_own(s) and s.query != text {
				others.prepend(s.query)
			} else {
				others
			},
		}
	}

	## Put a query of the report in the editor.
	load : SqlView.State, SqlView.Preset -> SqlView.State
	load = |s, preset| {
		kept = { ..SqlView.put(s, preset.sql), editing: False }
		if s.written.contains(preset.sql) {
			kept
		} else {
			{ ..kept, written: kept.written.append(preset.sql) }
		}
	}

	## Put the newest draft back. The reader's own text in the editor waits
	## last, so that doing this again leads through all of them.
	restore : SqlView.State -> SqlView.State
	restore = |s| match s.drafts {
		[draft, .. as others] => {
			..s,
			query: draft,
			drafts: if SqlView.is_own(s) {
				others.append(s.query)
			} else {
				others
			},
		}
		[] => s
	}

	## The statement that the result on screen belongs to.
	revert : SqlView.State -> SqlView.State
	revert = |s| SqlView.put(s, s.execute)

	## Whether a small screen can fold the editor away: it holds a query of the
	## report, and the result below is that query's. Text that would be out of
	## sight otherwise, the reader's own or one that has not run, stays open.
	folds : SqlView.State -> Bool
	folds = |s| s.query == s.execute and s.written.contains(s.query) and (
		match s.result {
			Done(_) => True
			_ => False
		}
	)

	expect {
		empty = Done({ columns: [], rows: [], elapsed_ms: 1, truncated: False })
		saved = { ..SqlView.run(SqlView.load(SqlView.initial, SqlView.runs_of("1")), ""), result: empty }
		own = SqlView.run({ ..saved, query: "SELECT 1" }, "")
		SqlView.folds(saved)
			and [{ ..saved, query: "SELECT 1" }, { ..own, result: empty }, { ..saved, result: Failed("") }, { ..saved, result: Running }, SqlView.load(saved, SqlView.runs_of("2")), SqlView.initial].all(|s| !SqlView.folds(s))
	}

	## Nothing that puts a text in the editor costs a draft or runs a query.
	expect {
		saved = SqlView.presets([])
		(first, other) = match saved {
			[a, b, ..] => (a, b)
			_ => (SqlView.runs_of("1"), SqlView.runs_of("2"))
		}
		typed = |s, query| { ..s, query }
		one = typed(load(typed(SqlView.initial, "SELECT 1"), other), "SELECT 2")
		back = restore(one)
		# A third draft, while two wait.
		three = load(typed(load(one, first), "SELECT 3"), other)
		turns = [restore(three), restore(restore(three)), restore(restore(restore(three)))].map(|s| s.query)
		(back.query, back.drafts) == ("SELECT 1", ["SELECT 2"])
			and (restore(back).query, restore(back).drafts) == ("SELECT 2", ["SELECT 1"])
			and restore(back).serial == one.serial
			and turns == ["SELECT 3", "SELECT 2", "SELECT 1"]
			and SqlView.revert(typed(SqlView.run(typed(SqlView.initial, "SELECT 1"), ""), "SELECT 2")).drafts == ["SELECT 2"]
			and load(load(SqlView.initial, other), first).drafts.is_empty()
	}

	## The report's text for a case is not a draft, and the same text with an
	## edit in any line is.
	expect {
		runs = SqlView.runs_of("14")
		after = |query| SqlView.load({ ..SqlView.load(SqlView.initial, runs), query }, SqlView.runs_of("6")).drafts
		edited = runs.sql.replace_each("= 14", "= 14 AND ns > 5000")
		after(runs.sql).is_empty() and after(edited) == [edited] and after("${runs.sql}\nLIMIT 5").len() == 1
	}

	cell : (Decode.SqlCell, Str) -> ReportTable.Cell
	cell = |(value, href)| match value {
		Null => { text: "NULL", placeholder: True, href: "" }
		Value("") => { text: "''", placeholder: True, href: "" }
		Value(text) => { text, placeholder: False, href }
	}

	## A `target_id` leads to the check that it names.
	linked : Decode.SqlResult(Decode.SqlCell), List(Decode.Row), Str -> List(List((Decode.SqlCell, Str)))
	linked = |result, checks, token| {
		at = result.columns.find_first_index(|name| name == "target_id")
		hrefs = Dict.from_list(checks.map(|r| (Decode.text(r, "target_id"), Route.link(Route.target(Decode.text(r, "kind"), Decode.uint(r, "target_id")), token))))
		result.rows.map(
			|row| row.map_with_index(
				|value, i| match (at, value) {
					(Ok(column), Value(id)) if column == i => (value, hrefs.get(id) ?? "")
					_ => (value, "")
				},
			),
		)
	}

	expect {
		result = { columns: ["target_id", "n"], rows: [[Value("19"), Value("19")], [Value("11"), Null], [Value("4"), Null]], elapsed_ms: 1, truncated: False }
		checks = [("11", "fuzz"), ("19", "profile")].map(|(id, kind)| [("target_id", id), ("kind", kind)])
		SqlView.linked(result, checks, "k").map(|r| r.map(|(_, href)| href)) == [["#/profile/19?token=k", ""], ["#/fuzz/11?token=k", ""], ["", ""]]
	}

	value_at : SqlView.State, ReportTable.Place -> Str
	value_at = |s, place| match s.result {
		Done(d) => match (d.rows.get(place.row) ?? []).get(place.column) {
			Ok(Value(text)) => text
			_ => ""
		}
		_ => ""
	}

	## The name that a cell with a link takes the focus under.
	place_ref : ReportTable.Place -> Str
	place_ref = |place| "sql-cell-${place.row.to_str()}-${place.column.to_str()}"

	name_ref = "suite-sql-name"

	## Where the focus goes when the reader comes back to the result: the link
	## that was followed, or the heading when that link is not on screen. The
	## place decides, because several rows can lead to one target.
	return_ref : SqlView.State -> Str
	return_ref = |s| {
		at = s.opened
		if s.serial == 0 {
			""
		} else if at.serial == s.serial and !at.id.is_empty() and SqlView.value_at(s, at.place) == at.id and s.page == at.place.row // ReportTable.page_rows {
			SqlView.place_ref(at.place)
		} else {
			SqlView.name_ref
		}
	}

	held : Engine.State(ctx, SqlView.State) -> ReportTable.Held(ctx, SqlView.State)
	held = |state| {
		state,
		page: |s| s.page,
		turn: |s, page| { ..s, page },
		opened: |s, place| { ..s, opened: { serial: s.serial, place, id: SqlView.value_at(s, place) } },
		name: SqlView.place_ref,
	}

	expect {
		rows = List.repeat([Value("2"), Value("7")], 40)
		shown = { ..SqlView.initial, serial: 3, page: 1, result: Done({ columns: ["case_id", "target_id"], rows, elapsed_ms: 1, truncated: False }) }
		followed = |row| { ..shown, opened: { serial: 3, place: { row, column: 1 }, id: "7" } }
		SqlView.return_ref(followed(35)) == "sql-cell-35-1"
			# Another page, another run of a query, other data, no link followed, no result.
			and [followed(5), { ..followed(35), serial: 4 }, { ..followed(35), result: Running }, shown].all(|s| SqlView.return_ref(s) == SqlView.name_ref)
			and SqlView.return_ref(SqlView.initial).is_empty()
			and SqlView.run(followed(35), "").page == 0
	}

	row_limit = 5000

	## How much of the result this is, in one line.
	extent : Decode.SqlResult(Decode.SqlCell) -> Str
	extent = |d| {
		size = Fmt.plural(d.rows.len(), "row", "rows")
		if d.truncated {
			"First ${size} shown · more available · ${d.elapsed_ms.to_str()} ms"
		} else {
			"${size} · ${d.elapsed_ms.to_str()} ms"
		}
	}

	## What to do about a result that was cut, by the limit that cut it.
	advice : Decode.SqlResult(Decode.SqlCell) -> Str
	advice = |d| if !d.truncated {
		""
	} else if d.rows.len() >= SqlView.row_limit {
		"The result stopped at the limit of ${Fmt.grouped(SqlView.row_limit)} rows, and the pages below hold only these. Group the rows with GROUP BY, or narrow them with WHERE."
	} else {
		"The result stopped at the limit of 8 MiB, and the pages below hold only these rows. Select fewer or shorter columns."
	}

	expect {
		result = |n, truncated| { columns: ["x"], rows: List.repeat([Null], n), elapsed_ms: 2, truncated }
		SqlView.extent(result(5000, False)) == "5,000 rows · 2 ms" and SqlView.advice(result(5000, False)).is_empty()
			and SqlView.extent(result(5000, True)) == "First 5,000 rows shown · more available · 2 ms" and SqlView.advice(result(5000, True)).contains("GROUP BY")
			and SqlView.advice(result(12, True)).contains("8 MiB")
	}

	## The cases a grouped result lists, as "1 size 2048".
	## Several targets can have a case of one size, so each names its target.
	cases : Decode.SqlResult(Decode.SqlCell), List(Decode.Row) -> List((Str, Str))
	cases = |d, inventory| {
		names = Dict.from_list(inventory.map(|t| (Decode.text(t, "target_id"), "${Outcome.numbered(t)} · ${Decode.text(t, "name")} · ")))
		at = |name| d.columns.find_first_index(|c| c == name)
		match (at("case_id"), at("label"), at("runs"), at("metric")) {
			(Ok(id), Ok(label), Ok(_), Err(_)) => d.rows.fold(
				[],
				|out, row| match (row.get(id), row.get(label)) {
					(Ok(Value(key)), Ok(Value(text))) => {
						owner = match at("target_id").map_ok(|i| row.get(i)) {
							Ok(Ok(Value(target))) => names.get(target) ?? ""
							_ => ""
						}
						out.append((key, "${owner}${text} (case ${key})"))
					}
					_ => out
				},
			)
			_ => []
		}
	}

	expect {
		result = { columns: ["target_id", "case_id", "label", "runs"], rows: [[Value("7"), Value("12"), Value("size 4096"), Value("3")]], elapsed_ms: 1, truncated: False }
		SqlView.cases(result, [[("target_id", "7"), ("name", "count")]]) == [("12", "Target 07 · count · size 4096 (case 12)")]
	}

	truth : Bool -> Str
	truth = |yes| if yes {
		"true"
	} else {
		"false"
	}

	view : Signal(ctx, Str), Str, Signal(ctx, Decode.Slice), Engine.State(ctx, SqlView.State) -> Elem(ctx)
	view = |token, shortcut, data, panel| {
		state = panel.signal()
		query = state.map(|s| s.query)
		saved = data.map(SqlView.presets)
		stale = state.map(|s| s.serial > 0 and s.query != s.execute)
		# Nothing is asked for when the view comes back with its answer.
		posted = state.map(|s| (s.serial, s.execute, s.result == Running)).map2(token, |(serial, text, waiting), key| (serial, text, key, waiting))
		run_draft = |s, all| SqlView.run(s, SqlView.name_of(all, s.query))
		done = state.map(
			|s| match s.result {
				Done(d) => d
				_ => { columns: [], rows: [], elapsed_ms: 0, truncated: False }
			},
		)
		Html.div(
			"suite-panel suite-sql-view",
			[
				Html.h2("Query recorded data (SQL)", ""),
				Html.p("Choose a query to run it, or write one read-only SELECT. Results are limited to 5,000 rows, 8 MiB and 2 seconds.", "muted suite-sql-wide"),
				Html.div(
					"toolbar suite-sql-saved",
					[
						Engine.each(
							saved.map(|all| Engine.Rows.distinct(all, |p| p.label)),
							|entry| {
								preset = entry.item()
								Html.button_s(
									preset.map(|p| p.label),
									[
										Engine.class_s(
											state.lift_row().map2(
												preset,
												|s, p| if s.serial > 0 and s.execute == p.sql {
													"chip active"
												} else {
													"chip"
												},
											),
										),
										Engine.attr_presence(
											"aria-current",
											state.lift_row().map2(
												preset,
												|s, p| if s.serial > 0 and s.execute == p.sql {
													Present("true")
												} else {
													Absent
												},
											),
										),
										Engine.attr_s("title", preset.map(|p| p.sql)),
									],
									panel.lift_row().update_by(preset, |s, p| SqlView.run(SqlView.load(s, p), p.label)),
								)
							},
						),
					],
				),
				# The same queries where the buttons would fill the screen. This one
				# only fills the editor.
				Html.div(
					"suite-sql-pick",
					[
						Html.p("Choose a saved query, then press Run query.", "muted"),
						Html.select(
							Engine.const("Saved query"),
							saved.map2(query, |all, text| SqlView.name_of(all, text)),
							saved.map(|all| Engine.Rows.distinct(all.map(|p| p.label).append("custom query"), |v| v)),
							{
								key: |v| v,
								label: |v| if v == "custom query" {
									"Custom query"
								} else {
									v
								},
							},
							[Engine.test_id("suite-sql-pick")],
							panel.set_value_by(
								saved,
								|s, all, event| match event {
									Chose(name) => match all.find_first(|p| p.label == name) {
										Ok(p) => SqlView.load(s, p)
										Err(_) => s
									}
									NotOffered => s
								},
							),
						),
					],
				),
				Html.div_attrs(
					[
						Engine.attr("id", "suite-sql-editor"),
						Engine.class_s(
							state.map(
								|s| if SqlView.folds(s) and !s.editing {
									"suite-sql-folded"
								} else {
									""
								},
							),
						),
					],
					[
						Html.textarea(
							Engine.const("SQL query"),
							query,
							[
								Engine.test_id("suite-sql-text"),
								Engine.class("suite-sql"),
								Engine.attr("spellcheck", "false"),
								Engine.attr_presence(
									"aria-describedby",
									stale.map(
										|old| if old {
											Present("suite-sql-stale")
										} else {
											Absent
										},
									),
								),
								Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([Engine.Chord.plain("Enter").primary()])) }, panel.update_by(saved, |s, all| { ..run_draft(s, all), editing: True })),
							],
							panel.set_value(|s, text| { ..s, query: text, editing: True }),
						),
					],
				),
				Html.div(
					"toolbar",
					[
						Html.action_button(Engine.const("Run query"), query.map(|text| text.trim().is_empty()), [Engine.test_id("suite-sql-run"), Engine.class("suite-sql-run")], panel.update_by(saved, run_draft)),
						Engine.when(
							state.map(SqlView.folds),
							|| Html.button(
								"Edit SQL",
								[
									Engine.class("suite-sql-edit"),
									Engine.attr("aria-controls", "suite-sql-editor"),
									Engine.attr_s("aria-expanded", state.map(|s| SqlView.truth(s.editing))),
								],
								panel.update(|s| { ..s, editing: !s.editing }),
							),
							|| Engine.text(""),
						),
						match shortcut.split_first(" ") {
							Ok({ before, after }) => Engine.element("span", [Engine.class("muted suite-sql-keys")], [Engine.element("kbd", [], [Engine.text(before)]), Engine.text(" ${after}")])
							Err(_) => Engine.element("kbd", [Engine.class("suite-sql-keys")], [Engine.text(shortcut)])
						},
						Engine.when(
							state.map(|s| !s.drafts.is_empty()),
							|| Html.button("Restore saved draft", [Engine.test_id("suite-sql-restore"), Engine.attr_s("title", state.map(|s| s.drafts.first() ?? ""))], panel.update(SqlView.restore)),
							|| Engine.text(""),
						),
						Engine.when(
							stale,
							|| Html.div_attrs(
								[Engine.class("banner warn"), Engine.attr("id", "suite-sql-stale")],
								[
									Engine.text("Edits haven’t run yet. The output below belongs to the last query."),
									Html.button("Revert to displayed query", [Engine.test_id("suite-sql-revert")], panel.update(SqlView.revert)),
								],
							),
							|| Engine.text(""),
						),
					],
				),
				Engine.keep_current(
					posted,
					|(serial, text, key, waiting)| if serial == 0 or !waiting {
						[]
					} else {
						[Api.post_sql(key, text)]
					},
					panel.on_result(
						|s, _, answer_| {
							result = match Api.answer(answer_).map_ok(Decode.sql_cells) {
								Ok(Ok(found)) => Done(found)
								Ok(Err(why)) => Failed(why)
								Err(why) => Failed(why)
							}
							{ ..s, result }
						},
					),
				),
				Engine.element(
					"section",
					[Engine.class("suite-sql-results"), Html.aria_label("Query result")],
					[
						Engine.when(state.map(|s| s.serial > 0), || Engine.element("h3", [Engine.test_id("suite-sql-name"), Engine.ref(SqlView.name_ref), Engine.attr("tabindex", "-1")], [Engine.text_s(state.map(|s| "Last result · ${s.label}"))]), || Engine.text("")),
						Html.p_s(state.map2(saved, |s, all| if (s.serial > 0) (all.find_first(|p| p.sql == s.execute).map_ok(|p| p.note) ?? "") else ""), [Engine.class("check-note"), Engine.test_id("suite-sql-note")]),
						Html.p_s(done.map(SqlView.advice), [Engine.class("banner warn"), Engine.test_id("suite-sql-cut")]),
						Engine.when(
							done.map(|d| !SqlView.cases(d, []).is_empty()),
							|| {
								listed = done.map2(data, |d, whole| SqlView.cases(d, Decode.rows(whole, "targets")))
								chosen = listed.map2(
									state,
									|all, s| if all.any(|(id, _)| id == s.case) {
										s.case
									} else {
										all.first().map_ok(|(id, _)| id) ?? ""
									},
								)
								Html.div(
									"toolbar",
									[
										Html.select(
											Engine.const("Benchmark case"),
											chosen.map2(listed, |id, all| all.find_first(|(key, _)| key == id) ?? ("", "")),
											listed.map(|all| Engine.Rows.distinct(all, |(id, _)| id)),
											{ key: |(id, _)| id, label: |(_, text)| text },
											[Engine.test_id("suite-sql-case")],
											panel.set_value(
												|s, event| match event {
													Chose((id, _)) => { ..s, case: id }
													NotOffered => s
												},
											),
										),
										Html.button(
											"View runs for this case",
											[Engine.test_id("suite-sql-runs")],
											panel.update_by(
												chosen,
												|s, id| {
													preset = SqlView.runs_of(id)
													SqlView.run(SqlView.load(s, preset), preset.label)
												},
											),
										),
									],
								)
							},
							|| Engine.text(""),
						),
						Engine.when(
							state.map(
								|s| match s.result {
									Failed(_) => True
									_ => False
								},
							),
							|| Html.p_s(
								state.map(
									|s| match s.result {
										Failed(why) => why
										_ => ""
									},
								),
								[Engine.class("status error"), Engine.attr("role", "alert")],
							),
							|| Engine.text(""),
						),
						Engine.when(
							done.map(|d| d.columns.len() > 3 and !d.rows.is_empty()),
							|| Html.div_attrs(
								[Engine.class("bench-segment"), Engine.attr("role", "group"), Html.aria_label("Show the rows as")],
								[("Table", False), ("List", True)].map(
									|(name, lists)| Html.button(name, [Engine.attr_s("aria-pressed", state.map(|s| SqlView.truth(s.as_lists == lists)))], panel.update(|s| { ..s, as_lists: lists })),
								),
							),
							|| Engine.text(""),
						),
						# The one line that is announced.
						Html.p_s(
							state.map(
								|s| match s.result {
									Running => "Running query…"
									Done(d) => SqlView.extent(d)
									_ => ""
								},
							),
							[Engine.class("muted"), Engine.attr("role", "status"), Engine.test_id("suite-sql-extent")],
						),
						Engine.when(
							state.map(
								|s| match s.result {
									Done(_) => True
									_ => False
								},
							),
							|| Html.div_attrs(
								[
									Engine.class_s(
										state.map(
											|s| if s.as_lists {
												"suite-as-lists"
											} else {
												""
											},
										),
									),
								],
								[
									ReportTable.held_dynamic(
										SqlView.held(panel),
										done.map(|d| d.columns),
										{ done, data, token }.Engine.Signal.map(|v| SqlView.linked(v.done, Decode.rows(v.data, "targets"), v.token)),
										"No rows matched this query.",
										SqlView.cell,
									),
								],
							),
							|| Engine.text(""),
						),
					],
				),
			],
		)
	}
}
