import pf.Engine exposing [Elem, Signal]
import pf.Html
import Chart
import CheckPage
import Decode
import Draw
import Fmt
import Outcome
import ReportTable
import SliceUi

SolveView := [].{
	view : Signal(ctx, Decode.Slice), Signal(ctx, Str), Engine.Cell(st, Str), Engine.Cell(st, Str), CheckPage.Kept(st) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	view = |data, token, active, active_solution, kept| {
		claims = data.map(|d| SolveView.prioritize(Decode.rows(d, "claims")))
		claim = SliceUi.selected(claims, "claim_id", active)
		all_vars = SliceUi.selected_rows(data, claim, "variables", "claim_id")
		solutions = all_vars.map(
			|rs| rs.fold(
				[],
				|out, row| {
					id = Decode.text(row, "solution_index")
					if out.any(|s| Decode.text(s, "solution_index") == id) {
						out
					} else {
						out.append([("solution_index", id), ("label", (Decode.uint(row, "solution_index") + 1).to_str())])
					}
				},
			),
		)
		solution = SliceUi.selected(solutions, "solution_index", active_solution)
		vars = all_vars.map2(solution, |rs, s| rs.keep_if(|r| Decode.text(r, "solution_index") == Decode.text(s, "solution_index")))
		nodes = SliceUi.selected_rows(data, claim, "eval_nodes", "claim_id").map2(
			solution,
			|ns, s| {
				id = Decode.text(s, "solution_index")
				ns.keep_if(
					|n| {
						index = Decode.text(n, "solution_index")
						if id.is_empty() {
							["", "0"].contains(index)
						} else {
							index == id
						}
					},
				)
			},
		)
		ops = SliceUi.selected_rows(data, claim, "blast_ops", "claim_id")
		CheckPage.body({
			data,
			row: data.map(|d| Decode.first(d, "target")),
			token,
			evidence_title: claim.map2(
				vars,
				|c, vs| match vs {
					[v] => Outcome.assignment(v)
					_ => if ["Refuted", "Crashes"].contains(Decode.text(c, "verdict")) {
						"The input that breaks the claim"
					} else {
						"What the solver answered"
					}
				},
			),
			has_figure: vars.map(|vs| !vs.is_empty()),
			caption: vars.map(SolveView.size_note),
			figure: [SolveView.input(claims, claim, vars, solutions, nodes, active, active_solution)],
			evidence: [
				Engine.when(
					claims.map(|cs| cs.len() > 1),
					|| CheckPage.fresh(
						data,
						|| ReportTable.typed(
							Titled("All claims"),
							[
								ReportTable.words("Claim", |c| Decode.text(c, "name")),
								ReportTable.words("Asked", |c| SolveView.asked(Decode.text(c, "query_kind"))),
								ReportTable.result("Answer", Outcome.claim_words),
							],
							claims,
							"",
						),
					),
					|| Engine.text(""),
				),
				Engine.when(claims.map(|cs| cs.is_empty()), || Html.p("No claim was recorded.", ""), || SolveView.answer(claims, claim, vars, active)),
			],
			subjects: Engine.const([]),
			advice: { claim, vars, nodes }.Engine.Signal.map(|v| SolveView.decide(v.claim, v.vars, v.nodes)),
			next: [
				Engine.when(
					claim.map(|c| !SolveView.advice(c).is_empty()),
					|| Engine.element(
						"ul",
						[Engine.class("check-list"), Engine.test_id("solve-advice")],
						[
							Engine.each(claim.map(|c| Engine.Rows.by_position(SolveView.advice(c))), |line| Engine.element("li", [], [Engine.text_s(line.item())])),
						],
					),
					|| Engine.text(""),
				),
				CheckPage.snippet({
					id: "roc",
					title: "Keep this input as a test",
					copy: "Copy test template",
					note: "Replace your_claim with the Roc function that states the claim. It takes these values and returns a Bool. The test fails until the claim holds for them.",
					text: claim.map2(vars, SolveView.test_snippet),
				}),
			],
			details: [
				{
					id: "working",
					label: "How the claim works out",
					hidden: nodes.map(|ns| ns.is_empty()),
					body: || Html.div(
						"",
						[
							Html.p("Each line is one part of the claim with its value for the input above.", "check-note"),
							Html.unsafe_html("div", [], nodes.map(SolveView.tree)),
						],
					),
				},
				{
					id: "bits",
					label: "Bits",
					hidden: vars.map(|rs| rs.all(|r| Decode.text(r, "sort") == "flag")),
					body: || Html.div(
						"",
						[
							Html.p_s(vars.map(SolveView.bit_legend_text), [Engine.class("check-note")]),
							Engine.each(
								vars.map(|xs| Engine.Rows.distinct(xs.keep_if(|r| Decode.text(r, "sort") != "flag"), |r| Decode.text(r, "var_order"))),
								|entry| Html.div(
									"suite-bit-row",
									[
										Html.p_s(entry.field(|r| "${Decode.text(r, "name")}, ${Decode.text(r, "width_bits")} bits"), [Engine.class("mono")]),
										Html.unsafe_html("div", [], entry.field(SolveView.bit_tape)),
									],
								),
							),
						],
					),
				},
				{ id: "solver", label: "Solver work", hidden: Engine.const(False), body: || SolveView.effort(claims, claim, ops, active) },
			],
			kept,
		})
	}

	asked : Str -> Str
	asked = |kind| match kind {
		"prove" => "Is it true for every input?"
		"prove_when" => "Is it true whenever its conditions hold?"
		"find" | "find_near" => "Is there a solution?"
		"enumerate" => "What are the solutions?"
		_ => ""
	}

	answer : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	answer = |claims, claim, vars, active| Html.div(
		"suite-lenses",
		[
			Engine.when(claims.map2(vars, |cs, vs| cs.len() > 1 and vs.is_empty()), || SolveView.which(claims, claim, vars, active), || Engine.text("")),
			Engine.when(claim.map(|c| !Decode.text(c, "error_message").is_empty()), || Html.p_s(claim.map(|c| Outcome.plain_line(Decode.text(c, "error_message"))), []), || Engine.text("")),
			CheckPage.facts(claims.map2(claim, SolveView.behind)),
		],
	)

	## The claim to look at, where there is more than one, and its own answer.
	which : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	which = |claims, claim, vars, active| Html.div(
		"suite-lenses",
		[
			SliceUi.pick(claims, "claim_id", "choice", "Show claim", active),
			Html.div(
				"check-result",
				[
					Html.span_s(claim.map(|c| Outcome.claim_words(c).text), [Engine.class_s(claim.map(|c| "suite-badge ${Outcome.tone_class(Outcome.claim_words(c).tone)}")), Engine.test_id("solve-verdict")]),
					Engine.element(
						"p",
						[Engine.test_id("solve-sentence")],
						[
							CheckPage.rich(
								claim.map2(
									vars,
									|c, vs| {
										why = Outcome.claim_reason(c, vs)
										Outcome.stop(
											if why.is_empty() {
												Outcome.claim_sentence(c)
											} else {
												why
											},
										)
									},
								),
							),
						],
					),
				],
			),
		],
	)

	## The recorded input: its bits where they are few, how the claim turns out
	## for it, and a table where the bits do not say everything.
	input : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	input = |claims, claim, vars, solutions, nodes, active, active_solution| Html.div(
		"suite-lenses",
		[
			# With one claim the top of the page has said this.
			Engine.when(claims.map(|cs| cs.len() > 1), || SolveView.which(claims, claim, vars, active), || Engine.text("")),
			Engine.when(
				solutions.map(|ss| ss.len() > 1),
				|| Html.div(
					"",
					[
						Html.p_s(solutions.map(|ss| "${ss.len().to_str()} solutions were recorded."), [Engine.class("check-note")]),
						SliceUi.pick(solutions, "solution_index", "label", "Solution", active_solution),
					],
				),
				|| Engine.text(""),
			),
			Engine.when(claim.map(|c| Decode.text(c, "verdict") == "Proved"), || Html.p("An input that meets the claim's conditions. It shows that the proof is about something.", "check-note"), || Engine.text("")),
			Engine.each(vars.map(|rs| Engine.Rows.by_position(if (rs.len() > 2) [] else rs.keep_if(SolveView.has_bits))), |v| SolveView.bit_row(v.item(), claim.lift_row())),
			Engine.when(
				nodes.map(|ns| !SolveView.broken(ns).is_empty()),
				|| Html.div(
					"proof-false",
					[
						Engine.each(
							nodes.map(|ns| Engine.Rows.by_position(SolveView.broken(ns))),
							|line| Engine.element("p", [Engine.class("mono"), Engine.test_id("proof-false")], [Engine.text_s(line.item().map(|l| "${l.text} → ")), Engine.element("strong", [], [Engine.text("False")])]),
						),
					],
				),
				|| Engine.text(""),
			),
			Engine.when(
				vars.map(|vs| !SolveView.bits_say_all(vs)),
				|| ReportTable.typed(
					Called("Values"),
					[
						ReportTable.code("Name", |v| Decode.text(v, "name")),
						ReportTable.code("Value", SolveView.value),
						ReportTable.quietly(ReportTable.code("In hex", SolveView.hex_of)),
						ReportTable.quietly(ReportTable.code("Allowed range", SolveView.range_of)),
						ReportTable.remarks("Remarks", SolveView.remark),
					],
					vars,
					"",
				),
				|| Engine.text(""),
			),
		],
	)

	hex_of : Decode.Row -> Str
	hex_of = |v| if Decode.text(v, "sort") == "flag" {
		""
	} else {
		SolveView.hex(Decode.uint(v, "value_u64"), Decode.uint(v, "width_bits").min(64))
	}

	range_of : Decode.Row -> Str
	range_of = |v| if Decode.text(v, "range_lo").is_empty() or Decode.text(v, "sort") == "flag" {
		""
	} else {
		"${Decode.text(v, "range_lo")} to ${Decode.text(v, "range_hi")}"
	}

	remark : Decode.Row -> Str
	remark = |v| {
		tag = Decode.text(v, "boundary_tag")
		near = Decode.text(v, "near_proposal_u64")
		Str.join_with(
			[
				if tag.is_empty() {
					""
				} else {
					"The ${tag}"
				},
				if near.is_empty() {
					""
				} else {
					"The closest to ${near}"
				},
			].drop_if(Str.is_empty),
			". ",
		)
	}

	## One value drawn bit by bit, with its hex and its range beside it.
	bits_say_all : List(Decode.Row) -> Bool
	bits_say_all = |vars| match vars {
		[v] => SolveView.has_bits(v) and SolveView.remark(v).is_empty()
		_ => False
	}

	size_note : List(Decode.Row) -> Str
	size_note = |vars| match vars {
		[v] => if Decode.text(v, "sort") == "flag" {
			""
		} else {
			"${SolveView.hex_of(v)} · ${Fmt.plural(Decode.uint(v, "width_bits"), "bit", "bits")}"
		}
		_ => Fmt.plural(vars.len(), "value", "values")
	}

	Compared : { text : Str, equal : Bool, strict : Bool }

	## The comparisons that make the claim false, with their values. A false part
	## breaks the claim only where every part must hold, so it stops at any other.
	broken : List(Decode.Row) -> List(SolveView.Compared)
	broken = |nodes| {
		is_false = |n| Decode.text(n, "claim_holds") == "0"
		under = |parent| nodes.keep_if(|n| Decode.text(n, "parent_node_id") == Decode.text(parent, "node_id"))
		var $open = nodes.keep_if(|n| Decode.text(n, "parent_node_id").is_empty() and is_false(n))
		var $found = []
		var $steps = 0.U64
		while !$open.is_empty() and $steps < 64 {
			node = $open.first() ?? []
			$open = $open.drop_first(1)
			$steps = $steps + 1
			op = Decode.text(node, "op_name")
			signed = op.starts_with("signed_")
			sign = match op.drop_prefix("signed_") {
				"less" => "<"
				"less_or_equal" => "<="
				"equal" => "=="
				_ => ""
			}
			parts = under(node)
			if ["all", "implies"].contains(op) {
				$open = $open.concat(parts.keep_if(is_false))
			} else if !sign.is_empty() {
				values = parts.map(|n| if (signed and !Decode.text(n, "signed_i64").is_empty()) Decode.text(n, "signed_i64") else Decode.text(n, "value_u64"))
				match values {
					[a, b] => if !a.is_empty() and !b.is_empty() {
						$found = $found.append({ text: "${a} ${sign} ${b}", equal: a == b, strict: sign == "<" })
					}
					_ => {}
				}
			}
		}
		$found.take_first(4)
	}

	expect {
		node = |id, parent, op, holds, value_| [("node_id", id), ("parent_node_id", parent), ("op_name", op), ("claim_holds", holds), ("value_u64", value_)]
		less = |id, parent, holds| [node(id, parent, "less", holds, ""), node("${id}1", id, "variable", "", "200"), node("${id}2", id, "literal", "", "9")]
		text = |nodes| SolveView.broken(nodes).map(|c| c.text)
		text(less("1", "", "0")) == ["200 < 9"] and text(less("1", "", "1")).is_empty()
			and text([node("0", "", "all", "0", "")].concat(less("1", "0", "1")).concat(less("2", "0", "0"))) == ["200 < 9"]
			# Below a `not` a false part is what makes the claim true.
			and text([node("0", "", "not", "0", "")].concat(less("1", "0", "0"))).is_empty()
	}

	## What to decide about the answer to this claim, before running it again.
	decide : Decode.Row, List(Decode.Row), List(Decode.Row) -> Str
	decide = |claim, vars, nodes| {
		at = if vars.is_empty() or vars.len() > 3 {
			"this input"
		} else {
			"`${Str.join_with(vars.map(Outcome.assignment), ", ")}`"
		}
		match Decode.text(claim, "verdict") {
			"Refuted" => match SolveView.broken(nodes) {
				[c] if c.equal and c.strict => "Both sides are equal at ${at}, and the claim does not allow that. Decide whether it should, or whether this value must never occur."
				_ => "Decide which one is wrong for ${at}: the claim or the code. Keep the input as a test."
			}
			"Crashes" => "Decide whether the code must handle ${at}. If this input never occurs, add a condition to the claim that leaves it out."
			"Found" if Outcome.claim_words(claim).tone == Bad => "Check whether ${at} is a real solution. If it is not one, the question lacks a condition."
			"None" if Outcome.claim_words(claim).tone == Bad => "Check the declared ranges and the conditions: together they leave no solution."
			"Vacuous" => "Check the conditions of the claim for a contradiction. No input meets all of them."
			"Disabled" => "Remove or correct the condition that is always false. The claim is not checked until then."
			"GaveUp" => "Make the declared ranges smaller, or split the claim. The same question stops at the same work limit."
			"Listed" if Outcome.list_cut(claim) => "Raise `limit` in this question if you need every solution. The same limit gives the same part of the list."
			"InvalidProof" | "Disagreement" => "Report this to roc-star with the summary below. It is not a fault in your code."
			_ => ""
		}
	}

	expect {
		x = [[("name", "x"), ("sort", "number"), ("value_u64", "200")]]
		less = |b| [[("node_id", "0"), ("op_name", "less"), ("claim_holds", "0")], [("node_id", "1"), ("parent_node_id", "0"), ("value_u64", "200")], [("node_id", "2"), ("parent_node_id", "0"), ("value_u64", b)]]
		SolveView.decide([("verdict", "Refuted")], x, less("200")).starts_with("Both sides are equal at `x = 200`")
			and SolveView.decide([("verdict", "Refuted")], x, less("9")).starts_with("Decide which one is wrong for `x = 200`")
			and SolveView.decide([("verdict", "Proved")], x, []).is_empty()
			and SolveView.decide([("verdict", "Listed"), ("query_kind", "enumerate"), ("diagnostic_json", "{\"kind\":\"enumeration\",\"exhausted\":false}")], x, []).contains("`limit`")
	}

	## A value short enough to draw each of its bits.
	has_bits : Decode.Row -> Bool
	has_bits = |v| {
		width = Decode.uint(v, "width_bits")
		width >= 4 and width <= 16 and Decode.text(v, "sort") != "flag" and Decode.uint(v, "value_u64") > 0
	}

	## The weight of each bit, the highest first, and whether it is set.
	bit_list : Decode.Row -> List({ weight : U64, on : Bool })
	bit_list = |v| {
		n = Decode.uint(v, "value_u64")
		var $out = []
		var $i = 0.U64
		while $i < Decode.uint(v, "width_bits").min(16) {
			weight = SolveView.pow2($i)
			$out = $out.prepend({ weight, on: (n // weight) % 2 == 1 })
			$i = $i + 1
		}
		$out
	}

	bit_sum : Decode.Row -> Str
	bit_sum = |v| "${Decode.text(v, "name")} = ${Str.join_with(SolveView.bit_list(v).keep_if(|b| b.on).map(|b| b.weight.to_str()), " + ")} = ${Decode.text(v, "value_u64")}"

	expect SolveView.bit_sum([("name", "x"), ("value_u64", "200"), ("width_bits", "8")]) == "x = 128 + 64 + 8 = 200"

	bit_row : Signal(ctx, Decode.Row), Signal(ctx, Decode.Row) -> Elem(ctx)
	bit_row = |v, claim| Html.div_attrs(
		[Engine.class_s(claim.map(|c| if (["Refuted", "Crashes"].contains(Decode.text(c, "verdict"))) "proof-bits proof-value refuted" else "proof-bits proof-value"))],
		[
			Engine.element(
				"div",
				[Engine.attr("aria-hidden", "true")],
				[
					Engine.each(
						v.map(|row| Engine.Rows.by_position(SolveView.bit_list(row))),
						|bit| Html.div_attrs(
							[Engine.class_s(bit.item().map(|b| if (b.on) "on" else ""))],
							[
								Html.span_s(bit.item().map(|b| if (b.on) "1" else "0"), []),
								Engine.element("small", [], [Engine.text_s(bit.item().map(|b| b.weight.to_str()))]),
							],
						),
					),
				],
			),
			Html.div(
				"proof-scale",
				[
					Engine.element("p", [Engine.class("mono"), Engine.test_id("proof-bits")], [Engine.text_s(v.map(SolveView.bit_sum))]),
					Html.p_s(v.map(|row| if (SolveView.range_of(row).is_empty()) "" else "Range ${SolveView.range_of(row)}"), [Engine.class("mono")]),
				],
			),
		],
	)

	## What was asked, and what the answer rests on.
	behind : List(Decode.Row), Decode.Row -> List((Str, Str))
	behind = |claims, c| {
		# A broken claim answers its question at the top of the page.
		question = if claims.len() > 1 or Decode.text(c, "verdict") == "Refuted" {
			""
		} else {
			SolveView.asked(Decode.text(c, "query_kind"))
		}
		[("Question", question), ("Proof checked independently", SolveView.proof_check(c))].concat(SolveView.conditions(c)).drop_if(|(_, text)| text.is_empty())
	}

	value : Decode.Row -> Str
	value = |v| match Outcome.assignment(v).split_first(" = ") {
		Ok({ after, .. }) => after
		Err(_) => ""
	}

	advice : Decode.Row -> List(Str)
	advice = |claim| Decode.list_text(Decode.text(Decode.object_text(Decode.text(claim, "diagnostic_json")), "suggestions"))

	## Failing claims first, then those without a full answer.
	prioritize : List(Decode.Row) -> List(Decode.Row)
	prioritize = |claims| {
		rows = claims.map(|c| c.append(("choice", "${Decode.text(c, "name")}: ${Outcome.claim_words(c).text}")))
		[Bad, Caution, Neutral, Good].map(|tone| rows.keep_if(|c| Outcome.claim_words(c).tone == tone)).join()
	}

	expect {
		found = [("name", "expected"), ("query_kind", "find"), ("verdict", "Found"), ("expect_mode", "Either")]
		unexpected = [("name", "unexpected"), ("query_kind", "find"), ("verdict", "Found"), ("expect_mode", "Unsatisfiable")]
		Decode.text(SolveView.prioritize([found, unexpected]).first() ?? [], "name") == "unexpected"
	}

	## A test that calls the claim with the recorded values. The values carry
	## no type suffix, so they take the types of the reader's function.
	test_snippet : Decode.Row, List(Decode.Row) -> Str
	test_snippet = |claim, vars| {
		if !["Refuted", "Crashes"].contains(Decode.text(claim, "verdict")) or vars.is_empty() {
			return ""
		}
		names = SolveView.roc_names(vars.map(|v| Decode.text(v, "name")))
		lines = vars.map_with_index(
			|v, i| {
				shown = SolveView.value(v)
				"    ${names.get(i) ?? "input"} = ${
					if Decode.text(v, "sort") == "flag" {
						"Bool.${shown}"
					} else {
						shown
					}
				}"
			},
		)
		about = "## Claim \"${Decode.text(claim, "name").replace_each("\n", " ")}\" is false for ${Str.join_with(vars.map(Outcome.assignment), ", ")}."
		"${about}\nexpect {\n${Str.join_with(lines, "\n")}\n    your_claim(${Str.join_with(names, ", ")})\n}"
	}

	## Recorded names as Roc names, each used once.
	roc_names : List(Str) -> List(Str)
	roc_names = |raw| raw.fold(
		[],
		|out, text| {
			plain = Str.from_utf8_lossy(
				text.to_utf8().map(
					|b| if b >= 'A' and b <= 'Z' {
						b + 32
					} else if (b >= 'a' and b <= 'z') or (b >= '0' and b <= '9') {
						b
					} else {
						'_'
					},
				),
			)
			first = plain.to_utf8().first() ?? '0'
			taken = ["and", "as", "break", "crash", "dbg", "else", "expect", "exposing", "for", "if", "import", "in", "match", "module", "or", "return", "var", "where", "while", "your_claim"]
			fine = first >= 'a' and first <= 'z' and !taken.contains(plain) and !out.contains(plain)
			out.append(
				if fine {
					plain
				} else {
					"input_${(out.len() + 1).to_str()}"
				},
			)
		},
	)

	expect SolveView.roc_names(["lo", "Hi there", "lo", "if", "", "9x"]) == ["lo", "hi_there", "input_3", "input_4", "input_5", "input_6"]

	## visual/fail.sqlite target 1, and a signed value.
	expect {
		vars = [
			[("name", "lo"), ("sort", "number"), ("width_bits", "32"), ("range_lo", "0"), ("value_u64", "1"), ("signed_i64", "1")],
			[("name", "hi"), ("sort", "number"), ("width_bits", "8"), ("range_lo", "-128"), ("value_u64", "200"), ("signed_i64", "-56")],
			[("name", "ok"), ("sort", "flag"), ("value_u64", "1")],
		]
		SolveView.test_snippet([("name", "order holds"), ("verdict", "Crashes")], vars) == "## Claim \"order holds\" is false for lo = 1, hi = -56, ok = True.\nexpect {\n    lo = 1\n    hi = -56\n    ok = Bool.True\n    your_claim(lo, hi, ok)\n}"
			and SolveView.test_snippet([("verdict", "Proved")], vars).is_empty()
	}

	conditions : Decode.Row -> List((Str, Str))
	conditions = |c| {
		names_of = |key| Str.join_with(Decode.list_text(Decode.text(c, key)), ", ")
		[
			(
				"Can any input meet the conditions?",
				match Decode.text(c, "vacuity_status") {
					"checked_witnessed" | "checked_sat" => "Yes"
					"vacuous" => "No"
					"ignored" => "Not checked, because the claim asked for that"
					"incomplete" => "Not known. The solver reached its work limit"
					"skipped_literal_false" => "No. One of them is always false"
					_ => ""
				},
			),
			(
				"Is every condition needed?",
				match Decode.text(c, "necessity_status") {
					"necessary" => "Yes"
					"redundant" => "No"
					"budget_skipped" => "Not known. The solver reached its work limit"
					_ => ""
				},
			),
			("Conditions the proof did not use", names_of("dropped_hypotheses_json")),
			("Conditions that contradict each other", names_of("unsat_core_json")),
			("Assumed", names_of("assumptions_json")),
		].drop_if(|(_, text)| text.is_empty())
	}

	proof_check : Decode.Row -> Str
	proof_check = |c| if Decode.text(c, "certified") == "1" {
		"Yes"
	} else if Decode.text(c, "verdict") == "InvalidProof" {
		"Yes, and it failed"
	} else if ["Proved", "None"].contains(Decode.text(c, "verdict")) {
		if Decode.text(c, "certify_requested") == "1" {
			"No, although it was asked for"
		} else {
			"No. Run with --certify to check it"
		}
	} else {
		""
	}

	## A request to check proofs says nothing about a claim that has no proof.
	expect SolveView.proof_check([("verdict", "Refuted"), ("certify_requested", "1")]).is_empty()

	effort : Signal(ctx, List(Decode.Row)), Signal(ctx, Decode.Row), Signal(ctx, List(Decode.Row)), Engine.Cell(st, Str) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	effort = |claims, claim, ops, active| Html.div(
		"suite-lenses",
		[
			Html.unsafe_html("div", [], claim.map(SolveView.budget)),
			CheckPage.facts(
				claim.map(
					|c| {
						count = |key| match Decode.uint_opt(c, key) {
							Ok(n) => Fmt.grouped(n)
							Err(_) => ""
						}
						[
							(
								"Time",
								match Decode.number(c, "wall_ns") {
									Ok(ns) => Fmt.unit(ns, "ns")
									Err(_) => ""
								},
							),
							("Size of the formula, in clauses", count("clauses")),
							("Input bits", count("input_bits")),
							("Solver variables", count("solver_variables")),
							("Decisions", count("decisions")),
							("Propagations", count("propagations")),
							("Restarts", count("restarts")),
						].drop_if(|(_, text)| text.is_empty())
					},
				),
			),
			Engine.when(
				claims.map(|cs| cs.len() > 1),
				|| Html.div(
					"",
					[
						Chart.view("solve-portfolio", "All claims by size and work", claims.map2(claim, |cs, c| SolveView.portfolio(cs, Decode.text(c, "claim_id"))), |id| [active.set(id)]),
					],
				),
				|| Engine.text(""),
			),
			Engine.when(
				ops.map(|rs| !rs.is_empty()),
				|| Html.div(
					"",
					[
						Html.h3("Which operations make the formula large", ""),
						Engine.each(ops.map(|rs| Engine.Rows.distinct(rs.take_first(12), |r| "${Decode.text(r, "op_name")}:${Decode.text(r, "width_bits")}")), |r| Html.unsafe_html("div", [], r.item().map2(claim.lift_row(), SolveView.operator))),
						Engine.when(ops.map(|rs| rs.len() > 12), || Html.p_s(ops.map(|rs| "${(rs.len().max(12) - 12).to_str()} smaller ones are not shown."), [Engine.class("check-note")]), || Engine.text("")),
					],
				),
				|| Engine.text(""),
			),
		],
	)

	op_words : Str -> Str
	op_words = |raw| raw.replace_each("_", " ")

	portfolio : List(Decode.Row), Str -> Chart.Layout
	portfolio = |claims, selected_id| {
		coords = claims.keep_if(|r| !Decode.text(r, "clauses").is_empty() and !Decode.text(r, "conflicts").is_empty()).map(
			|r| {
				verdict_ = Decode.text(r, "verdict")
				kind = match verdict_ {
					"Proved" => 1
					"Found" => if Decode.text(r, "expect_mode") == "Unsatisfiable" {
						4
					} else {
						0
					}
					"Listed" => 0
					"None" => if Decode.text(r, "expect_mode") == "Satisfiable" {
						4
					} else {
						0
					}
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
					label: "${Decode.text(r, "name")} · ${Outcome.claim_words(r).text} · ${Fmt.grouped(Decode.uint(r, "clauses"))} clauses · ${Fmt.grouped(Decode.uint(r, "conflicts"))} conflicts",
					id: Decode.text(r, "claim_id"),
					series: kind,
				}
			},
		)
		moved = claims.keep_if(|r| ["clauses", "conflicts"].any(|key| Decode.number(r, key) == Ok(0)) and coords.any(|c| c.id == Decode.text(r, "claim_id"))).len()
		aside = if moved == 0 {
			""
		} else {
			"${moved.to_str()} of ${Fmt.plural(coords.len(), "claim", "claims")} took zero clauses or conflicts. This scale cannot show zero, so the points are at 1."
		}
		budget_val = Decode.number(claims.find_first(|r| Decode.text(r, "claim_id") == selected_id) ?? [], "conflict_budget") ?? 0
		ceiling = if budget_val > 0 {
			Ok({ y: budget_val, label: "Limit (${Fmt.compact(budget_val)})" })
		} else {
			Err(NoCeiling)
		}
		keys = [("Proved", 1), ("Solution, or none exists", 0), ("Failed", 4), ("No full answer", 3), ("Not recorded", 2)].keep_if(|(_, series)| coords.any(|c| c.series == series)).map(|(label, series)| Chart.key(label, series))
		{ ..Chart.layout_ext("solve-portfolio", "Clauses", "Conflicts", Log10, Dots, coords, selected_id, ceiling), keys, aside }
	}

	operator : Decode.Row, Decode.Row -> Str
	operator = |op, claim| {
		count = Decode.uint(op, "clauses_added")
		uses = Decode.uint(op, "op_count")
		clauses = Decode.uint(claim, "clauses").max(1)
		share = count.to_f64() / clauses.to_f64()
		uses_txt = if uses > 0 {
			" · ×${Fmt.grouped(uses)}"
		} else {
			""
		}
		text = "${SolveView.op_words(Decode.text(op, "op_name"))} (${Decode.text(op, "width_bits")}-bit${uses_txt}) · ${Fmt.grouped(count)} clauses (${Fmt.share(share)})"
		"<div class=\"chart-bullet\"><span class=\"chart-bullet-name\">${Fmt.xml(text)}</span><span class=\"chart-bullet-track\" aria-hidden=\"true\"><i style=\"width:${Fmt.fixed(share.min(1) * 100, 1)}%\"></i></span></div>"
	}

	budget : Decode.Row -> Str
	budget = |r| {
		limit = Decode.uint(r, "conflict_budget")
		actual = Decode.uint(r, "conflicts")
		if limit == 0 or Decode.text(r, "conflicts").is_empty() {
			return ""
		}
		ratio = actual.to_f64() / limit.to_f64()
		fill = if ratio >= 1 {
			"var(--bad)"
		} else if ratio >= 0.75 {
			"var(--warnc)"
		} else {
			"var(--c0)"
		}
		caption = "${Fmt.grouped(actual)} of ${Fmt.grouped(limit)} conflicts allowed"
		"<div class=\"chart-bullet\"><span class=\"chart-bullet-name\">${caption}</span><span class=\"chart-bullet-track\" aria-hidden=\"true\"><i style=\"width:${Fmt.fixed(ratio.min(1) * 100, 1)}%;background:${fill}\"></i></span></div>"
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
		has_msb = bits.any(
			|r| {
				w = Decode.uint(r, "width_bits").min(64)
				n = Decode.uint(r, "value_u64")
				w > 0 and (n // SolveView.pow2(w - 1)) % 2 == 1
			},
		)
		has_hatch = bits.any(
			|r| {
				rhi = U64.from_str(Decode.text(r, "range_hi"))
				match rhi {
					Ok(hi) => {
						w = Decode.uint(r, "width_bits").min(64)
						if w == 0 or w >= 64 {
							False
						} else {
							hi < SolveView.pow2(w) - 1
						}
					}
					Err(_) => False
				}
			},
		)
		has_diff = bits.any(|r| !Decode.text(r, "near_proposal_u64").is_empty() and Decode.text(r, "near_proposal_u64") != Decode.text(r, "value_u64"))
		parts = [
			"Bits are in groups of four.",
			if has_msb {
				"A red top marks a set highest bit, which is the sign bit of a signed number."
			} else {
				""
			},
			if has_hatch {
				"Hatched bits are always 0 in the declared range."
			} else {
				""
			},
			if has_diff {
				"Amber bits differ from the target."
			} else {
				""
			},
		].drop_if(Str.is_empty)
		Str.join_with(parts, " ")
	}

	bit_tape : Decode.Row -> Str
	bit_tape = |r| {
		n = Decode.uint(r, "value_u64")
		width = Decode.uint(r, "width_bits").min(64)
		if width == 0 or Decode.text(r, "value_u64").is_empty() {
			return ""
		}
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
			text = if set {
				"1"
			} else {
				"0"
			}
			stroke = if diff {
				" stroke=\"var(--warnc)\" stroke-width=\"2\""
			} else {
				""
			}
			msb_cap = if ord == 0 and set {
				"<rect x=\"${x.to_str()}\" y=\"2\" width=\"12\" height=\"3\" rx=\"1\" fill=\"var(--bad)\"/>"
			} else {
				""
			}
			fill = if $max == 0 {
				"var(--line)"
			} else if set {
				"var(--info-bg)"
			} else {
				"var(--sel)"
			}
			hatch = if $max == 0 {
				"<path fill=\"none\" stroke=\"var(--muted)\" stroke-width=\"0.6\" d=\"M ${x.to_str()} 19 l 12 -14\"/>"
			} else {
				""
			}
			tip = "bit ${$i.to_str()} = ${text}${
				if ord == 0 {
					" (MSB / sign)"
				} else {
					""
				}
			}${
				if diff {
					" (differs from target)"
				} else {
					""
				}
			}${
				if $max == 0 {
					" (fixed 0 by range)"
				} else {
					""
				}
			}"
			$rects = $rects.append("<g><title>${tip}</title><rect x=\"${x.to_str()}\" y=\"4\" width=\"12\" height=\"16\" rx=\"2\" fill=\"${fill}\"${stroke}/>${hatch}${msb_cap}<text x=\"${(x + 6).to_str()}\" y=\"16\" text-anchor=\"middle\" fill=\"var(--ink)\">${text}</text></g>")
			$value = $value // 2
			$other = $other // 2
			$max = $max // 2
			$i = $i + 1
		}
		tape_width = width * 13 + total_groups * 5 + 2
		Draw.svg(tape_width, 24, "class=\"suite-tape\" role=\"img\" aria-label=\"${width.to_str()}-bit value\"", Str.join_with($rects, ""))
	}

	tree : List(Decode.Row) -> Str
	tree = |nodes| {
		ids = Set.from_list(nodes.map(|r| Decode.text(r, "node_id")))
		parent_of = Dict.from_list(nodes.map(|r| (Decode.text(r, "node_id"), Decode.text(r, "parent_node_id"))))
		# Auto-expand every ancestor of a fault, undefined, or false node at any depth.
		expand_ids = nodes.fold(
			Set.empty(),
			|acc, r| {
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
			},
		)
		groups = nodes.fold(
			Dict.empty(),
			|map, row| {
				parent = Decode.text(row, "parent_node_id")
				key = if ids.contains(parent) {
					parent
				} else {
					""
				}
				map.insert(key, (map.get(key) ?? []).append(row))
			},
		)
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
		type_txt = if w_bits == "1" {
			"Bool"
		} else if w_bits.is_empty() {
			""
		} else {
			"${w_bits}-bit"
		}
		op_meta = if !show_op and type_txt.is_empty() {
			""
		} else {
			meta_txt = Str.join_with(
				[
					if show_op {
						op
					} else {
						""
					},
					type_txt,
				].drop_if(Str.is_empty),
				" · ",
			)
			" <span class=\"muted\">· ${Fmt.xml(meta_txt)}</span>"
		}
		is_fault = Decode.text(node, "is_fault_origin") == "1"
		undefined = Decode.text(node, "defined") == "0"
		u_val = Decode.text(node, "value_u64")
		s_val = Decode.text(node, "signed_i64")
		val_txt = if !s_val.is_empty() and s_val != u_val {
			"${u_val} (signed ${s_val})"
		} else {
			u_val
		}
		(status_txt, status_cls) = if undefined {
			("Crashes or overflows", "suite-removed mono")
		} else if Decode.text(node, "claim_holds") == "1" {
			("True", "suite-added mono")
		} else if Decode.text(node, "claim_holds") == "0" {
			("False", "suite-removed mono")
		} else {
			(val_txt, "mono")
		}
		badge = if is_fault {
			" <strong class=\"suite-removed\">The problem starts here</strong>"
		} else {
			""
		}
		label = "${name}${op_meta} <span class=\"${status_cls}\">${Fmt.xml(status_txt)}</span>${badge}"
		children = groups.get(id) ?? []
		if depth >= 64 {
			"<li>${label} · deeper parts are in the SQL tables</li>"
		} else if children.is_empty() {
			"<li>${label}</li>"
		} else {
			expanded = if expand_ids.contains(id) or depth < 2 {
				" open"
			} else {
				""
			}
			"<li><details${expanded}><summary>${label}</summary><ul>${Str.join_with(children.map(|r| SolveView.expression(r, groups, expand_ids, depth + 1)), "")}</ul></details></li>"
		}
	}

	## A missing measurement is not a recorded zero.
	expect SolveView.portfolio([[("claim_id", "1"), ("verdict", "Proved")]], "1").hits.is_empty()

	## A claim that needed no conflict keeps its point, which is not at zero.
	expect {
		claim = |id, conflicts| [("claim_id", id), ("verdict", "Proved"), ("clauses", "9"), ("conflicts", conflicts)]
		said = |claims| SolveView.portfolio(claims, "1").aside
		said([claim("1", "0"), claim("2", "7"), claim("3", "")]) == "1 of 2 claims took zero clauses or conflicts. This scale cannot show zero, so the points are at 1." and said([claim("2", "7")]).is_empty()
	}

	expect SolveView.hex(0, 32) == "0x00000000"
	expect SolveView.hex(18446744073709551615, 64) == "0xffffffffffffffff"
}
