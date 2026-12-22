import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import ReportTable

SqlView := [].{
	State : { query : Str, execute : Str, serial : U64, result : [Idle, Running, Failed(Str), Done(Decode.SqlResult(Decode.SqlCell))] }

	overview = "SELECT name, kind, status, trust_level, duration_ms, summary_line\nFROM v_suite_overview ORDER BY seq_order"

	presets : List({ label : Str, sql : Str })
	presets = [
		{ label: "Suite overview", sql: SqlView.overview },
		{ label: "Evidence summary", sql: "SELECT name, status, trust_level, evidence_summary\nFROM v_assurance_summary ORDER BY seq_order" },
		{ label: "Failures to fix", sql: "SELECT target_name, status, repair_class, failure_mode, summary_line\nFROM v_repair_queue\nWHERE status IN ('finding', 'error', 'inconclusive')\nORDER BY priority, seq_order" },
		{ label: "Mutation scores", sql: "SELECT target_name, baseline_ok, total_mutants, killed_mutants, survived_mutants, mutation_score_pct\nFROM v_spec_mutation_score ORDER BY mutation_score_pct, target_id" },
		{ label: "CPU speed by run", sql: "SELECT target_id, case_id, label, x_value, run_idx, ns, instructions, cycles, ipc, effective_ghz\nFROM v_bench_run_health ORDER BY case_id, run_idx" },
		{ label: "Bench case summary", sql: "SELECT target_id, case_id, label, x_value, runs, metric, median, iqr, ci_low, ci_high\nFROM v_bench_case_summary ORDER BY case_id, metric" },
		{ label: "Missed fuzz goals", sql: "SELECT target_name, goal_name, hit_inputs\nFROM v_fuzz_goal_gaps WHERE required = 1 AND reached = 0\nORDER BY target_name, goal_name" },
		{ label: "Proof solver usage", sql: "SELECT target_name, claim_name, verdict, clauses, conflicts, conflict_budget, budget_pct\nFROM v_solve_pressure ORDER BY budget_pct DESC, claim_id" },
		{ label: "List all tables", sql: "SELECT type, name FROM sqlite_schema WHERE type IN ('table', 'view') ORDER BY type, name" },
	]

	run : SqlView.State -> SqlView.State
	run = |s| if s.query.trim().is_empty() {
		s
	} else {
		{ ..s, execute: s.query, serial: s.serial + 1, result: Running }
	}

	cell : Decode.SqlCell -> ReportTable.Cell
	cell = |value| match value {
		Null => { text: "NULL", placeholder: True }
		Value("") => { text: "''", placeholder: True }
		Value(text) => { text, placeholder: False }
	}

	view : Signal(ctx, Str), Str -> Elem(ctx)
	view = |token, shortcut| {
		initial : SqlView.State
		initial = { query: SqlView.overview, execute: "", serial: 0.U64, result: Idle }
		Engine.state(
			initial,
			|panel| {
				state = panel.signal()
				query = state.map(|s| s.query)
				posted = state.map(|s| (s.serial, s.execute)).map2(token.lift(), |(serial, text), key| (serial, text, key))
				Html.div(
					"suite-panel",
					[
						Html.h2("Query recorded data (SQL)", ""),
						Html.p("Choose a query to run it, or write one read-only SELECT. Results are limited to 5,000 rows, 8 MiB and 2 seconds.", "muted"),
						Html.div(
							"toolbar",
							SqlView.presets.map(
								|entry| Html.button(
									entry.label,
									[
										Engine.class_s(
											state.map(
												|s| if s.serial > 0 and s.execute == entry.sql {
													"chip active"
												} else {
													"chip"
												},
											),
										),
										Engine.attr("title", entry.sql),
									],
									panel.update(|s| SqlView.run({ ..s, query: entry.sql })),
								),
							),
						),
						Html.textarea(
							Engine.const("SQL query"),
							query,
							[
								Engine.test_id("suite-sql-text"),
								Engine.class("suite-sql"),
								Engine.attr("spellcheck", "false"),
								Engine.on_key({ keymap: Engine.const(Engine.Keymap.prevent([Engine.Chord.plain("Enter").primary()])) }, panel.update(SqlView.run)),
							],
							panel.set_value(|s, text| { ..s, query: text }),
						),
						Html.div(
							"toolbar",
							[
								Html.action_button(Engine.const("Run query"), query.map(|text| text.trim().is_empty()), [Engine.test_id("suite-sql-run"), Engine.class("suite-sql-run")], panel.update(SqlView.run)),
								match shortcut.split_first(" ") {
									Ok({ before, after }) => Engine.element("span", [Engine.class("muted")], [Engine.element("kbd", [], [Engine.text(before)]), Engine.text(" ${after}")])
									Err(_) => Engine.element("kbd", [], [Engine.text(shortcut)])
								},
								Engine.when(
									state.map(|s| s.serial > 0 and s.query != s.execute),
									|| Html.div(
										"banner warn",
										[
											Engine.text("Edits haven’t run yet. The output below belongs to the last query."),
											Html.button("Restore last query", [], panel.update(|s| { ..s, query: s.execute })),
										],
									),
									|| Engine.text(""),
								),
							],
						),
						Engine.keep_current(
							posted,
							|(serial, text, key)| if serial == 0 {
								[]
							} else {
								[Api.post_sql(key, text)]
							},
							panel.on_result(
								|s, _, answer_| {
									result = match Api.answer(answer_).map_ok(Decode.sql_cells) {
										Ok(Ok(data)) => Done(data)
										Ok(Err(why)) => Failed(why)
										Err(why) => Failed(why)
									}
									{ ..s, result }
								},
							),
						),
						Engine.switch(
							state.map(
								|s| match s.result {
									Idle => "idle"
									Running => "running"
									Failed(_) => "error"
									Done(_) => "done"
								},
							),
							["idle", "running", "error", "done"],
							|mode| {
								if mode == "done" {
									rows = state.map(
										|s| match s.result {
											Done(d) => d
											_ => { columns: [], rows: [], elapsed_ms: 0, truncated: False }
										},
									)
									Html.div(
										"suite-sql-results",
										[
											Html.p_s(
												rows.map(
													|d| "${d.rows.len().to_str()} ${
														if d.rows.len() == 1 {
															"row"
														} else {
															"rows"
														}
													} · ${d.elapsed_ms.to_str()} ms",
												),
												[Engine.class("muted"), Engine.attr("role", "status")],
											),
											Engine.when(rows.map(|d| d.truncated), || Html.p("Only part of the result is shown. Select fewer columns or narrow the rows with WHERE.", "banner warn"), || Engine.text("")),
											ReportTable.dynamic(rows.map(|d| d.columns), rows.map(|d| d.rows), "No rows matched this query.", SqlView.cell),
										],
									)
								} else if mode == "error" {
									Html.p_s(
										state.map(
											|s| match s.result {
												Failed(why) => why
												_ => ""
											},
										),
										[Engine.class("status error"), Engine.attr("role", "alert")],
									)
								} else if mode == "running" {
									Html.p("Running query…", "muted")
								} else {
									Engine.text("")
								}
							},
						),
					],
				)
			},
		)
	}
}
