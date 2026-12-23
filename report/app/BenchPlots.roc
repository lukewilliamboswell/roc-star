import Chart
import ChartFrame
import Decode
import DrawFlame
import Fmt
import Outcome
import Stats

BenchPlots := [].{

	## Values a scale can show: a logarithm has no zero, and a cost per unit
	## needs a size.
	transform : Chart.Scale, F64, F64 -> Try((F64, F64), [Missing])
	transform = |mode, x, y| match mode {
		Linear => Ok((x, y))
		NormalizedPerX => if x > 0 {
			Ok((x, y / x))
		} else {
			Err(Missing)
		}
		Log10 => if x > 0 and y > 0 {
			Ok((x, y))
		} else {
			Err(Missing)
		}
	}

	## The host counts an allocation or a byte, so the figure is what happened
	## and not an estimate. Times and hardware counters are estimates.
	is_exact : Str -> Bool
	is_exact = |metric| !["ns", "cpu_ns", "instructions", "cycles", "ipc", "effective_ghz"].contains(metric)

	## How far a figure may be off, `per` being what it is divided by. An exact
	## count has no such interval: it can only differ between runs.
	uncertainty : Decode.Row, Str, F64 -> Str
	uncertainty = |measure, metric, per| {
		(low, high) = if (BenchPlots.is_exact(metric)) ("min_val", "max_val") else ("ci_low", "ci_high")
		match (Decode.number(measure, low), Decode.number(measure, high)) {
			(Ok(lo), Ok(hi)) => {
				range = "${Fmt.metric_value(lo / per, metric)} to ${Fmt.metric_value(hi / per, metric)}"
				if !BenchPlots.is_exact(metric) {
					"95% CI ${range}"
				} else if hi > lo {
					"${range} across runs"
				} else {
					""
				}
			}
			_ => ""
		}
	}

	## A metric's name inside a sentence. "CPU time" keeps its capitals.
	in_sentence : Str -> Str
	in_sentence = |metric| {
		label = Fmt.metric_label(metric)
		if label.starts_with("CPU") {
			label
		} else {
			Outcome.lower_first(label)
		}
	}

	## Which cases a scale leaves out, and why. A case without a value, a true
	## zero and a case of size zero are three things. `drawn` counts the failed
	## cases too, since each has a cross.
	Gaps : { metric : Str, scale : Chart.Scale, noun : (Str, Str), total : U64, drawn : U64, missing : U64, zero : U64, sizeless : U64, all_zero : Bool }

	gaps : Decode.Slice, Str, Chart.Scale, List(Str) -> BenchPlots.Gaps
	gaps = |data, metric, scale, allowed| {
		cases = BenchPlots.case_rows(data, metric, allowed)
		by_size = Set.from_list(cases.map(|c| c.x)).len() == cases.len()
		start : BenchPlots.Gaps
		start = { metric, scale, noun: if (by_size) ("size", "sizes") else ("case", "cases"), total: cases.len(), drawn: 0, missing: 0, zero: 0, sizeless: 0, all_zero: False }
		counted = cases.fold(
			start,
			|g, c| {
				failed = !Decode.text(c.row, "failed_reason").is_empty()
				cost = Decode.number(c.metric, "median")
				if !failed and cost.is_err() {
					{ ..g, missing: g.missing + 1 }
				} else if BenchPlots.transform(scale, c.x, 1).is_err() {
					{ ..g, sizeless: g.sizeless + 1 }
				} else if !failed and BenchPlots.transform(scale, c.x, cost ?? 0).is_err() {
					{ ..g, zero: g.zero + 1 }
				} else {
					{ ..g, drawn: g.drawn + 1 }
				}
			},
		)
		{ ..counted, all_zero: !cases.is_empty() and cases.all(|c| Decode.text(c.row, "failed_reason").is_empty() and Decode.number(c.metric, "median") == Ok(0)) }
	}

	## What the scale leaves out, in words. Empty when it leaves out nothing.
	left_out : BenchPlots.Gaps -> Str
	left_out = |g| {
		name = BenchPlots.in_sentence(g.metric)
		some = |n| if n == g.total {
			if n == 1 {
				"The only ${g.noun.0}"
			} else {
				"All ${n.to_str()} ${g.noun.1}"
			}
		} else {
			"${n.to_str()} of ${g.total.to_str()} ${g.noun.1}"
		}
		if g.total == 0 {
			return "No case was measured for this view."
		}
		Str.join_with(
			[
				if g.zero == 0 {
					""
				} else {
					"${some(g.zero)} recorded zero ${name}, and a log scale has no place for zero."
				},
				if g.sizeless == 0 {
					""
				} else {
					"${some(g.sizeless)} had a size of zero, which this scale cannot show."
				},
				if g.missing == 0 {
					""
				} else {
					"${some(g.missing)} ${if (g.missing == 1) "has" else "have"} no recorded value for ${name}."
				},
				if BenchPlots.linear_shows_more(g) {
					"Use Linear to see the values."
				} else {
					""
				},
			].drop_if(Str.is_empty),
			" ",
		)
	}

	linear_shows_more : BenchPlots.Gaps -> Bool
	linear_shows_more = |g| g.zero + g.sizeless > 0

	## How to read the chart. Nothing can be selected in an empty one.
	guide : BenchPlots.Gaps -> Str
	guide = |g| {
		how = if g.drawn == 0 {
			""
		} else if g.all_zero {
			if g.total == 1 {
				"The only ${g.noun.0} recorded zero ${BenchPlots.in_sentence(g.metric)}."
			} else {
				"All ${g.total.to_str()} ${g.noun.1} recorded zero ${BenchPlots.in_sentence(g.metric)}."
			}
		} else {
			match g.scale {
				NormalizedPerX => "A flat line means the cost grows in proportion to the size."
				Log10 => "On this scale a power of the size is a straight line, and the dotted lines show common ones."
				Linear => ""
			}
		}
		Str.join_with([how, if (g.drawn == 0) "" else "Select a point to choose that case."].drop_if(Str.is_empty), " ")
	}

	## A repeated measurement of a case has the same label, so say which
	## repeat it is.
	case_label : Decode.Row -> Str
	case_label = |r| {
		label = Decode.text(r, "label")
		if BenchPlots.is_repeat(r) {
			"${label} · repeat ${Decode.text(r, "probe_seq")}"
		} else {
			label
		}
	}

	is_repeat : Decode.Row -> Bool
	is_repeat = |r| Decode.uint(r, "probe_seq") > 0

	log : F64 -> F64
	log = |value| Stats.ln(value) / Stats.ln(10)

	Case : { row : Decode.Row, metric : Decode.Row, x : F64, seeds : List({ seed : Str, median : F64 }) }

	case_rows : Decode.Slice, Str, List(Str) -> List(BenchPlots.Case)
	case_rows = |data, metric, allowed| {
		measures = Dict.from_list(Decode.rows(data, "metrics").keep_if(|r| Decode.text(r, "metric") == metric).map(|r| (Decode.text(r, "case_id"), r)))
		Decode.rows(data, "cases").fold(
			[],
			|cases, row| {
				id = Decode.text(row, "case_id")
				x = Decode.number(row, "x_value") ?? (Decode.number(row, "size_value") ?? 0)
				if !allowed.is_empty() and !allowed.contains(id) {
					cases
				} else {
					cases.append({ row, metric: measures.get(id) ?? [], x, seeds: BenchPlots.seed_values(Decode.text(row, "seed_spread_json"), metric) })
				}
			},
		).sort_with(|a, b| number_order(a.x, b.x))
	}

	seed_values : Str, Str -> List({ seed : Str, median : F64 })
	seed_values = |json, metric| {
		decoded = Decode.slice(
			"{\"instances\":${
				if json.is_empty() {
					"[]"
				} else {
					json
				}
			}}",
		) ?? []
		Decode.rows(decoded, "instances").fold(
			[],
			|seeds, inst| {
				stored = Decode.slice("{\"metrics\":[${Decode.text(inst, "metrics")}]}") ?? []
				metric_json = Decode.text(Decode.first(stored, "metrics"), metric)
				wrapped = Decode.slice("{\"m\":[${metric_json}]}") ?? []
				match Decode.number(Decode.first(wrapped, "m"), "median") {
					Ok(median) => if Decode.text(inst, "failed").is_empty() {
						seeds.append({ seed: Decode.text(inst, "seed"), median })
					} else {
						seeds
					}
					Err(_) => seeds
				}
			},
		)
	}

	growth_for : Decode.Slice, Str -> Decode.Row
	growth_for = |data, metric| Decode.rows(data, "growth").find_first(|r| Decode.text(r, "metric") == metric) ?? []

	## How one fitted cost did against the declared limit. A limit is on the
	## headline cost alone; older recordings repeat it on every cost. Unless
	## the recording says it was judged, it was not.
	verdict : Decode.Slice, Decode.Row -> [NoLimit, Within(Str), Exceeds(Str), NotJudged(Str)]
	verdict = |data, fit| {
		limit = Decode.text(fit, "max_growth_declared")
		headline = Decode.text(Decode.first(data, "run_meta"), "headline_metric")
		if limit.is_empty() or (!headline.is_empty() and Decode.text(fit, "metric") != headline) {
			NoLimit
		} else if Decode.text(fit, "max_growth_judged") != "1" {
			NotJudged(limit)
		} else {
			match Decode.text(fit, "max_growth_over") {
				"1" => Exceeds(limit)
				"0" => Within(limit)
				_ => NotJudged(limit)
			}
		}
	}

	## A case that was stopped from outside did not fail. The words are those of
	## the bench command, as in the host's own reason for the target.
	not_judged : Str -> Bool
	not_judged = |reason| ["timed out after ", "interrupted ", "not run: ", "stopped from outside: ", "ended without an answer: "].any(|start| reason.starts_with(start)) or reason.contains(" instances were not judged: ")

	expect BenchPlots.not_judged("timed out after 5 s (--timeout)") and BenchPlots.not_judged("stopped from outside: measuring (killed)") and !BenchPlots.not_judged("in run: [roc crashed] it timed out after 5 s")

	power : Str -> Try(F64, [Missing])
	power = |name| match name {
		"Constant" | "constant" => Ok(0)
		"Linear" | "linear" => Ok(1)
		"Quadratic" | "quadratic" => Ok(2)
		"Cubic" | "cubic" => Ok(3)
		_ => F64.from_str(name).map_err(|_| Missing)
	}

	ceiling : Str, F64, F64, F64 -> Try(F64, [Missing])
	ceiling = |class, anchor_x, anchor_y, x| {
		if x < anchor_x or anchor_x <= 0 {
			return Err(Missing)
		}
		ratio = match class {
			"Logarithmic" | "logarithmic" | "log" => Ok(Stats.ln(x.max(2)) / Stats.ln(anchor_x.max(2)))
			"NLogN" | "nlogn" | "n log n" => Ok(x * Stats.ln(x.max(2)) / (anchor_x * Stats.ln(anchor_x.max(2))))
			_ => BenchPlots.power(class).map_ok(|p| F64.pow(x / anchor_x, p))
		}?
		Ok(anchor_y * ratio)
	}

	## The fitted cost at a size: a fixed part, and `scale` times the fitted
	## shape. `power` is the exponent of another fit, the one without a named
	## shape, so it goes with `scale` only when no named shape was fitted.
	fitted_cost : Decode.Row, F64 -> Try(F64, [Missing])
	fitted_cost = |fit, x| {
		fixed = (Decode.number(fit, "fixed").map_err(|_| Missing)?).max(0)
		scale = Decode.number(fit, "scale").map_err(|_| Missing)?
		free = || Decode.number(fit, "power").map_ok(|p| F64.pow(x, p)).map_err(|_| Missing)
		grown = if Decode.text(fit, "class").starts_with("n^") {
			free()?
		} else {
			match Decode.text(fit, "shape") {
				"log n" => Stats.ln(x)
				"linear" => x
				"n log n" => x * Stats.ln(x)
				"quadratic" => x * x
				"cubic" => x * x * x
				"constant" | "irregular" | "exponential" => return Err(Missing)
				_ => free()?
			}
		}
		if x > 0 and scale > 0 {
			Ok(fixed + scale * grown)
		} else {
			Err(Missing)
		}
	}

	## The lowest and highest cost at a size that the range of exponents
	## allows, starting from the fitted cost at the smallest fitted size. The
	## fitted cost itself always lies inside. A recording without the parts of
	## the fit starts at the measured cost.
	growth_range : Decode.Row, F64, F64, F64 -> Try({ low : F64, high : F64 }, [Missing])
	growth_range = |fit, anchor_x, anchor_y, x| {
		least = Decode.number(fit, "power_low").map_err(|_| Missing)?
		most = Decode.number(fit, "power_high").map_err(|_| Missing)?
		if x < anchor_x or anchor_x <= 0 or most <= least {
			return Err(Missing)
		}
		match (BenchPlots.fitted_cost(fit, anchor_x), BenchPlots.fitted_cost(fit, x)) {
			(Ok(start), Ok(here)) => {
				fixed = (Decode.number(fit, "fixed") ?? 0).max(0)
				reach = |p| fixed + (start - fixed) * F64.pow(x / anchor_x, p)
				Ok({ low: here.min(reach(least)), high: here.max(reach(most)) })
			}
			_ => Ok({ low: anchor_y * F64.pow(x / anchor_x, least), high: anchor_y * F64.pow(x / anchor_x, most) })
		}
	}

	## The cases the growth estimate was fitted to: not the failed ones, the
	## ones left out of the fit, or repeated measurements.
	fitted : List(BenchPlots.Case) -> List(BenchPlots.Case)
	fitted = |cases| cases.keep_if(|c| Decode.text(c.row, "in_fit") == "1" and !BenchPlots.is_repeat(c.row) and Decode.text(c.row, "failed_reason").is_empty())

	scaling : Decode.Slice, Str, Chart.Scale, List(Str), Str -> Chart.Layout
	scaling = |data, metric, mode, allowed, selected| {
		cases = BenchPlots.case_rows(data, metric, allowed)
		fit = BenchPlots.growth_for(data, metric)
		at = |x, y| tupled(mode, x, y)
		placed = cases.keep_if(|c| !at(c.x, 1).is_empty())
		left = BenchPlots.gaps(data, metric, mode, allowed)
		if left.drawn == 0 {
			return ChartFrame.none(BenchPlots.left_out(left))
		}
		values = placed.fold(
			[],
			|out, c| {
				observed = ["p5", "q1", "median", "q3", "p95"].concat(if (Decode.number(c.metric, "q1").is_ok()) [] else ["ci_low", "ci_high"]).fold(
					[],
					|ps, key| match Decode.number(c.metric, key) {
						Ok(n) => ps.concat(at(c.x, n))
						Err(_) => ps
					},
				)
				out.concat(observed).concat(c.seeds.fold([], |ps, seed| ps.concat(at(c.x, seed.median))))
			},
		).map(|(_, y)| y)
		high = if values.is_empty() {
			1
		} else {
			Stats.max(values)
		}

		used = BenchPlots.fitted(placed)
		anchor = used.find_first(|r| r.x > 0 and Decode.text(r.row, "at_floor") != "1" and (Decode.number(r.metric, "median") ?? 0) > 0).map_ok(|r| (r.x, Decode.number(r.metric, "median") ?? 0))
		curve = |cost| placed.fold(
			[],
			|ps, c| match cost(c.x) {
				Ok(y) => ps.concat(at(c.x, y))
				Err(_) => ps
			},
		)
		declared = match BenchPlots.verdict(data, fit) {
			NoLimit => ""
			Within(name) | Exceeds(name) | NotJudged(name) => name
		}
		# The area under a limit says that the cost may be there. A limit that was
		# not judged says nothing about the cost, so it is only a line.
		judged = match BenchPlots.verdict(data, fit) {
			NotJudged(_) => False
			_ => True
		}
		limit_color = if (judged) "var(--c2)" else "var(--muted)"
		limit = match anchor {
			Ok((ax, ay)) => curve(|x| BenchPlots.ceiling(declared, ax, ay, x))
			Err(_) => []
		}
		limit_marks = if limit.len() > 1 {
			(first_x, _) = limit.first() ?? (0, 0)
			(last_x, _) = limit.last() ?? (0, 0)
			within = if (judged) [Area(limit.concat([(last_x, 0), (first_x, 0)]), limit_color, 0.1)] else []
			within.append(Poly(limit, ChartFrame.dashed(limit_color, 2)))
		} else {
			[]
		}
		range = match anchor {
			Ok((ax, ay)) => placed.keep_oks(|c| BenchPlots.growth_range(fit, ax, ay, c.x).map_ok(|r| { x: c.x, low: r.low, high: r.high }))
			Err(_) => []
		}
		edge = |side| range.fold([], |ps, r| ps.concat(at(r.x, side(r))))
		band = edge(|r| r.low).concat(edge(|r| r.high).rev())
		guides = match anchor {
			Ok((ax, ay)) if mode == Log10 => [("Linear", "O(n)"), ("NLogN", "O(n log n)"), ("Quadratic", "O(n²)")].drop_if(|(class, _)| class == declared).fold(
				[],
				|out, (class, tag)| {
					ps = curve(|x| BenchPlots.ceiling(class, ax, ay, x))
					match ps.last() {
						Ok((x, y)) if ps.len() > 1 => out.concat([Poly(ps, { color: "var(--muted)", width: 1.2, dash: "2 4" }), Note(x, y, tag, "var(--muted)")])
						_ => out
					}
				},
			)
			_ => []
		}
		cliff = match Decode.number(fit, "step_to") {
			Ok(size) => if at(size, 1).is_empty() {
				[]
			} else {
				[RuleX(size, "Step up", "var(--warnc)")]
			}
			Err(_) => []
		}
		line = used.fold(
			[],
			|ps, c| match Decode.number(c.metric, "median") {
				Ok(y) => ps.concat(at(c.x, y))
				Err(_) => ps
			},
		)
		has_line = line.len() > 1 and Set.from_list(used.map(|c| c.x)).len() == used.len()
		drawn = placed.map(|c| BenchPlots.case_mark(c, metric, mode, at, high))
		signs = drawn.fold([], |out, d| out.concat(d.marks))
		kinds = drawn.fold([], |out, d| out.concat(d.keys))
		present = |key| if kinds.any(|k| k == key.label) {
			[key]
		} else {
			[]
		}
		axis = Decode.text(placed.first().map_ok(|r| r.row) ?? [], "axis_name")
		xs = placed.map(|c| c.x)
		title = "${Fmt.metric_label(metric)}${
			if mode == NormalizedPerX {
				" per unit"
			} else {
				""
			}
		}"
		unit = Fmt.field_unit(metric)
		# Room for the range of the growth, but the cases keep half of the height.
		most = values.fold(0, |top, v| if (v > top) v else top)
		band_room = band.map(|(_, y)| if (y > most * 2) most * 2 else y)
		summary = match (line.first(), line.last()) {
			(Ok((x0, y0)), Ok((x1, y1))) if line.len() > 1 => "${title} goes from ${Fmt.unit(y0, unit)} at ${BenchPlots.plain_size(x0)} to ${Fmt.unit(y1, unit)} at ${BenchPlots.plain_size(x1)}."
			_ => "${Fmt.plural(left.drawn, "case", "cases")}."
		}
		against = match BenchPlots.verdict(data, fit) {
			_ if limit_marks.is_empty() => ""
			NoLimit => ""
			Within(name) => " The cost stays within the declared ${name} limit."
			Exceeds(name) => " The cost is over the declared ${name} limit."
			NotJudged(name) => " The ${name} line is only a reference: the limit was not evaluated."
		}
		{
			..ChartFrame.blank,
			about: "${summary}${against}${
				if left.drawn == left.total {
					""
				} else {
					" ${BenchPlots.left_out(left)}"
				}
			}",
			height: 260,
			x: { ..ChartFrame.axis(
				if axis.is_empty() {
					"Size"
				} else {
					axis
				},
				"",
				xs,
			), log: mode != Linear, whole: Chart.is_whole(xs), ticks: BenchPlots.size_ticks(xs) },
			# A cost starts at zero, so a small wobble does not look like growth.
			y: { ..ChartFrame.axis(
				title,
				unit,
				values.concat(band_room).concat(
					if mode == Log10 {
						[]
					} else {
						[0]
					},
				),
			), log: mode == Log10 },
			marks: (
				if band.len() >= 4 {
					[Area(band, "var(--c0)", 0.15)]
				} else {
					[]
				}
			).concat(limit_marks).concat(guides).concat(cliff).concat(
				if has_line {
					[Poly(line, ChartFrame.line("var(--c0)", 2))]
				} else {
					[]
				},
			).concat(signs),
			hits: drawn.fold([], |out, d| out.concat(d.hits)),
			selected,
			keys: (
				if has_line {
					[{ label: BenchPlots.line_words(fit), symbol: Line, color: "var(--c0)" }]
				} else {
					[]
				}
			)
				.concat(present({ label: "Case", symbol: Dot, color: "var(--c0)" }))
				.concat(present({ label: "Repeated measurement, not in the fit", symbol: Square, color: "var(--c2)" }))
				.concat(present({ label: "Left out of the fit", symbol: Diamond, color: "var(--c1)" }))
				.concat(present({ label: "Below the measurement floor", symbol: Hollow, color: "var(--c0)" }))
				.concat(present({ label: "Failed", symbol: Cross, color: "var(--bad)" }))
				.concat(present({ label: "Not judged", symbol: Cross, color: "var(--warnc)" }))
				.concat(present({ label: "Middle 50% (thick) and 5% to 95% (thin)", symbol: Range, color: "var(--c0)" }))
				.concat(present({ label: "95% interval of the CPU time", symbol: Range, color: "var(--c0)" }))
				.concat(present({ label: "Drift or two cost groups", symbol: Ring, color: "var(--warnc)" }))
				.concat(present({ label: "One seed's median", symbol: Speck, color: "var(--c1)" }))
				.concat(
					if band.len() >= 4 {
						[{ label: "Growth that fits about as well, from the smallest size", symbol: Band, color: "var(--c0)" }]
					} else {
						[]
					},
				)
				.concat(
					if limit_marks.is_empty() {
						[]
					} else {
						[
							{
								label: if (judged) "Declared limit: ${declared}" else "${declared} reference · not evaluated",
								symbol: Dashed,
								color: limit_color,
							},
						]
					},
				),
		}
	}

	## A size as the names of the cases give it: "size 4096".
	plain_size : F64 -> Str
	plain_size = |x| match x.round_to_i64_try() {
		Ok(whole) if whole.to_f64() == x => whole.to_str()
		_ => Fmt.unit(x, "")
	}

	## The measured sizes themselves, so a point can be read off the axis.
	size_ticks : List(F64) -> ChartFrame.Ticks
	size_ticks = |xs| At(Set.from_list(xs).to_list().sort_with(|a, b| if (a < b) Before else if (a > b) After else Same).map(|x| (x, BenchPlots.plain_size(x))))

	## The line joins what was measured, and is no fitted curve. How it grows is what the fit found, and
	## is said only when the fit settled it.
	line_words : Decode.Row -> Str
	line_words = |fit| {
		class = Decode.text(fit, "class")
		if class.is_empty() or class == "unsettled" {
			"Case medians"
		} else {
			"Case medians, growth fitted as ${class}"
		}
	}

	case_mark : BenchPlots.Case, Str, Chart.Scale, (F64, F64 -> List((F64, F64))), F64 -> { marks : List(ChartFrame.Mark), hits : List(ChartFrame.Hit), keys : List(Str) }
	case_mark = |c, metric, mode, at, high| {
		id = Decode.text(c.row, "case_id")
		name = BenchPlots.case_label(c.row)
		failed = Decode.text(c.row, "failed_reason")
		measured = Decode.number(c.metric, "median")
		if !failed.is_empty() {
			# A failed case has no cost: its cross stands at the top of the plot.
			(word, color, key) = if (BenchPlots.not_judged(failed)) ("not judged", "var(--warnc)", "Not judged") else ("failed", "var(--bad)", "Failed")
			return { marks: [Sign(c.x, high, Cross, color)], hits: [{ id, label: "${name} · ${word}: ${failed}", x: c.x, y: high, reach: Near }], keys: [key] }
		}
		match measured {
			Err(_) => { marks: [], hits: [], keys: [] }
			Ok(cost) => match at(c.x, cost).first() {
				Err(_) => { marks: [], hits: [], keys: [] }
				Ok((x, y)) => {
					spread = |low, high_, width| match (Decode.number(c.metric, low), Decode.number(c.metric, high_)) {
						(Ok(lo), Ok(hi)) => {
							ends = at(c.x, lo).concat(at(c.x, hi))
							if hi > lo and ends.len() == 2 {
								[Poly(ends, ChartFrame.line("var(--c0)", width))]
							} else {
								[]
							}
						}
						_ => []
					}
					quartiles = Decode.number(c.metric, "q1").is_ok()
					# CPU time has one value a round, so its error is all that is known.
					spreads = if quartiles {
						spread("p5", "p95", 1.5).concat(spread("q1", "q3", 5))
					} else if BenchPlots.is_exact(metric) {
						[]
					} else {
						spread("ci_low", "ci_high", 1.5)
					}
					unsteady = Decode.text(c.metric, "bimodal") == "1" or (Decode.number(c.metric, "drift_score") ?? 0).abs() > 0.05
					(kind, shape, color) = if BenchPlots.is_repeat(c.row) {
						("Repeated measurement, not in the fit", Square, "var(--c2)")
					} else if Decode.text(c.row, "at_floor") == "1" {
						("Below the measurement floor", Hollow, "var(--c0)")
					} else if Decode.text(c.row, "in_fit") != "1" {
						("Left out of the fit", Diamond, "var(--c1)")
					} else {
						("Case", Dot, "var(--c0)")
					}
					# The interval is in the unit of the axis.
					per_unit = mode == NormalizedPerX and c.x > 0
					within = BenchPlots.uncertainty(c.metric, metric, if (per_unit) c.x else 1)
					ci = if per_unit and !within.is_empty() {
						"${within} per unit"
					} else {
						within
					}
					faults = Decode.uint(c.row, "minor_page_faults")
					label = Str.join_with(
						[
							name,
							"${Fmt.metric_label(metric)} ${Fmt.metric_value(cost, metric)} per case",
							if c.x > 0 {
								"${Fmt.metric_value(cost / c.x, metric)} per unit"
							} else {
								""
							},
							ci,
							Fmt.plural(Decode.uint(c.row, "runs"), "run", "runs"),
							if faults == 0 {
								""
							} else {
								Fmt.plural(faults, "minor fault", "minor faults")
							},
							if kind == "Case" {
								""
							} else {
								kind
							},
						].drop_if(Str.is_empty),
						" · ",
					)
					seeds = c.seeds.fold(
						[],
						|out, seed| out.concat(
							at(c.x, seed.median).map(
								|(sx, sy)| {
									mark: Sign(sx, sy, Speck, "var(--c1)"),
									hit: { id: "", label: "${name} · seed ${seed.seed} · ${Fmt.metric_label(metric)} ${Fmt.metric_value(seed.median, metric)}", x: sx, y: sy, reach: Near },
								},
							),
						),
					)
					{
						marks: spreads.concat(
							if unsteady {
								[Sign(x, y, Ring, "var(--warnc)")]
							} else {
								[]
							},
						).append(Sign(x, y, shape, color)).concat(seeds.map(|v| v.mark)),
						hits: [{ id, label, x, y, reach: Near }].concat(seeds.map(|v| v.hit)),
						keys: [kind].concat(
							if spreads.is_empty() {
								[]
							} else if quartiles {
								["Middle 50% (thick) and 5% to 95% (thin)"]
							} else {
								["95% interval of the CPU time"]
							},
						).concat(
							if unsteady {
								["Drift or two cost groups"]
							} else {
								[]
							},
						).concat(
							if seeds.is_empty() {
								[]
							} else {
								["One seed's median"]
							},
						),
					}
				}
			}
		}
	}

	param_axes : List(Decode.Row) -> List(Str)
	param_axes = |rows| {
		by_name = rows.fold(
			Dict.empty(),
			|axes, row| {
				key = Decode.text(row, "param_name")
				value = Decode.text(row, "param_value")
				axes.insert(key, (axes.get(key) ?? Set.empty()).insert(value))
			},
		)
		by_name.to_list().keep_if(|(_, values)| values.len() > 1).map(|(key, _)| key)
	}

	cases_for : List(Decode.Row), (Str, Str) -> List(Str)
	cases_for = |params, (axis, value)| params.keep_if(|r| Decode.text(r, "param_name") == axis and Decode.text(r, "param_value") == value).map(|r| Decode.text(r, "case_id"))

	grid : Decode.Slice, Str, Str, Str, Str -> Chart.Layout
	grid = |data, x_name, y_name, metric, selected| {
		params = Decode.rows(data, "params")
		xs = param_vals(params, x_name)
		ys = param_vals(params, y_name)
		if x_name == y_name or xs.is_empty() or ys.is_empty() {
			return ChartFrame.none("Choose two varying parameters to compare.")
		}
		case_params = params.fold(
			Dict.empty(),
			|by_case, row| {
				id = Decode.text(row, "case_id")
				name = Decode.text(row, "param_name")
				by_case.insert(id, (by_case.get(id) ?? []).append((name, Decode.text(row, "param_value"))))
			},
		)
		cells = BenchPlots.case_rows(data, metric, []).fold(
			Dict.empty(),
			|items, c| {
				id = Decode.text(c.row, "case_id")
				p = case_params.get(id) ?? []
				k = (Decode.text(p, x_name), Decode.text(p, y_name))
				rate = match Decode.number(c.metric, "median") {
					Ok(_) if c.x <= 0 => Err(NoSize)
					Ok(whole) => Ok(whole / c.x)
					Err(_) => Err(NotRecorded)
				}
				current = items.get(k) ?? []
				if !xs.contains(k.0) or !ys.contains(k.1) {
					items
				} else {
					items.insert(k, current.append({ c, rate, id }))
				}
			},
		)
		fills = cells.to_list().fold([], |values, (_, entries)| values.concat(entries.map(|e| e.rate ?? 0).keep_if(|rate| rate > 0).map(log)))
		lo = Stats.min(fills)
		hi = Stats.max(fills)
		x_vals = xs.take_first(20)
		y_vals = ys.take_first(20)
		boxes = y_vals.map_with_index(
			|yv, yi| x_vals.map_with_index(
				|xv, xi| {
					options = cells.get((xv, yv)) ?? []
					entry = options.find_first(|candidate| candidate.id == selected) ?? (options.first() ?? { c: { row: [], metric: [], x: 0, seeds: [] }, rate: Err(NotRecorded), id: "" })
					rate = entry.rate ?? 0
					failed = Decode.text(entry.c.row, "failed_reason")
					level = if rate <= 0 {
						4
					} else if hi > lo {
						8 + 37 * (log(rate) - lo) / (hi - lo)
					} else {
						25
					}
					ended = if (BenchPlots.not_judged(failed)) "not judged" else "failed"
					value = if !failed.is_empty() {
						ended
					} else {
						match entry.rate {
							Ok(known) => Fmt.unit(known, Fmt.field_unit(metric))
							Err(_) => "—"
						}
					}
					(cx, cy) = (xi.to_f64(), 0 - yi.to_f64())
					place = { x0: cx - 0.5, x1: cx + 0.5, y0: cy + 0.5, y1: cy - 0.5 }
					notes = [
						if entry.id.is_empty() {
							"not measured"
						} else if !failed.is_empty() {
							"${ended}: ${failed}"
						} else {
							match entry.rate {
								Ok(_) => "${Fmt.metric_label(metric)} per unit ${value}"
								Err(NoSize) => "size zero, so there is no cost per unit"
								Err(NotRecorded) => "${Fmt.metric_label(metric)} not recorded"
							}
						},
						if Decode.text(entry.c.metric, "bimodal") == "1" {
							"two cost groups"
						} else {
							""
						},
						if options.len() > 1 {
							"${options.len().to_str()} cases share this cell"
						} else {
							""
						},
					]
					{
						mark: Cell(
							place,
							{
								text: value,
								fill: DrawFlame.tint(
									if failed.is_empty() {
										"var(--c0)"
									} else {
										"var(--bad)"
									},
									level,
								),
								ink: "var(--ink)",
								strong: !entry.id.is_empty() and entry.id == selected,
							},
						),
						hit: { id: entry.id, label: Str.join_with(["${x_name} ${xv}", "${y_name} ${yv}"].concat(notes).drop_if(Str.is_empty), " · "), x: cx, y: cy, reach: Within(place) },
					}
				},
			),
		).fold([], |out, row| out.concat(row))
		cropped = if xs.len() > 20 or ys.len() > 20 {
			" Only the first 20 values of each parameter are drawn."
		} else {
			""
		}
		{
			..ChartFrame.blank,
			about: "${Fmt.metric_label(metric)} per unit for ${xs.len().to_str()} by ${ys.len().to_str()} parameter values.${cropped}",
			height: 30 * y_vals.len(),
			room: AtLeast(64 * x_vals.len() + 60),
			x: ChartFrame.across(x_name, x_vals),
			y: ChartFrame.down(y_name, y_vals),
			marks: boxes.map(|b| b.mark),
			hits: boxes.map(|b| b.hit),
			keys: [
				{ label: "Lower cost per unit", symbol: Fill, color: DrawFlame.tint("var(--c0)", 8) },
				{ label: "Higher cost per unit", symbol: Fill, color: DrawFlame.tint("var(--c0)", 45) },
			],
		}
	}

	## The cases that have a profile of this series. Recording the stacks can
	## reach a limit, and then a case has its costs and no profile. A function
	## without a share there was not measured; it did not cost nothing.
	profiled : Decode.Slice, Str -> Set(Str)
	profiled = |data, series| Set.from_list(Decode.rows(data, "function_cases").keep_if(|r| Decode.text(r, "series") == series).map(|r| Decode.text(r, "case_id")))

	## The labels of the cases that ran and lack that profile, when others
	## have one.
	unprofiled : Decode.Slice, Str -> List(Str)
	unprofiled = |data, series| {
		seen = BenchPlots.profiled(data, series)
		if seen.is_empty() {
			[]
		} else {
			Decode.rows(data, "cases").keep_if(|r| !BenchPlots.is_repeat(r) and Decode.text(r, "failed_reason").is_empty() and !seen.contains(Decode.text(r, "case_id"))).map(|r| Decode.text(r, "label"))
		}
	}

	function_rows : Decode.Slice, Str -> List(Decode.Row)
	function_rows = |data, series| {
		known = Decode.rows(data, "functions").keep_if(|r| Decode.text(r, "series") == series)
		estimates = Dict.from_list(known.map(|r| (Decode.text(r, "frame_id"), r)))
		frames = Decode.rows(data, "frames")
		cases = Decode.rows(data, "cases").keep_if(|r| Decode.uint(r, "probe_seq") == 0)
		biggest = cases.fold(
			[],
			|best, r| if best.is_empty() or case_size(r) > case_size(best) {
				r
			} else {
				best
			},
		)
		has_profile = BenchPlots.profiled(data, series)
		complete = has_profile.is_empty() or has_profile.contains(Decode.text(biggest, "case_id"))
		big_id = if complete {
			Decode.text(biggest, "case_id")
		} else {
			""
		}
		measured = Decode.rows(data, "function_cases").keep_if(|r| Decode.text(r, "series") == series)
		shares = Dict.from_list(measured.keep_if(|r| Decode.text(r, "case_id") == big_id).map(|r| (Decode.text(r, "frame_id"), Decode.text(r, "share"))))
		measured_ids = Set.from_list(measured.map(|r| Decode.text(r, "frame_id")))
		other = frames.keep_if(
			|r| {
				id = Decode.text(r, "frame_id")
				measured_ids.contains(id) and !estimates.contains(id)
			},
		).map(
			|r| r.append((
				"share_largest",
				shares.get(Decode.text(r, "frame_id")) ?? if complete {
					"0"
				} else {
					""
				},
			)).append(("series", series)),
		)
		# Without a profile of the largest case nobody knows a share there.
		stated = if complete {
			known
		} else {
			known.map(
				|r| r.map(
					|(key, value)| if key == "share_largest" {
						(key, "")
					} else {
						(key, value)
					},
				),
			)
		}
		stated.concat(other).sort_with(|a, b| number_order(Decode.number(b, "share_largest") ?? 0, Decode.number(a, "share_largest") ?? 0))
	}

	## Each function's inclusive share at every size. One size alone is drawn
	## as bars.
	contribution : Decode.Slice, Str, Str, Str, List(Str) -> Chart.Layout
	contribution = |data, series, active, focus, allowed| {
		every = BenchPlots.function_rows(data, series)
		fns = every.take_first(6)
		has_profile = BenchPlots.profiled(data, series)
		cases = Decode.rows(data, "cases").keep_if(|r| !BenchPlots.is_repeat(r) and has_profile.contains(Decode.text(r, "case_id")) and (allowed.is_empty() or allowed.contains(Decode.text(r, "case_id")))).sort_with(|a, b| number_order(case_size(a), case_size(b)))
		by_trace = Dict.from_list(Decode.rows(data, "function_cases").keep_if(|r| Decode.text(r, "series") == series).map(|r| ((Decode.text(r, "case_id"), Decode.text(r, "frame_id")), Decode.number(r, "share") ?? 0)))
		if fns.is_empty() or cases.is_empty() or by_trace.len() == 0 {
			return ChartFrame.none("No function shares by case were recorded for this series.")
		}
		about = "Inclusive share of ${
			if every.len() > fns.len() {
				"the ${fns.len().to_str()} largest of ${Fmt.plural(every.len(), "function", "functions")}"
			} else {
				Fmt.plural(fns.len(), "function", "functions")
			}
		}."
		percent = ChartFrame.axis("Inclusive share", "%", [0, 100])
		traces = fns.map_with_index(
			|r, rank| {
				id = Decode.text(r, "frame_id")
				chosen = focus == id or focus == DrawFlame.frame_key(r)
				color = Chart.color(rank)
				{
					rank,
					id,
					name: Fmt.pretty_fn(Decode.text(r, "name")),
					chosen,
					color: if focus.is_empty() or chosen {
						color
					} else {
						DrawFlame.tint(color, 40)
					},
					width: if chosen {
						3.2
					} else {
						2
					},
				}
			},
		)
		# Focus on a function that is not drawn dims nothing.
		shown = if traces.any(|t| t.chosen) {
			traces
		} else {
			traces.map(|t| { ..t, color: Chart.color(t.rank) })
		}
		share_of = |case_, id| 100 * (by_trace.get((Decode.text(case_, "case_id"), id)) ?? 0).max(0).min(1)
		focus_id = shown.find_first(|t| t.chosen).map_ok(|t| t.id) ?? ""
		if cases.len() == 1 {
			only = cases.first() ?? []
			rows = shown.map(|t| { t, y: 0 - t.rank.to_f64(), share: share_of(only, t.id) })
			return {
				..ChartFrame.blank,
				about,
				height: 30 * rows.len(),
				x: { ..percent, pad: False },
				y: ChartFrame.down("", rows.map(|r| r.t.name)),
				marks: rows.map(
					|r| Reach({
						y: r.y,
						from: 0,
						to: r.share,
						color: if r.t.chosen or focus_id.is_empty() {
							"var(--c0)"
						} else {
							DrawFlame.tint("var(--c0)", 40)
						},
					}),
				).concat(rows.map(|r| Note(r.share, r.y - 0.3, "${Fmt.fixed(r.share, 1)}%", "var(--ink)"))),
				hits: rows.map(|r| { id: "${r.t.id}|${Decode.text(only, "case_id")}", label: "${Decode.text(only, "label")} · ${r.t.name} · ${Fmt.fixed(r.share, 1)}% inclusive", x: r.share, y: r.y, reach: Within({ x0: 0, x1: 100, y0: r.y + 0.5, y1: r.y - 0.5 }) }),
			}
		}
		lines = shown.map(
			|t| {
				points = cases.map_with_index(|c, i| { x: i.to_f64(), y: share_of(c, t.id), c })
				{
					line: Poly(points.map(|p| (p.x, p.y)), ChartFrame.line(t.color, t.width)),
					dots: points.map(|p| Sign(p.x, p.y, Chart.symbol(t.rank), t.color)),
					hits: points.map(|p| { id: "${t.id}|${Decode.text(p.c, "case_id")}", label: "${Decode.text(p.c, "label")} · ${t.name} · ${Fmt.fixed(p.y, 1)}% inclusive", x: p.x, y: p.y, reach: Near }),
				}
			},
		)
		cursor = cases.find_first_index(|r| Decode.text(r, "case_id") == active).map_ok(|i| [RuleX(i.to_f64(), "", "var(--muted)")]) ?? []
		{
			..ChartFrame.blank,
			about,
			height: 220,
			x: ChartFrame.across("Case", cases.map(|c| Decode.text(c, "label"))),
			y: percent,
			marks: cursor.concat(lines.map(|l| l.line)).concat(lines.fold([], |out, l| out.concat(l.dots))),
			hits: lines.fold([], |out, l| out.concat(l.hits)),
			selected: if focus_id.is_empty() {
				""
			} else {
				"${focus_id}|${active}"
			},
			keys: shown.map(|t| { label: t.name, symbol: Chart.symbol(t.rank), color: t.color }),
		}
	}
}

