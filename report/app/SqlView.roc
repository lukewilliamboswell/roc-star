import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Fmt
import ReportTable
import Route

SqlView := [].{

	## `query` is the draft and `execute` the statement that was run last, with
	## its name. Both outlive the view, so that a look at another part of the
	## report loses nothing. `replaced` is a draft that a saved query replaced.
	State : {
		query : Str,
		execute : Str,
		label : Str,
		serial : U64,
		result : [Idle, Running, Failed(Str), Done(Decode.SqlResult(Decode.SqlCell))],
		replaced : Str,
		case : Str,
		as_lists : Bool,
	}

	initial : SqlView.State
	initial = { query: SqlView.overview, execute: "", label: "", serial: 0, result: Idle, replaced: "", case: "", as_lists: False }

	Preset : { label : Str, sql : Str, note : Str }

	overview = "SELECT target_id, name, kind, status, trust_level, duration_ms, summary_line\nFROM v_suite_overview ORDER BY seq_order"

	## What a check is called, for a table alias that has `target_id` and
	## `kind`. A trace is stored as a fuzz check with a note.
	spoken_kind : Str -> Str
	spoken_kind = |table| "CASE WHEN EXISTS (SELECT 1 FROM notes n WHERE n.target_id = ${table}.target_id AND n.code = 'trace_target') THEN 'trace' ELSE ${table}.kind END AS kind"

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
			{ label: "Targets needing attention", sql: "SELECT q.target_id, ${SqlView.spoken_kind("q")},\n  q.target_name, q.status, ${reason}, q.repair_class, q.failure_mode\nFROM v_repair_queue AS q\nWHERE q.status IN ('finding', 'error', 'inconclusive')\nORDER BY q.priority, q.seq_order", note: "" },
			{ label: "Mutation scores", sql: "SELECT target_id, target_name, baseline_ok, total_mutants, killed_mutants, survived_mutants, mutation_score_pct\nFROM v_spec_mutation_score ORDER BY mutation_score_pct, target_id", note: "" },
			runs_by_case,
			{ label: "Bench case summary", sql: "SELECT target_id, case_id, label, x_value, runs, metric, median, iqr, ci_low, ci_high\nFROM v_bench_case_summary ORDER BY case_id, metric", note: "" },
			{ label: "Goals not reached", sql: "SELECT g.target_id, ${SqlView.spoken_kind("t")},\n  g.target_name, t.status, g.goal_name, g.hit_inputs\nFROM v_fuzz_goal_gaps AS g JOIN targets AS t ON t.target_id = g.target_id\nWHERE g.required = 1 AND g.reached = 0\nORDER BY g.target_name, g.goal_name", note: "" },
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
		{ ..s, execute: s.query, label, serial: s.serial + 1, result: Running }
	}

	## The name of a statement that the reader runs as it is in the editor.
	name_of : List(SqlView.Preset), Str -> Str
	name_of = |saved, sql| saved.find_first(|p| p.sql == sql).map_ok(|p| p.label) ?? "custom query"

	## Put a saved query in the editor. Text that the reader wrote is kept.
	load : SqlView.State, List(SqlView.Preset), SqlView.Preset -> SqlView.State
	load = |s, saved, preset| {
		own = !s.query.trim().is_empty() and s.query != preset.sql and !saved.any(|p| p.sql == s.query) and !SqlView.is_runs(s.query)
		{
			..s,
			query: preset.sql,
			replaced: if own {
				s.query
			} else {
				s.replaced
			},
		}
	}

	is_runs : Str -> Bool
	is_runs = |sql| match sql.split_first("WHERE case_id = ") {
		Ok({ after, .. }) => sql == SqlView.runs_of(after.split_first("\n").map_ok(|p| p.before) ?? "").sql
		Err(_) => False
	}

	restore : SqlView.State -> SqlView.State
	restore = |s| { ..s, query: s.replaced, replaced: "" }

	## A saved query never costs a draft, and putting the draft back runs nothing.
	expect {
		saved = SqlView.presets([])
		first = saved.first() ?? SqlView.runs_of("1")
		other = saved.get(1) ?? first
		draft = { ..SqlView.initial, query: "SELECT 42 AS unsaved_draft" }
		after = SqlView.load(SqlView.run(SqlView.load(draft, saved, other), other.label), saved, first)
		after.query == first.sql and after.replaced == draft.query and after.execute == other.sql
			and SqlView.restore(after).query == draft.query
			and SqlView.restore(after).serial == after.serial
			and SqlView.load({ ..SqlView.initial, query: other.sql }, saved, first).replaced.is_empty()
			and SqlView.load({ ..SqlView.initial, query: SqlView.runs_of("6").sql }, saved, first).replaced.is_empty()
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
	cases : Decode.SqlResult(Decode.SqlCell) -> List((Str, Str))
	cases = |d| {
		at = |name| d.columns.find_first_index(|c| c == name)
		match (at("case_id"), at("label"), at("runs"), at("metric")) {
			(Ok(id), Ok(label), Ok(_), Err(_)) => d.rows.fold(
				[],
				|out, row| match (row.get(id), row.get(label)) {
					(Ok(Value(key)), Ok(Value(text))) => out.append((key, "Case ${key}: ${text}"))
					_ => out
				},
			)
			_ => []
		}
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
				Html.p("Choose a query to run it, or write one read-only SELECT. Results are limited to 5,000 rows, 8 MiB and 2 seconds.", "muted"),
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
									panel.lift_row().update_by(preset.map2(saved.lift_row(), |p, all| (p, all)), |s, (p, all)| SqlView.run(SqlView.load(s, all, p), p.label)),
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
										Ok(p) => SqlView.load(s, all, p)
										Err(_) => s
									}
									NotOffered => s
								},
							),
						),
					],
				),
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
						Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([Engine.Chord.plain("Enter").primary()])) }, panel.update_by(saved, run_draft)),
					],
					panel.set_value(|s, text| { ..s, query: text }),
				),
				Html.div(
					"toolbar",
					[
						Html.action_button(Engine.const("Run query"), query.map(|text| text.trim().is_empty()), [Engine.test_id("suite-sql-run"), Engine.class("suite-sql-run")], panel.update_by(saved, run_draft)),
						match shortcut.split_first(" ") {
							Ok({ before, after }) => Engine.element("span", [Engine.class("muted suite-sql-keys")], [Engine.element("kbd", [], [Engine.text(before)]), Engine.text(" ${after}")])
							Err(_) => Engine.element("kbd", [Engine.class("suite-sql-keys")], [Engine.text(shortcut)])
						},
						Engine.when(
							state.map(|s| !s.replaced.is_empty()),
							|| Html.button("Restore draft", [Engine.test_id("suite-sql-restore"), Engine.attr_s("title", state.map(|s| s.replaced))], panel.update(SqlView.restore)),
							|| Engine.text(""),
						),
						Engine.when(
							stale,
							|| Html.div_attrs(
								[Engine.class("banner warn"), Engine.attr("id", "suite-sql-stale")],
								[
									Engine.text("Edits haven’t run yet. The output below belongs to the last query."),
									Html.button("Restore last query", [], panel.update_by(saved, |s, all| SqlView.load(s, all, { label: "", sql: s.execute, note: "" }))),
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
						Engine.when(state.map(|s| s.serial > 0), || Engine.element("h3", [Engine.test_id("suite-sql-name")], [Engine.text_s(state.map(|s| "Last result · ${s.label}"))]), || Engine.text("")),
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
						Html.p_s(state.map2(saved, |s, all| if (s.serial > 0) (all.find_first(|p| p.sql == s.execute).map_ok(|p| p.note) ?? "") else ""), [Engine.class("check-note"), Engine.test_id("suite-sql-note")]),
						Html.p_s(done.map(SqlView.advice), [Engine.class("banner warn"), Engine.test_id("suite-sql-cut")]),
						Engine.when(
							done.map(|d| !SqlView.cases(d).is_empty()),
							|| {
								listed = done.map(SqlView.cases)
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
												chosen.map2(saved, |id, all| (id, all)),
												|s, (id, all)| {
													preset = SqlView.runs_of(id)
													SqlView.run(SqlView.load(s, all, preset), preset.label)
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
									Engine.when(
										done.map(|d| d.columns.len() > 3 and !d.rows.is_empty()),
										|| Html.button(
											"Show each row as a list",
											[
												Engine.class("small"),
												Engine.test_id("suite-sql-lists"),
												Engine.attr_s(
													"aria-pressed",
													state.map(
														|s| if s.as_lists {
															"true"
														} else {
															"false"
														},
													),
												),
											],
											panel.update(|s| { ..s, as_lists: !s.as_lists }),
										),
										|| Engine.text(""),
									),
									ReportTable.dynamic(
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
