import Decode
import Stats

## What the report says of a declared growth limit without a verdict. The
## numbers in it come from the host, which judges by them. The host's own full
## diagnostic stays in the details.
GrowthLimit := [].{

	Rules : { min_sizes : F64, min_span : F64, time_sizes : F64 }

	rules : Decode.Slice -> Try(GrowthLimit.Rules, [Missing])
	rules = |data| {
		row = Decode.first(data, "growth_rules")
		of = |key| Decode.number(row, key).map_err(|_| Missing)
		Ok({ min_sizes: of("min_sizes")?, min_span: of("min_span")?, time_sizes: of("time_sizes")? })
	}

	is_time : Str -> Bool
	is_time = |metric| metric == "ns" or metric == "cpu_ns"

	instrumented : Decode.Slice -> Bool
	instrumented = |data| Decode.text(Decode.first(data, "run_meta"), "instrumented") == "1"

	of_target : Decode.Slice, Str, Str -> List(Decode.Row)
	of_target = |data, section, id| Decode.rows(data, section).keep_if(|r| id.is_empty() or ["", id].contains(Decode.text(r, "target_id")))

	never : Decode.Slice, Str -> Decode.Row
	never = |data, id| GrowthLimit.of_target(data, "notes", id).find_first(|n| Decode.text(n, "code") == "max_growth_cannot_be_checked") ?? []

	## The fit that left the limit of a target open: in the rows of its own page,
	## or in those of the list. A limit that another axis exceeds is not open.
	open : Decode.Slice, Str -> Decode.Row
	open = |data, id| {
		held = GrowthLimit.of_target(data, "growth", id).concat(GrowthLimit.of_target(data, "bench_limits", id)).drop_if(|r| Decode.text(r, "max_growth_declared").is_empty())
		if held.any(|r| Decode.text(r, "max_growth_over") == "1") {
			[]
		} else {
			held.find_first(|r| Decode.text(r, "max_growth_judged") != "1") ?? []
		}
	}

	was_fitted : Decode.Row -> Bool
	was_fitted = |fit| !["", "unsettled"].contains(Decode.text(fit, "class")) and Decode.uint(fit, "points") > 0

	## A time can only fail from a certain number of sizes on.
	too_few_to_fail : Decode.Slice, Decode.Row -> Try(F64, [No])
	too_few_to_fail = |data, fit| match GrowthLimit.rules(data) {
		Ok(r) if GrowthLimit.is_time(Decode.text(fit, "metric")) and GrowthLimit.was_fitted(fit) and Decode.uint(fit, "points").to_f64() < r.time_sizes => Ok(r.time_sizes)
		_ => Err(No)
	}

	## The outcome of the limit in one or two short sentences, for a row or the
	## top of a page. Empty when the target has no open limit.
	short : Decode.Slice, Str -> Str
	short = |data, id| {
		impossible = Decode.text(GrowthLimit.never(data, id), "message")
		if !impossible.is_empty() {
			return match impossible.split_first(", and measuring how a cost grows") {
				Ok({ before, .. }) => "${before}."
				Err(_) => impossible
			}
		}
		fit = GrowthLimit.open(data, id)
		limit = Decode.text(fit, "max_growth_declared")
		if fit.is_empty() {
			""
		} else if GrowthLimit.instrumented(data) and GrowthLimit.is_time(Decode.text(fit, "metric")) {
			"${limit} limit not evaluated. Fuzzing instrumentation changes the times."
		} else if GrowthLimit.was_fitted(fit) {
			few = match GrowthLimit.too_few_to_fail(data, fit) {
				Ok(needed) => " A time can fail a limit only with ${needed.to_str()} sizes or more."
				Err(No) => ""
			}
			"${limit} limit unresolved. Measured growth: ${Decode.text(fit, "class")}.${few}"
		} else {
			why = first_clause(Decode.text(fit, "unsettled_reason"))
			"${limit} limit not evaluated.${if (why.is_empty()) "" else " ${why}."}"
		}
	}

	## What the plotted cost does and does not say about the limit it has.
	beside_plot : Decode.Slice, Decode.Row -> Str
	beside_plot = |data, fit| {
		limit = Decode.text(fit, "max_growth_declared")
		power = Decode.text(fit, "growth_ruled_out")
		why = Decode.text(fit, "unsettled_reason")
		if !GrowthLimit.never(data, Decode.text(fit, "target_id")).is_empty() {
			# The top of the page has said it.
			""
		} else if !power.is_empty() {
			"At these sizes, the measurements rule out growth of n^${power} or faster. They do not settle the ${limit} limit."
		} else if GrowthLimit.was_fitted(fit) and !(GrowthLimit.instrumented(data) and GrowthLimit.is_time(Decode.text(fit, "metric"))) {
			# Older recordings do not say what was ruled out.
			nothing = if why.contains("cannot rule out any growth rate") or why.contains("no growth is ruled out") {
				", and cannot rule out any growth rate"
			} else {
				""
			}
			"The measurements do not settle the ${limit} limit${nothing}."
		} else {
			"The ${limit} limit was not evaluated."
		}
	}

	## What gives the next run a better chance of a verdict. It never promises one.
	advice : Decode.Slice -> Str
	advice = |data| {
		fit = GrowthLimit.open(data, "")
		if fit.is_empty() {
			return ""
		}
		if !GrowthLimit.never(data, "").is_empty() {
			message = Decode.text(GrowthLimit.never(data, ""), "message")
			tried = message.split_first("Try [").map_ok(|p| "Try the sizes ${p.after.split_first("]").map_ok(|q| q.before) ?? ""}.") ?? ""
			rule = match GrowthLimit.rules(data) {
				Ok(r) => "A growth limit needs at least ${r.min_sizes.to_str()} sizes, the largest at least ${r.min_span.to_str()} times the smallest."
				Err(_) => ""
			}
			return Str.join_with([tried, rule].drop_if(Str.is_empty), " ")
		}
		timed = GrowthLimit.is_time(Decode.text(fit, "metric"))
		fuzzed = timed and GrowthLimit.instrumented(data)
		fitted = GrowthLimit.was_fitted(fit)
		sizes = Set.from_list(
			Decode.rows(data, "cases").keep_if(|r| Decode.uint(r, "probe_seq") == 0 and Decode.text(r, "failed_reason").is_empty()).keep_oks(
				|r| match Decode.number(r, "x_value") {
					Ok(x) if x > 1 => Ok(x)
					_ => Err(Missing)
				},
			),
		).to_list()
		build = if fuzzed {
			"Build without `--fuzz`, because fuzzing instrumentation changes the times."
		} else {
			""
		}
		enough = match GrowthLimit.rules(data) {
			Ok(r) => {
				needed = if (timed) r.time_sizes else r.min_sizes
				if sizes.is_empty() or (sizes.len().to_f64() >= needed and Stats.max(sizes) >= r.min_span * Stats.min(sizes)) {
					""
				} else {
					room = "Measure at least ${needed.to_str()} sizes, the largest at least ${r.min_span.to_str()} times the smallest."
					if timed and r.time_sizes > r.min_sizes {
						"${room} With ${r.min_sizes.to_str()} a time can pass a limit, but not fail it."
					} else {
						room
					}
				}
			}
			Err(_) => ""
		}
		more = if fuzzed or !fitted or !enough.is_empty() {
			""
		} else if timed {
			counters = if Decode.text(Decode.first(data, "run_meta"), "counter_backend") == "none" {
				" On a system with hardware counters, roc-star judges instruction counts instead of time."
			} else {
				""
			}
			"More sizes, a wider range or a quieter machine may settle it.${counters}"
		} else {
			"More sizes or a wider range may settle it."
		}
		Str.join_with([build, enough, more].drop_if(Str.is_empty), " ")
	}
}