case_size : Decode.Row -> F64
case_size = |r| Decode.number(r, "x_value") ?? (Decode.number(r, "size_value") ?? 0)

number_order : F64, F64 -> [Before, Same, After]
number_order = |a, b| if a < b {
	Before
} else if a > b {
	After
} else {
	Same
}

param_vals : List(Decode.Row), Str -> List(Str)
param_vals = |params, name| params.fold(
	[],
	|values, r| {
		v = Decode.text(r, "param_value")
		if Decode.text(r, "param_name") != name or values.contains(v) {
			values
		} else {
			values.append(v)
		}
	},
).sort_with(|a, b| number_order(F64.from_str(a) ?? 0, F64.from_str(b) ?? 0))

tupled : Chart.Scale, F64, F64 -> List((F64, F64))
tupled = |mode, x, y| match BenchPlots.transform(mode, x, y) {
	Ok(p) => [p]
	Err(_) => []
}

## The range of the growth holds the fitted cost at every size, whichever shape
## was fitted, and starts on it.
expect {
	sizes = [2048.0, 4096, 8192, 16384, 32768, 65536]
	fit = |shape, class, fixed, scale, power, low, high| [("shape", shape), ("class", class), ("fixed", fixed), ("scale", scale), ("power", power), ("power_low", low), ("power_high", high)]
	[
		# "count marks" as it was recorded: its medians are near 2.3 ns per unit.
		fit("linear", "linear", "0", "2.296543712495424", "1.01", "1.0", "1.03"),
		fit("linear", "between linear and n log n", "900", "2.3", "1.06", "1.02", "1.11"),
		fit("n log n", "n log n", "0", "3.1", "1.11", "1.07", "1.15"),
		fit("quadratic", "quadratic", "50000", "0.4", "2.02", "1.9", "2.1"),
		fit("quadratic", "n^2.04 (quadratic)", "10", "0.4", "2.04", "2.0", "2.09"),
		fit("super-linear", "n^1.42 (super-linear)", "10", "7", "1.42", "1.38", "1.45"),
		fit("log n", "log n", "10", "7", "0.11", "0.08", "0.14"),
	].all(
		|row| sizes.all(
			|x| match (BenchPlots.fitted_cost(row, x), BenchPlots.growth_range(row, 2048, 1, x)) {
				(Ok(cost), Ok(r)) => r.low <= cost and cost <= r.high and (x > 2048 or r.high - r.low < cost * 0.000001)
				_ => False
			},
		),
	)
}

