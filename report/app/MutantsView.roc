import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import CheckPage
import Decode
import Fmt
import Outcome
import ReportTable
import SliceUi
import WitnessView

MutantsView := [].{
	State : [Waiting, Failed(Str), Done({ rows : List(Decode.Row), cut : Bool })]

	query : U64 -> Str
	query = |id| "SELECT m.slot, m.name, m.outcome, m.kill_kind, m.primary_rule, m.phase, m.states_visited, m.steps_checked, m.duration_ms, m.witness_id, m.witness_text, m.error_message, s.baseline_ok, s.baseline_status, s.baseline_duration_ms, s.total_mutants, s.seconds_per_mutant, coalesce(s.target_id, '') AS summary FROM targets t LEFT JOIN mutant_summaries s ON s.target_id = t.target_id LEFT JOIN mutant_results m ON m.target_id = t.target_id WHERE t.target_id = ${id.to_str()} ORDER BY m.slot"

	to_rows : Decode.Sql -> List(Decode.Row)
	to_rows = |sql| sql.rows.map(|cells| sql.columns.map_with_index(|name, i| (name, cells.get(i) ?? "")))

	## Those the check let through first, then those without an answer.
	ordered : List(Decode.Row) -> List(Decode.Row)
	ordered = |rows| {
		real = rows.keep_if(|r| !Decode.text(r, "slot").is_empty()).map(|r| r.append(("choice", "${Decode.text(r, "name")}: ${Outcome.mutant(r).text}")))
		[Bad, Caution, Neutral, Good].map(|tone| real.keep_if(|r| Outcome.mutant(r).tone == tone)).join()
	}

	expect {
		row = |slot, outcome| [("slot", slot), ("outcome", outcome)]
		MutantsView.ordered([row("1", "Killed"), row("2", "TimedOut"), row("3", "Survived"), [("slot", "")]]).map(|r| Decode.text(r, "slot")) == ["3", "2", "1"]
	}

	## The check without a fault must pass before a caught fault means anything.
	baseline : Decode.Row -> Outcome.Words
	baseline = |r| {
		raw = Decode.text(r, "baseline_status")
		match Decode.text(r, "baseline_ok") {
			"1" => if raw == "Bounded" {
				{ text: "Passed in the part checked", tone: Caution }
			} else {
				{ text: "Passed", tone: Good }
			}
			"0" => match raw {
				"Bounded" => { text: "Not usable: the search stopped at a limit", tone: Bad }
				"" => { text: "Did not run", tone: Bad }
				_ => { text: "Failed", tone: Bad }
			}
			_ => { text: "Not recorded", tone: Neutral }
		}
	}

	## A summary that was never written is not a passing baseline.
	expect MutantsView.baseline([]).text == "Not recorded"
	expect MutantsView.baseline([("baseline_ok", "1"), ("baseline_status", "Holds")]).text == "Passed"
	expect MutantsView.baseline([("baseline_ok", "0"), ("baseline_status", "Bounded")]).tone == Bad

	facts : List(Decode.Row) -> List((Str, Str))
	facts = |rows| {
		r = rows.first() ?? []
		real = MutantsView.ordered(rows)
		n = |names| real.keep_if(|m| names.contains(Decode.text(m, "outcome"))).len()
		total = Decode.uint(r, "total_mutants").max(real.len())
		caught = n(["Killed", "KilledByCrash"])
		not_run = total - (real.len() - n(["", "NotTried"])).min(total)
		some = |count, label| if count == 0 {
			[]
		} else {
			[(label, count.to_str())]
		}
		[
			[("The check without a fault", MutantsView.baseline(r).text)],
			if total == 0 {
				[]
			} else {
				[
					(
						"Caught",
						if not_run == total {
							"None were run"
						} else {
							"${caught.to_str()} of ${total.to_str()}"
						},
					),
				]
			},
			some(n(["Survived"]), "Not caught"),
			some(n(["TimedOut"]), "Reached the time limit"),
			some(n(["Error", "Inconclusive", "InvalidReduction", "BoundedMiss"]), "No answer"),
			if not_run == total {
				[]
			} else {
				some(not_run, "Not run")
			},
		].join()
	}

	## evidence/apps/mutants.sqlite targets 1 and 4. The recorded count of
	## errors includes time limits, so the rows are counted instead.
	expect {
		m = |outcome| [("slot", "1"), ("outcome", outcome), ("baseline_ok", "1"), ("baseline_status", "Holds"), ("total_mutants", "5"), ("errored_mutants", "1")]
		shown = MutantsView.facts([m("Killed"), m("Killed"), m("Survived"), m("KilledByCrash"), m("TimedOut")])
		shown == [("The check without a fault", "Passed"), ("Caught", "3 of 5"), ("Not caught", "1"), ("Reached the time limit", "1")]
	}
	expect MutantsView.facts([[("slot", ""), ("baseline_ok", "0"), ("baseline_status", "Violated"), ("total_mutants", "1")]]).contains(("Caught", "None were run"))

	how : Decode.Row -> Str
	how = |m| {
		reason = Outcome.mutant_reason(m).replace_each("`", "")
		message = Decode.text(m, "error_message")
		if !reason.is_empty() {
			reason
		} else if message.is_empty() or message.starts_with("Report: ") {
			match Decode.text(m, "outcome") {
				"NotTried" => "No example or saved input tried this fault"
				"Survived" => "The check passed with this fault"
				"TimedOut" => "The check did not finish with this fault"
				"Error" => "The check could not run with this fault"
				_ => ""
			}
		} else {
			Outcome.plain_line(message)
		}
	}

	phase : Str -> Str
	phase = |raw| match raw {
		"model" => "Searching the model"
		"replay" => "Running examples"
		"explore" => "Trying random inputs"
		_ => ""
	}

	view : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str), Signal(ctx, U64), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, row, token, revision, active, tab| Engine.when(
		row.map(|r| r.is_empty()),
		|| Html.div(
			"suite-problem",
			[
				Engine.element("h1", [Engine.test_id("suite-problem")], [Engine.text("This page could not be shown")]),
				Engine.element("p", [Engine.attr("role", "alert")], [Engine.text(Api.not_found)]),
			],
		),
		|| Engine.state(
			Waiting,
			|panel| {
				# A live run adds results, so ask again whenever the suite is refreshed.
				request = { id: row.map(|r| Decode.uint(r, "target_id")), token, revision }.Engine.Signal.lift()
				state = panel.signal()
				doc = data.lift()
				target = row.lift()
				key = token.lift()
				loaded = state.map(
					|s| match s {
						Done(d) => d
						_ => { rows: [], cut: False }
					},
				)
				rows = loaded.map(|d| d.rows)
				mutants = rows.map(MutantsView.ordered)
				with_input = mutants.map(|ms| ms.keep_if(|m| !Decode.text(m, "witness_id").is_empty()))
				chosen = SliceUi.selected(with_input, "slot", active)
				Html.div(
					"",
					[
						Engine.keep_current(
							request,
							|r| [Api.post_sql(r.token, MutantsView.query(r.id))],
							panel.on_result(
								|_, _, answer| match Api.answer(answer).map_ok(Decode.sql) {
									Ok(Ok(sql)) => Done({ rows: MutantsView.to_rows(sql), cut: sql.truncated })
									Ok(Err(why)) => Failed(why)
									Err(why) => Failed(why)
								},
							),
						),
						CheckPage.body({
							data: doc,
							row: target,
							token: key,
							evidence_title: Engine.const("Which faults the check caught"),
							evidence: [
								Html.p("Each mutant is the same code with one deliberate fault. A check that is good enough fails on every one of them.", "check-note"),
								Engine.switch(
									state.map(
										|s| match s {
											Waiting => "wait"
											Failed(_) => "bad"
											Done(_) => "done"
										},
									),
									["wait", "bad", "done"],
									|mode| match mode {
										"wait" => Html.p("Loading…", "muted")
										"bad" => Html.p_s(
											state.map(
												|s| match s {
													Failed(why) => "The results could not be read. ${why}"
													_ => ""
												},
											),
											[Engine.class("banner error"), Engine.attr("role", "alert")],
										)
										_ => Html.div(
											"",
											[
												Engine.when(loaded.map(|d| d.cut), || Html.p("The list is too long to show in full. Use Query with SQL to read the rest.", "banner warn"), || Engine.text("")),
												CheckPage.facts(rows.map(MutantsView.facts)),
												Engine.when(
													mutants.map(|ms| !ms.is_empty()),
													|| ReportTable.typed(
														"Mutants",
														[
															ReportTable.words("Fault", |m| Decode.text(m, "name")),
															ReportTable.result("Result", Outcome.mutant),
															ReportTable.words("How", MutantsView.how),
															ReportTable.code("Input or path", |m| Fmt.clip(Decode.text(m, "witness_text").replace_each("\n", " "), 60)),
														],
														mutants,
														"",
													),
													|| Engine.text(""),
												),
											],
										)
									},
								),
							],
							subjects: Engine.const([]),
							next: [
								Html.p_s(
									rows.map2(
										loaded,
										|rs, d| if d.cut {
											""
										} else {
											MutantsView.advice(rs)
										},
									),
									[],
								),
							],
							details: [
								{
									id: "inputs",
									label: "Inputs that caught a fault",
									hidden: with_input.map(|ms| ms.is_empty()),
									body: || Html.div(
										"",
										[
											SliceUi.pick(with_input, "slot", "choice", "Mutant", active),
											WitnessView.view(key, chosen.map(|m| Decode.text(m, "witness_id"))),
										],
									),
								},
								{
									id: "work",
									label: "Work per mutant",
									hidden: mutants.map(|ms| ms.is_empty()),
									body: || ReportTable.typed(
										"Work per mutant",
										[
											ReportTable.words("Fault", |m| Decode.text(m, "name")),
											ReportTable.words("Ended while", |m| MutantsView.phase(Decode.text(m, "phase"))),
											ReportTable.number("States", |m| MutantsView.figure(m, "states_visited")),
											ReportTable.number("Steps or inputs", |m| MutantsView.figure(m, "steps_checked")),
											ReportTable.number(
												"Time",
												|m| match Decode.number(m, "duration_ms") {
													Ok(ms) => CheckPage.duration(ms)
													Err(_) => ""
												},
											),
										],
										mutants,
										"",
									),
								},
							],
							tab,
						}),
					],
				)
			},
		),
	)

	## What to do about these results. Nothing is said before they arrive.
	advice : List(Decode.Row) -> Str
	advice = |rows| {
		real = MutantsView.ordered(rows)
		outcome = |names| real.any(|m| names.contains(Decode.text(m, "outcome")))
		if rows.is_empty() {
			""
		} else if MutantsView.baseline(rows.first() ?? []).tone == Bad {
			"Make the check pass without a fault first. The mutants run only after that."
		} else if real.is_empty() {
			"Declare mutants for this check, then run it again. Until then nothing shows whether it can fail."
		} else if real.all(|m| Decode.text(m, "outcome") == "NotTried") {
			"Add an example to each mutant, or build with --fuzz to search for inputs. Until then nothing shows whether this check can fail."
		} else if outcome(["Survived"]) {
			"For each fault that was not caught, add a rule, a goal or an expect that fails when the fault is present. If the fault changes nothing that matters, remove the mutant."
		} else if real.all(|m| Outcome.mutant(m).tone == Good) and MutantsView.baseline(rows.first() ?? []).tone == Good {
			"Nothing. The check caught every deliberate fault."
		} else {
			"Some faults have no answer yet. Give the check a longer time limit or a larger search limit, then run it again."
		}
	}

	expect {
		m = |outcome| [("slot", "1"), ("outcome", outcome), ("baseline_ok", "1"), ("baseline_status", "Holds")]
		MutantsView.advice([m("Killed")]).starts_with("Nothing.") and !MutantsView.advice([m("Killed"), m("TimedOut")]).starts_with("Nothing.") and MutantsView.advice([]).is_empty()
	}

	expect {
		m = |outcome| [("slot", "1"), ("outcome", outcome), ("baseline_ok", "1"), ("baseline_status", "nothing_to_check"), ("total_mutants", "1")]
		MutantsView.facts([m("NotTried")]).contains(("Caught", "None were run")) and MutantsView.advice([m("NotTried")]).starts_with("Add an example")
	}

	figure : Decode.Row, Str -> Str
	figure = |m, key| match Decode.uint_opt(m, key) {
		Ok(n) => Fmt.grouped(n)
		Err(_) => ""
	}
}
