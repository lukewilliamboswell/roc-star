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
					title: "Reproduce this failure in a test",
					copy: "Copy test template",
					note: { claim, vars, nodes }.Engine.Signal.map(|v| SolveView.test_note(v.claim, v.vars, v.nodes)),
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
										Html.p_s(entry.field(SolveView.readings), [Engine.class("mono"), Engine.test_id("solve-readings")]),
										Html.unsafe_html("div", [], entry.field(SolveView.bit_tape)),
										Html.p_s(entry.field(SolveView.top_bit), [Engine.class("check-note")]),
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
			Engine.each(vars.map(|rs| Engine.Rows.by_position(if (rs.len() > 2) [] else rs.keep_if(SolveView.has_bits))), |v| SolveView.bit_row(v.item())),
			Engine.when(
				nodes.map(|ns| !SolveView.broken(ns).is_empty()),
				|| Html.div(
					"proof-false",
					[
						Engine.each(
							nodes.map(|ns| Engine.Rows.by_position(SolveView.broken(ns))),
							|line| Engine.element("p", [Engine.class("mono"), Engine.test_id("proof-false")], [Engine.text_s(line.item().map(|l| "${l.text} → ")), Engine.element("strong", [], [Engine.text("False")]), Engine.text_s(line.item().map(|l| if (l.signed) " as signed numbers" else ""))]),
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
	hex_of = |v| if Decode.text(v, "sort") == "flag" or Decode.text(v, "value_u64").is_empty() {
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
				match tag {
					"" => ""
					"zero" => "Zero"
					_ => "The ${tag}"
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

	## One value drawn bit by bit, with its range and its remark below it.
	bits_say_all : List(Decode.Row) -> Bool
	bits_say_all = |vars| match vars {
		[v] => SolveView.has_bits(v)
		_ => False
	}

	size_note : List(Decode.Row) -> Str
	size_note = |vars| match vars {
		[v] => if Decode.text(v, "sort") == "flag" {
			""
		} else {
			known = SolveView.hex_of(v)
			"${if (known.is_empty()) "value not recorded" else known} · ${Fmt.plural(Decode.uint(v, "width_bits"), "bit", "bits")}"
		}
		_ => Fmt.plural(vars.len(), "value", "values")
	}

	## `signed` when the comparison reads one of its numbers as negative.
	Compared : { text : Str, signed : Bool }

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
						$found = $found.append({ text: "${a} ${sign} ${b}", signed: signed and (a.starts_with("-") or b.starts_with("-")) })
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

	## What the constant in a claim leaves out of the declared range: the values
	## from `first` to `last`, but for the one in `except`.
	Failing : { wants : Str, signed : Bool, lo : I128, hi : I128, first : I128, last : I128, except : Try(I128, [Nothing]) }

	## Every input that breaks this claim. Known only where the whole claim
	## compares its one input with a constant, and where the declared range is
	## one range in the order of that comparison. Anything else is `Unknown`:
	## then the page has no word on which other inputs break the claim.
	failing : Decode.Row, List(Decode.Row), List(Decode.Row) -> Try(SolveView.Failing, [Unknown])
	failing = |claim, vars, nodes| {
		given = Decode.text(claim, "assumptions_json")
		direct = Decode.text(claim, "verdict") == "Refuted" and Decode.text(claim, "query_kind") == "prove" and ["", "[]"].contains(given)
		if !direct {
			return Err(Unknown)
		}
		match (vars, nodes) {
			([v], [root, left, right]) => {
				width = Decode.uint(v, "width_bits")
				id = Decode.text(root, "node_id")
				alike = |n| Decode.text(n, "parent_node_id") == id and Decode.text(n, "width_bits") == Decode.text(v, "width_bits")
				whole = Decode.text(root, "parent_node_id").is_empty() and Decode.text(root, "claim_holds") == "0" and alike(left) and alike(right)
				if !whole or Decode.text(v, "sort") != "number" or width == 0 or width > 64 {
					return Err(Unknown)
				}
				is_input = |n| Decode.text(n, "op_name") == "variable" and Decode.text(n, "label") == Decode.text(v, "name") and Decode.text(n, "value_u64") == Decode.text(v, "value_u64")
				is_constant = |n| Decode.text(n, "op_name") == "literal"
				op = Decode.text(root, "op_name")
				signed = op.starts_with("signed_")
				read = |n| I128.from_str(Decode.text(n, if (signed) "signed_i64" else "value_u64")).map_err(|_| Unknown)
				(lo, hi) = SolveView.declared(v, signed)?
				(input_first, x, c) = if is_input(left) and is_constant(right) {
					(Bool.True, read(left)?, read(right)?)
				} else if is_constant(left) and is_input(right) {
					(Bool.False, read(right)?, read(left)?)
				} else {
					return Err(Unknown)
				}
				found = match (op.drop_prefix("signed_"), input_first) {
					("less", True) => { wants: "below ${c.to_str()}", first: lo.max(c), last: hi, except: Err(Nothing) }
					("less_or_equal", True) => { wants: "at most ${c.to_str()}", first: lo.max(c + 1), last: hi, except: Err(Nothing) }
					("less", False) => { wants: "above ${c.to_str()}", first: lo, last: hi.min(c), except: Err(Nothing) }
					("less_or_equal", False) => { wants: "at least ${c.to_str()}", first: lo, last: hi.min(c - 1), except: Err(Nothing) }
					("equal", _) => {
						wants: "equal to ${c.to_str()}",
						first: if (c == lo) lo + 1 else lo,
						last: if (c == hi) hi - 1 else hi,
						except: if (c > lo and c < hi) Ok(c) else Err(Nothing),
					}
					_ => return Err(Unknown)
				}
				# The recorded input must be one of them.
				if x < found.first or x > found.last or found.except == Ok(x) {
					Err(Unknown)
				} else {
					Ok({ wants: found.wants, signed, lo, hi, first: found.first, last: found.last, except: found.except })
				}
			}
			_ => Err(Unknown)
		}
	}

	## The declared range in the order of a signed or unsigned comparison. A
	## range of unsigned numbers that crosses the sign bit is two ranges of
	## signed ones, unless it holds every number of its width.
	declared : Decode.Row, Bool -> Try((I128, I128), [Unknown])
	declared = |v, signed| {
		lo = I128.from_str(Decode.text(v, "range_lo")).map_err(|_| Unknown)?
		hi = I128.from_str(Decode.text(v, "range_hi")).map_err(|_| Unknown)?
		half = SolveView.pow2(Decode.uint(v, "width_bits").max(1) - 1).to_i128()
		if lo > hi {
			Err(Unknown)
		} else if SolveView.signed_range(v) {
			if (signed and lo >= 0 - half and hi < half) Ok((lo, hi)) else Err(Unknown)
		} else if hi >= half * 2 {
			Err(Unknown)
		} else if !signed or hi < half {
			Ok((lo, hi))
		} else if lo >= half {
			Ok((lo - half * 2, hi - half * 2))
		} else if lo == 0 and hi == half * 2 - 1 {
			Ok((0 - half, half - 1))
		} else {
			Err(Unknown)
		}
	}

	## A range that was declared with a negative end.
	signed_range : Decode.Row -> Bool
	signed_range = |v| Decode.text(v, "range_lo").starts_with("-")

	## Which inputs break the claim, and what to do about all of them.
	about_failing : Str, SolveView.Failing -> Str
	about_failing = |name, f| {
		whole = "${f.lo.to_str()} to ${f.hi.to_str()}"
		breaking = match f.except {
			Ok(c) => "Every value from ${f.first.to_str()} to ${f.last.to_str()} except ${c.to_str()} breaks it."
			Err(Nothing) => if f.first == f.last {
				"In the declared range, ${whole}, only ${f.first.to_str()} breaks it."
			} else if f.first == f.lo and f.last == f.hi {
				"Every value in the declared range, ${whole}, breaks it."
			} else {
				"Every value from ${f.first.to_str()} to ${f.last.to_str()} breaks it."
			}
		}
		"The claim requires `${name}`${if (f.signed) ", read as a signed number," else ""} to be ${f.wants}. ${breaking} Check which values can reach this code. If all of them can, revisit the claim. If callers guarantee a smaller range, verify that guarantee and declare it in the proof."
	}

	## What to decide about the answer to this claim, before running it again.
	decide : Decode.Row, List(Decode.Row), List(Decode.Row) -> Str
	decide = |claim, vars, nodes| {
		at = if vars.is_empty() or vars.len() > 3 or vars.any(|v| Decode.text(v, "value_u64").is_empty()) {
			"this input"
		} else {
			"`${Str.join_with(vars.map(Outcome.assignment), ", ")}`"
		}
		match Decode.text(claim, "verdict") {
			"Refuted" => match SolveView.failing(claim, vars, nodes) {
				Ok(f) => SolveView.about_failing(Decode.text(vars.first() ?? [], "name"), f)
				Err(Unknown) => "Decide which one is wrong for ${at}: the claim or the code. Keep the input as a test."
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
		SolveView.decide([("verdict", "Proved")], x, []).is_empty()
			and SolveView.decide([("verdict", "Refuted")], [[("name", "x"), ("sort", "number"), ("value_u64", "")]], []).contains("for this input:")
			and SolveView.decide([("verdict", "Listed"), ("query_kind", "enumerate"), ("diagnostic_json", "{\"kind\":\"enumeration\",\"exhausted\":false}")], x, []).contains("`limit`")
	}

	## A value short enough to draw each of its bits. Zero is a value: only one
	## that was not recorded has no bits.
	has_bits : Decode.Row -> Bool
	has_bits = |v| {
		width = Decode.uint(v, "width_bits")
		width >= 4 and width <= 16 and Decode.text(v, "sort") != "flag" and !Decode.text(v, "value_u64").is_empty()
	}

	## The digits of a value, the highest first.
	bits_of : Decode.Row -> List(U64)
	bits_of = |v| {
		var $rest = Decode.uint(v, "value_u64")
		var $out = []
		while $out.len() < Decode.uint(v, "width_bits").min(64) {
			$out = $out.prepend($rest % 2)
			$rest = $rest // 2
		}
		$out
	}

	## The weight of each bit, the highest first, and whether it is set. The
	## highest bit of a signed number has a negative weight.
	bit_list : Decode.Row -> List({ weight : Str, on : Bool })
	bit_list = |v| {
		width = Decode.uint(v, "width_bits").min(64)
		SolveView.bits_of(v).map_with_index(
			|digit, i| {
				weight = SolveView.pow2(width - 1 - i).to_str()
				{ weight: if (i == 0 and SolveView.signed_range(v)) "-${weight}" else weight, on: digit == 1 }
			},
		)
	}

	bit_sum : Decode.Row -> Str
	bit_sum = |v| match SolveView.bit_list(v).keep_if(|b| b.on).map(|b| b.weight) {
		[] => "No bits set"
		[_] => "${Decode.text(v, "name")} = ${SolveView.value(v)}"
		weights => "${Decode.text(v, "name")} = ${Str.join_with(weights, " + ")} = ${SolveView.value(v)}"
	}

	expect {
		sum = |n| SolveView.bit_sum([("name", "x"), ("value_u64", n), ("width_bits", "8")])
		sum("200") == "x = 128 + 64 + 8 = 200" and sum("128") == "x = 128" and sum("0") == "No bits set"
	}

	## All that a drawing of these bits shows, for a reader who does not see it.
	in_words : Decode.Row -> Str
	in_words = |v| {
		width = Decode.uint(v, "width_bits").min(64)
		bits = SolveView.bits_of(v)
		set = bits.map_with_index(|digit, i| if (digit == 1) [(width - 1 - i).to_str()] else []).join()
		named = match set {
			[] => "No bits are set."
			[one] => "Bit ${one} is set."
			_ => "Bits ${Str.join_with(set.drop_last(1), ", ")} and ${set.last() ?? ""} are set."
		}
		"${if (SolveView.signed_range(v)) "Signed" else "Unsigned"} ${width.to_str()}-bit value ${SolveView.value(v)}. Binary ${Str.join_with(bits.map(U64.to_str), " ")}, most significant bit first. ${named}"
	}

	expect {
		byte = |n| SolveView.in_words([("name", "x"), ("value_u64", n), ("width_bits", "8")])
		byte("200") == "Unsigned 8-bit value 200. Binary 1 1 0 0 1 0 0 0, most significant bit first. Bits 7, 6 and 3 are set."
			and byte("0") == "Unsigned 8-bit value 0. Binary 0 0 0 0 0 0 0 0, most significant bit first. No bits are set."
			and byte("1") == "Unsigned 8-bit value 1. Binary 0 0 0 0 0 0 0 1, most significant bit first. Bit 0 is set."
			and byte("128") == "Unsigned 8-bit value 128. Binary 1 0 0 0 0 0 0 0, most significant bit first. Bit 7 is set."
			and SolveView.in_words([("name", "x"), ("value_u64", "258"), ("width_bits", "16")]) == "Unsigned 16-bit value 258. Binary 0 0 0 0 0 0 0 1 0 0 0 0 0 0 1 0, most significant bit first. Bits 8 and 1 are set."
	}

	## The same bits read in each way, with the digits in groups of four.
	readings : Decode.Row -> Str
	readings = |v| {
		bits = SolveView.bits_of(v)
		if Decode.text(v, "value_u64").is_empty() {
			return "The value was not recorded"
		}
		start = bits.len() % 4
		binary = Str.join_with(bits.map_with_index(|digit, i| if (i > 0 and i % 4 == start) " ${digit.to_str()}" else digit.to_str()), "")
		signed = Decode.text(v, "signed_i64")
		Str.join_with(["unsigned ${Decode.text(v, "value_u64")}", if (signed.is_empty()) "" else "signed ${signed}", "hex ${SolveView.hex_of(v)}", "binary ${binary}"].drop_if(Str.is_empty), " · ")
	}

	expect SolveView.readings([("value_u64", "200"), ("signed_i64", "-56"), ("width_bits", "8")]) == "unsigned 200 · signed -56 · hex 0xC8 · binary 1100 1000"
	expect SolveView.readings([("value_u64", "5"), ("signed_i64", "5"), ("width_bits", "6")]) == "unsigned 5 · signed 5 · hex 0x05 · binary 00 0101"
	expect SolveView.readings([("width_bits", "8")]) == "The value was not recorded"

	## What the red top of the highest bit means here.
	top_bit : Decode.Row -> Str
	top_bit = |v| match SolveView.bits_of(v) {
		[1, ..] => {
			weight = SolveView.pow2(Decode.uint(v, "width_bits").min(64) - 1).to_str()
			"Red top: the highest bit is set. It counts as ${weight} in an unsigned number and as -${weight} in a signed one."
		}
		_ => ""
	}

	expect SolveView.top_bit([("value_u64", "200"), ("width_bits", "8")]).contains("as 128 in an unsigned number and as -128 in a signed one")
	expect SolveView.top_bit([("value_u64", "100"), ("width_bits", "8")]).is_empty()

	bit_row : Signal(ctx, Decode.Row) -> Elem(ctx)
	bit_row = |v| Html.div_attrs(
		[Engine.class("proof-bits proof-value")],
		[
			Engine.element(
				"div",
				[Engine.attr("role", "img"), Engine.attr_s("aria-label", v.map(SolveView.in_words))],
				[
					Engine.each(
						v.map(|row| Engine.Rows.by_position(SolveView.bit_list(row))),
						|bit| Html.div_attrs(
							[Engine.class_s(bit.item().map(|b| if (b.on) "on" else "")), Engine.attr("aria-hidden", "true")],
							[
								Html.span_s(bit.item().map(|b| if (b.on) "1" else "0"), []),
								Engine.element("small", [], [Engine.text_s(bit.item().map(|b| b.weight))]),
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
					Html.p_s(v.map(SolveView.remark), [Engine.test_id("proof-remark")]),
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
		if !["Refuted", "Crashes"].contains(Decode.text(claim, "verdict")) or vars.is_empty() or vars.any(|v| Decode.text(v, "value_u64").is_empty()) {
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
		ends = if (Decode.text(claim, "verdict") == "Crashes") "crashes or overflows" else "is false"
		about = "## Claim \"${Decode.text(claim, "name").replace_each("\n", " ")}\" ${ends} for ${Str.join_with(vars.map(Outcome.assignment), ", ")}.\n## This test passes once the claim is True for that input."
		"${about}\nexpect {\n${Str.join_with(lines, "\n")}\n    your_claim(${Str.join_with(names, ", ")})\n}"
	}

	## What the test asserts, and what it leaves open.
	test_note : Decode.Row, List(Decode.Row), List(Decode.Row) -> Str
	test_note = |claim, vars, nodes| {
		signed = nodes.any(|n| Decode.text(n, "op_name").starts_with("signed_"))
		types = vars.map(SolveView.roc_type)
		function = if signed or types.any(Str.is_empty) {
			"your function. It takes these values and returns a `Bool`"
		} else {
			"a function from `${Str.join_with(types, ", ")}` to `Bool`"
		}
		as_signed = if signed {
			vars.keep_if(|v| Decode.text(v, "sort") != "flag" and !SolveView.signed_range(v) and Decode.text(v, "signed_i64").starts_with("-")).map(|v| "`${SolveView.value(v)}` is ${Decode.text(v, "signed_i64")} as a signed number. Write the one your function takes.")
		} else {
			[]
		}
		at = "`${Str.join_with(vars.map(Outcome.assignment), ", ")}`"
		now = if (Decode.text(claim, "verdict") == "Crashes") "The claim crashes or overflows there now." else "The claim is False there now."
		instead = match SolveView.failing(claim, vars, nodes) {
			Ok(f) => match SolveView.edge(f) {
				Ok((passes, fails)) => ["If your function should reject such values, test that it accepts ${passes.to_str()} and rejects ${fails.to_str()} instead."]
				Err(Nothing) => []
			}
			Err(Unknown) => []
		}
		Str.join_with(["Replace `your_claim` with ${function}."].concat(as_signed).concat(["This example expects True for ${at}. ${now}"]).concat(instead).append("The test covers this one input. Run the proof again to cover the full range."), " ")
	}

	## The last value that keeps the claim and the first that breaks it.
	edge : SolveView.Failing -> Try((I128, I128), [Nothing])
	edge = |f| if f.except.is_ok() {
		Err(Nothing)
	} else if f.first > f.lo {
		Ok((f.first - 1, f.first))
	} else if f.last < f.hi {
		Ok((f.last + 1, f.last))
	} else {
		Err(Nothing)
	}

	## The Roc type with this many bits, or "" where there is none.
	roc_type : Decode.Row -> Str
	roc_type = |v| {
		width = Decode.text(v, "width_bits")
		if Decode.text(v, "sort") == "flag" {
			"Bool"
		} else if ["8", "16", "32", "64"].contains(width) {
			"${if (SolveView.signed_range(v)) "I" else "U"}${width}"
		} else {
			""
		}
	}

	## Recorded names as Roc names, each used once.
	roc_names : List(Str) -> List(Str)
	roc_names = |raw| {
		plain = raw.map(SolveView.lower_name)
		plain.fold(
			[],
			|out, name| {
				var $name = name
				var $next = out.len() + 1
				while $name.is_empty() or out.contains($name) {
					fresh = "input_${$next.to_str()}"
					$next = $next + 1
					# Not a name that another input was recorded with.
					$name = if (plain.contains(fresh)) "" else fresh
				}
				out.append($name)
			},
		)
	}

	## The text as a Roc name, or "" where it gives none.
	lower_name : Str -> Str
	lower_name = |text| {
		name = Str.from_utf8_lossy(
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
		first = name.to_utf8().first() ?? '0'
		reserved = ["and", "app", "as", "break", "crash", "dbg", "else", "expect", "exposes", "exposing", "for", "generates", "has", "hosted", "if", "implements", "import", "imports", "in", "interface", "match", "module", "or", "package", "packages", "platform", "provides", "requires", "return", "targets", "var", "where", "while", "with", "your_claim"]
		if first >= 'a' and first <= 'z' and !reserved.contains(name) {
			name
		} else {
			""
		}
	}

	expect SolveView.roc_names(["input_2", "if"]) == ["input_2", "input_3"]
	expect SolveView.roc_names(["if", "x", "x", "input_1", "platform"]) == ["input_2", "x", "input_3", "input_1", "input_5"]
	expect SolveView.roc_names(["lo", "Hi there", "lo", "if", "", "9x"]) == ["lo", "hi_there", "input_3", "input_4", "input_5", "input_6"]

	## visual/fail.sqlite target 1, and a signed value.
	expect {
		vars = [
			[("name", "lo"), ("sort", "number"), ("width_bits", "32"), ("range_lo", "0"), ("value_u64", "1"), ("signed_i64", "1")],
			[("name", "hi"), ("sort", "number"), ("width_bits", "8"), ("range_lo", "-128"), ("value_u64", "200"), ("signed_i64", "-56")],
			[("name", "ok"), ("sort", "flag"), ("value_u64", "1")],
		]
		SolveView.test_snippet([("name", "order holds"), ("verdict", "Crashes")], vars) == "## Claim \"order holds\" crashes or overflows for lo = 1, hi = -56, ok = True.\n## This test passes once the claim is True for that input.\nexpect {\n    lo = 1\n    hi = -56\n    ok = Bool.True\n    your_claim(lo, hi, ok)\n}"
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
								"Solver time",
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
		caption = "${Fmt.plural(actual, "conflict", "conflicts")} · limit ${Fmt.grouped(limit)}"
		if actual == 0 {
			# An empty track says less than the words.
			return "<div class=\"chart-bullet\"><span class=\"chart-bullet-name\">${caption}</span></div>"
		}
		"<div class=\"chart-bullet\"><span class=\"chart-bullet-name\">${caption}</span><span class=\"chart-bullet-track\" aria-hidden=\"true\"><i style=\"width:${Fmt.fixed(ratio.min(1) * 100, 1)}%;background:${fill}\"></i></span></div>"
	}

	hex : U64, U64 -> Str
	hex = |n, width| {
		digits = "0123456789ABCDEF".to_utf8()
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
		has_hatch = bits.any(|r| SolveView.highest_of(r) < (SolveView.pow2(Decode.uint(r, "width_bits").min(64) - 1) - 1) * 2 + 1)
		has_diff = bits.any(|r| !Decode.text(r, "near_proposal_u64").is_empty() and Decode.text(r, "near_proposal_u64") != Decode.text(r, "value_u64"))
		parts = [
			"Bits are in groups of four.",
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

	## The highest number whose bits the declared range can set. A negative
	## number sets the highest bit, so such a range fixes none.
	highest_of : Decode.Row -> U64
	highest_of = |v| if (SolveView.signed_range(v)) U64.highest else U64.from_str(Decode.text(v, "range_hi")) ?? U64.highest

	bit_tape : Decode.Row -> Str
	bit_tape = |r| {
		n = Decode.uint(r, "value_u64")
		width = Decode.uint(r, "width_bits").min(64)
		if width == 0 or Decode.text(r, "value_u64").is_empty() {
			return ""
		}
		compare = Decode.text(r, "near_proposal_u64")
		proposal = U64.from_str(compare) ?? 0
		range_max = SolveView.highest_of(r)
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
			$rects = $rects.prepend("<g><title>${tip}</title><rect x=\"${x.to_str()}\" y=\"4\" width=\"12\" height=\"16\" rx=\"2\" fill=\"${fill}\"${stroke}/>${hatch}${msb_cap}<text x=\"${(x + 6).to_str()}\" y=\"16\" text-anchor=\"middle\" fill=\"var(--ink)\">${text}</text></g>")
			$value = $value // 2
			$other = $other // 2
			$max = $max // 2
			$i = $i + 1
		}
		tape_width = width * 13 + total_groups * 5 + 2
		Draw.svg(tape_width, 24, "class=\"suite-tape\" role=\"img\" aria-label=\"${Fmt.xml(SolveView.in_words(r))}\"", "<g aria-hidden=\"true\">${Str.join_with($rects, "")}</g>")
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
	expect SolveView.hex(18446744073709551615, 64) == "0xFFFFFFFFFFFFFFFF"
}

signed_byte : I64 -> I64
signed_byte = |byte| if (byte > 127) byte - 256 else byte

## A recorded claim that compares the byte `x` with a constant, as
## `solve_claims`, `solve_variables` and `solve_eval_nodes` hold it.
compared : { op : Str, input_first : Bool, constant : I64, x : I64, lo : I64, hi : I64 } -> { claim : Decode.Row, vars : List(Decode.Row), nodes : List(Decode.Row) }
compared = |c| {
	leaf = |id, op_name, label, byte| [("node_id", id), ("parent_node_id", "0"), ("op_name", op_name), ("label", label), ("width_bits", "8"), ("value_u64", byte.to_str()), ("signed_i64", signed_byte(byte).to_str())]
	input = |id| leaf(id, "variable", "x", c.x)
	constant = |id| leaf(id, "literal", c.constant.to_str(), c.constant)
	{
		claim: [("claim_id", "1"), ("verdict", "Refuted"), ("query_kind", "prove"), ("name", "every byte is below 200")],
		vars: [[("claim_id", "1"), ("name", "x"), ("sort", "number"), ("width_bits", "8"), ("range_lo", c.lo.to_str()), ("range_hi", c.hi.to_str()), ("value_u64", c.x.to_str()), ("signed_i64", signed_byte(c.x).to_str())]],
		nodes: [[("node_id", "0"), ("op_name", c.op), ("label", c.op), ("width_bits", "1"), ("claim_holds", "0")]].concat(if (c.input_first) [input("1"), constant("2")] else [constant("1"), input("2")]),
	}
}

below_200 : I64 -> { claim : Decode.Row, vars : List(Decode.Row), nodes : List(Decode.Row) }
below_200 = |x| compared({ op: "less", input_first: Bool.True, constant: 200, x, lo: 0, hi: 255 })

advice_for : { claim : Decode.Row, vars : List(Decode.Row), nodes : List(Decode.Row) } -> Str
advice_for = |r| SolveView.decide(r.claim, r.vars, r.nodes)

## What the page says breaks a claim is what breaks it: every comparison,
## each way round, against each byte of the declared range.
expect {
	holds = |op, a, b| match op {
		"less" => a < b
		"less_or_equal" => a <= b
		"equal" => a == b
		"signed_less" => signed_byte(a) < signed_byte(b)
		_ => signed_byte(a) <= signed_byte(b)
	}
	right = |op, input_first, constant, lo, hi| {
		var $breaks = []
		var $x = lo
		while $x <= hi {
			if !(if (input_first) holds(op, $x, constant) else holds(op, constant, $x)) {
				$breaks = $breaks.append($x)
			}
			$x = $x + 1
		}
		# The first, the last and one between them.
		[$breaks.first(), $breaks.last(), $breaks.get($breaks.len() // 2)].all(
			|witness| match witness {
				Err(_) => Bool.True
				Ok(x) => {
					recorded = compared({ op, input_first, constant, x, lo, hi })
					match SolveView.failing(recorded.claim, recorded.vars, recorded.nodes) {
						Err(Unknown) => op.starts_with("signed_") and lo < 128 and hi > 127 and !(lo == 0 and hi == 255)
						Ok(f) => {
							var $said = []
							var $y = lo
							while $y <= hi {
								n = (if (op.starts_with("signed_")) signed_byte($y) else $y).to_i128()
								if n >= f.first and n <= f.last and f.except != Ok(n) {
									$said = $said.append($y)
								}
								$y = $y + 1
							}
							# And no value that the range does not hold.
							count = f.last - f.first + (if (f.except.is_ok()) 0 else 1)
							$said == $breaks and count == $breaks.len().to_i128()
						}
					}
				}
			},
		)
	}
	["less", "less_or_equal", "equal", "signed_less", "signed_less_or_equal"].all(
		|op| [Bool.True, Bool.False].all(
			|input_first| [0, 100, 127, 128, 200, 255].all(
				|constant| [(0, 255), (0, 100), (0, 200), (90, 210), (150, 220)].all(|(lo, hi)| right(op, input_first, constant, lo, hi)),
			),
		),
	)
}

## Two inputs that break the same claim get the same advice, and it covers
## every byte that does. To allow 200 would leave 55 of them.
expect advice_for(below_200(200)) == advice_for(below_200(231))
	and advice_for(below_200(200)).starts_with("The claim requires `x` to be below 200. Every value from 200 to 255 breaks it. ")

expect advice_for(compared({ op: "less", input_first: Bool.True, constant: 255, x: 255, lo: 0, hi: 255 })).contains("In the declared range, 0 to 255, only 255 breaks it.")
expect advice_for(compared({ op: "equal", input_first: Bool.True, constant: 5, x: 9, lo: 0, hi: 255 })).contains("Every value from 0 to 255 except 5 breaks it.")
expect advice_for(compared({ op: "signed_less_or_equal", input_first: Bool.False, constant: 0, x: 200, lo: 0, hi: 255 })).starts_with("The claim requires `x`, read as a signed number, to be at least 0. Every value from -128 to -1 breaks it. ")

## A claim with conditions, or of more than one part, gives no range. Nor does
## one whose input is not what the comparison reads.
expect {
	plain = below_200(200)
	root = |op| [("node_id", "9"), ("op_name", op), ("width_bits", "1"), ("claim_holds", "0")]
	under = |nodes| nodes.map(|n| if (Decode.text(n, "node_id") == "0") n.append(("parent_node_id", "9")) else n)
	general = |r| advice_for(r) == "Decide which one is wrong for `x = 200`: the claim or the code. Keep the input as a test."
	changed = |index, key, text| { ..plain, nodes: plain.nodes.map_with_index(|n, i| if (i == index) [(key, text)].concat(n) else n) }
	general({ ..plain, claim: [("query_kind", "prove_when")].concat(plain.claim) })
		and general({ ..plain, claim: [("assumptions_json", "[\"x is even\"]")].concat(plain.claim) })
		and ["implies", "all", "any", "not"].all(|op| general({ ..plain, nodes: [root(op)].concat(under(plain.nodes)) }))
		and general(changed(1, "op_name", "add"))
		and general(changed(2, "op_name", "add"))
		and general(changed(1, "label", "y"))
		and general(changed(1, "width_bits", "16"))
		and SolveView.failing(plain.claim, plain.vars.concat(plain.vars), plain.nodes) == Err(Unknown)
		and general({ ..plain, nodes: [] })
}

## The note says what the test asserts and what it does not show.
expect {
	note = |r| SolveView.test_note(r.claim, r.vars, r.nodes)
	below = below_200(200)
	note(below) == "Replace `your_claim` with a function from `U8` to `Bool`. This example expects True for `x = 200`. The claim is False there now. If your function should reject such values, test that it accepts 199 and rejects 200 instead. The test covers this one input. Run the proof again to cover the full range."
		and note({ ..below_200(231), nodes: [] }).contains("expects True for `x = 231`. The claim is False there now. The test covers")
		and note({ ..below, claim: [("verdict", "Crashes")].concat(below.claim) }).contains("The claim crashes or overflows there now.")
		and note(compared({ op: "signed_less_or_equal", input_first: Bool.False, constant: 0, x: 200, lo: 0, hi: 255 })).contains("`200` is -56 as a signed number. Write the one your function takes.")
}

## The comment above the test names the recorded answer.
expect {
	r = below_200(200)
	SolveView.test_snippet(r.claim, r.vars).starts_with("## Claim \"every byte is below 200\" is false for x = 200.")
		and SolveView.test_snippet([("verdict", "Crashes")].concat(r.claim), r.vars).starts_with("## Claim \"every byte is below 200\" crashes or overflows for x = 200.")
}

## Zero is drawn like any other value. One that was not recorded is not zero.
expect {
	byte = |n| [("name", "x"), ("sort", "number"), ("width_bits", "8"), ("value_u64", n), ("range_lo", "0"), ("range_hi", "255")]
	missing = byte("")
	[byte("0"), byte("1"), byte("3")].all(|v| SolveView.bits_say_all([v]) and SolveView.bit_list(v).len() == 8)
		and !SolveView.has_bits(missing)
		and SolveView.value(missing) == "not recorded"
		and SolveView.size_note([missing]) == "value not recorded · 8 bits"
		and SolveView.size_note([byte("0")]) == "0x00 · 8 bits"
		and SolveView.hex_of(missing).is_empty()
		and SolveView.test_snippet([("verdict", "Refuted")], [missing]).is_empty()
}

## A range declared with a negative end: the number, the weight of its highest
## bit and the bits that the range fixes agree.
expect {
	v = [("name", "x"), ("sort", "number"), ("width_bits", "8"), ("value_u64", "200"), ("signed_i64", "-56"), ("range_lo", "-128"), ("range_hi", "127")]
	fixed = "fixed 0 by range"
	SolveView.bit_sum(v) == "x = -128 + 64 + 8 = -56"
		and SolveView.in_words(v).starts_with("Signed 8-bit value -56. Binary 1 1 0 0 1 0 0 0,")
		and !SolveView.bit_tape(v).contains(fixed)
		and !SolveView.bit_legend_text([v]).contains("Hatched")
		and SolveView.roc_type(v) == "I8"
		and SolveView.bit_tape([("range_lo", "0"), ("range_hi", "100"), ("value_u64", "9")].concat(v)).contains(fixed)
		and SolveView.bit_legend_text([[("range_lo", "0"), ("range_hi", "100"), ("value_u64", "9")].concat(v)]).contains("Hatched")
}

## The digits of the small drawing stand in the order that it shows.
expect {
	v = [("name", "x"), ("width_bits", "8"), ("value_u64", "200")]
	SolveView.bit_tape(v).split_on("text-anchor=\"middle\" fill=\"var(--ink)\">").drop_first(1).map(|part| part.split_first("<").map_ok(|p| p.before) ?? "") == ["1", "1", "0", "0", "1", "0", "0", "0"]
}