## A case without a profile is left out of the shares, never drawn as zero.
expect {
	data = [
		("cases", [sized("1", "10", "0", "1"), sized("2", "20", "0", "1"), sized("3", "40", "0", "1")]),
		("frames", [[("frame_id", "7"), ("name", "work")]]),
		("functions", [[("frame_id", "7"), ("name", "work"), ("series", "cpu"), ("share_largest", "0")]]),
		("function_cases", [[("case_id", "1"), ("frame_id", "7"), ("series", "cpu"), ("share", "0.5")], [("case_id", "2"), ("frame_id", "7"), ("series", "cpu"), ("share", "0.6")]]),
	]
	frame = BenchPlots.contribution(data, "cpu", "", "", [])
	BenchPlots.unprofiled(data, "cpu") == ["size 40"]
		and frame.hits.len() == 2 and !frame.hits.any(|h| h.y == 0)
		and BenchPlots.function_rows(data, "cpu").map(|r| Decode.text(r, "share_largest")) == [""]
}

## The scale of a named shape does not go with the exponent of the free fit.
expect {
	row = [("shape", "linear"), ("class", "linear"), ("fixed", "0"), ("scale", "2.296543712495424"), ("power", "1.01"), ("power_low", "1.0"), ("power_high", "1.03")]
	match BenchPlots.growth_range(row, 2048, 4700, 2048) {
		Ok(r) => (r.low / 2048 - 2.2965).abs() < 0.001 and (r.high / 2048 - 2.2965).abs() < 0.001
		Err(_) => False
	}
}

