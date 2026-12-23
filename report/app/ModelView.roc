import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import CheckPage
import Decode
import Draw
import DrawModel
import DrawStateGraph
import Fmt
import Outcome
import ReportTable
import SliceUi

ModelView := [].{
	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), CheckPage.Kept(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, active, kept| {
		run = data.map(|d| Decode.first(d, "run"))
		row = data.map(|d| Decode.first(d, "target"))
		options = data.map(|d| ModelView.trace_options(Decode.rows(d, "traces"), Decode.rows(d, "rules")))
		failures = options.map(|xs| xs.keep_if(|o| Decode.text(o, "trace_purpose") != "goal_witness"))
		chosen = SliceUi.selected(options, "trace_id", active)
		trace = SliceUi.selected_rows(data, chosen, "traces", "trace_id")
		rules = data.map(ModelView.rule_rows)
		CheckPage.body({
			data,
			row,
			token,
			evidence_title: failures.map(
				|xs| if xs.is_empty() {
					"New states at each distance from the start"
				} else {
					"States and events"
				},
			),
			has_figure: failures.map2(data, |xs, d| if (xs.is_empty()) !Decode.rows(d, "frontier").is_empty() else ModelView.drawn_failure(d).is_ok()),
			caption: run.map(
				|r| match Decode.uint_opt(r, "total_states") {
					Ok(n) => "${Fmt.plural(n, "state", "states")} found"
					Err(_) => ""
				},
			),
			figure: [
				Engine.when(
					failures.map(|xs| !xs.is_empty()),
					|| CheckPage.fresh(data, || ModelView.failing_graph(data)),
					|| Chart.view("model-reach", "New states at each distance from the start", data.map2(run, |d, r| DrawModel.frontier(Decode.rows(d, "frontier"), r)), |_| []),
				),
			],
			evidence: [
				# The same path in words.
				Engine.when(failures.map(|xs| !xs.is_empty()), || CheckPage.fresh(data, || ModelView.trace_panel(options, chosen, trace, run, active)), || Engine.text("")),
				Engine.when(data.map(|d| Decode.missing(d, ["rules"]).is_empty() and Decode.rows(d, "rules").is_empty()), || Html.p("No rule or goal was recorded for this target.", "check-note"), || Engine.text("")),
				Engine.when(
					rules.map(|rs| !rs.is_empty()),
					|| CheckPage.fresh(
						data,
						|| ReportTable.typed(
							Titled("Rules and goals for the whole search"),
							[
								ReportTable.words("Name", |r| Decode.text(r, "name")),
								ReportTable.words("What it says", |r| Outcome.rule_kind(Decode.text(r, "rule_kind"))),
								ReportTable.result("Result", |r| Outcome.rule_verdict({ verdict: Decode.text(r, "verdict"), extent: Decode.text(r, "extent") })),
							],
							rules,
							"",
						),
					),
					|| Engine.text(""),
				),
			],
			subjects: Engine.const([]),
			advice: data.map(ModelView.advice),
			next: [
				CheckPage.snippet({
					id: "roc",
					title: "Keep this path as a test",
					copy: "Copy test template",
					note: Engine.const("Replace `your_machine` with the machine this target explores, and put the test in the same file. It fails until the rule holds along this path."),
					text: data.map2(chosen, ModelView.replay_snippet),
				}),
			],
			details: [
				{ id: "search", label: "How the search went", hidden: Engine.const(False), body: || ModelView.search_detail(data, run, failures.map(|xs| !xs.is_empty())) },
				{ id: "goals", label: "Paths to goals", hidden: options.map2(failures, |all, bad| all.is_empty() or !bad.is_empty()), body: || ModelView.trace_panel(options, chosen, trace, run, active) },
				{ id: "states", label: "States and events", hidden: data.map(|d| Decode.rows(d, "edges").is_empty() and Decode.rows(d, "events").is_empty()), body: || ModelView.states_detail(data) },
				{ id: "solver", label: "Solver", hidden: data.map(|d| Decode.rows(d, "claims").is_empty()), body: || ModelView.solver_detail(data) },
				{ id: "fuzz", label: "Fuzzing this model", hidden: data.map(|d| Decode.rows(d, "companion").is_empty()), body: || ModelView.companion(data) },
			],
			kept,
		})
	}

	## The states and events around a failure, where they are few enough to read
	## without a scroll bar.
	failing_graph : Signal(ctx, Decode.Slice) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	failing_graph = |data| Chart.view("model-failing", "States and events", data.map(|d| ModelView.drawn_failure(d) ?? DrawStateGraph.graph([])), |_| [])

	drawn_failure : Decode.Slice -> Try(Chart.Layout, [TooLarge])
	drawn_failure = |d| {
		frame = DrawStateGraph.failing_graph(Decode.rows(d, "edges"), ModelView.last_step(d))
		wide = match frame.room {
			Exactly(n) => n
			_ => 0
		}
		if frame.marks.is_empty() or wide > ModelView.graph_room.width or frame.height > ModelView.graph_room.height {
			Err(TooLarge)
		} else {
			Ok(frame)
		}
	}

	graph_room = { width: 760.U64, height: 900.U64 }

	## The last step of the failing path, which the graph marks.
	last_step : Decode.Slice -> DrawStateGraph.Fault
	last_step = |data| {
		first = Decode.rows(data, "traces").find_first(|r| Decode.text(r, "trace_purpose") == "counterexample") ?? []
		id = Decode.text(first, "trace_id")
		final = Decode.rows(data, "traces").keep_if(|r| Decode.text(r, "trace_id") == id).last() ?? []
		if final.is_empty() or Decode.text(Decode.first(data, "run"), "verdict") != "Violated" {
			DrawStateGraph.no_fault
		} else {
			{ from: ModelView.summary(final, "state_before_json"), event: Decode.text(final, "event_name"), to: ModelView.summary(final, "state_after_json"), says: "breaks the rule" }
		}
	}

	## What to look at, from how the failing path ends.
	look_at : Decode.Slice -> Str
	look_at = |data| {
		run = Decode.first(data, "run")
		broken = Decode.rows(data, "rules").find_first(|r| ["violated", "unfulfilled", "stranded", "unreached"].contains(Decode.text(r, "verdict"))) ?? []
		rule = if broken.is_empty() {
			"the rule"
		} else {
			"`${Decode.text(broken, "name")}`"
		}
		id = Decode.text(Decode.rows(data, "traces").find_first(|r| Decode.text(r, "trace_purpose") != "goal_witness") ?? [], "trace_id")
		final = Decode.rows(data, "traces").keep_if(|r| Decode.text(r, "trace_id") == id).last() ?? []
		event = Decode.text(final, "event_name")
		state = |key| {
			text = ModelView.summary(final, key)
			if ModelView.unknown_state(text) or text == "<crashed>" or text.count_utf8_bytes() > 90 {
				""
			} else {
				"`${text}`"
			}
		}
		(before, after) = (state("state_before_json"), state("state_after_json"))
		here = |text| if text.is_empty() {
			""
		} else {
			" in the state ${text}"
		}
		match Decode.text(run, "verdict") {
			"Violated" => if event.is_empty() {
				"Check the starting states of the model. One of them already breaks ${rule}."
			} else {
				"Check what allows `${event}`${here(before)}. This step breaks ${rule}."
			}
			"Crashed" => if event.is_empty() {
				""
			} else {
				"Check how the model handles `${event}`${here(before)}. This step crashes."
			}
			"Deadlock" => "Decide whether the model may end${here(after)}. No event is possible there."
			"Unfulfilled" => "Decide which event must leave the steps that repeat. Until one does, ${rule} is put off forever."
			"Stranded" => "Check `${event}`${here(before)}. After this step ${rule} is out of reach."
			"KeyCollision" => "Add to the key what differs between the two states at the end of the path."
			"Unreached" => if Decode.text(run, "extent") == "Bounded" {
				""
			} else {
				"Check which event should lead to ${rule}. The search tried every state and none of them reaches it."
			}
			"NotInductive" => "Add to the rule what else is always true of a state. The proof tried a state that the model may never reach."
			_ => ""
		}
	}

	## Every part of the sentence is in the recording.
	expect {
		step = |event, before, after| [("trace_id", "1"), ("trace_purpose", "counterexample"), ("event_name", event), ("state_before_json", "\"${before}\""), ("state_after_json", "\"${after}\"")]
		page = |verdict, last| [("run", [[("verdict", verdict)]]), ("rules", [[("name", "one holds"), ("verdict", "violated")]]), ("traces", [step("", "0", "0"), last])]
		ModelView.look_at(page("Violated", step("Enter", "1", "2"))) == "Check what allows `Enter` in the state `1`. This step breaks `one holds`."
			and ModelView.look_at(page("Crashed", step("Enter", "...", "<crashed>"))) == "Check how the model handles `Enter`. This step crashes."
			and ModelView.look_at(page("Holds", step("Enter", "1", "2"))).is_empty()
			and ModelView.last_step(page("Violated", step("Enter", "1", "2"))) == { from: "1", event: "Enter", to: "2", says: "breaks the rule" }
	}

	## A search that stopped at a limit gives the same answer until its limit
	## or the model changes.
	advice : Decode.Slice -> Str
	advice = |data| {
		row = Decode.first(data, "target")
		if Outcome.stopped_at(data, row).is_empty() {
			return ModelView.look_at(data)
		}
		option = match Decode.text(Decode.assurance_for(data, Decode.text(row, "target_id")), "bounded_reason") {
			"max_steps" => "`depth`"
			"max_states" => "`max_states`"
			_ => return ""
		}
		"Raise ${option} in the options of this model, or make the model smaller. The same options stop the search at the same place."
	}

	expect {
		page = |reason, status| [("target", [[("target_id", "6"), ("kind", "model_explore"), ("status", status)]]), ("assurance", [[("target_id", "6"), ("model_extent", "Bounded"), ("bounded_reason", reason)]])]
		ModelView.advice(page("max_states", "inconclusive")).starts_with("Raise `max_states`") and ModelView.advice(page("max_steps", "inconclusive")).starts_with("Raise `depth`") and ModelView.advice(page("max_states", "finding")).is_empty()
	}

	## Broken rules first, then rules without a full answer.
	rule_rows : Decode.Slice -> List(Decode.Row)
	rule_rows = |data| {
		extent = Decode.text(Decode.first(data, "run"), "extent")
		rows = Decode.rows(data, "rules").map(|r| r.append(("extent", extent)))
		pick = |tone| rows.keep_if(|r| Outcome.rule_verdict({ verdict: Decode.text(r, "verdict"), extent }).tone == tone)
		[Bad, Caution, Neutral, Good].map(pick).join()
	}

	## A crash or key collision may have no rule reference. Select from
	## recorded traces and put counterexamples ahead of reached goals.
	trace_options : List(Decode.Row), List(Decode.Row) -> List(Decode.Row)
	trace_options = |steps, rules| {
		names = rules.fold(
			Dict.empty(),
			|acc, rule| {
				id = Decode.text(rule, "shortest_trace_id")
				if id.is_empty() or acc.contains(id) {
					acc
				} else {
					acc.insert(id, Decode.text(rule, "name"))
				}
			},
		)
		choices = steps.fold(
			{ seen: Set.empty(), issues: [], goals: [] },
			|acc, step| {
				id = Decode.text(step, "trace_id")
				if acc.seen.contains(id) {
					return acc
				}
				purpose = Decode.text(step, "trace_purpose")
				rule_name = Decode.text(step, "rule_name")
				name = if rule_name.is_empty() {
					names.get(id) ?? "path ${id}"
				} else {
					rule_name
				}
				label = match purpose {
					"goal_witness" => "Reaches: ${name}"
					"counterexample" | "lasso_stem" | "lasso_cycle" => "Breaks: ${name}"
					"crash_trace" => "Crashes"
					_ => name
				}
				item = step.append(("trace_label", label))
				if purpose == "goal_witness" {
					{ ..acc, seen: acc.seen.insert(id), goals: acc.goals.append(item) }
				} else {
					{ ..acc, seen: acc.seen.insert(id), issues: acc.issues.append(item) }
				}
			},
		)
		choices.issues.concat(choices.goals)
	}

	## A goal declared first cannot hide an unlinked failure.
	expect {
		goal = [("trace_id", "2"), ("trace_purpose", "goal_witness")]
		fault = [("trace_id", "3"), ("trace_purpose", "counterexample"), ("rule_name", "key collision")]
		items = ModelView.trace_options([goal, goal, fault], [[("shortest_trace_id", "2"), ("name", "sent")]])
		items.map(|r| Decode.text(r, "trace_label")) == ["Breaks: key collision", "Reaches: sent"]
	}

	## A test that replays the recorded events. It is offered only where
	## `Model.replay` can see the failure, and only for a model whose events
	## are written as Roc.
	replay_snippet : Decode.Slice, Decode.Row -> Str
	replay_snippet = |data, option| {
		run = Decode.first(data, "run")
		id = Decode.text(option, "trace_id")
		steps = Decode.rows(data, "traces").keep_if(|r| Decode.text(r, "trace_id") == id).drop_first(1)
		events = steps.fold(
			Ok([]),
			|acc, r| match (acc, CheckPage.roc_tag(Decode.text(r, "event_name"))) {
				(Ok(xs), Ok(event)) => Ok(xs.append(event))
				_ => Err(NotRoc)
			},
		)
		visible = ["Violated", "Deadlock", "Crashed"].contains(Decode.text(run, "verdict"))
		if id.is_empty() or Decode.text(option, "trace_purpose") == "goal_witness" or !visible or Decode.text(run, "mode").starts_with("symbolic_") {
			return ""
		}
		match events {
			Ok(xs) => if xs.is_empty() {
				""
			} else {
				shown = Str.join_with(xs, ", ")
				listed = if shown.to_utf8().len() <= 72 {
					"[${shown}]"
				} else {
					"[\n        ${Str.join_with(xs, ",\n        ")},\n    ]"
				}
				"expect {\n    events = ${listed}\n    Model.replay(your_machine, events).verdict == Completed\n}"
			}
			Err(_) => ""
		}
	}

	## All four events of visual/fail.sqlite target 3, written as Roc.
	expect {
		step = |event| [("trace_id", "1"), ("trace_purpose", "counterexample"), ("event_name", event)]
		data = [("run", [[("mode", "bfs_search"), ("verdict", "Violated")]]), ("traces", [step(""), step("Request"), step("Request"), step("Enter"), step("Enter")])]
		ModelView.replay_snippet(data, step("")) == "expect {\n    events = [Request, Request, Enter, Enter]\n    Model.replay(your_machine, events).verdict == Completed\n}"
	}

	## No snippet where the test would pass at once, or would not compile.
	expect {
		step = |event| [("trace_id", "1"), ("trace_purpose", "counterexample"), ("event_name", event)]
		text = |verdict, event| ModelView.replay_snippet([("run", [[("mode", "bfs_search"), ("verdict", verdict)]]), ("traces", [step(""), step(event)])], step(""))
		text("Unfulfilled", "Try").is_empty() and text("Violated", "worker one").is_empty() and text("Violated", "Add(<fn>)").is_empty() and !text("Violated", "Add(2)").is_empty()
	}

	# --------------------------------------------------------------- trace

	Step : { index : U64, event : Str, change : Str, mark : Str, repeats : Bool }

	## Each row of the path in words. The last row says how the path ends.
	path_steps : List(Decode.Row), Decode.Row -> List(ModelView.Step)
	path_steps = |rows, run| {
		first = rows.first() ?? []
		purpose = Decode.text(first, "trace_purpose")
		rule = Decode.text(first, "rule_name")
		start = ModelView.loop_start(rows, run)
		last = rows.len().max(1) - 1
		rows.map_with_index(
			|r, index| {
				after = ModelView.summary(r, "state_after_json")
				is_crash = after == "<crashed>"
				moves = ModelView.changes(r)
				change = if index == 0 {
					if ModelView.unknown_state(after) {
						"State not recorded"
					} else {
						after
					}
				} else if is_crash {
					"The step crashed, so there is no state after it"
				} else if ModelView.unknown_state(after) {
					"State not recorded"
				} else if !moves.is_empty() {
					Str.join_with(moves.map(|c| "${c.field}: ${ModelView.or_none(c.before)} → ${ModelView.or_none(c.after)}"), ", ")
				} else if Decode.text(r, "state_before_json") != Decode.text(r, "state_after_json") {
					before = ModelView.summary(r, "state_before_json")
					if ModelView.unknown_state(before) {
						after
					} else {
						"${before} → ${after}"
					}
				} else {
					"The state stays the same"
				}
				mark = if is_crash {
					"Crashes here"
				} else if index != last or purpose == "goal_witness" {
					""
				} else if start > 0 {
					""
				} else {
					match Decode.text(run, "verdict") {
						"Violated" => "Breaks the rule"
						"Deadlock" => "No event is possible here"
						"Unfulfilled" => "The path ends here without it"
						"KeyCollision" => "Shares a key with a different state"
						"Stranded" => "Can no longer get there from here"
						_ => if rule.is_empty() {
							""
						} else {
							"Breaks the rule"
						}
					}
				}
				{
					index,
					event: if index == 0 {
						"Start"
					} else {
						Decode.text(r, "event_name")
					},
					change,
					mark,
					repeats: start > 0 and index >= start,
				}
			},
		)
	}

	or_none : Str -> Str
	or_none = |text| if text.is_empty() {
		"nothing"
	} else {
		text
	}

	## A crash keeps only the last state. The others are placeholders.
	unknown_state : Str -> Bool
	unknown_state = |text| ["", "...", "…", "<init>"].contains(text)

	## The first step of the part that repeats, or 0.
	loop_start : List(Decode.Row), Decode.Row -> U64
	loop_start = |rows, run| {
		purpose = Decode.text(rows.first() ?? [], "trace_purpose")
		recorded = Decode.uint(run, "cycle_start_step")
		found = rows.find_first_index(|r| Decode.text(r, "trace_purpose") == "lasso_cycle") ?? 0
		start = if found > 0 {
			found
		} else if ["goal_witness", "crash_trace"].contains(purpose) {
			0
		} else {
			recorded
		}
		if start < rows.len() {
			start
		} else {
			0
		}
	}

	## evidence/apps/model.sqlite target 8 records "..." for lost states.
	expect {
		step = |event, before, after| [("trace_purpose", "crash_trace"), ("rule_name", "crash (step)"), ("event_name", event), ("state_before_json", "\"${before}\""), ("state_after_json", "\"${after}\""), ("diff_json", "{}")]
		rows = ModelView.path_steps([step("", "<init>", "..."), step("Up", "...", "..."), step("Up", "...", "3"), step("Up", "3", "<crashed>")], [("verdict", "Crashed")])
		rows.map(|r| r.change) == ["State not recorded", "State not recorded", "3", "The step crashed, so there is no state after it"] and rows.map(|r| r.mark) == ["", "", "", "Crashes here"]
	}

	trace_panel : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	trace_panel = |options, chosen, trace, run, active| Html.div(
		"model-trace",
		[
			Engine.when(options.map(|xs| xs.len() > 1), || SliceUi.pick(options, "trace_id", "trace_label", "Path", active), || Engine.text("")),
			Html.p_s(chosen.map2(trace, ModelView.trace_intro), [Engine.class("check-note")]),
			ModelView.walk(trace, run),
		],
	)

	trace_intro : Decode.Row, List(Decode.Row) -> Str
	trace_intro = |option, rows| {
		count = Fmt.plural(rows.len().max(1) - 1, "event", "events")
		match Decode.text(option, "trace_purpose") {
			"goal_witness" => "The shortest path found to this goal takes ${count}."
			"crash_trace" => "${count} lead to the crash. The states before it were lost with the process, apart from the last one."
			"lasso_stem" | "lasso_cycle" => "The marked steps can repeat forever, so what must happen never does."
			_ => "This is the shortest path found to the failure."
		}
	}

	## The whole path as a list, and the state after the chosen step.
	walk : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row) -> Elem(ctx)
	walk = |trace, run_row| Engine.remount_on(
		trace.map(|rs| Decode.text(rs.first() ?? [], "trace_id")),
		|| Engine.state(
			{ picked: U64.highest, all: False },
			|cursor| {
				rows = trace.lift()
				listed = rows.map2(run_row.lift(), ModelView.path_steps)
				held = cursor.signal()
				position = rows.map2(
					held,
					|rs, h| {
						last = rs.len().max(1) - 1
						{ index: h.picked.min(last), last }
					},
				)
				current = rows.map2(position, |rs, pos| rs.get(pos.index) ?? [])
				start = rows.map2(run_row.lift(), ModelView.loop_start)
				# The end of a long path explains the failure, so keep it in view.
				shown = listed.map2(
					held,
					|xs, h| if h.all or xs.len() <= 14 {
						xs
					} else {
						xs.take_first(2).concat(xs.take_last(10))
					},
				)
				skipped = listed.map2(shown, |xs, ys| xs.len().max(ys.len()) - ys.len())
				up = Engine.Chord.plain("ArrowUp")
				down = Engine.Chord.plain("ArrowDown")
				Html.div(
					"model-walk",
					[
						Html.div(
							"model-path",
							[
								Html.div_attrs(
									[
										Engine.class("model-steps"),
										Engine.attr("role", "group"),
										Html.aria_label("Steps. The up and down arrow keys move between them."),
										Engine.on_key(
											{ keymap: Engine.const(Engine.Keymap.prevent([up, down])) },
											cursor.set_value_by(
												position,
												|h, pos, press|
													{
														..h,
														all: True,
														picked: if press.heard == up {
															pos.index.max(1) - 1
														} else {
															(pos.index + 1).min(pos.last)
														},
													},
											),
										),
									],
									[
										Engine.each(
											shown.map(|xs| Engine.Rows.distinct(xs, |s| s.index.to_str())),
											|entry| {
												step = entry.item()
												is_current = step.map2(position.lift_row(), |s, pos| s.index == pos.index)
												Html.div(
													"model-step-row",
													[
														Engine.when(step.map2(skipped.lift_row(), |s, n| n > 0 and s.index == n + 2), || Html.p_s(skipped.lift_row().map(|n| "${Fmt.plural(n, "step", "steps")} not shown"), [Engine.class("check-note")]), || Engine.text("")),
														Engine.element(
															"button",
															[
																Engine.attr("type", "button"),
																Engine.class_s(
																	step.map2(
																		is_current,
																		|s, c| "model-step${
																			if c {
																				" active"
																			} else {
																				""
																			}
																		}${
																			if s.mark.is_empty() {
																				""
																			} else {
																				" fault"
																			}
																		}${
																			if s.repeats {
																				" repeats"
																			} else {
																				""
																			}
																		}",
																	),
																),
																Engine.attr_s(
																	"aria-pressed",
																	is_current.map(
																		|c| if c {
																			"true"
																		} else {
																			"false"
																		},
																	),
																),
																Engine.on_click(cursor.lift_row().update_by(step, |h, s| { ..h, picked: s.index })),
															],
															[
																Html.span_s(step.map(|s| s.index.to_str()), [Engine.class("model-step-index")]),
																Html.span_s(step.map(|s| s.event), [Engine.class("model-step-event")]),
																Html.span_s(step.map(|s| s.change), [Engine.class("model-step-change")]),
																Engine.when(step.map(|s| s.repeats), || Engine.element("span", [Engine.class("model-step-mark")], [Engine.text("Repeats")]), || Engine.text("")),
																Engine.when(step.map(|s| !s.mark.is_empty()), || Html.span_s(step.map(|s| s.mark), [Engine.class("model-step-mark bad")]), || Engine.text("")),
															],
														),
													],
												)
											},
										),
									],
								),
								Engine.when(skipped.map(|n| n > 0), || Html.button_s(listed.map(|xs| "Show all ${(xs.len().max(1) - 1).to_str()} steps"), [Engine.class("small"), Engine.test_id("model-all-steps")], cursor.update(|h| { ..h, all: True })), || Engine.text("")),
								Engine.when(start.map(|s| s > 0), || Html.button_s(start.map(|s| "Then back to step ${s.to_str()}, again and again"), [Engine.class("small model-loop"), Engine.test_id("model-loop")], cursor.update_by(start, |h, s| { ..h, picked: s })), || Engine.text("")),
							],
						),
						Html.div(
							"model-state",
							[
								Html.div(
									"model-state-head",
									[
										Engine.element(
											"h3",
											[Engine.test_id("model-state-title")],
											[
												Engine.text_s(
													position.map(
														|pos| if pos.index == 0 {
															"State at the start"
														} else {
															"State after step ${pos.index.to_str()} of ${pos.last.to_str()}"
														},
													),
												),
											],
										),
										Html.div(
											"bench-segment",
											[
												Html.action_button(Engine.const("Previous"), position.map(|pos| pos.index == 0), [Engine.attr("aria-label", "Previous step"), Engine.test_id("model-previous-step")], cursor.update_by(position, |h, pos| { ..h, all: True, picked: pos.index.max(1) - 1 })),
												Html.action_button(Engine.const("Next"), position.map(|pos| pos.index == pos.last), [Engine.attr("aria-label", "Next step"), Engine.test_id("model-next-step")], cursor.update_by(position, |h, pos| { ..h, all: True, picked: (pos.index + 1).min(pos.last) })),
											],
										),
									],
								),
								Html.pre_s(current.map(|r| ModelView.state_text(ModelView.summary(r, "state_after_json"))), [Engine.class("suite-source"), Engine.test_id("model-state")]),
								ModelView.event_lists(current.map2(position, |r, pos| ModelView.possible(r, pos.index))),
								Engine.when(
									position.map(|pos| pos.index > 0),
									|| Engine.element(
										"details",
										[Engine.class("suite-trace-before")],
										[
											Engine.element("summary", [], [Engine.text("State before this step")]),
											Html.pre_s(current.map(|r| ModelView.state_text(ModelView.summary(r, "state_before_json"))), [Engine.class("suite-source")]),
										],
									),
									|| Engine.text(""),
								),
							],
						),
					],
				)
			},
		),
	)

	state_text : Str -> Str
	state_text = |text| if text == "<crashed>" {
		"No state: the step crashed"
	} else if ModelView.unknown_state(text) {
		"Not recorded"
	} else {
		text
	}

	Possible : { title : Str, enabled : Str, disabled : Str }

	## Recordings before 0.12 list the events of the state before the step.
	## At the start the two are the same.
	possible : Decode.Row, U64 -> ModelView.Possible
	possible = |r, index| {
		fresh = Decode.text(r, "enabled_state") == "after" or index == 0
		none = |key, text| {
			items = Decode.list_text(Decode.text(r, key))
			if Decode.text(r, key).is_empty() {
				"Not recorded"
			} else if items.is_empty() {
				text
			} else {
				Str.join_with(items, ", ")
			}
		}
		{
			title: if fresh {
				"Events that can happen next"
			} else {
				"Events that could happen before this step"
			},
			enabled: none("enabled_events_json", "None"),
			disabled: none("disabled_events_json", "None"),
		}
	}

	expect ModelView.possible([("enabled_state", "after"), ("enabled_events_json", "[\"Leave\"]")], 4) == { title: "Events that can happen next", enabled: "Leave", disabled: "Not recorded" }
	expect ModelView.possible([("enabled_events_json", "[]"), ("disabled_events_json", "[]")], 4) == { title: "Events that could happen before this step", enabled: "None", disabled: "None" }

	event_lists : Signal(ctx, ModelView.Possible) -> Elem(ctx)
	event_lists = |info| Html.div(
		"model-events",
		[
			Engine.element("h4", [Engine.test_id("model-events-title")], [Engine.text_s(info.map(|i| i.title))]),
			Html.p_s(info.map(|i| i.enabled), [Engine.class("mono"), Engine.test_id("model-enabled")]),
			Engine.when(
				info.map(|i| !["None", "Not recorded"].contains(i.disabled)),
				|| Html.div(
					"",
					[
						Engine.element("h4", [], [Engine.text("Not possible there")]),
						Html.p_s(info.map(|i| i.disabled), [Engine.class("mono muted"), Engine.test_id("model-disabled")]),
					],
				),
				|| Engine.text(""),
			),
		],
	)

	Change : { field : Str, before : Str, after : Str }

	changes : Decode.Row -> List(ModelView.Change)
	changes = |step| Decode.object_text(Decode.text(step, "diff_json")).map(
		|(field, json)| {
			pair = Decode.list_text(json)
			{ field, before: pair.get(0) ?? "", after: pair.get(1) ?? "" }
		},
	)

	summary : Decode.Row, Str -> Str
	summary = |step, key| {
		text = Decode.text(step, key)
		value = Decode.text(Decode.object_text(text), "summary")
		if !value.is_empty() {
			return value
		}
		# A crash trace records its states as JSON strings.
		(Decode.list_text("[${text}]").first()) ?? text
	}

	# ------------------------------------------------------------- details

	## `apart` is whether the evidence shows something else than this chart.
	search_detail : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Bool) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	search_detail = |data, run, apart| Html.div(
		"suite-lenses",
		[
			CheckPage.facts(data.map(ModelView.search_facts)),
			Engine.when(data.map2(apart, |d, yes| yes and !Decode.rows(d, "frontier").is_empty()), || Chart.view("model-frontier", "New states at each distance from the start", data.map2(run, |d, r| DrawModel.frontier(Decode.rows(d, "frontier"), r)), |_| []), || Engine.text("")),
		],
	)

	## Steps of one kind at every distance, or empty where none is recorded.
	summed : Decode.Slice, Str -> Str
	summed = |data, key| {
		total = Decode.rows(data, "frontier").fold(0.U64, |n, r| n + Decode.uint(r, key))
		if total == 0 {
			""
		} else {
			Fmt.grouped(total)
		}
	}

	search_facts : Decode.Slice -> List((Str, Str))
	search_facts = |data| {
		run = Decode.first(data, "run")
		n = |key| match Decode.uint_opt(run, key) {
			Ok(v) => Fmt.grouped(v)
			Err(_) => ""
		}
		deepest = match Decode.uint_opt(run, "max_depth_reached") {
			Ok(v) => Fmt.plural(v, "step", "steps")
			Err(_) => ""
		}
		allowed = match Decode.uint_opt(run, "depth_limit") {
			Ok(v) => Fmt.plural(v, "step", "steps")
			Err(_) => ""
		}
		stopped = Outcome.limit(Decode.text(run, "bounded_reason"))
		[
			(
				"Method",
				match Decode.text(run, "mode") {
					"bfs_search" => "Tries every event from every state"
					"symbolic_inductive" | "symbolic_k_inductive" => "Solver proof over all states"
					"symbolic_bmc" => "Solver check of the first steps"
					_ => ""
				},
			),
			("Different states found", n("total_states")),
			("Steps checked", n("total_steps")),
			("Led to a state seen before", ModelView.summed(data, "revisited_transitions")),
			("Changed nothing", ModelView.summed(data, "self_loops")),
			(
				"Furthest from the start",
				if Decode.text(run, "mode").ends_with("inductive") {
					""
				} else {
					deepest
				},
			),
			("Step limit", allowed),
			("Stopped by", stopped),
			("Solver steps per proof", n("k_bound")),
			("Event kinds in the proof", n("actions_checked")),
			(
				"How repeated states are found",
				match Decode.text(run, "dedup_mode") {
					"Exact" => "By comparing whole states"
					"Fingerprint128" => "By a 128-bit fingerprint"
					"KeyOnly" | "Key-only" => "By the key the target supplies"
					_ => ""
				},
			),
			(
				"Rules are checked",
				match Decode.text(run, "verify_mode") {
					"EveryStep" => "After every step"
					"NewStates" => "In each new state"
					_ => ""
				},
			),
			(
				"Skipping equivalent event orders",
				match Decode.text(run, "por_mode") {
					"active" => "On"
					"auto_disabled" => "Turned off for this target"
					"disabled" => "Off"
					_ => ""
				},
			),
		].drop_if(|(_, value)| value.is_empty())
	}

	## The furthest step is what was reached, not the limit that was allowed:
	## evidence/apps/model.sqlite target 5.
	expect {
		run = [("mode", "bfs_search"), ("bounded_reason", "max_states"), ("depth_limit", "100"), ("max_depth_reached", "10"), ("total_states", "60")]
		facts = ModelView.search_facts([("run", [run])])
		facts.contains(("Furthest from the start", "10 steps")) and facts.contains(("Step limit", "100 steps")) and facts.contains(("Stopped by", "its limit on states"))
	}

	states_detail : Signal(ctx, Decode.Slice) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	states_detail = |data| Engine.state(
		"",
		|event| {
			doc = data.lift()
			edges = doc.map(|d| Decode.rows(d, "edges"))
			names = edges.map(
				|rs| rs.fold(
					[""],
					|seen, r| {
						name = Decode.text(r, "event_name")
						if seen.contains(name) {
							seen
						} else {
							seen.append(name)
						}
					},
				),
			)
			picked = names.map2(
				event.signal(),
				|ns, name| if ns.contains(name) {
					name
				} else {
					""
				},
			)
			Html.div(
				"suite-lenses",
				[
					Engine.when(
						edges.map(|rs| !rs.is_empty()),
						|| Html.div(
							"suite-lenses",
							[
								Chart.view("model-graph", "How events move between states", edges.map(DrawStateGraph.graph), |_| []),
								Html.div(
									"toolbar",
									[
										Html.span_s(Engine.const("Event"), [Engine.class("muted")]),
										Html.select(
											Engine.const("Event"),
											picked,
											names.map(|xs| Engine.Rows.distinct(xs, |v| v)),
											{
												key: |v| v,
												label: |v| if v.is_empty() {
													"All events"
												} else {
													v
												},
											},
											[],
											event.set_value(
												|s, choice| match choice {
													Chose(v) => v
													NotOffered => s
												},
											),
										),
									],
								),
								ReportTable.typed(
									Titled("Moves between states"),
									[
										ReportTable.code("From", |r| Decode.text(r, "from_label")),
										ReportTable.code("Event", |r| Decode.text(r, "event_name")),
										ReportTable.code("To", |r| Decode.text(r, "to_label")),
										ReportTable.number("Times", |r| Fmt.grouped(Decode.uint(r, "transition_count"))),
									],
									edges.map2(picked, |rs, name| rs.keep_if(|r| name.is_empty() or Decode.text(r, "event_name") == name)),
									"No move was recorded.",
								),
							],
						),
						|| Engine.text(""),
					),
					ReportTable.typed(
						Titled("Events"),
						[
							ReportTable.code("Event", |r| Decode.text(r, "event_name")),
							ReportTable.number("States where it was possible", |r| ModelView.figure(r, "times_enabled")),
							ReportTable.number("Times taken", |r| ModelView.figure(r, "times_taken")),
							ReportTable.number("Times it changed nothing", |r| ModelView.figure(r, "self_loops")),
							ReportTable.remarks("Broke", |r| Str.join_with(Decode.list_text(Decode.text(r, "rules_violated_json")), ", ")),
							ReportTable.remarks("Reached", |r| Str.join_with(Decode.list_text(Decode.text(r, "rules_reached_json")), ", ")),
						],
						doc.map(|d| Decode.rows(d, "events")),
						"No event was recorded.",
					),
				],
			)
		},
	)

	figure : Decode.Row, Str -> Str
	figure = |r, key| match Decode.uint_opt(r, key) {
		Ok(n) => Fmt.grouped(n)
		Err(_) => ""
	}

	solver_detail : Signal(ctx, Decode.Slice) -> Elem(ctx)
	solver_detail = |data| ReportTable.typed(
		Called("Questions given to the solver"),
		[
			ReportTable.words("Question", |c| Decode.text(c, "name")),
			ReportTable.result("Answer", Outcome.claim_words),
			ReportTable.words("Proof checked independently", ModelView.certificate),
			ReportTable.number("Clauses", |c| ModelView.figure(c, "clauses")),
			ReportTable.number("Conflicts", |c| ModelView.figure(c, "conflicts")),
			ReportTable.number("Conflict limit", |c| ModelView.figure(c, "conflict_budget")),
			ReportTable.number(
				"Time",
				|c| match Decode.number(c, "wall_ns") {
					Ok(ns) => Fmt.unit(ns, "ns")
					Err(_) => ""
				},
			),
		],
		data.map(|d| Decode.rows(d, "claims")),
		"No solver question was recorded.",
	)

	certificate : Decode.Row -> Str
	certificate = |c| if Decode.text(c, "certified") == "1" {
		"Yes"
	} else if ["Proved", "None"].contains(Decode.text(c, "verdict")) {
		"No"
	} else {
		"No proof to check"
	}

	companion : Signal(ctx, Decode.Slice) -> Elem(ctx)
	companion = |data| Html.div(
		"suite-lenses",
		[
			CheckPage.facts(
				data.map(
					|d| {
						c = Decode.first(d, "companion")
						[
							("Fuzz target", Decode.text(c, "name")),
							("Typical path length", ModelView.figure(c, "trace_len_p50")),
							("Longest path", ModelView.figure(c, "trace_len_max")),
							("Inputs outside the model", ModelView.figure(c, "outside_rejects")),
						].drop_if(|(_, value)| value.is_empty())
					},
				),
			),
			ReportTable.typed(
				Titled("Goals while fuzzing"),
				[
					ReportTable.words("Goal", |r| Decode.text(r, "name")),
					ReportTable.result(
						"Result",
						|r| if Decode.text(r, "reached") == "1" {
							{ text: "Reached", tone: Good }
						} else {
							{ text: "Not reached by any passing input", tone: Caution }
						},
					),
					ReportTable.number("Inputs", |r| ModelView.figure(r, "hit_inputs")),
				],
				data.map(|d| Decode.rows(d, "companion_goals")),
				"No goal was recorded.",
			),
			ReportTable.typed(
				Titled("Path lengths"),
				[
					ReportTable.number("From", |r| ModelView.figure(r, "minimum")),
					ReportTable.number("To", |r| ModelView.figure(r, "maximum")),
					ReportTable.number("Paths", |r| ModelView.figure(r, "count")),
				],
				data.map(|d| Decode.rows(d, "companion_histogram")),
				"No path length was recorded.",
			),
		],
	)
}