## The first clause of the host's reason, as a sentence without its end. What
## follows the first semicolon is advice, or what was ruled out.
first_clause : Str -> Str
first_clause = |why| {
	clause = why.split_first("; ").map_ok(|p| p.before) ?? why
	bytes = clause.to_utf8()
	match bytes.first() {
		Ok(b) if b >= 'a' and b <= 'z' => Str.from_utf8_lossy(bytes.drop_first(1).prepend(b - 32))
		_ => clause
	}
}

## One page of a benchmark with an open limit: `sizes` that ran and the fit.
page : { build : Str, counters : Str, sizes : List(Str), time_sizes : Str, fit : Decode.Row } -> Decode.Slice
page = |p| [
	("growth_rules", [[("min_sizes", "4"), ("min_span", "4"), ("time_sizes", p.time_sizes)]]),
	("run_meta", [[("instrumented", p.build), ("counter_backend", p.counters)]]),
	("cases", p.sizes.map(|x| [("case_id", x), ("x_value", x)])),
	("growth", [[("target_id", "7"), ("max_growth_declared", "Linear"), ("max_growth_judged", "0"), ("max_growth_over", "0"), ("points", p.sizes.len().to_str())].concat(p.fit)]),
]

six : List(Str)
six = ["256", "512", "1024", "2048", "4096", "8192"]

between : Decode.Row
between = [("metric", "cpu_ns"), ("class", "between linear and n log n"), ("growth_ruled_out", "1.3"), ("unsettled_reason", "between linear and n log n, and growth of n^1.3 or more is ruled out at these sizes, so the measured sizes do not settle it; more sizes, a wider range or a quieter machine may")]