expect BenchPlots.transform(NormalizedPerX, 100, 300) == Ok((100, 3))
expect BenchPlots.transform(Log10, 0, 96) == Err(Missing)
expect BenchPlots.ceiling("Quadratic", 16, 5, 32) == Ok(20)
expect BenchPlots.seed_values("[{\"seed\":33,\"failed\":null,\"metrics\":{\"ns\":{\"median\":123}}}]", "ns") == [{ seed: "33", median: 123 }]

sized : Str, Str, Str, Str -> Decode.Row
sized = |id, x, probe, in_fit| [("case_id", id), ("label", "size ${x}"), ("x_value", x), ("probe_seq", probe), ("in_fit", in_fit)]

cost : Str, Str -> Decode.Row
cost = |id, median| [("case_id", id), ("metric", "ns"), ("median", median)]

repeated : Decode.Slice
repeated = [
	("cases", [sized("1", "10", "0", "1"), sized("2", "10", "1", "1"), sized("3", "20", "0", "1"), sized("4", "40", "0", "0")]),
	("metrics", [cost("1", "100"), cost("2", "180"), cost("3", "200"), cost("4", "900")]),
]

## The fit line runs through the fitted cases alone. A repeat is labelled
## and has its own symbol and legend entry.
expect {
	frame = BenchPlots.scaling(repeated, "ns", Linear, [], "")
	line = frame.marks.fold(
		[],
		|found, m| match m {
			Poly(ps, _) => ps
			_ => found
		},
	)
	line == [(10, 100), (20, 200)] and frame.hits.any(|h| h.label.starts_with("size 10 · repeat 1")) and frame.keys.map(|k| k.symbol) == [Line, Dot, Square, Diamond]
}

