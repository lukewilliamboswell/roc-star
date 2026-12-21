import pf.Engine exposing [Elem, Signal]
import pf.Html
import Api
import Decode
import Fmt
import Route
import ReportTable
import WitnessView

MutantsView := [].{
	col = ReportTable.column

	State : [Waiting, Failed(Str), Done(List(Decode.Row))]

	query : U64 -> Str
	query = |id|
		"SELECT coalesce(s.mode, '') AS mode, coalesce(s.baseline_ok, 1) AS baseline_ok, coalesce(s.baseline_status, '') AS baseline_status, coalesce(s.baseline_duration_ms, 0) AS baseline_duration_ms, coalesce(s.total_mutants, 0) AS total_mutants, coalesce(s.killed_mutants, 0) AS killed_mutants, coalesce(s.survived_mutants, 0) AS survived_mutants, coalesce(s.crashed_mutants, 0) AS crashed_mutants, coalesce(s.errored_mutants, 0) AS errored_mutants, s.mutation_score_pct, s.seconds_per_mutant, coalesce(s.paired_target_id, '') AS paired_target_id, coalesce(pt.name, '') AS paired_target_name, coalesce(pt.kind, '') AS paired_target_kind, m.slot, coalesce(m.name, '') AS mutant_name, coalesce(m.outcome, '') AS outcome, coalesce(m.kill_kind, '') AS kill_kind, coalesce(m.primary_rule, '') AS primary_rule, coalesce(m.phase, '') AS phase, coalesce(m.states_visited, '') AS states_visited, coalesce(m.steps_checked, '') AS steps_checked, coalesce(m.duration_ms, '') AS mutant_duration_ms, coalesce(m.witness_id, '') AS witness_id, coalesce(m.witness_text, '') AS witness_text, coalesce(m.error_message, '') AS error_message FROM targets t LEFT JOIN mutant_summaries s ON s.target_id = t.target_id LEFT JOIN targets pt ON pt.target_id = s.paired_target_id LEFT JOIN mutant_results m ON m.target_id = t.target_id WHERE t.target_id = ${id.to_str()} ORDER BY m.slot"

	to_rows : Decode.Sql -> List(Decode.Row)
	to_rows = |sql| sql.rows.map(|cells|
		sql.columns.map_with_index(|name, i| (name, cells.get(i) ?? ""))
	)

	outcome_rank : Str -> U64
	outcome_rank = |raw| match raw {
		"Survived" => 0
		"TimedOut" | "Error" | "InvalidReduction" | "Inconclusive" | "BoundedMiss" => 1
		_ => 2
	}

	outcome_label : Str -> Str
	outcome_label = |raw| match raw {
		"Killed" => "✓ Caught (rule)"
		"KilledByCrash" => "✓ Caught (crash)"
		"Survived" => "! Survived"
		"BoundedMiss" => "◇ Goal missed within bound"
		"TimedOut" => "× Timed out"
		"InvalidReduction" => "× Invalid reduction"
		"Inconclusive" => "◇ Inconclusive"
		"Error" => "× Error"
		_ => raw
	}

	kill_kind_label : Str -> Str
	kill_kind_label = |raw| match raw {
		"" => "—"
		"Violated" => "Rule violated"
		"Crash" | "KilledByCrash" => "Crashed"
		"Unfulfilled" => "Liveness unfulfilled"
		"Deadlock" => "Deadlock"
		other => other.replace_each("_", " ")
	}

	view : Signal(ctx, U64), Signal(ctx, Str) -> Elem(ctx)
	view = |target_id, token| Engine.state(Waiting, |panel| {
		request = target_id.lift().map2(token.lift(), |id, key| (id, key))
		state = panel.signal()
		Html.div("suite-discipline", [
			Engine.keep_current(
				request,
				|(id, key)| if id == 0 { [] } else { [Api.post_sql(key, MutantsView.query(id))] },
				panel.on_result(|_, _, answer_| match Api.answer(answer_).map_ok(Decode.sql) {
					Ok(Ok(data)) => Done(MutantsView.to_rows(data))
					Ok(Err(why)) => Failed(why)
					Err(why) => Failed(why)
				}),
			),
			Engine.switch(
				state.map(|s| match s { Waiting => "loading", Failed(_) => "error", Done(_) => "ready" }),
				["loading", "error", "ready"],
				|mode| if mode == "loading" {
					Html.p("Loading mutation results…", "muted")
				} else if mode == "error" {
					Html.p_s(state.map(|s| match s { Failed(why) => why, _ => "" }), [Engine.class("status error")])
				} else {
					rows_sig = state.map(|s| match s { Done(rs) => rs, _ => [] })
					summary = rows_sig.map(|rs| rs.first() ?? [])
					mutants = rows_sig.map(|rs|
						rs.keep_if(|r| !Decode.text(r, "mutant_name").is_empty() or !Decode.text(r, "slot").is_empty())
							.sort_with(|a, b| {
								ra = MutantsView.outcome_rank(Decode.text(a, "outcome"))
								rb = MutantsView.outcome_rank(Decode.text(b, "outcome"))
								if ra < rb {
									Before
								} else if ra > rb {
									After
								} else {
									sa = Decode.uint(a, "slot")
									sb = Decode.uint(b, "slot")
									if sa < sb { Before } else if sa > sb { After } else { Same }
								}
							})
							.map(|r| {
								out_fmt = MutantsView.outcome_label(Decode.text(r, "outcome"))
								kill_fmt = MutantsView.kill_kind_label(Decode.text(r, "kill_kind"))
								ms = Decode.text(r, "mutant_duration_ms")
								dur_fmt = if ms.is_empty() { "—" } else { "${ms} ms" }
								detail = {
									w: Decode.text(r, "witness_text"),
									e: Decode.text(r, "error_message"),
									res: if !Decode.text(r, "witness_text").is_empty() {
										Decode.text(r, "witness_text")
									} else if !Decode.text(r, "error_message").is_empty() {
										Decode.text(r, "error_message")
									} else {
										"—"
									},
								}.res
								wid = Decode.text(r, "witness_id")
								pick_lbl = if wid.is_empty() { "" } else { "${Decode.text(r, "mutant_name")} (witness #${wid})" }
								r.concat([("outcome_fmt", out_fmt), ("kill_fmt", kill_fmt), ("dur_fmt", dur_fmt), ("detail_fmt", detail), ("pick_lbl", pick_lbl)])
							})
					)
					survivors = mutants.map(|rs| rs.keep_if(|r| Decode.text(r, "outcome") == "Survived"))
					timed_out = mutants.map(|rs| rs.keep_if(|r| Decode.text(r, "outcome") == "TimedOut").len())
					with_witness = mutants.map(|rs| rs.keep_if(|r| !Decode.text(r, "witness_id").is_empty()))
					Html.div("suite-lenses", [
						Engine.when(
							summary.map(|r| Decode.text(r, "baseline_ok") == "0"),
							|| Html.p_s(summary.map(|r| "Baseline check failed (${Decode.text(r, "baseline_status")}); mutation check aborted."), [Engine.class("banner error"), Engine.test_id("mutants-baseline-error")]),
							|| Engine.text(""),
						),
						Engine.when(
							survivors.map(|rs| !rs.is_empty()),
							|| Html.p_s(survivors.map(|rs| "${Fmt.plural(rs.len(), "mutant", "mutants")} survived: strengthen invariants or oracle checks to catch them."), [Engine.class("banner warn"), Engine.test_id("mutants-survivor-warning")]),
							|| Engine.text(""),
						),
						Html.div("suite-panel", [
							Html.div("bench-stat-line", [
								Html.div("bench-stat", [
									Html.span_s(Engine.const("Mutation score"), [Engine.class("bench-stat-label")]),
									Html.span_s(summary.map(|r| {
										pct = Decode.number(r, "mutation_score_pct")
										killed = Decode.text(r, "killed_mutants")
										total = Decode.text(r, "total_mutants")
										match pct {
											Ok(v) => "${Fmt.fixed(v, 1)}% (${killed}/${total})"
											Err(_) => if total.is_empty() { "—" } else { "${killed}/${total}" }
										}
									}), [Engine.class("bench-stat-value"), Engine.test_id("mutants-score")]),
								]),
								Html.div("bench-stat", [
									Html.span_s(Engine.const("Baseline"), [Engine.class("bench-stat-label")]),
									Html.span_s(summary.map(|r| {
										ok = Decode.text(r, "baseline_ok") != "0"
										st = Decode.text(r, "baseline_status")
										if ok { if st.is_empty() { "Passed" } else { "Passed (${st})" } } else { "Failed (${st})" }
									}), [Engine.class("bench-stat-value"), Engine.test_id("mutants-baseline")]),
								]),
								Html.div("bench-stat", [
									Html.span_s(Engine.const("Caught (rule) / Caught (crash) / Survived"), [Engine.class("bench-stat-label")]),
									Html.span_s(summary.map2(timed_out, |r, t_out| {
										killed = Decode.uint(r, "killed_mutants")
										crashed = Decode.uint(r, "crashed_mutants")
										rule_caught = if killed >= crashed { killed - crashed } else { 0 }
										survived = Decode.uint(r, "survived_mutants")
										errored = Decode.uint(r, "errored_mutants")
										base_txt = "${Fmt.grouped(rule_caught)} / ${Fmt.grouped(crashed)} / ${Fmt.grouped(survived)}"
										extras = [
											if t_out > 0 { "${Fmt.grouped(t_out)} timed out" } else { "" },
											if errored > 0 { "${Fmt.grouped(errored)} errored" } else { "" },
										].drop_if(Str.is_empty)
										if extras.is_empty() { base_txt } else { "${base_txt} (${Str.join_with(extras, ", ")})" }
									}), [Engine.class("bench-stat-value"), Engine.test_id("mutants-breakdown")]),
								]),
								Engine.when(
									summary.map(|r| !Decode.text(r, "paired_target_id").is_empty()),
									|| Html.div("bench-stat", [
										Html.span_s(Engine.const("Paired target"), [Engine.class("bench-stat-label")]),
										Engine.element("a", [
											Engine.class("suite-matrix-check"),
											Engine.attr_s("href", summary.map2(token.lift(), |r, key| Route.link(Route.target(Decode.text(r, "paired_target_kind"), Decode.uint(r, "paired_target_id")), key))),
										], [Engine.text_s(summary.map(|r| Decode.text(r, "paired_target_name")))]),
									]),
									|| Engine.text(""),
								),
							]),
						]),
						Engine.when(
							mutants.map(|rs| rs.is_empty()),
							|| Html.p("No mutant execution rows were recorded.", "muted"),
							|| ReportTable.named(
								"Mutant oracle results",
								[
									MutantsView.col("slot", "Slot"),
									MutantsView.col("mutant_name", "Mutant"),
									MutantsView.col("outcome_fmt", "Outcome"),
									MutantsView.col("kill_fmt", "How caught"),
									MutantsView.col("primary_rule", "Rule"),
									MutantsView.col("phase", "Phase"),
									MutantsView.col("dur_fmt", "Duration"),
									MutantsView.col("detail_fmt", "Witness / Error"),
								],
								mutants,
							),
						),
						Engine.when(
							with_witness.map(|rs| !rs.is_empty()),
							|| Engine.state("", |picked_w| {
								list_ = with_witness.lift()
								pairs = list_.map(|xs| xs.map(|r| (Decode.text(r, "witness_id"), Decode.text(r, "pick_lbl"))))
								selected_pair = pairs.map2(picked_w.signal(), |ps, choice| ps.find_first(|(k, _)| k == choice) ?? (ps.first() ?? ("", "")))
								wid = selected_pair.map(|(k, _)| k)
								Html.div("suite-panel", [
									Html.h3("Mutant witness input", ""),
									Html.div("toolbar", [
										Html.span_s(Engine.const("Witness"), [Engine.class("muted")]),
										Html.select(
											Engine.const("Witness"),
											selected_pair,
											pairs.map(|xs| Engine.Rows.distinct(xs, |(k, _)| k)),
											{ key: |(k, _)| k, label: |(_, lbl)| lbl },
											[],
											picked_w.set_value(|cur, ev| match ev { Chose((k, _)) => k, NotOffered => cur }),
										),
									]),
									WitnessView.view(token.lift().lift(), wid),
								])
							}),
							|| Engine.text(""),
						),
					])
				},
			),
		])
	})
}
