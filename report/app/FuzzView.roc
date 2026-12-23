import pf.Engine exposing [Elem, Signal]
import pf.Html
import BenchPlots
import Chart
import CheckPage
import Decode
import DrawFlame
import DrawFuzz
import Fmt
import Outcome
import ReportTable
import SliceUi
import WitnessView

FuzzView := [].{
	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), CheckPage.Kept(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |document, access, active, witness, kept| Engine.state(
		# The failure whose larger, first input the reader asked for.
		"",
		|asked| {
			data = document.lift()
			found = data.map(|d| Decode.rows(d, "findings").map(|f| f.append(("choice", FuzzView.finding_label(f)))))
			finding = SliceUi.selected(found, "finding_id", active)
			key = data.map2(finding, |d, f| "${Decode.subject(d)}/${Decode.text(f, "finding_id")}")
			original = asked.signal().map2(key, |a, k| !a.is_empty() and a == k)
			choose = Html.div(
				"bench-segment",
				[
					DrawFlame.toggle("Smaller input", "", original.map(|o| !o), Engine.const(False), asked.update(|_| "")),
					DrawFlame.toggle("Input as found", "", original, Engine.const(False), asked.update_by(key, |_, k| k)),
				],
			)
			FuzzView.laid_out({ data, token: access.lift(), active, witness, kept, original, choose })
		},
	)

	laid_out : { data : Signal(ctx, Decode.Slice), token : Signal(ctx, Str), active : Engine.Cell(st, Str), witness : Engine.Cell(st, Str), kept : CheckPage.Kept(st), original : Signal(ctx, Bool), choose : Elem(ctx) } -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	laid_out = |{ data, token, active, witness, kept, original, choose }| {
		findings = data.map(|d| Decode.rows(d, "findings").map(|f| f.append(("choice", FuzzView.finding_label(f)))))
		finding = SliceUi.selected(findings, "finding_id", active)
		shown = finding.map2(original, FuzzView.finding_witness)
		cells = data.map2(shown, |d, id| WitnessView.cells(WitnessView.sent(d, id)))
		calls = finding.map(FuzzView.call_marks)
		pictured = cells.map2(calls, |cs, c| !cs.is_empty() or !c.is_empty())
		CheckPage.body({
			data,
			row: data.map(|d| Decode.first(d, "target")),
			token,
			evidence_title: data.map2(
				finding,
				|d, f| if !FuzzView.call_marks(f).is_empty() {
					"${Decode.text(f, "budget_value")} ${BenchPlots.in_sentence(Decode.text(f, "budget_metric"))}"
				} else if !Decode.rows(d, "findings").is_empty() {
					"The failing input"
				} else if FuzzView.is_trace_target(d) and Decode.rows(d, "examples").is_empty() {
					"What a recording would decide"
				} else if FuzzView.is_trace_target(d) {
					"What was replayed"
				} else {
					"What was tried"
				},
			),
			has_figure: pictured,
			caption: { finding, cells, calls }.Engine.Signal.map(
				|v| if v.calls.is_empty() {
					Fmt.plural(v.cells.len(), "byte", "bytes")
				} else {
					"Budget ${Decode.text(v.finding, "budget_limit")}"
				},
			),
			figure: [
				Engine.when(calls.map(|c| !c.is_empty()), || FuzzView.squares(calls), || WitnessView.byte_cells(cells)),
			],
			evidence: [
				Engine.when(findings.map(|fs| !fs.is_empty()), || FuzzView.failure({ data, findings, finding, token, active, shown, pictured, choose }), || Engine.text("")),
				Engine.when(
					data.map(|d| !FuzzView.broken_rules(d).is_empty()),
					|| Html.div(
						"",
						[
							Html.h3("Broken trace rules", ""),
							Engine.element(
								"ul",
								[Engine.class("check-list"), Engine.test_id("fuzz-broken-rules")],
								[
									Engine.each(data.map(|d| Engine.Rows.by_position(FuzzView.broken_rules(d))), |rule| Engine.element("li", [], [CheckPage.rich(rule.item())])),
								],
							),
						],
					),
					|| Engine.text(""),
				),
				CheckPage.facts(data.map(FuzzView.tried)),
				Engine.when(
					data.map(|d| !Decode.rows(d, "goals").is_empty()),
					|| CheckPage.fresh(data, || Html.div("suite-fold suite-goals", [FuzzView.goal_table(data)])),
					|| Engine.text(""),
				),
			],
			subjects: data.map2(
				finding,
				|d, f| if f.is_empty() {
					Decode.rows(d, "examples").keep_if(|e| !["passed", ""].contains(Decode.text(e, "outcome"))).map(|e| { kind: "example", id: Decode.text(e, "example_id") })
				} else {
					[{ kind: "finding", id: Decode.text(f, "finding_id") }]
				},
			),
			advice: { data, finding, shown }.Engine.Signal.map(|v| if (v.finding.is_empty()) FuzzView.advice(v.data) else FuzzView.decide(v.finding, WitnessView.sent(v.data, v.shown))),
			next: [],
			details: [
				{ id: "progress", label: "Progress", hidden: data.map(|d| Decode.rows(d, "progress").is_empty()), body: || FuzzView.progress(data, token, witness, kept.shell) },
				{ id: "cost", label: "Most costly inputs", hidden: data.map(|d| Decode.rows(d, "frontier").is_empty()), body: || FuzzView.costly(data, token, witness, kept.shell) },
				{ id: "goals", label: "Inputs that reached goals", hidden: data.map(|d| !Decode.rows(d, "goals").any(|g| !Decode.text(g, "witness_id").is_empty())), body: || FuzzView.goal_inputs(data, token, witness, kept.shell) },
				{
					id: "examples",
					label: "Examples",
					hidden: data.map(|d| Decode.rows(d, "examples").is_empty()),
					body: || ReportTable.typed(
						Called("Declared examples"),
						[
							ReportTable.words("Example", |e| Decode.text(e, "name")),
							ReportTable.result("Result", FuzzView.example_outcome),
							ReportTable.result("Trace rules", |e| FuzzView.example_rules(e)),
							ReportTable.number(
								"Time",
								|e| match Decode.number(e, "duration_ms") {
									Ok(ms) => CheckPage.duration(ms)
									Err(_) => ""
								},
							),
						],
						data.map(
							|d| {
								declared = !Decode.rows(d, "trace_rules").is_empty()
								Decode.rows(d, "examples").map(
									|e| e.append((
										"has_rules",
										if declared {
											"1"
										} else {
											"0"
										},
									)),
								)
							},
						),
						"",
					),
				},
				{ id: "memory", label: "Memory", hidden: data.map(|d| Decode.rows(d, "regions").is_empty()), body: || FuzzView.memory(data) },
				{ id: "trace", label: "Recorded events", hidden: data.map(|d| Decode.rows(d, "trace_events").is_empty() and Decode.rows(d, "trace_rules").is_empty()), body: || FuzzView.trace(data) },
			],
			kept,
		})
	}

	## Suggest an input that can answer the question the run left open.
	advice : Decode.Slice -> Str
	advice = |d| {
		row = Decode.first(d, "target")
		status = Outcome.status_of(d, row)
		missed = Decode.rows(d, "goals").keep_if(|g| Decode.text(g, "required") == "1" and Decode.text(g, "reached") == "0").map(|g| "`${Decode.text(g, "name").replace_each("`", "")}`")
		if !FuzzView.is_trace_target(d) {
			if !["verified", "improved", "inconclusive"].contains(status) {
				return ""
			}
			a = Decode.first(d, "assurance")
			if Decode.uint(a, "fuzz_attempted") > 0 and Decode.uint_opt(a, "fuzz_accepted") == Ok(0) {
				return "Check why the target rejects inputs. Add an example it accepts and adjust the generator to produce more like it."
			}
			if status == "inconclusive" and !missed.is_empty() {
				return if missed.len() == 1 {
					"Add a passing example that reaches ${Str.join_with(missed, "")}, then run this target again."
				} else {
					"Add a passing example for each missed goal, then run this target again."
				}
			}
			return match Outcome.extent_of(d, row) {
				"ExamplesOnly" => "Build with `--fuzz` and run this target again to try random inputs."
				"NoInputEvidence" => "Run this target again and check the input counts before relying on the result."
				_ => ""
			}
		}
		# Before 0.12 a trace without a recording was stored as inconclusive.
		bare = status == "nothing_to_check" or Decode.text(row, "summary_line").starts_with("the trace target declares no recording")
		if !bare {
			return if status != "inconclusive" or missed.is_empty() {
				""
			} else {
				"No recording that was checked reaches ${Str.join_with(missed, " or ")}. Add one that does, or change the goal if it asks for something else than you mean."
			}
		}
		name = Decode.text(row, "name")
		quoted = if name.contains("'") {
			"NAME"
		} else {
			"'${name}'"
		}
		"Add a recording to the examples of this target. Or check a recorded database with this executable and `validate DATABASE.sqlite --target=${quoted} --query-file=QUERY.sql`."
	}

	expect {
		page = |status| [("target", [[("target_id", "1"), ("name", "the lock"), ("kind", "fuzz"), ("status", status)]]), ("notes", [[("target_id", "1"), ("code", "trace_target")]])]
		FuzzView.advice(page("nothing_to_check")).contains("`validate DATABASE.sqlite --target='the lock' --query-file=QUERY.sql`") and FuzzView.advice(page("finding")).is_empty()
	}

	expect {
		page = |summary, reached| FuzzView.advice([("run_meta", [[("status", "ok")]]), ("target", [[("target_id", "1"), ("name", "the lock"), ("kind", "fuzz"), ("status", "inconclusive"), ("summary_line", summary)]]), ("notes", [[("target_id", "1"), ("code", "trace_target")]]), ("goals", [[("name", "two wait"), ("required", "1"), ("reached", reached)]])])
		page("", "0").starts_with("No recording that was checked reaches `two wait`.") and page("", "1").is_empty() and page("the trace target declares no recording, so nothing was checked", "0").starts_with("Add a recording")
	}

	## The same words on the page of a profile that the crash stopped.
	on_crash : Str -> Str
	on_crash = |at| "Decide what the code must do with ${at} instead of crashing. If the crash is right, declare it as expected."

	## What to decide about a failure and the input that caused it.
	decide : Decode.Row, Decode.Row -> Str
	decide = |f, input| {
		text = WitnessView.shown(input).text
		at = if text.is_empty() or text.contains("\n") or text.contains("`") or text.count_utf8_bytes() > 40 {
			"this input"
		} else {
			"`${text}`"
		}
		(used, allowed) = (Decode.number(f, "budget_value"), Decode.number(f, "budget_limit"))
		metric = Decode.text(f, "budget_metric")
		if !Decode.text(f, "contract_expected").is_empty() {
			return if Decode.text(f, "contract_actual").is_empty() {
				"Decide whether ${at} must still crash. If it no longer has to, remove the expected crash."
			} else {
				"Compare the two messages. Decide which one is right before you change the expected text."
			}
		}
		match (used, allowed) {
			(Ok(u), Ok(a)) if !metric.is_empty() and u > a => return if Fmt.field_unit(metric).is_empty() and BenchPlots.is_exact(metric) {
				"Decide whether ${at} needs ${Fmt.metric_value(u, metric)} ${BenchPlots.in_sentence(metric)}. Look at where they are made before you raise the budget of ${Fmt.metric_value(a, metric)}."
			} else {
				"Look at what makes the ${BenchPlots.in_sentence(metric)} of ${at} ${Fmt.metric_value(u, metric)}, before you raise the budget of ${Fmt.metric_value(a, metric)}."
			}
			_ => {}
		}
		match Decode.text(f, "finding_kind") {
			"roc_crash" => FuzzView.on_crash(at)
			"assertion" => "Decide which one is wrong for ${at}: the expectation or the code."
			# A recording before 0.12.0 does not say which budget it was.
			"performance_budget" => "Run ${at} again to see which budget it is over. Look at that cost before you raise the budget."
			"leak" => "Look for memory that is still held after ${at} has run."
			"timeout" => "Look for work that does not end for ${at}, before you raise the time limit."
			"oom" => "Look for memory that grows without a bound for ${at}, before you raise the memory limit."
			"trace_violation" => "Compare the recorded events with the broken rule. Decide which one is wrong."
			"native_crash" => "The process crashed outside the checks of Roc. Run ${at} in a debugger to see where."
			"infrastructure_error" => "Mend what the message names first. The input was not judged."
			_ => ""
		}
	}

	expect {
		let_ = [("byte_len", "3"), ("hex_preview", "4c4554"), ("shown_text", "LET")]
		crash_ = [("finding_kind", "roc_crash")]
		FuzzView.decide([("finding_kind", "performance_budget")], let_).starts_with("Run `LET` again")
			and FuzzView.decide(crash_, let_).contains("must do with `LET` instead") and FuzzView.decide(crash_, []).contains("with this input instead")
			and FuzzView.decide(crash_.concat([("contract_expected", "a"), ("contract_actual", "b")]), let_).starts_with("Compare the two messages.")
			and FuzzView.decide([("finding_kind", "performance_budget"), ("budget_metric", "allocs"), ("budget_value", "15"), ("budget_limit", "1")], let_).starts_with("Decide whether `LET` needs 15 allocation calls.")
	}

	is_trace_target : Decode.Slice -> Bool
	is_trace_target = |data| Decode.rows(data, "notes").any(|n| Decode.text(n, "code") == "trace_target")

	finding_label : Decode.Row -> Str
	finding_label = |f| "${Outcome.finding_kind(Decode.text(f, "finding_kind"))}: ${Fmt.clip(Outcome.finding_reason(f).replace_each("`", ""), 80)}"

	broken_rules : Decode.Slice -> List(Str)
	broken_rules = |data| Decode.rows(data, "trace_rules").keep_if(|r| Decode.text(r, "passed") == "0").map(|r| Outcome.stop(Outcome.trace_rule(r, Outcome.example_name(data, r))))

	example_outcome : Decode.Row -> Outcome.Words
	example_outcome = |e| match Decode.text(e, "outcome") {
		"passed" => { text: "Passed", tone: Good }
		"rejected" => { text: "Not used by the target", tone: Neutral }
		"failed" => { text: "Failed", tone: Bad }
		"trace_violation" => { text: "Broke a trace rule", tone: Bad }
		"undecided" => { text: "Not decided", tone: Caution }
		"stopped" => { text: "Stopped before it ended", tone: Neutral }
		"error" => { text: "Could not run", tone: Neutral }
		_ => { text: "Not recorded", tone: Neutral }
	}

	## Every example records its trace rules as passed, even with none declared.
	example_rules : Decode.Row -> Outcome.Words
	example_rules = |e| if Decode.text(e, "has_rules") == "0" {
		{ text: "None declared", tone: Neutral }
	} else match Decode.text(e, "trace_rules_passed") {
		"1" => { text: "Kept", tone: Good }
		"0" => { text: "Broken", tone: Bad }
		_ => { text: "Not recorded", tone: Neutral }
	}

	expect FuzzView.example_rules([("has_rules", "0"), ("trace_rules_passed", "1")]).text == "None declared"

	tried : Decode.Slice -> List((Str, Str))
	tried = |data| {
		a = Decode.first(data, "assurance")
		last = Decode.rows(data, "progress").last() ?? []
		count = |key, label| match Decode.uint_opt(a, key) {
			Ok(n) => [(label, Fmt.grouped(n))]
			Err(_) => []
		}
		attempted = Decode.uint(a, "fuzz_attempted")
		some = |key, label| if Decode.uint(last, key) == 0 {
			[]
		} else {
			[(label, Fmt.grouped(Decode.uint(last, key)))]
		}
		[
			if attempted == 0 {
				# The page says it as a limit.
				[]
			} else {
				[("Random inputs", Fmt.grouped(attempted))].concat(count("fuzz_accepted", "Kept"))
			},
			some("property_rejected", "Rejected by the target"),
			some("decode_rejected", "Did not decode"),
			if attempted == 0 and (!Decode.rows(data, "findings").is_empty() or Decode.uint(a, "fuzz_examples_total") == 0) {
				# The page names the example that failed, or says that there is none.
				[]
			} else {
				count("fuzz_examples_total", "Declared examples")
			},
		].join()
	}

	expect FuzzView.tried([("assurance", [[("fuzz_attempted", "0"), ("fuzz_examples_total", "2")]])]) == [("Declared examples", "2")]

	# ------------------------------------------------------------- failure

	failure : { data : Signal(ctx, Decode.Slice), findings : Signal(ctx, List(Decode.Row)), finding : Signal(ctx, Decode.Row), token : Signal(ctx, Str), active : Engine.Cell(st, Str), shown : Signal(ctx, Str), pictured : Signal(ctx, Bool), choose : Elem(ctx) } -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	failure = |{ data, findings, finding, token, active, shown, pictured, choose }| Html.div(
		"suite-lenses",
		[
			Engine.when(
				findings.map(|fs| fs.len() > 1),
				|| Html.div(
					"",
					[
						SliceUi.pick(findings, "finding_id", "choice", "Failure", active),
						Engine.element("p", [Engine.test_id("fuzz-finding-reason")], [CheckPage.rich(finding.map(|f| Outcome.stop(Outcome.finding_reason(f))))]),
					],
				),
				|| Engine.text(""),
			),
			Html.div(
				"check-rows",
				[
					CheckPage.facts(data.map2(finding, |d, f| FuzzView.comparison(f).concat(FuzzView.origin(d, f)))),
					CheckPage.fresh(
						data,
						|| Engine.when(
							pictured,
							|| WitnessView.below_picture(data, token, shown),
							|| WitnessView.view(data, token, shown),
						),
					),
				],
			),
			Engine.when(finding.map(FuzzView.has_two_inputs), || choose, || Engine.text("")),
			Html.p_s(finding.map(FuzzView.reduction), [Engine.class("check-note")]),
			Engine.when(shown.map(|id| id.is_empty()), || Html.p_s(finding.map(FuzzView.no_input), [Engine.test_id("fuzz-no-input")]), || Engine.text("")),
			Engine.when(
				finding.map(|f| !["", "[]"].contains(Decode.text(f, "breadcrumbs_json"))),
				|| Html.div(
					"",
					[
						Html.h3("Steps noted before the failure", ""),
						Engine.element(
							"ol",
							[Engine.class("check-list")],
							[
								Engine.each(finding.map(|f| Engine.Rows.by_position(Decode.list_text(Decode.text(f, "breadcrumbs_json")))), |step| Engine.element("li", [Engine.class("mono")], [Engine.text_s(step.item())])),
							],
						),
					],
				),
				|| Engine.text(""),
			),
			Engine.when(data.map2(finding, |d, f| Decode.text(f, "trace_complete") == "0" and !Decode.rows(d, "trace_events").is_empty()), || Html.p_s(finding.map(|f| "The list of recorded events is not complete: ${Fmt.plural(Decode.uint(f, "dropped_trace_events"), "event was", "events were")} dropped."), [Engine.class("check-note")]), || Engine.text("")),
		],
	)

	has_two_inputs : Decode.Row -> Bool
	has_two_inputs = |f| {
		(a, b) = (Decode.text(f, "witness_id"), Decode.text(f, "minimized_witness_id"))
		!a.is_empty() and !b.is_empty() and a != b
	}

	## A square for each call against a budget of calls, True for each that is
	## over it. None for a cost that is no count, or for more than fit.
	call_marks : Decode.Row -> List(Bool)
	call_marks = |f| {
		metric = Decode.text(f, "budget_metric")
		match (Decode.uint_opt(f, "budget_value"), Decode.uint_opt(f, "budget_limit")) {
			(Ok(used), Ok(allowed)) if ["allocs", "reallocs", "deallocs", "short_lived_allocs"].contains(metric) and used <= 60 =>
				List.repeat({}, used).map_with_index(|_, i| i >= allowed)
			_ => []
		}
	}

	expect {
		used = |metric, n| FuzzView.call_marks([("budget_metric", metric), ("budget_value", n), ("budget_limit", "1")])
		used("allocs", "3") == [False, True, True] and used("alloc_bytes", "3").is_empty() and used("allocs", "61").is_empty()
	}

	squares : Signal(ctx, List(Bool)) -> Elem(ctx)
	squares = |calls_| Html.div(
		"proof-calls",
		[
			Engine.element(
				"div",
				[Engine.attr("aria-hidden", "true")],
				[Engine.each(calls_.map(Engine.Rows.by_position), |call| Html.span_s(Engine.const(""), [Engine.class_s(call.item().map(|over| if (over) "over" else ""))]))],
			),
			Html.p("One square for each. A filled square is over the budget.", "check-note"),
		],
	)

	## Which declared example failed. A failure without one says nothing: only
	## an example's own record names it.
	origin : Decode.Slice, Decode.Row -> List((Str, Str))
	origin = |data, f| {
		witness = Decode.text(f, "witness_id")
		match Decode.rows(data, "examples").find_first(|e| !witness.is_empty() and Decode.text(e, "witness_id") == witness and ["failed", "trace_violation"].contains(Decode.text(e, "outcome"))) {
			Err(_) => []
			Ok(e) => [("Declared example", Decode.text(e, "name"))]
		}
	}

	expect {
		page = |outcome| [("examples", [[("name", "seed"), ("witness_id", "3"), ("outcome", outcome)]])]
		FuzzView.origin(page("failed"), [("witness_id", "3")]) == [("Declared example", "seed")]
			and FuzzView.origin(page("passed"), [("witness_id", "3")]).is_empty() and FuzzView.origin(page("failed"), [("witness_id", "4")]).is_empty()
	}

	no_input : Decode.Row -> Str
	no_input = |f| if Decode.text(f, "input_captured") == "0" {
		"The input that failed was too large to save, or the process ended before it could be saved."
	} else {
		"This failure has no input of its own."
	}

	## What was expected and what happened, side by side. Recordings before
	## 0.12 hold both only inside the message.
	comparison : Decode.Row -> List((Str, Str))
	comparison = |f| {
		message = Decode.text(f, "message")
		split = |text, mark| match text.split_first(mark) {
			Ok({ before, after }) => (before.trim(), after.trim())
			Err(_) => ("", "")
		}
		(expected, actual) = if !Decode.text(f, "contract_expected").is_empty() {
			(Decode.text(f, "contract_expected"), Decode.text(f, "contract_actual"))
		} else {
			(before, after) = split(message, "; actual:")
			if before.is_empty() {
				("", "")
			} else {
				(split(before, "expected:").1, after)
			}
		}
		metric = Decode.text(f, "budget_metric")
		value = |key| match Decode.number(f, key) {
			Ok(n) => Fmt.metric_value(n, metric)
			Err(_) => "Not recorded"
		}
		contract = if expected.is_empty() {
			[]
		} else {
			[
				("Expected", expected),
				(
					"Received",
					if actual.is_empty() {
						"It did not crash"
					} else {
						actual
					},
				),
			]
		}
		budget = if metric.is_empty() {
			[]
		} else {
			match (Decode.number(f, "budget_value"), Decode.number(f, "budget_limit")) {
				# The squares show the other two.
				(Ok(used), Ok(allowed)) if !FuzzView.call_marks(f).is_empty() and used > allowed => [("Over budget", Fmt.metric_value(used - allowed, metric))]
				_ => [(Fmt.metric_label(metric), value("budget_value")), ("Budget", value("budget_limit"))]
			}
		}
		contract.concat(budget)
	}

	expect FuzzView.comparison([("budget_metric", "allocs"), ("budget_limit", "1"), ("budget_value", "15")]) == [("Over budget", "14")]
	expect FuzzView.comparison([("budget_metric", "allocs"), ("budget_limit", "100"), ("budget_value", "150")]) == [(Fmt.metric_label("allocs"), "150"), ("Budget", "100")]
	expect FuzzView.comparison([("contract_expected", "division by zero"), ("contract_actual", "")]) == [("Expected", "division by zero"), ("Received", "It did not crash")]
	expect FuzzView.comparison([("finding_kind", "roc_crash"), ("message", "bang")]).is_empty()

	reduction : Decode.Row -> Str
	reduction = |f| match (Decode.number(f, "original_bytes"), Decode.number(f, "minimized_bytes")) {
		(Ok(original), Ok(small)) => if small < original {
			"roc-star made the input smaller: from ${Fmt.unit(original, "bytes")} to ${Fmt.unit(small, "bytes")}."
		} else {
			"roc-star could not make the input smaller than ${Fmt.unit(original, "bytes")}."
		}
		_ => ""
	}

	## A missing minimized size says nothing about whether shrinking ran.
	expect FuzzView.reduction([("original_bytes", "14")]).is_empty() and FuzzView.reduction([("original_bytes", "14"), ("minimized_bytes", "14")]).contains("could not")

	# --------------------------------------------------------------- goals

	goal_result : Decode.Row -> Outcome.Words
	goal_result = |g| {
		contract = Decode.text(g, "name").starts_with("crash:")
		match Decode.text(g, "reached") {
			"1" => {
				text: if contract {
					"Crashed as expected"
				} else {
					"Reached"
				},
				tone: Good,
			}
			"0" => if Decode.uint(g, "hit_inputs") > 0 {
				{ text: "Reached only by a failing input", tone: Caution }
			} else match Decode.text(g, "tried") {
				"unplayed" => { text: "Not evaluated", tone: Neutral }
				"none" => { text: "Not checked", tone: Caution }
				"going" => { text: "Not reached yet", tone: Neutral }
				"stopped" => { text: "Not reached before the target stopped", tone: Caution }
				_ => { text: "Not reached", tone: Caution }
			}
			_ => { text: "Not recorded", tone: Neutral }
		}
	}

	expect FuzzView.goal_result([("name", "seven"), ("reached", "0"), ("hit_inputs", "3")]).text == "Reached only by a failing input"

	## The goals, those not reached first, each with how much of the check ran.
	## A goal that nothing tried has no result.
	goal_rows : Decode.Slice -> List(Decode.Row)
	goal_rows = |d| {
		a = Decode.first(d, "assurance")
		status = Outcome.status_of(d, Decode.first(d, "target"))
		untried = Decode.uint(a, "fuzz_attempted") == 0 and Decode.rows(d, "examples").is_empty()
		progress_ = match status {
			"nothing_to_check" => "unplayed"
			"waiting" | "pending" => "none"
			"going" => "going"
			"running" | "not_run" | "error" => if untried {
				"none"
			} else {
				"stopped"
			}
			# Nothing evaluated the goal, as in the saved query for goals.
			_ => if (untried) "unplayed" else ""
		}
		goals = Decode.rows(d, "goals").map(|g| g.append(("tried", progress_)))
		goals.keep_if(|g| Decode.text(g, "reached") != "1").concat(goals.keep_if(|g| Decode.text(g, "reached") == "1"))
	}

	expect {
		page = |status, stopped, examples| [
			("run_meta", [[("status", "verified")]]),
			("target", [[("target_id", "1"), ("kind", "fuzz"), ("status", status), ("stopped_by", stopped)]]),
			("examples", examples),
			("goals", [[("name", "seven"), ("reached", "0"), ("hit_inputs", "0")]]),
		]
		said = |d| FuzzView.goal_rows(d).map(|g| (FuzzView.goal_result(g).text, FuzzView.goal_hits(g)))
		one = [[("outcome", "passed")]]
		said(page("nothing_to_check", "", [])) == [("Not evaluated", "—")]
			and said(page("error", "interrupted", [])) == [("Not checked", "—")]
			and said(page("error", "deadline", one)) == [("Not reached before the target stopped", "0")]
			and said(page("verified", "", one)) == [("Not reached", "0")]
			and said(page("verified", "", [])) == [("Not evaluated", "—")]
	}

	goal_hits : Decode.Row -> Str
	goal_hits = |g| if ["none", "unplayed"].contains(Decode.text(g, "tried")) {
		"—"
	} else {
		Fmt.grouped(Decode.uint(g, "hit_inputs"))
	}

	goal_table : Signal(ctx, Decode.Slice) -> Elem(ctx)
	goal_table = |data| ReportTable.typed(
		Called("Goals"),
		[
			ReportTable.words("Goal", |g| Outcome.goal_name(Decode.text(g, "name"))),
			ReportTable.result("Result", FuzzView.goal_result),
			ReportTable.quietly(ReportTable.number("Inputs", FuzzView.goal_hits)),
			ReportTable.remarks(
				"First reached by",
				|g| match Decode.text(g, "first_source") {
					"example" => "An example"
					"exploration" => "A random input"
					_ => ""
				},
			),
		],
		data.map(FuzzView.goal_rows),
		"",
	)

	## An input picked on a chart, with the commands that act on it.
	saved : Signal(ctx, Decode.Slice), Signal(ctx, Str), Signal(ctx, Str), Str, Signal(ctx, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	saved = |data, token, id, kind, metric, shell| Engine.when(
		id.map(|n| !n.is_empty()),
		|| Html.div(
			"check-saved",
			[
				WitnessView.view(data, token, id),
				CheckPage.command_list({ data, id, metric }.Engine.Signal.map(|v| Decode.rows(v.data, "commands").keep_if(|c|
					Decode.text(c, "subject_kind") == kind and Decode.text(c, "witness_id") == v.id and (v.metric.is_empty() or Decode.text(c, "metric") == v.metric))), shell, "Commands for this input"),
			],
		),
		|| Html.p("No input was saved here.", "muted"),
	)

	goal_inputs : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	goal_inputs = |data, token, witness, shell| {
		goals = data.map(|d| Decode.rows(d, "goals").keep_if(|g| !Decode.text(g, "witness_id").is_empty()).map(|g| g.append(("label", Outcome.goal_name(Decode.text(g, "name"))))))
		Html.div(
			"suite-lenses",
			[
				SliceUi.pick(goals, "witness_id", "label", "Goal", witness),
				FuzzView.saved(data, token, goals.map2(witness.signal(), FuzzView.chart_witness), "goal", Engine.const(""), shell),
			],
		)
	}

	# ------------------------------------------------------------- details

	progress : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	progress = |data, token, witness, shell| {
		ticks = data.map(|d| Decode.rows(d, "progress"))
		goals = data.map(|d| Decode.rows(d, "goals"))
		pin = goals.map2(
			witness.signal(),
			|rs, id| if rs.any(|g| Decode.text(g, "witness_id") == id) {
				id
			} else {
				""
			},
		)
		Html.div(
			"suite-lenses",
			[
				Engine.when(
					ticks.map(|ts| ts.any(|t| !Decode.text(t, "cov_edges").is_empty())),
					|| Chart.view("fuzz-discovery", "Code reached over time", ticks.map2(goals, DrawFuzz.coverage), |id| [witness.set(id)]),
					|| Engine.text(""),
				),
				Engine.when(pin.map(|id| !id.is_empty()), || FuzzView.saved(data, token, pin, "goal", Engine.const(""), shell), || Engine.text("")),
				Chart.view("fuzz-throughput", "Share of inputs the target kept", ticks.map(DrawFuzz.rejections), |_| []),
			],
		)
	}

	costly : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	costly = |data, token, witness, shell| Engine.state(
		"",
		|metric| {
			doc = data.lift()
			rows = doc.map(|d| Decode.rows(d, "frontier"))
			metrics = rows.map(FuzzView.frontier_metrics)
			chosen = metrics.map2(
				metric.signal(),
				|ms, m| if ms.contains(m) {
					m
				} else {
					ms.first() ?? ""
				},
			)
			points = rows.map2(chosen, |rs, m| rs.keep_if(|r| Decode.text(r, "metric") == m))
			picked = points.map2(witness.signal(), FuzzView.frontier_witness)
			Html.div(
				"suite-lenses",
				[
					Engine.when(
						metrics.map(|ms| ms.len() > 1),
						|| Html.div(
							"toolbar",
							[
								Html.span_s(Engine.const("Cost"), [Engine.class("muted")]),
								Html.select(
									Engine.const("Cost"),
									chosen,
									metrics.map(|xs| Engine.Rows.distinct(xs, |v| v)),
									{ key: |v| v, label: Fmt.metric_label },
									[],
									metric.set_value(
										|s, ev| match ev {
											Chose(v) => v
											NotOffered => s
										},
									),
								),
							],
						),
						|| Engine.text(""),
					),
					Chart.view("fuzz-frontier", "Cost by input size", { points, chosen, picked }.Engine.Signal.map(|v| FuzzView.frontier_plot(v.points, v.chosen, v.picked)), |id| [witness.set(id)]),
					Html.p("Select a point to see its input.", "check-note"),
					FuzzView.saved(doc, token.lift(), picked, "frontier", chosen, shell),
				],
			)
		},
	)

	memory : Signal(ctx, Decode.Slice) -> Elem(ctx)
	memory = |data| Engine.state(
		{ scope: "", all: False },
		|panel| {
			rows = data.lift().map(|d| Decode.rows(d, "regions"))
			scopes = rows.map(
				|rs| rs.fold(
					[],
					|seen, r| {
						name = Decode.text(r, "scope_kind")
						if seen.contains(name) {
							seen
						} else {
							seen.append(name)
						}
					},
				),
			)
			scope = scopes.map2(
				panel.signal(),
				|ss, p| if ss.contains(p.scope) {
					p.scope
				} else {
					ss.first() ?? ""
				},
			)
			inside = rows.map2(scope, |rs, name| rs.keep_if(|r| Decode.text(r, "scope_kind") == name))
			most = inside.map(DrawFuzz.region_scale)
			shown = inside.map2(
				panel.signal(),
				|rs, p| if p.all {
					rs
				} else {
					rs.take_first(30)
				},
			)
			Html.div(
				"suite-lenses",
				[
					Engine.when(
						scopes.map(|ss| ss.len() > 1),
						|| Html.div(
							"toolbar",
							[
								Html.span_s(Engine.const("Memory of"), [Engine.class("muted")]),
								Html.select(
									Engine.const("Memory of"),
									scope,
									scopes.map(|ss| Engine.Rows.distinct(ss, |s| s)),
									{ key: |s| s, label: Outcome.scope },
									[Engine.test_id("fuzz-memory-scope")],
									panel.set_value(
										|p, ev| match ev {
											Chose(s) => { ..p, scope: s }
											NotOffered => p
										},
									),
								),
							],
						),
						|| Engine.text(""),
					),
					Html.h3("Most memory in use at one time, by region", ""),
					Html.p("All bars share one scale. A region inside another is indented. The line across a bar is its saved baseline.", "check-note"),
					Html.div(
						"",
						[
							Engine.each(
								rows.map2(shown, |all, rs| (all, rs)).map2(most, |(all, rs), top| Engine.Rows.distinct(rs.map(|r| (r, DrawFuzz.region_depth(all, r), top)), |(r, _, _)| Decode.text(r, "region_id"))),
								|entry| Html.unsafe_html("div", [Engine.class("suite-bullet-row")], entry.field(|(r, depth, top)| DrawFuzz.region_bullet(r, depth, top))),
							),
						],
					),
					Engine.when(inside.map2(shown, |rs, ys| rs.len() > ys.len()), || Html.button_s(inside.map(|rs| "Show all ${Fmt.grouped(rs.len())} regions"), [Engine.class("small"), Engine.test_id("fuzz-all-regions")], panel.update(|p| { ..p, all: True })), || Engine.text("")),
					ReportTable.typed(
						Titled("Memory asked for"),
						[
							ReportTable.words("Region", |r| Outcome.region(Decode.text(r, "name"))),
							ReportTable.number("Total", |r| FuzzView.bytes(r, "requested_bytes")),
							ReportTable.quietly(ReportTable.number("Baseline", |r| FuzzView.bytes(r, "baseline_requested_bytes"))),
							ReportTable.result("Compared", |r| Outcome.baseline(Decode.text(r, "baseline_status"))),
							ReportTable.number(
								"Inputs",
								|r| match Decode.uint_opt(r, "observed_inputs") {
									Ok(n) => Fmt.grouped(n)
									Err(_) => ""
								},
							),
						],
						inside,
						"No region was recorded.",
					),
				],
			)
		},
	)

	bytes : Decode.Row, Str -> Str
	bytes = |r, key| match Decode.number(r, key) {
		Ok(n) => Fmt.unit(n, "bytes")
		Err(_) => ""
	}

	trace : Signal(ctx, Decode.Slice) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	trace = |data| {
		events = data.map(|d| Decode.rows(d, "trace_events"))
		Html.div(
			"suite-lenses",
			[
				ReportTable.typed(
					Titled("Trace rules"),
					[
						ReportTable.words("Rule", |r| Decode.text(r, "sentence")),
						ReportTable.result(
							"Result",
							|r| match Decode.text(r, "passed") {
								"1" => { text: "Kept", tone: Good }
								"0" => { text: "Broken", tone: Bad }
								_ => { text: "Not recorded", tone: Neutral }
							},
						),
					],
					data.map(
						|d| {
							rules = Decode.rows(d, "trace_rules").map(|r| r.append(("sentence", Outcome.trace_rule(r, Outcome.example_name(d, r)).replace_each("`", ""))))
							rules.keep_if(|r| Decode.text(r, "passed") != "1").concat(rules.keep_if(|r| Decode.text(r, "passed") == "1"))
						},
					),
					"No trace rule was declared.",
				),
				Engine.when(
					events.map(|es| !es.is_empty()),
					|| Html.div(
						"suite-lenses",
						[
							Chart.view("fuzz-trace-swimlane", "Events by region, in order", events.map(DrawFuzz.trace_swimlane), |_| []),
							Engine.when(events.map(|es| es.len() > DrawFuzz.lane_limit), || Html.p_s(events.map(|es| "The diagram shows the first ${DrawFuzz.lane_limit.to_str()} of ${Fmt.grouped(es.len())} events. The table has all of them."), [Engine.class("check-note"), Engine.test_id("fuzz-lane-cut")]), || Engine.text("")),
						],
					),
					|| Engine.text(""),
				),
				ReportTable.typed(
					Titled("Events"),
					[
						ReportTable.number("Step", |r| Decode.text(r, "seq")),
						ReportTable.words(
							"What",
							|r| match Decode.text(r, "event_kind") {
								"begin" => "Begins"
								"end" => "Ends"
								"mark" => "Mark"
								_ => ""
							},
						),
						ReportTable.code("Name", |r| Outcome.region(Decode.text(r, "name"))),
						ReportTable.words("In region", |r| Outcome.region(Decode.text(r, "region_name"))),
					],
					events,
					"No event was recorded.",
				),
			],
		)
	}

	frontier_metrics : List(Decode.Row) -> List(Str)
	frontier_metrics = |rows| rows.fold(
		[],
		|seen, r| {
			m = Decode.text(r, "metric")
			if m.is_empty() or seen.contains(m) {
				seen
			} else {
				seen.append(m)
			}
		},
	)

	frontier_plot : List(Decode.Row), Str, Str -> Chart.Layout
	frontier_plot = |rows, metric, selected_witness| {
		m = if metric.is_empty() {
			Decode.text(rows.first() ?? [], "metric")
		} else {
			metric
		}
		points = rows.keep_if(|r| Decode.text(r, "metric") == m).fold(
			[],
			|out, r| {
				size = Decode.number(r, "size_class_bytes") ?? 0
				size_lbl = Fmt.unit(size, "bytes")
				add_pt = |key, id_key, series, tag| match Decode.number(r, key) {
					Ok(v) => [
						{
							x: size,
							y: v,
							id: if id_key.is_empty() {
								""
							} else {
								Decode.text(r, id_key)
							},
							label: "${size_lbl} · ${tag}: ${Fmt.metric_value(v, m)}",
							series,
						},
					]
					Err(_) => []
				}
				out.concat(add_pt("typical_median", "", 0, "Typical input"))
					.concat(add_pt("worst_value", "witness_id", 4, "Most costly input"))
					.concat(add_pt("budget_limit", "", 3, "Budget"))
			},
		)
		used = |series| points.any(|p| p.series == series)
		keys = [Chart.key("Typical input", 0), Chart.key("Most costly input", 4), Chart.key("Budget", 3)]
		{
			..Chart.layout_ext("fuzz-frontier", "Input size (bytes)", Fmt.metric_label(m), Log10, Lines, points, selected_witness, Err(NoCeiling)),
			keys: if used(3) {
				keys
			} else {
				keys.take_first(2)
			},
		}
	}

	frontier_witness : List(Decode.Row), Str -> Str
	frontier_witness = |rows, choice| {
		plotted = rows.keep_if(|r| (Decode.number(r, "size_class_bytes") ?? 0) > 0 and (Decode.number(r, "worst_value") ?? 0) > 0 and !Decode.text(r, "witness_id").is_empty())
		if plotted.is_empty() {
			FuzzView.chart_witness(rows, choice)
		} else {
			FuzzView.chart_witness(plotted, choice)
		}
	}

	chart_witness : List(Decode.Row), Str -> Str
	chart_witness = |rows, choice| {
		ids = rows.map(|r| Decode.text(r, "witness_id")).drop_if(Str.is_empty)
		if ids.contains(choice) {
			choice
		} else {
			ids.first() ?? ""
		}
	}

	finding_witness : Decode.Row, Bool -> Str
	finding_witness = |r, show_original| {
		original = Decode.text(r, "witness_id")
		minimized = Decode.text(r, "minimized_witness_id")
		if minimized.is_empty() or (show_original and !original.is_empty()) {
			original
		} else {
			minimized
		}
	}

	## Chart selections cannot leak a replay input from another metric or goal.
	expect {
		rows = [[("witness_id", "")], [("witness_id", "23")], [("witness_id", "42")]]
		FuzzView.chart_witness(rows, "7") == "23" and FuzzView.chart_witness(rows, "42") == "42" and FuzzView.chart_witness([], "42").is_empty()
	}

	## Only the selected finding can provide an input for replay.
	expect {
		row = [("witness_id", "7"), ("minimized_witness_id", "2")]
		FuzzView.finding_witness(row, True) == "7" and FuzzView.finding_witness(row, False) == "2"
			and FuzzView.finding_witness([("witness_id", "7")], False) == "7" and FuzzView.finding_witness([], False).is_empty()
	}
}