## The axis is marked at the measured sizes, with a grid line each where there
## is room, and the text gives a size as it was. The legend says how the line
## grows once the fit has settled it.
expect {
	page = |class| [
		("cases", [sized("1", "1024", "0", "1"), sized("2", "1100", "0", "1"), sized("3", "4096", "0", "1")]),
		("metrics", [cost("1", "100"), cost("2", "110"), cost("3", "1600")]),
		("growth", [[("metric", "ns"), ("class", class)]]),
	]
	frame = BenchPlots.scaling(page("quadratic"), "ns", Linear, [], "")
	svg = ChartFrame.draw(frame, "", 600).svg
	legend = |class| BenchPlots.scaling(page(class), "ns", Linear, [], "").keys.first().map_ok(|k| k.label)
	svg.contains(">1024<") and svg.contains(">4096<") and !svg.contains(">1100<") and svg.split_on("class=\"grid\"").len() > ChartFrame.lay_axis(frame.y, 6).ticks.len() + 2
		and frame.about.starts_with("Wall time goes from 100 ns at 1024 to 1.6 µs at 4096.")
		and legend("quadratic") == Ok("Case medians, growth fitted as quadratic")
		and legend("unsettled") == Ok("Case medians") and legend("") == Ok("Case medians")
}

## The declared limit is not drawn a second time as a guide.
expect {
	limited = repeated.append(("growth", [[("metric", "ns"), ("max_growth_declared", "NLogN")]]))
	notes = BenchPlots.scaling(limited, "ns", Log10, [], "").marks.fold(
		[],
		|out, m| match m {
			Note(_, _, text, _) => out.append(text)
			_ => out
		},
	)
	notes == ["O(n)", "O(n²)"]
}

