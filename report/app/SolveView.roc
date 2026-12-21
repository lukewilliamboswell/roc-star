import pf.Engine exposing [Elem, Signal]
import pf.Html
import pf.Clipboard
import Draw
import Chart
import Decode
import Fmt
import SliceUi
import SuiteLenses
import ReportTable

SolveView := [].{
	col = ReportTable.column

	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, active, active_solution| {
		claims = data.map(|d| SolveView.prioritize(Decode.rows(d, "claims")))
		assurance = data.map(|d| Decode.first(d, "assurance"))
		links = data.map(Decode.related_links)
		claim = SliceUi.selected(claims, "claim_id", active)
		all_vars = SliceUi.selected_rows(data, claim, "variables", "claim_id")
		solutions = all_vars.map(
			|rs| rs.fold(
				[],
				|out, row| {
					id = Decode.text(row, "solution_index")
					if out.any(|d| Decode.text(d, "solution_index") == id) {
						out
					} else {
						out.append([("solution_index", id), ("label", "Solution ${(Decode.uint(row, "solution_index") + 1).to_str()}")])
					}
				},
			),
		)
		solution = SliceUi.selected(solutions, "solution_index", active_solution)
		vars = all_vars.map2(solution, |rs, selected| rs.keep_if(|r| Decode.text(r, "solution_index") == Decode.text(selected, "solution_index")))
		formulas = SliceUi.selected_rows(data, claim, "eval_nodes", "claim_id").map2(
			solution,
			|nodes, current| {
				id = Decode.text(current, "solution_index")
				nodes.keep_if(
					|r| {
						index = Decode.text(r, "solution_index")
						if id.is_empty() {
							index.is_empty() or index == "0"
						} else {
							index == id
						}
					},
				)
			},
		)
		ops = SliceUi.selected_rows(data, claim, "blast_ops", "claim_id")
		Engine.state(
			"Claim result",
			|lens| {
				property = claim.lift()
				properties = claims.lift()
				variables = vars.lift()
				options = solutions.lift()
				expressions = formulas.lift()
				operators = ops.lift()
				strip_items = property.map2(assurance.lift(), SolveView.evidence_items)
				tabs = ["Claim result", "Solver effort"]
				shown = lens.signal()
				Html.div(
					"suite-discipline",
					[
						SliceUi.evidence_strip({
							test_id: "solve-evidence-strip",
							items: strip_items,
							links: links.lift(),
							token: token.lift(),
							empty_links_label: "Standalone",
						}),
						SuiteLenses.bar(
							tabs,
							shown,
							lens,
							[
								Engine.when(properties.map(|rs| rs.len() > 1), || SliceUi.pick(properties, "claim_id", "property_label", "Property", active), || Engine.text("")),
							],
						),
						Engine.switch(
							shown,
							tabs,
							|mode| if mode == "Solver effort" {
								Html.div(
									"suite-lenses",
									[
										Html.div(
											"suite-split-equal",
											[
												Html.div(
													"suite-panel",
													[
														Chart.view("solve-portfolio", "All properties by formula size and solver effort", properties.map2(property, |cs, sel| SolveView.portfolio(cs, Decode.text(sel, "claim_id"))), |id| [active.set(id)]),
														Html.div("suite-plot-legend", [
															Html.p("Proved", "plot-key shape-square accepted"),
															Html.p("Found / listed / UNSAT", "plot-key shape-circle typical"),
															Html.p("Counterexample, vacuity, defect or unexpected result", "plot-key shape-hollow worst"),
															Html.p("Budget exhausted or incomplete", "plot-key shape-triangle budget"),
														]),
													],
												),
												Html.div(
													"suite-panel",
													[
														Html.h2("Solver effort for selected property", ""),
														Html.unsafe_html("div", [], property.map(SolveView.budget)),
														SliceUi.detail(
															"Recorded solver effort",
															property.map(|r| {
																grp = |k| if Decode.text(r, k).is_empty() { "—" } else { Fmt.grouped(Decode.uint(r, k)) }
																wall = match Decode.number(r, "wall_ns") { Ok(ns) => Fmt.unit(ns, "ns"), Err(_) => "—" }
																assump = Decode.list_text(Decode.text(r, "assumptions_json"))
																assump_txt = if assump.is_empty() { "None" } else { Str.join_with(assump, ", ") }
																expect_raw = Decode.text(r, "expect_mode")
																expect_fmt = if expect_raw.is_empty() { "Either" } else { expect_raw }
																r.concat([
																	("clauses_fmt", grp("clauses")),
																	("bits_fmt", grp("input_bits")),
																	("vars_fmt", grp("solver_variables")),
																	("dec_fmt", grp("decisions")),
																	("prop_fmt", grp("propagations")),
																	("rest_fmt", grp("restarts")),
																	("wall_fmt", wall),
																	("assump_fmt", assump_txt),
																	("proof_fmt", SolveView.certificate(r).value),
																	("expect_fmt", expect_fmt),
																])
															}),
															[
																SolveView.col("clauses_fmt", "Clauses"),
																SolveView.col("bits_fmt", "Input bits"),
																SolveView.col("vars_fmt", "Solver variables"),
																SolveView.col("dec_fmt", "Decisions"),
																SolveView.col("prop_fmt", "Propagations"),
																SolveView.col("rest_fmt", "Restarts"),
																SolveView.col("wall_fmt", "Wall time"),
																SolveView.col("assump_fmt", "Assumptions"),
																SolveView.col("proof_fmt", "Proof certificate"),
																SolveView.col("expect_fmt", "Expectation"),
															],
														),
													],
												),
											],
										),
										Engine.when(
											operators.map(|rs| !rs.is_empty()),
											|| Html.section(
												"Bit-blast clause costs",
												"suite-panel",
												[
													Engine.each(
														operators.map(|rows| Engine.Rows.distinct(rows.take_first(12), |r| "${Decode.text(r, "op_name")}:${Decode.text(r, "width_bits")}")),
														|r| {
															Html.unsafe_html("div", [], r.field(|row| row).map2(property.lift_row(), SolveView.operator))
														},
													),
													ReportTable.named("Clauses by operator", [SolveView.col("op_name", "Operator"), SolveView.col("width_bits", "Width"), SolveView.col("op_count", "Uses"), SolveView.col("clauses_added", "Clauses")], operators),
												],
											),
											|| Engine.text(""),
										),
									],
								)
							} else {
								Engine.when(
									property.map(|c| !Decode.text(c, "verdict").is_empty()),
									|| Html.div(
										"suite-panel suite-proof-result",
										[
											Html.div("suite-title-row", [
												Html.h2_s(property.map(|c| {
																name = Decode.text(c, "name")
																result = Decode.text(c, "verdict")
																if ["Refuted", "Crashes"].contains(result) { "Counterexample for ${name}" } else { "${name} · ${result}" }
															}), [Engine.test_id("solve-verdict")]),
												Engine.when(
													property.map(|c| Decode.text(c, "certified") == "1"),
													|| Html.span_s(property.map(|c| {
														fmt = SolveView.proof_format(c)
														if fmt == "LRAT" { "✓ Proof checked (LRAT)" } else { "✓ Proof checked" }
													}), [
														Engine.class("suite-badge pass"),
														Engine.test_id("solve-certified-badge"),
														Engine.attr_s("title", property.map(|c| {
															steps = Decode.text(c, "proof_steps")
															fmt = SolveView.proof_format(c)
															if steps.is_empty() { "Independent ${fmt} UNSAT certificate verified." } else { "Independent ${fmt} UNSAT certificate verified in ${Fmt.grouped(Decode.uint(c, "proof_steps"))} steps." }
														})),
													]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| Decode.text(c, "vacuous") == "1" or Decode.text(c, "verdict") == "Vacuous"),
													|| Engine.element("span", [Engine.class("suite-badge problem"), Engine.test_id("solve-vacuous-badge")], [Engine.text("! Vacuous premise")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| Decode.text(c, "verdict") == "Disabled" or Decode.text(c, "vacuity_status") == "skipped_literal_false"),
													|| Engine.element("span", [Engine.class("suite-badge caution"), Engine.test_id("solve-disabled-badge")], [Engine.text("◐ Disabled premise")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| {
														dropped = Decode.text(c, "dropped_hypotheses_json")
														!dropped.is_empty() and !["[]", "null"].contains(dropped)
													}),
													|| Html.span_s(property.map(|c| {
														n = Decode.list_text(Decode.text(c, "dropped_hypotheses_json")).len()
														if n > 0 { "! Redundant premises (${n.to_str()})" } else { "! Redundant premises" }
													}), [Engine.class("suite-badge caution"), Engine.test_id("solve-redundant-badge")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| ["InvalidProof", "Disagreement"].contains(Decode.text(c, "verdict"))),
													|| Html.span_s(property.map(|c| "× Solver defect (${Decode.text(c, "verdict")})"), [Engine.class("suite-badge problem"), Engine.test_id("solve-defect-badge")]),
													|| Engine.text(""),
												),
												Engine.when(
													property.map(|c| {
														em = Decode.text(c, "expect_mode")
														!em.is_empty() and em != "Either"
													}),
													|| Html.span_s(property.map(|c| "Expect: ${Decode.text(c, "expect_mode")}"), [Engine.class("suite-badge"), Engine.test_id("solve-expect-badge")]),
													|| Engine.text(""),
												),
											]),
											Html.p_s(property.map(SolveView.verdict), [Engine.class("bench-section-note")]),
											Html.p_s(property.map(|c| Decode.text(c, "error_message")), [Engine.class("muted")]),
											SolveView.json_list_panel("Minimal unsatisfiable core (UNSAT core)", "solve-unsat-core", "bad", property, "unsat_core_json"),
											SolveView.json_list_panel("Unused / dropped hypotheses", "solve-dropped-hypotheses", "warn", property, "dropped_hypotheses_json"),
											SolveView.diagnostic_panel(property),
											Engine.when(
												variables.map(|rs| !rs.is_empty()),
												|| {
													is_proved = property.map(|c| Decode.text(c, "verdict") == "Proved")
													example_summary = variables.map(|rs| Str.join_with(rs.map(|r| "${Decode.text(r, "name")} = ${if Decode.text(r, "sort") == "flag" { if Decode.text(r, "value_u64") == "1" { "True" } else { "False" } } else { Decode.text(r, "value_u64") }}"), ", "))
													bit_legend = variables.map(SolveView.bit_legend_text)
													assignment_body = Html.div("", [
														Engine.when(
															bit_legend.map(|t| !t.is_empty()),
															|| Html.p_s(bit_legend, [Engine.class("bench-section-note")]),
															|| Engine.text(""),
														),
														Engine.when(options.map(|items| items.len() > 1), || SliceUi.pick(options, "solution_index", "label", "Solution", active_solution), || Engine.text("")),
														Engine.each(
															variables.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "var_order"))),
															|r| {
																row = r.field(|v| v)
																Html.div(
																	"suite-bit-row",
																	[
																		Html.p_s(row.map(SolveView.variable_label), [Engine.class("mono suite-variable")]),
																		Html.unsafe_html("div", [], row.map(SolveView.bit_tape)),
																		Html.unsafe_html("div", [], row.map(SolveView.var_grid)),
																	],
																)
															},
														),
														Engine.when(
															is_proved.map(|p| !p),
															|| SolveView.copy_assignment(variables, property),
															|| Engine.text(""),
														),
													])
													Engine.when(
														is_proved,
														|| Engine.element("details", [Engine.class("suite-panel suite-proof-witness")], [
															Engine.element("summary", [], [Engine.text_s(example_summary.map(|s| "Example valid input (confirms preconditions can hold: ${s})"))]),
															assignment_body,
														]),
														|| Html.section(
															"Recorded assignment",
															"suite-panel",
															[
																Html.h3("Recorded assignment", ""),
																assignment_body,
															],
														),
													)
												},
												|| Engine.text(""),
											),
											Engine.when(
												expressions.map(|ns| !ns.is_empty()),
												|| Engine.when(
													property.map(|c| Decode.text(c, "verdict") == "Proved"),
													|| Engine.element("details", [Engine.class("suite-panel")], [
														Engine.element("summary", [], [Engine.text("Example evaluation (for valid input above)")]),
														Html.unsafe_html("div", [], expressions.map(SolveView.tree)),
													]),
													|| Html.section(
														"Concrete expression",
														"suite-panel",
														[
															Html.h3("Concrete expression", ""),
															Html.unsafe_html("div", [], expressions.map(SolveView.tree)),
														],
													),
												),
												|| Engine.text(""),
											),
										],
									),
									|| Html.p("No claim result recorded.", "muted"),
								)
							},
						),
					],
				)
			},
		)
	}

	## Show failures before successful claims, preserving their order within each group.
	prioritize : List(Decode.Row) -> List(Decode.Row)
	prioritize = |claims| {
		grouped = claims.fold({ issues: [], rest: [] }, |acc, claim| {
			verdict_ = Decode.text(claim, "verdict")
			mode = Decode.text(claim, "expect_mode")
			issue = match verdict_ {
				"Found" => mode == "Unsatisfiable"
				"None" => mode == "Satisfiable"
				"Proved" | "Listed" => False
				_ => True
			}
			row = claim.append(("property_label", "${Decode.text(claim, "name")} · ${verdict_}"))
			if issue { { ..acc, issues: acc.issues.append(row) } } else { { ..acc, rest: acc.rest.append(row) } }
		})
		grouped.issues.concat(grouped.rest)
	}

	portfolio : List(Decode.Row), Str -> Chart.Layout
	portfolio = |claims, selected_id| {
		coords = claims.keep_if(|r| !Decode.text(r, "clauses").is_empty() and !Decode.text(r, "conflicts").is_empty()).map(|r| {
			verdict_ = Decode.text(r, "verdict")
			kind = match verdict_ {
				"Proved" => 1
				"Found" => if Decode.text(r, "expect_mode") == "Unsatisfiable" { 4 } else { 0 }
				"Listed" => 0
				"None" => if Decode.text(r, "expect_mode") == "Satisfiable" { 4 } else { 0 }
				"Refuted" => 4
				"Crashes" => 4
				"Vacuous" => 4
				"InvalidProof" => 4
				"Disagreement" => 4
				"GaveUp" | "Incomplete" => 3
				_ => 2
			}
			{
				x: (Decode.number(r, "clauses") ?? 0).max(1),
				y: (Decode.number(r, "conflicts") ?? 0).max(1),
				label: "${Decode.text(r, "name")} · ${verdict_} · ${Fmt.grouped(Decode.uint(r, "clauses"))} clauses · ${Fmt.grouped(Decode.uint(r, "conflicts"))} conflicts",
				id: Decode.text(r, "claim_id"),
				series: kind,
			}
		})
		budget_val = Decode.number(claims.find_first(|r| Decode.text(r, "claim_id") == selected_id) ?? [], "conflict_budget") ?? 0
		ceiling = if budget_val > 0 {
			Ok({ y: budget_val, label: "Selected limit (${Fmt.compact(budget_val)})" })
		} else {
			Err(NoCeiling)
		}
		Chart.layout_ext("solve-portfolio", "Clauses", "Conflicts (log scale)", Log10, Dots, coords, selected_id, ceiling)
	}

	operator : Decode.Row, Decode.Row -> Str
	operator = |op, claim| {
		count = Decode.uint(op, "clauses_added")
		uses = Decode.uint(op, "op_count")
		clauses = Decode.uint(claim, "clauses").max(1)
		share = count.to_f64() / clauses.to_f64()
		uses_txt = if uses > 0 { " · ×${Fmt.grouped(uses)}" } else { "" }
		text = "${Decode.text(op, "op_name")} (${Decode.text(op, "width_bits")}-bit${uses_txt}) · ${Fmt.grouped(count)} clauses (${Fmt.share(share)})"
		"<svg class=\"suite-svg\" viewBox=\"0 0 600 36\" role=\"img\" aria-label=\"${Fmt.xml(text)}\"><text x=\"0\" y=\"13\" font-size=\"11\" fill=\"var(--ink)\">${Fmt.xml(text)}</text><rect x=\"0\" y=\"20\" width=\"600\" height=\"10\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"0\" y=\"20\" width=\"${Draw.px(share.min(1) * 600)}\" height=\"10\" rx=\"3\" fill=\"var(--c0)\"/></svg>"
	}

	copy_assignment : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row) -> Elem(ctx)
	copy_assignment = |vars, claim| {
		snippet = vars.map2(claim, |rows, proof| {
			title = Decode.text(proof, "name").replace_each("\n", " ").replace_each("\r", " ")
			entries = rows.map_with_index(|r, i| {
				label = Decode.text(r, "name").replace_each("\n", " ").replace_each("\r", " ")
				name = "input_${(i + 1).to_str()}"
				value = Decode.uint(r, "value_u64")
				width = Decode.uint(r, "width_bits")
				suffix = if width > 0 and width <= 8 { "U8" } else if width > 0 and width <= 16 { "U16" } else if width > 0 and width <= 32 { "U32" } else { "U64" }
				text = if Decode.text(r, "sort") == "flag" {
					if value == 0 { "Bool.False" } else { "Bool.True" }
				} else {
					"${value.to_str()}.${suffix}"
				}
				{ name, definition: "    ${name} = ${text} # ${label}" }
			})
			params = Str.join_with(entries.map(|e| e.name), ", ")
			"# ${title}\nexpect {\n${Str.join_with(entries.map(|e| e.definition), "\n")}\n    claim_under_test(${params})\n}"
		})
		Engine.remount_on(snippet, || Engine.state({ box: Engine.outbox({}), notice: "" }, |store|
			Html.div("suite-proof-template", [
				Html.div("toolbar", [
					Html.p("Use this assignment in a Roc test.", "muted"),
					Html.button("Copy expect template", [], store.update_by(snippet.lift(), |s, text| { box: s.box.post(text), notice: "" })),
					Html.span_s(store.signal().map(|s| s.notice), [Engine.class("muted"), Engine.attr("role", "status")]),
					Engine.on_post(store.signal().map(|s| s.box), |text| [Clipboard.text(text)], store.on_result(|s, _, result| {
						{ ..s, notice: if result.is_ok() { "Copied!" } else { "Copy blocked. Select the template below to copy it." } }
					})),
				]),
				Html.pre_s(snippet.lift(), [Engine.class("suite-source")]),
			]),
		))
	}

	verdict : Decode.Row -> Str
	verdict = |r| {
		em = Decode.text(r, "expect_mode")
		match Decode.text(r, "verdict") {
			"Proved" => "The solver found no counterexample in the declared input range."
			"None" => if em == "Satisfiable" {
				"No solution exists in the declared range (unexpected UNSAT against expect: Satisfiable)."
			} else {
				"No solution exists in the declared range."
			}
			"Refuted" => "This assignment makes the claim false."
			"Crashes" => "This assignment makes the claim undefined."
			"Vacuous" => "The preconditions are mutually unsatisfiable; the claim holds vacuously over zero valid inputs."
			"Disabled" => "This claim has a literal-False premise and was skipped rather than proved."
			"GaveUp" => "Budget reached — the solver stopped at its conflict limit. The claim remains unresolved."
			"InvalidProof" => "The proof certificate failed independent verification. Treat this result as a solver defect."
			"Disagreement" => "The concrete evaluator rejected the solver’s model. Treat this result as a tool defect."
			"Problem" => "The solver could not construct this query."
			"Incomplete" => "Some premise paths could not be checked. Review the recorded limits."
			"Listed" => {
				detail = Decode.object_text(Decode.text(r, "diagnostic_json"))
				match Decode.text(detail, "exhausted") {
					"true" => "All satisfying assignments were enumerated."
					"false" => "Enumeration reached the assignment limit. More solutions may exist."
					_ => "Enumeration returned assignments within the requested limit."
				}
			}
			"Found" => if em == "Unsatisfiable" { "This assignment satisfies a claim expected to have no solution." } else { "The solver found a concrete assignment." }
			_ => "No recognized solver verdict."
		}
	}

	json_list_panel : Str, Str, Str, Signal(ctx, Decode.Row), Str -> Elem(ctx)
	json_list_panel = |heading, tid, tone, claim, field| {
		raw_sig = claim.map(|c| Decode.text(c, field))
		items_sig = raw_sig.map(|raw| Decode.list_text(raw))
		has_content = raw_sig.map(|raw| !raw.is_empty() and !["[]", "null"].contains(raw))
		Engine.when(
			has_content,
			|| Engine.element("section", [Engine.attr("aria-label", heading), Engine.class("suite-panel"), Engine.test_id(tid)], [
				Html.h3(heading, ""),
				Engine.when(
					items_sig.map(|xs| !xs.is_empty()),
					|| Html.div("suite-chip-row", [
						Engine.each(items_sig.map(|xs| Engine.Rows.distinct(xs, |item| item)), |item| Html.span_s(item.field(|v| v), [Engine.class("suite-event-chip ${tone}")])),
					]),
					|| Html.pre_s(raw_sig, [Engine.class("suite-source")]),
				),
			]),
			|| Engine.text(""),
		)
	}

	proof_format : Decode.Row -> Str
	proof_format = |claim| {
		fmt = Decode.text(claim, "proof_format")
		diag = Decode.text(claim, "diagnostic_json")
		if fmt.contains("LRAT") or fmt.contains("lrat") or diag.contains("LRAT") or diag.contains("lrat") {
			"LRAT"
		} else {
			"DRUP"
		}
	}

	## Both the evidence strip and the effort panel describe the same property.
	certificate : Decode.Row -> SliceUi.EvidenceItem
	certificate = |claim| {
		verdict_ = Decode.text(claim, "verdict")
		if Decode.text(claim, "certified") == "1" {
			fmt = SolveView.proof_format(claim)
			steps = Decode.text(claim, "proof_steps")
			val = if steps.is_empty() {
				if fmt == "LRAT" { "Proof checked (LRAT)" } else { "Proof checked" }
			} else if fmt == "LRAT" {
				"Proof checked (LRAT · ${Fmt.grouped(Decode.uint(claim, "proof_steps"))} steps)"
			} else {
				"Proof checked (${Fmt.grouped(Decode.uint(claim, "proof_steps"))} steps)"
			}
			SliceUi.item_tip("Certification", val, Good, "Independent ${fmt} UNSAT certificate verified.")
		} else if verdict_ == "InvalidProof" {
			SliceUi.item("Certification", "Invalid proof", Problem)
		} else if ["Found", "Refuted", "Crashes", "Listed"].contains(verdict_) {
			SliceUi.item("Certification", "N/A", Neutral)
		} else if Decode.text(claim, "certify_requested") == "1" {
			SliceUi.item("Certification", "Requested, unverified", Caution)
		} else {
			SliceUi.item("Certification", "Uncertified", Neutral)
		}
	}

	evidence_items : Decode.Row, Decode.Row -> List(SliceUi.EvidenceItem)
	evidence_items = |claim, assurance| {
		cert_item = if !claim.is_empty() {
			SolveView.certificate(claim)
		} else {
			total = Decode.uint(assurance, "certifiable_claims")
			cert = Decode.uint(assurance, "certified_claims")
			if total > 0 and cert == total {
				SliceUi.item("Certification", "Proof checked", Good)
			} else {
				SliceUi.item("Certification", "Uncertified", Neutral)
			}
		}
		vac_item = if Decode.text(claim, "verdict") == "Vacuous" or Decode.text(claim, "vacuous") == "1" {
			SliceUi.item_tip("Preconditions", "Unreachable", Problem, "No input satisfies all preconditions, so the claim holds vacuously.")
		} else if Decode.text(claim, "verdict") == "Incomplete" or Decode.text(claim, "vacuity_status") == "incomplete" or (claim.is_empty() and Decode.uint(assurance, "capped") > 0 and Decode.uint(assurance, "vacuity_incomplete_claims") == 0) {
			SliceUi.item("Preconditions", "Incomplete", Caution)
		} else match Decode.text(claim, "vacuity_status") {
			"checked_witnessed" => SliceUi.item_tip("Preconditions", "Reachable", Good, "Found an input matching all assumptions, so the proof is not trivially true.")
			"checked_sat" => SliceUi.item_tip("Preconditions", "Satisfiable", Good, "Preconditions can be satisfied together.")
			"ignored" => SliceUi.item("Preconditions", "Not checked", Caution)
			"vacuous" => SliceUi.item_tip("Preconditions", "Unreachable", Problem, "No input satisfies all preconditions, so the claim holds vacuously.")
			"skipped_literal_false" => SliceUi.item("Preconditions", "Disabled", Caution)
			"not_applicable" => SliceUi.item("Preconditions", "N/A", Neutral)
			_ => if Decode.text(claim, "verdict") == "Disabled" {
				SliceUi.item("Preconditions", "Disabled", Caution)
			} else {
				SliceUi.item("Preconditions", "Unknown", Neutral)
			}
		}
		dropped = Decode.text(claim, "dropped_hypotheses_json")
		has_dropped = !dropped.is_empty() and !["[]", "null"].contains(dropped)
		nec_item = match Decode.text(claim, "necessity_status") {
			"necessary" => SliceUi.item("Necessity", "Necessary", Good)
			"redundant" => SliceUi.item("Necessity", "Redundant", Caution)
			"budget_skipped" => SliceUi.item("Necessity", "Budget skipped", Caution)
			_ => if has_dropped {
				SliceUi.item("Necessity", "Redundant", Caution)
			} else {
				SliceUi.item("Necessity", "Not checked", Neutral)
			}
		}
		limit = Decode.uint(claim, "conflict_budget")
		actual = Decode.uint(claim, "conflicts")
		budget_item = if limit > 0 and !Decode.text(claim, "conflicts").is_empty() {
			used_pct = (actual.to_f64() * 100.0 / limit.to_f64()).min(100.0)
			val = if actual == 0 { "0% used" } else if used_pct < 1.0 { "<1% used" } else { "${Fmt.fixed(used_pct, 0)}% used" }
			tone = if actual >= limit { Problem } else if used_pct >= 75.0 { Caution } else { Good }
			SliceUi.item_tip("Conflict budget", val, tone, "${Fmt.grouped(actual)} / ${Fmt.grouped(limit)} conflicts used")
		} else if !claim.is_empty() {
			SliceUi.item("Conflict budget", "—", Neutral)
		} else {
			match Decode.number(assurance, "max_budget_pct") {
				Ok(used_pct) => {
					val = if used_pct == 0 { "0% used" } else if used_pct < 1.0 { "<1% used" } else { "${Fmt.fixed(used_pct, 0)}% used" }
					tone = if used_pct >= 100.0 { Problem } else if used_pct >= 75.0 { Caution } else { Good }
					SliceUi.item("Conflict budget", val, tone)
				}
				Err(_) => SliceUi.item("Conflict budget", "—", Neutral)
			}
		}
		[cert_item, vac_item, nec_item, budget_item]
	}

	diagnostic_panel : Signal(ctx, Decode.Row) -> Elem(ctx)
	diagnostic_panel = |claim| {
		raw_sig = claim.map(|c| Decode.text(c, "diagnostic_json"))
		has_content = raw_sig.map(|raw| !raw.is_empty() and !["{}", "null"].contains(raw))
		parsed = raw_sig.map(|raw| {
			obj = Decode.object_text(raw)
			{
				summary: Decode.text(obj, "summary"),
				kind: Decode.text(obj, "kind"),
				suggestions: Decode.list_text(Decode.text(obj, "suggestions")),
			}
		})
		Engine.when(
			has_content,
			|| Engine.element("section", [Engine.attr("aria-label", "Solver diagnostics"), Engine.class("suite-panel"), Engine.test_id("solve-diagnostic")], [
				Html.h3("Solver diagnostics", ""),
				Engine.when(
					parsed.map(|d| !d.summary.is_empty()),
					|| Html.div("", [
						Html.p_s(parsed.map(|d| d.summary), [Engine.class("banner warn"), Engine.test_id("solve-diagnostic-summary")]),
						Engine.when(
							parsed.map(|d| !d.kind.is_empty()),
							|| Html.p_s(parsed.map(|d| "Cause: ${d.kind.replace_each("_", " ")}"), [Engine.class("muted")]),
							|| Engine.text(""),
						),
						Engine.when(
							parsed.map(|d| !d.suggestions.is_empty()),
							|| Engine.element("ul", [], [
								Engine.each(parsed.map(|d| Engine.Rows.by_position(d.suggestions)), |item| Engine.element("li", [], [Engine.text_s(item.item())])),
							]),
							|| Engine.text(""),
						),
						Engine.element("details", [Engine.class("suite-lens-details")], [
							Engine.element("summary", [], [Engine.text("Raw diagnostic JSON")]),
							Html.pre_s(raw_sig, [Engine.class("suite-source")]),
						]),
					]),
					|| Html.pre_s(raw_sig, [Engine.class("suite-source")]),
				),
			]),
			|| Engine.text(""),
		)
	}

	budget : Decode.Row -> Str
	budget = |r| {
		limit = Decode.uint(r, "conflict_budget")
		actual = Decode.uint(r, "conflicts")
		if limit == 0 or Decode.text(r, "conflicts").is_empty() { return "" }
		ratio = actual.to_f64() / limit.to_f64()
		fill = if ratio >= 1 { "var(--bad)" } else if ratio >= 0.75 { "var(--warnc)" } else { "var(--c0)" }
		caption = "${Fmt.grouped(actual)} / ${Fmt.grouped(limit)} conflicts (${Fmt.fixed(ratio * 100, 1)}%)"
		warning = if ratio >= 0.75 and ratio < 1 and Decode.text(r, "verdict") == "Proved" { "<p class=\"banner warn\">This proof is close to its conflict budget.</p>" } else { "" }
		"<svg viewBox=\"0 0 400 46\" class=\"suite-meter\" role=\"img\" aria-label=\"${caption}\"><text x=\"0\" y=\"12\" font-size=\"11\" fill=\"var(--ink)\">${caption}</text><rect x=\"0\" y=\"19\" width=\"400\" height=\"12\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"0\" y=\"19\" width=\"${Fmt.fixed(ratio.min(1) * 400, 1)}\" height=\"12\" rx=\"3\" fill=\"${fill}\"/><line x1=\"300\" x2=\"300\" y1=\"16\" y2=\"34\" stroke=\"var(--ink)\" stroke-dasharray=\"2 2\"/><text x=\"300\" y=\"44\" text-anchor=\"middle\" font-size=\"9.5\" fill=\"var(--muted)\">75% warning</text></svg>${warning}"
	}

	hex : U64, U64 -> Str
	hex = |n, width| {
		digits = "0123456789abcdef".to_utf8()
		count = (width + 3) // 4
		var $value = n
		var $bytes = []
		var $i = 0
		while $i < count {
			$bytes = $bytes.prepend(digits.get($value % 16) ?? '0')
			$value = $value // 16
			$i = $i + 1
		}
		"0x${Str.from_utf8_lossy($bytes)}"
	}

	variable_label : Decode.Row -> Str
	variable_label = |r| {
		name = Decode.text(r, "name")
		width = Decode.uint(r, "width_bits").min(64)
		u = Decode.text(r, "value_u64")
		if Decode.text(r, "sort") == "flag" {
			"${name} · Bool · ${if u == "1" { "True" } else { "False" }}"
		} else {
			"${name} (${width.to_str()}-bit)"
		}
	}

	pow2 : U64 -> U64
	pow2 = |exp| {
		var $out = 1.U64
		var $i = 0.U64
		while $i < exp and $i < 63 {
			$out = $out * 2
			$i = $i + 1
		}
		$out
	}

	bit_legend_text : List(Decode.Row) -> Str
	bit_legend_text = |rows| {
		bits = rows.keep_if(|r| Decode.text(r, "sort") != "flag" and Decode.uint(r, "width_bits") > 0 and !Decode.text(r, "value_u64").is_empty())
		if bits.is_empty() {
			return ""
		}
		has_msb = bits.any(|r| {
			w = Decode.uint(r, "width_bits").min(64)
			n = Decode.uint(r, "value_u64")
			w > 0 and (n // SolveView.pow2(w - 1)) % 2 == 1
		})
		has_hatch = bits.any(|r| {
			rhi = U64.from_str(Decode.text(r, "range_hi"))
			match rhi {
				Ok(hi) => {
					w = Decode.uint(r, "width_bits").min(64)
					if w == 0 or w >= 64 { False } else { hi < SolveView.pow2(w) - 1 }
				}
				Err(_) => False
			}
		})
		has_diff = bits.any(|r| !Decode.text(r, "near_proposal_u64").is_empty() and Decode.text(r, "near_proposal_u64") != Decode.text(r, "value_u64"))
		parts = [
			"Bit cells are grouped in 4-bit nibbles from the least significant bit.",
			if has_msb { "Red top border = sign/MSB." } else { "" },
			if has_hatch { "Hatched = fixed 0 by range." } else { "" },
			if has_diff { "Amber = differs from target." } else { "" },
		].drop_if(Str.is_empty)
		Str.join_with(parts, " ")
	}

	var_grid : Decode.Row -> Str
	var_grid = |r| {
		if Decode.text(r, "sort") == "flag" { return "" }
		width = Decode.uint(r, "width_bits").min(64)
		u = Decode.text(r, "value_u64")
		signed = Decode.text(r, "signed_i64")
		rlo = Decode.text(r, "range_lo")
		rhi = Decode.text(r, "range_hi")
		sort = Decode.text(r, "sort")
		show_signed = !signed.is_empty() and (signed != u or rlo.starts_with("-") or sort.starts_with("int") or sort.starts_with("signed"))
		hex_val = SolveView.hex(U64.from_str(u) ?? 0, width)
		tag = Decode.text(r, "boundary_tag")
		near = Decode.text(r, "near_proposal_u64")
		cell = |k, v| if v.is_empty() { "" } else { "<div><span class=\"muted\">${k}</span> <span class=\"mono\">${Fmt.xml(v)}</span></div>" }
		range_txt = if rlo.is_empty() or rhi.is_empty() { "" } else { "${rlo} to ${rhi}" }
		"<div class=\"suite-var-grid\">${cell("Unsigned", u)}${if show_signed { cell("Signed", signed) } else { "" }}${cell("Hex", hex_val)}${cell("Range", range_txt)}${cell("Near target", near)}${cell("Boundary", tag)}</div>"
	}

	bit_tape : Decode.Row -> Str
	bit_tape = |r| {
		n = Decode.uint(r, "value_u64")
		width = Decode.uint(r, "width_bits").min(64)
		if width == 0 or Decode.text(r, "value_u64").is_empty() { return "" }
		compare = Decode.text(r, "near_proposal_u64")
		proposal = U64.from_str(compare) ?? 0
		range_max = U64.from_str(Decode.text(r, "range_hi")) ?? U64.highest
		total_groups = (width - 1) // 4
		var $i = 0
		var $value = n
		var $other = proposal
		var $max = range_max
		var $rects = []
		while $i < width {
			set = $value % 2 == 1
			diff = !compare.is_empty() and $other % 2 != $value % 2
			ord = width - $i - 1
			# Group nibbles from the LSB so each 4-bit block aligns 1:1 with hex digits.
			group_from_msb = total_groups - ($i // 4)
			x = ord * 13 + group_from_msb * 5
			text = if set { "1" } else { "0" }
			stroke = if diff { " stroke=\"var(--warnc)\" stroke-width=\"2\"" } else { "" }
			msb_cap = if ord == 0 and set { "<rect x=\"${x.to_str()}\" y=\"2\" width=\"12\" height=\"3\" rx=\"1\" fill=\"var(--bad)\"/>" } else { "" }
			fill = if $max == 0 { "var(--line)" } else if set { "var(--info-bg)" } else { "var(--sel)" }
			hatch = if $max == 0 { "<path fill=\"none\" stroke=\"var(--muted)\" stroke-width=\"0.6\" d=\"M ${x.to_str()} 19 l 12 -14\"/>" } else { "" }
			tip = "bit ${$i.to_str()} = ${text}${if ord == 0 { " (MSB / sign)" } else { "" }}${if diff { " (differs from target)" } else { "" }}${if $max == 0 { " (fixed 0 by range)" } else { "" }}"
			$rects = $rects.append("<g><title>${tip}</title><rect x=\"${x.to_str()}\" y=\"4\" width=\"12\" height=\"16\" rx=\"2\" fill=\"${fill}\"${stroke}/>${hatch}${msb_cap}<text x=\"${(x + 6).to_str()}\" y=\"16\" text-anchor=\"middle\" font-size=\"10.5\" fill=\"var(--ink)\">${text}</text></g>")
			$value = $value // 2
			$other = $other // 2
			$max = $max // 2
			$i = $i + 1
		}
		tape_width = (width * 13 + total_groups * 5 + 2).to_str()
		"<svg class=\"suite-tape\" width=\"${tape_width}\" height=\"24\" viewBox=\"0 0 ${tape_width} 24\" role=\"img\" aria-label=\"${width.to_str()}-bit value\">${Str.join_with($rects, "")}</svg>"
	}

	tree : List(Decode.Row) -> Str
	tree = |nodes| {
		ids = Set.from_list(nodes.map(|r| Decode.text(r, "node_id")))
		parent_of = Dict.from_list(nodes.map(|r| (Decode.text(r, "node_id"), Decode.text(r, "parent_node_id"))))
		# Auto-expand every ancestor of a fault, undefined, or false node at any depth.
		expand_ids = nodes.fold(Set.empty(), |acc, r| {
			hot = Decode.text(r, "is_fault_origin") == "1" or Decode.text(r, "defined") == "0" or Decode.text(r, "claim_holds") == "0"
			if !hot {
				acc
			} else {
				var $cur = Decode.text(r, "node_id")
				var $out = acc
				var $steps = 0.U64
				while !$cur.is_empty() and $steps < 64 {
					$out = $out.insert($cur)
					$cur = parent_of.get($cur) ?? ""
					$steps = $steps + 1
				}
				$out
			}
		})
		groups = nodes.fold(Dict.empty(), |map, row| {
			parent = Decode.text(row, "parent_node_id")
			key = if ids.contains(parent) { parent } else { "" }
			map.insert(key, (map.get(key) ?? []).append(row))
		})
		roots = groups.get("") ?? []
		"<ul class=\"suite-expression\">${Str.join_with(roots.map(|r| SolveView.expression(r, groups, expand_ids, 0)), "")}</ul>"
	}

	expression : Decode.Row, Dict(Str, List(Decode.Row)), Set(Str), U64 -> Str
	expression = |node, groups, expand_ids, depth| {
		id = Decode.text(node, "node_id")
		raw_label = Decode.text(node, "label")
		name = Fmt.xml(raw_label)
		op = Decode.text(node, "op_name")
		w_bits = Decode.text(node, "width_bits")
		show_op = !op.is_empty() and op != raw_label and op.replace_each("_", " ") != raw_label and !raw_label.contains(op)
		type_txt = if w_bits == "1" { "Bool" } else if w_bits.is_empty() { "" } else { "${w_bits}-bit" }
		op_meta = if !show_op and type_txt.is_empty() {
			""
		} else {
			meta_txt = Str.join_with([if show_op { op } else { "" }, type_txt].drop_if(Str.is_empty), " · ")
			" <span class=\"muted\">· ${Fmt.xml(meta_txt)}</span>"
		}
		is_fault = Decode.text(node, "is_fault_origin") == "1"
		undefined = Decode.text(node, "defined") == "0"
		u_val = Decode.text(node, "value_u64")
		s_val = Decode.text(node, "signed_i64")
		val_txt = if !s_val.is_empty() and s_val != u_val { "${u_val} (signed ${s_val})" } else { u_val }
		(status_txt, status_cls) = if undefined {
			("Undefined", "suite-removed mono")
		} else if Decode.text(node, "claim_holds") == "1" {
			("True", "suite-added mono")
		} else if Decode.text(node, "claim_holds") == "0" {
			("False", "suite-removed mono")
		} else {
			(val_txt, "mono")
		}
		badge = if is_fault { " <strong class=\"suite-removed\">Fault origin</strong>" } else { "" }
		label = "${name}${op_meta} <span class=\"${status_cls}\">${Fmt.xml(status_txt)}</span>${badge}"
		children = groups.get(id) ?? []
		if depth >= 64 {
			"<li>${label} · more operands in SQL</li>"
		} else if children.is_empty() {
			"<li>${label}</li>"
		} else {
			expanded = if expand_ids.contains(id) or depth < 2 { " open" } else { "" }
			"<li><details${expanded}><summary>${label}</summary><ul>${Str.join_with(children.map(|r| SolveView.expression(r, groups, expand_ids, depth + 1)), "")}</ul></details></li>"
		}
	}

	expect {
		limited = [("verdict", "Listed"), ("diagnostic_json", "{\"exhausted\":false}")]
		full = [("verdict", "Listed"), ("diagnostic_json", "{\"exhausted\":true}")]
		SolveView.verdict(limited).contains("limit") and SolveView.verdict(full).contains("All satisfying assignments")
	}

	# A sibling result cannot supply evidence for the selected claim.
	expect {
		group = [("max_budget_pct", "90"), ("capped", "1"), ("vacuity_checked_claims", "1"), ("necessity_checked_claims", "1")]
		missing = SolveView.evidence_items([("verdict", "Proved")], group)
		partial = SolveView.evidence_items([("verdict", "Incomplete"), ("necessity_status", "budget_skipped")], group)
		witnessed = SolveView.evidence_items([("vacuity_status", "checked_witnessed")], [("capped", "1"), ("vacuity_incomplete_claims", "1")])
		witnessed.any(|i| i.value == "Reachable")
			and missing.map(|i| i.value) == ["Uncertified", "Unknown", "Not checked", "—"]
			and partial.map(|i| i.value) == ["Uncertified", "Incomplete", "Budget skipped", "—"]
	}

	## A missing measurement is not a recorded zero.
	expect SolveView.portfolio([[("claim_id", "1"), ("verdict", "Proved")]], "1").hits.is_empty()

	## A satisfiable result is evidence of a mismatch only when UNSAT was required.
	expect {
		sat = [("name", "expected"), ("verdict", "Found")]
		unexpected = [("name", "unexpected"), ("verdict", "Found"), ("expect_mode", "Unsatisfiable")]
		first = SolveView.prioritize([sat, unexpected]).first() ?? []
		Decode.text(first, "name") == "unexpected" and SolveView.certificate(first).value == "N/A"
	}

	expect SolveView.hex(0, 32) == "0x00000000"
	expect SolveView.hex(18446744073709551615, 64) == "0xffffffffffffffff"
}