## The row, the plot and the next step each say their own part, once.
expect {
	data = page({ build: "0", counters: "none", sizes: six, time_sizes: "5", fit: between })
	fit = Decode.first(data, "growth")
	GrowthLimit.short(data, "7") == "Linear limit unresolved. Measured growth: between linear and n log n."
		and GrowthLimit.beside_plot(data, fit) == "At these sizes, the measurements rule out growth of n^1.3 or faster. They do not settle the Linear limit."
		and GrowthLimit.advice(data) == "More sizes, a wider range or a quieter machine may settle it. On a system with hardware counters, roc-star judges instruction counts instead of time."
		and GrowthLimit.short(data, "8").is_empty()
}

## Four well-spaced sizes can keep a limit on time and cannot break it. The
## number is the host's.
expect {
	quadratic = [("metric", "ns"), ("class", "quadratic"), ("growth_ruled_out", ""), ("unsettled_reason", "quadratic, and these measurements cannot rule out any growth rate, but 4 sizes are too few to find a time over its limit")]
	built = |time_sizes, metric| page({ build: "0", counters: "none", sizes: six.take_first(4), time_sizes, fit: quadratic.map(|(k, v)| if (k == "metric") (k, metric) else (k, v)) })
	five = built("5", "ns")
	GrowthLimit.short(five, "7") == "Linear limit unresolved. Measured growth: quadratic. A time can fail a limit only with 5 sizes or more."
		and GrowthLimit.advice(five) == "Measure at least 5 sizes, the largest at least 4 times the smallest. With 4 a time can pass a limit, but not fail it."
		and GrowthLimit.advice(built("6", "ns")).starts_with("Measure at least 6 sizes")
		and GrowthLimit.advice(built("5", "instructions")) == "More sizes or a wider range may settle it."
		and GrowthLimit.beside_plot(five, Decode.first(five, "growth")) == "The measurements do not settle the Linear limit, and cannot rule out any growth rate."
}

## Instrumentation, and runs that were too short, evaluate nothing.
expect {
	fuzzed = page({ build: "1", counters: "none", sizes: six, time_sizes: "5", fit: [("metric", "ns"), ("class", "linear"), ("unsettled_reason", "a --fuzz build distorts time; build without --fuzz")] })
	short_runs = page({ build: "0", counters: "none", sizes: six, time_sizes: "5", fit: [("metric", "ns"), ("class", "unsettled"), ("points", "0"), ("unsettled_reason", "each run is shorter than one tick of the 100 ns clock: give it larger sizes; no growth is ruled out")] })
	GrowthLimit.short(fuzzed, "7") == "Linear limit not evaluated. Fuzzing instrumentation changes the times."
		and GrowthLimit.advice(fuzzed) == "Build without `--fuzz`, because fuzzing instrumentation changes the times."
		and GrowthLimit.beside_plot(fuzzed, Decode.first(fuzzed, "growth")) == "The Linear limit was not evaluated."
		and GrowthLimit.short(short_runs, "7") == "Linear limit not evaluated. Each run is shorter than one tick of the 100 ns clock: give it larger sizes."
		and GrowthLimit.advice(short_runs).is_empty()
}

## Sizes that can never check the limit are the benchmark's fault. A limit that
## was exceeded on another axis is not open.
expect {
	base = page({ build: "0", counters: "none", sizes: ["1024", "4096"], time_sizes: "5", fit: [("metric", "ns"), ("class", "unsettled")] })
	said = "max_growth Linear cannot be checked. It has 2 sizes (1024, 4096), and measuring how a cost grows takes at least 4, the largest at least 4 times the smallest. Try [256, 512, 1024, 2048, 4096]."
	data = base.append(("notes", [[("target_id", "7"), ("code", "max_growth_cannot_be_checked"), ("message", said)]]))
	over = [("bench_limits", [[("target_id", "7"), ("max_growth_declared", "Linear"), ("max_growth_judged", "0"), ("max_growth_over", "0"), ("class", "linear"), ("points", "6")], [("target_id", "7"), ("max_growth_declared", "Linear"), ("max_growth_judged", "1"), ("max_growth_over", "1")]])]
	GrowthLimit.short(data, "7") == "max_growth Linear cannot be checked. It has 2 sizes (1024, 4096)."
		and GrowthLimit.beside_plot(data, Decode.first(data, "growth")).is_empty()
		and GrowthLimit.advice(data) == "Try the sizes 256, 512, 1024, 2048, 4096. A growth limit needs at least 4 sizes, the largest at least 4 times the smallest."
		and GrowthLimit.short(over, "7").is_empty() and GrowthLimit.short(over.map(|(k, rows)| (k, rows.take_first(1))), "7") == "Linear limit unresolved. Measured growth: linear."
}