## Only a limit that was judged is drawn as an area that the cost may fill.
expect {
	drawn = |judged_| {
		frame = BenchPlots.scaling(repeated.append(("growth", [[("metric", "ns"), ("max_growth_declared", "Linear"), ("max_growth_judged", judged_), ("max_growth_over", "0")]])), "ns", Linear, [], "")
		areas = frame.marks.keep_if(
			|m| match m {
				Area(_, _, _) => True
				_ => False
			},
		)
		(areas.len(), frame.keys.last().map_ok(|k| k.label) ?? "")
	}
	drawn("1") == (1, "Declared limit: Linear") and drawn("0") == (0, "Linear reference · not evaluated") and drawn("0") != drawn("1")
}

## A failed case is drawn as the cross that the legend names.
expect {
	failed = [("cases", [sized("1", "10", "0", "1").append(("failed_reason", "timeout"))])]
	frame = BenchPlots.scaling(failed, "ns", Linear, [], "")
	frame.marks == [Sign(10, 1, Cross, "var(--bad)")] and frame.keys == [{ label: "Failed", symbol: Cross, color: "var(--bad)" }]
}

## A missing or unknown answer never reads as within the limit.
expect {
	of = |fields| BenchPlots.verdict([("run_meta", [[("headline_metric", "ns")]])], [("metric", "ns"), ("max_growth_declared", "Linear")].concat(fields))
	of([("max_growth_judged", "1"), ("max_growth_over", "0")]) == Within("Linear") and of([("max_growth_judged", "1"), ("max_growth_over", "1")]) == Exceeds("Linear") and of([("max_growth_judged", "0"), ("max_growth_over", "0")]) == NotJudged("Linear") and of([]) == NotJudged("Linear")
}

## A value that is missing, a true zero and a value that the scale cannot
## show are told apart: in the chart, in its description and in the caption.
expect {
	page = |costs| [
		("cases", costs.map_with_index(|_, i| sized(i.to_str(), (64 * (i + 1)).to_str(), "0", "1"))),
		("metrics", costs.map_with_index(|n, i| [("case_id", i.to_str()), ("metric", "allocs"), ("median", n), ("ci_low", n), ("ci_high", n), ("min_val", n), ("max_val", n)]).drop_if(|r| Decode.text(r, "median").is_empty())),
	]
	at = |costs, scale| {
		frame = BenchPlots.scaling(page(costs), "allocs", scale, [], "")
		g = BenchPlots.gaps(page(costs), "allocs", scale, [])
		{ points: frame.hits.len(), empty: if (frame.marks.is_empty()) frame.empty else "", about: frame.about, labels: Str.join_with(frame.hits.map(|h| h.label), " / "), guide: BenchPlots.guide(g), linear: BenchPlots.linear_shows_more(g) }
	}
	zeros = ["0", "0", "0"]
	on_log = at(zeros, Log10)
	mixed = at(["0", "4", "8"], Log10)
	partial = at(["", "4", "8"], Log10)
	none = at(["", ""], Linear)
	positive = [Linear, NormalizedPerX, Log10].map(|scale| at(["2", "4", "8"], scale))
	on_log.points == 0 and on_log.linear and on_log.guide.is_empty()
		and on_log.empty == "All 3 sizes recorded zero allocation calls, and a log scale has no place for zero. Use Linear to see the values."
		and [Linear, NormalizedPerX].map(|scale| at(zeros, scale)).all(|r| r.points == 3 and !r.linear and r.guide.starts_with("All 3 sizes recorded zero allocation calls.") and !r.guide.contains("flat line") and !r.labels.contains("CI"))
		and mixed.points == 2 and mixed.linear and mixed.about.ends_with("1 of 3 sizes recorded zero allocation calls, and a log scale has no place for zero. Use Linear to see the values.")
		and partial.points == 2 and !partial.linear and partial.about.ends_with("1 of 3 sizes has no recorded value for allocation calls.")
		and none.points == 0 and none.guide.is_empty() and none.empty == "All 2 sizes have no recorded value for allocation calls."
		and positive.all(|r| r.points == 3 and !r.linear and !r.labels.contains("CI") and !r.about.contains(" of 3 sizes"))
}

## An interval belongs to an estimate. An exact count can only differ.
expect {
	row = |lo, hi| [("ci_low", lo), ("ci_high", hi), ("min_val", lo), ("max_val", hi)]
	BenchPlots.uncertainty(row("0", "0"), "allocs", 1).is_empty()
		and BenchPlots.uncertainty(row("3", "5"), "allocs", 1) == "3 to 5 across runs"
		and BenchPlots.uncertainty(row("100", "120"), "cpu_ns", 1) == "95% CI 100 ns to 120 ns"
}

## A cell of the parameter grid shows zero as a value and a gap as a gap.
expect {
	params = [("1", "1"), ("2", "2")].fold([], |out, (id, d)| out.concat([[("case_id", id), ("param_name", "size"), ("param_value", id)], [("case_id", id), ("param_name", "density"), ("param_value", d)]]))
	data = [("params", params), ("cases", [sized("1", "10", "0", "1"), sized("2", "20", "0", "1")]), ("metrics", [cost("1", "0")])]
	labels = BenchPlots.grid(data, "size", "density", "ns", "").hits.map(|h| h.label)
	labels.any(|l| l.ends_with("Wall time per unit 0 ns")) and labels.any(|l| l.ends_with("Wall time not recorded")) and labels.any(|l| l.ends_with("not measured"))
}
