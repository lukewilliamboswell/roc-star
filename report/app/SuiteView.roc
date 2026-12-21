import pf.Engine exposing [Elem, Signal]
import pf.Html
import Route
import Decode
import SqlView
import Fmt

SuiteView := [].{
	kind_name : Str -> Str
	kind_name = |kind| match kind {
		"solve" => "Proof"
		"model_explore" => "State machine"
		"model_mutants" => "Model mutants"
		"fuzz" => "Fuzz"
		"trace_replay" => "Trace"
		"fuzz_mutants" => "Fuzz mutants"
		"bench_workload" => "Benchmark"
		"bench_scenario" => "Benchmark scenario"
		"profile" => "Profile"
		_ => kind
	}

	effective_kind : Decode.Slice, Decode.Row -> Str
	effective_kind = |data, row| {
		tid = Decode.text(row, "target_id")
		is_trace = Decode.rows(data, "notes").any(|n| Decode.text(n, "target_id") == tid and Decode.text(n, "code") == "trace_target")
		if is_trace { "trace_replay" } else { Decode.text(row, "kind") }
	}

	status : Str -> Str
	status = |code| match code {
		"pending" => "○ Waiting"
		"running" => "▷ Running"
		"verified" => "✓ Passed"
		"passed_bounded" => "◐ Passed within bounds"
		"improved" => "↑ Improved"
		"inconclusive" => "◇ Inconclusive"
		"finding" => "! Issue found"
		"error" => "× Error"
		_ => if code.is_empty() { "Unknown status" } else { code }
	}

	status_for : Decode.Slice, Decode.Row -> Str
	status_for = |data, row| {
		code = Decode.text(row, "status")
		trust_code = Decode.text(row, "trust_level")
		kind = SuiteView.effective_kind(data, row)
		if code == "verified" and trust_code == "caveat" {
			assurance = Decode.assurance_for(data, Decode.text(row, "target_id"))
			examples_only = kind == "fuzz" and Decode.uint(assurance, "fuzz_attempted") == 0 and Decode.uint(assurance, "fuzz_examples_total") > 0
			if examples_only { "◐ Examples only" } else { "◐ Passed with caveats" }
		} else if code == "verified" and trust_code != "degraded" {
			match kind {
				"solve" => "✓ Proved"
				"trace_replay" => "✓ Replayed"
				"bench_workload" | "bench_scenario" | "profile" => "✓ Recorded"
				"model_explore" => "✓ Checked"
				_ => "✓ Passed"
			}
		} else {
			SuiteView.status(code)
		}
	}

	trust : Str -> Str
	trust = |trust_code| match trust_code {
		"full" => "Full evidence"
		"caveat" => "Caveats"
		"degraded" => "Partial evidence"
		_ => ""
	}

	measurement : Decode.Row -> Str
	measurement = |meta| {
		metric = Decode.text(meta, "headline_metric")
		if metric == "instructions" and Decode.text(meta, "counter_verified") == "1" {
			scope = match Decode.text(meta, "counter_scope") {
				"process_user_kernel" => "process user + kernel"
				"thread_user_only" => "thread user space"
				_ => "scope unavailable"
			}
			"Hardware counter · ${Decode.text(meta, "counter_backend")} · ${scope}"
		} else {
			"Wall clock · affected by scheduling and system load"
		}
	}

	card_points : Decode.Slice, Decode.Row -> List(F64)
	card_points = |data, target| {
		id = Decode.text(target, "target_id")
		(section, metric) = match Decode.text(target, "kind") {
			"fuzz" => ("fuzz_points", "accepted")
			"model_explore" => ("model_points", "new_states")
			"solve" => ("solve_points", "conflicts")
			"bench_workload" => ("bench_points", "median")
			"bench_scenario" => ("bench_points", "median")
			"profile" => ("profile_points", "ns_median")
			_ => ("", "")
		}
		Decode.rows(data, section).keep_if(|row| Decode.text(row, "target_id") == id).fold([], |ys, row|
			match Decode.number(row, metric) { Ok(n) => ys.append(n), Err(_) => ys }
		)
	}

	micro_for : Decode.Slice, Decode.Row -> Str
	micro_for = |data, target| {
		id = Decode.text(target, "target_id")
		kind = Decode.text(target, "kind")
		status_ = Decode.text(target, "status")
		stroke = SuiteView.timeline_color(target)
		if kind == "solve" {
			rows = Decode.rows(data, "solve_points").keep_if(|r| Decode.text(r, "target_id") == id and Decode.number(r, "conflicts").is_ok())
			best = rows.fold({ hi_pct: 0.F64, hi_c: 0.F64 }, |acc, r| {
				c = Decode.number(r, "conflicts") ?? 0
				b = Decode.number(r, "conflict_budget") ?? 0
				pct = if b > 0 { (c / b).min(1) } else { 0 }
				if pct > acc.hi_pct or (pct == acc.hi_pct and c > acc.hi_c) { { hi_pct: pct, hi_c: c } } else { acc }
			})
			if rows.is_empty() {
				return ""
			}
			fill_w = if best.hi_pct == 0 { 0.F64 } else { (best.hi_pct * 110).max(1).min(110) }
			bar_col = if best.hi_pct >= 1 { "var(--bad)" } else if best.hi_pct >= 0.75 { "var(--warnc)" } else { stroke }
			lbl = if best.hi_pct > 0 and best.hi_pct < 0.01 { "<1% of limit" } else if best.hi_pct > 0 { "${Fmt.fixed(best.hi_pct * 100, 0)}% of limit" } else { "${Fmt.compact(best.hi_c)} conflicts" }
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Solver effort ${Fmt.xml(lbl)}\"><rect x=\"2\" y=\"6\" width=\"110\" height=\"6\" rx=\"3\" fill=\"var(--sel)\"/><rect x=\"2\" y=\"6\" width=\"${Fmt.fixed(fill_w, 1)}\" height=\"6\" rx=\"3\" fill=\"${bar_col}\"/><text x=\"2\" y=\"24\" fill=\"var(--muted)\" font-size=\"9.5\">${Fmt.xml(lbl)}</text></svg>"
		}
		if kind == "model_explore" {
			rows = Decode.rows(data, "model_points").keep_if(|r| Decode.text(r, "target_id") == id)
			ys = rows.fold([], |acc, r| match Decode.number(r, "new_states") { Ok(n) => acc.append(n), Err(_) => acc })
			if ys.is_empty() {
				return ""
			}
			hi = ys.fold(1.F64, |m, y| m.max(y))
			bw = (104 / ys.len().to_f64()).min(14).max(3)
			gap = 108 / ys.len().to_f64()
			bars = ys.map_with_index(|y, i| {
				h = if y == 0 { 0.F64 } else { (22 * y / hi).max(1) }
				x = 2 + i.to_f64() * gap
				"<rect x=\"${Fmt.fixed(x, 1)}\" y=\"${Fmt.fixed(25 - h, 1)}\" width=\"${Fmt.fixed(bw - 1, 1)}\" height=\"${Fmt.fixed(h, 1)}\" rx=\"1\" fill=\"var(--c0)\" opacity=\"0.85\"/>"
			})
			wall = if status_ == "passed_bounded" { "<line x1=\"113\" y1=\"2\" x2=\"113\" y2=\"26\" stroke=\"var(--warnc)\" stroke-width=\"1.5\" stroke-dasharray=\"3 2\"/>" } else { "" }
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"States found by depth\">${Str.join_with(bars, "")}${wall}</svg>"
		}
		if kind == "profile" {
			rows = Decode.rows(data, "profile_points").keep_if(|r| Decode.text(r, "target_id") == id)
			pts = rows.fold([], |acc, r| match (Decode.number(r, "byte_len"), Decode.number(r, "ns_median")) {
				(Ok(bx), Ok(by)) => acc.append((bx, by))
				_ => acc
			})
			if pts.is_empty() {
				return ""
			}
			max_x = pts.fold(1.F64, |m, (bx, _)| m.max(bx))
			max_y = pts.fold(1.F64, |m, (_, by)| m.max(by))
			dots = pts.map(|(bx, by)| {
				cx = 6 + 106 * bx / max_x
				cy = 24 - 20 * by / max_y
				"<circle cx=\"${Fmt.fixed(cx, 1)}\" cy=\"${Fmt.fixed(cy, 1)}\" r=\"2.2\" fill=\"var(--c0)\" opacity=\"0.8\"/>"
			})
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Profile input costs\"><line x1=\"4\" y1=\"25\" x2=\"116\" y2=\"25\" stroke=\"var(--line)\"/>${Str.join_with(dots, "")}</svg>"
		}
		ys = SuiteView.card_points(data, target)
		if ys.len() == 1 {
			v = ys.first() ?? 0
			return "<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Measured value\"><rect x=\"2\" y=\"19\" width=\"110\" height=\"4\" rx=\"2\" fill=\"${stroke}\" opacity=\"0.45\"/><text x=\"2\" y=\"13\" fill=\"var(--ink)\" font-size=\"10\">${Fmt.xml(Fmt.compact(v))}</text></svg>"
		}
		SuiteView.micro_styled(ys, stroke)
	}

	micro_styled : List(F64), Str -> Str
	micro_styled = |ys, stroke| {
		max_ = ys.fold(0.F64, |hi, y| hi.max(y)).max(1)
		denominator = ys.len().max(2) - 1
		coords = ys.map_with_index(|y, i| "${(2 + i * 112 // denominator).to_str()},${((25 - 21 * y / max_).round_to_u64_try() ?? 0).to_str()}")
		if ys.len() < 2 {
			""
		} else {
			area = "2,25 ${Str.join_with(coords, " ")} 114,25"
			"<svg class=\"suite-micro\" viewBox=\"0 0 120 28\" role=\"img\" aria-label=\"Recorded trend\"><polygon points=\"${area}\" fill=\"${stroke}\" opacity=\"0.12\"/><polyline points=\"${Str.join_with(coords, " ")}\" stroke=\"${stroke}\" fill=\"none\" stroke-width=\"1.8\"/></svg>"
		}
	}

	micro : List(F64) -> Str
	micro = |ys| SuiteView.micro_styled(ys, "var(--c0)")

	## Use the same outcome as the ledger, including degraded evidence and
	## checks with both a finding and a caveat.
	timeline_color : Decode.Row -> Str
	timeline_color = |row| match SuiteView.tone(row) {
		"pass" => "var(--ok)"
		"caution" => "var(--warnc)"
		"running" => "var(--accent)"
		_ => "var(--bad)"
	}

	timeline : List(Decode.Row), Str -> Str
	timeline = |entries, token| {
		started = entries.keep_if(|row| !Decode.text(row, "started_ms").is_empty() or (Decode.number(row, "duration_ms") ?? 0) > 0)
		if started.len() < 2 { return "" }
		raw_starts = started.fold([], |acc, row| match Decode.number(row, "started_ms") { Ok(s) => acc.append(s), Err(_) => acc })
		origin = raw_starts.fold(raw_starts.first() ?? 0.F64, |lo, s| lo.min(s))
		laid = started.fold({ cursor: 0.F64, items: [] }, |acc, row| {
			dur = (Decode.number(row, "duration_ms") ?? 0).max(1)
			start = match Decode.number(row, "started_ms") {
				Ok(s) => (s - origin).max(0)
				Err(_) => acc.cursor
			}
			{ cursor: (start + dur).max(acc.cursor), items: acc.items.append({ row, start, dur }) }
		})
		extent = laid.cursor.max(1)
		segments = laid.items.map(|item| {
			x = Fmt.fixed(item.start / extent * 776, 2)
			width = Fmt.fixed((item.dur / extent * 776).max(3), 2)
			fill = SuiteView.timeline_color(item.row)
			label = Fmt.xml("${Decode.text(item.row, "name")} (${SuiteView.kind_name(Decode.text(item.row, "kind"))}) · ${SuiteView.status(Decode.text(item.row, "status"))} · ${SuiteView.row_time(item.row)}")
			href = Fmt.xml(SuiteView.target_href(item.row, token))
			"<a href=\"${href}\" aria-label=\"${label}\"><rect x=\"${x}\" y=\"0\" width=\"${width}\" height=\"6\" fill=\"${fill}\"><title>${label}</title></rect></a>"
		})
		label = SuiteView.duration(extent)
		"<svg class=\"suite-svg\" viewBox=\"0 0 776 6\" preserveAspectRatio=\"none\" role=\"img\" aria-label=\"Serial execution over ${label}\"><rect x=\"0\" y=\"0\" width=\"776\" height=\"6\" fill=\"var(--line)\"/>${Str.join_with(segments, "")}</svg>"
	}

	counts : List(Decode.Row) -> Str
	counts = |rows| {
		groups = [("Needs attention", "need attention"), ("Passed with caveats", "passed with caveats"), ("Passed", "passed"), ("In progress", "in progress")]
		Str.join_with(groups.fold([], |parts, (label, caption)| {
			n = rows.keep_if(|row| SuiteView.group(row) == label).len()
			if n == 0 { parts } else if n == 1 and label == "Needs attention" { parts.append("1 needs attention") } else { parts.append("${n.to_str()} ${caption}") }
		}), " · ")
	}

	filters = [("", "All"), ("solve", "Proofs"), ("model", "State machines"), ("fuzz", "Fuzz"), ("trace_replay", "Traces"), ("bench", "Benchmarks"), ("profile", "Profiles")]

	group : Decode.Row -> Str
	group = |row| {
		code = Decode.text(row, "status")
		trust_code = Decode.text(row, "trust_level")
		if ["pending", "running"].contains(code) {
			"In progress"
		} else if !["verified", "improved", "passed_bounded"].contains(code) or trust_code == "degraded" {
			"Needs attention"
		} else if trust_code == "caveat" or code == "passed_bounded" {
			"Passed with caveats"
		} else {
			"Passed"
		}
	}

	tone : Decode.Row -> Str
	tone = |row| match SuiteView.group(row) {
		"Passed" => "pass"
		"Passed with caveats" => "caution"
		"In progress" => "running"
		_ => "problem"
	}

	headline : List(Decode.Row) -> Str
	headline = |rows| {
		attention = rows.keep_if(|row| SuiteView.group(row) == "Needs attention").len()
		caveats = rows.keep_if(|row| SuiteView.group(row) == "Passed with caveats").len()
		if attention > 0 {
			"${attention.to_str()} ${if attention == 1 { "check needs" } else { "checks need" }} attention"
		} else if rows.any(|row| SuiteView.group(row) == "In progress") {
			"Checks are running"
		} else if caveats > 0 {
			"${caveats.to_str()} ${if caveats == 1 { "check passed" } else { "checks passed" }} with caveats"
		} else if rows.is_empty() {
			"No checks recorded"
		} else {
			"All checks passed"
		}
	}

	duration : F64 -> Str
	duration = |ms| if ms < 1000 { "${Fmt.fixed(ms, 0)} ms" } else { "${Fmt.fixed(ms / 1000, 1)} s" }

	row_time : Decode.Row -> Str
	row_time = |row| {
		if ["pending", "running"].contains(Decode.text(row, "status")) { return "…" }
		match Decode.number(row, "duration_ms") {
			Ok(ms) => SuiteView.duration(ms)
			Err(_) => "—"
		}
	}

	elapsed : List(Decode.Row) -> Str
	elapsed = |rows| {
		times = rows.keep_if(|row| !Decode.text(row, "duration_ms").is_empty())
		ms = times.fold(0.F64, |total, row| total + (Decode.number(row, "duration_ms") ?? 0))
		if times.is_empty() { "" } else { "${SuiteView.duration(ms)} of checks" }
	}

	badge : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row) -> Elem(ctx)
	badge = |data, row| Html.span_s(data.map2(row, SuiteView.status_for), [
		Engine.class_s(row.map(|r| "suite-badge ${SuiteView.tone(r)}")),
	])

	target_href : Decode.Row, Str -> Str
	target_href = |row, key| Route.link(Route.target(Decode.text(row, "kind"), Decode.uint(row, "target_id")), key)

	## The fuzz runner can leave a temporary path or a generic "passed"
	## label in summary_line. Prefer the saved evidence in those cases.
	description : Decode.Row -> Str
	description = |record| {
		line = Decode.text(record, "summary_line")
		if line.starts_with("Report: ") or line == "passed" or line == Decode.text(record, "status") { "" } else { line }
	}

	check_summary : Decode.Slice, Decode.Row -> Str
	check_summary = |data, record| {
		tid = Decode.text(record, "target_id")
		kind = SuiteView.effective_kind(data, record)
		caveat_note = Decode.rows(data, "notes").find_first(|n| Decode.text(n, "target_id") == tid and !["", "info"].contains(Decode.text(n, "severity"))).map_ok(|n| Decode.text(n, "message")) ?? ""
		summary = SuiteView.description(record)
		status_ = Decode.text(record, "status")
		if ["finding", "error", "inconclusive"].contains(status_) {
			repair = Decode.rows(data, "repairs").find_first(|r| Decode.text(r, "target_id") == tid) ?? []
			mode = Decode.text(repair, "failure_mode")
			if !mode.is_empty() and mode != status_ {
				cause = if mode == "roc_crash" { "Roc crash" } else { mode.replace_each("_", " ") }
				return if summary.is_empty() or summary == cause { cause } else { "${cause} · ${summary}" }
			}
		}
		if !summary.is_empty() {
			return if !caveat_note.is_empty() and !summary.contains(caveat_note) { "${summary} · ${caveat_note}" } else { summary }
		}
		assurance = Decode.assurance_for(data, tid)
		raw_evidence = Decode.text(assurance, "evidence_summary")
		if !raw_evidence.is_empty() and raw_evidence != status_ {
			cleaned = raw_evidence
				.replace_each("DRUP certified", "proof checked")
				.replace_each("vacuity witnessed", "preconditions reachable")
				.replace_each("Exhausted (", "All states checked (")
			# The stored summary rounds to whole percent. The chart shows
			# low but nonzero usage using the individual conflict counts.
			no_zero_budget = if kind == "solve" and cleaned.ends_with(" · 0% budget") {
				cleaned.drop_suffix(" · 0% budget")
			} else {
				cleaned
			}
			return if !caveat_note.is_empty() and !no_zero_budget.contains(caveat_note) { "${no_zero_budget} · ${caveat_note}" } else { no_zero_budget }
		}
		if kind == "profile" {
			pts = Decode.rows(data, "profile_points").keep_if(|r| Decode.text(r, "target_id") == tid)
			if !pts.is_empty() {
				times = pts.fold([], |acc, r| match Decode.number(r, "ns_median") { Ok(ns) => acc.append(ns), Err(_) => acc })
				count_txt = "${Fmt.plural(pts.len(), "input", "inputs")} profiled"
				return match (times.first(), times.fold(Err(Missing), |lo, n| match lo { Ok(a) => Ok(a.min(n)), Err(_) => Ok(n) }), times.fold(Err(Missing), |hi, n| match hi { Ok(a) => Ok(a.max(n)), Err(_) => Ok(n) })) {
					(Ok(_), Ok(lo), Ok(hi)) => if lo == hi { "${count_txt} · ${Fmt.unit(lo, "ns")}" } else { "${count_txt} · ${Fmt.unit(lo, "ns")}–${Fmt.unit(hi, "ns")}" }
					_ => count_txt
				}
			}
		}
		if kind.starts_with("bench") {
			validity = Decode.slice("{\"validity\":[${Decode.text(record, "validity_json")}]}") ?? []
			quality = Decode.first(validity, "validity")
			series = SuiteView.card_points(data, record)
			metric = Decode.text(Decode.first(data, "run_meta"), "headline_metric")
			base_bench = match (series.first(), series.last()) {
				(Ok(first), Ok(last)) => {
					format = |value| if metric == "ns" { Fmt.unit(value, "ns") } else { "${Fmt.compact(value)} insns" }
					if series.len() == 1 { format(first) } else { "${format(first)} → ${format(last)}" }
				}
				_ => ""
			}
			worst_growth = Decode.rows(data, "bench_growth").keep_if(|r| Decode.text(r, "target_id") == tid).fold([], |best, r| {
				exp = Decode.number(r, "exponent") ?? -1.0
				best_exp = Decode.number(best, "exponent") ?? -1.0
				over = Decode.text(r, "max_growth_over") == "1"
				best_over = Decode.text(best, "max_growth_over") == "1"
				if best.is_empty() or (over and !best_over) or (over == best_over and exp > best_exp) { r } else { best }
			})
			growth_txt = match Decode.number(worst_growth, "exponent") {
				Ok(exp) => if exp >= 1.35 or Decode.text(worst_growth, "max_growth_over") == "1" {
					"${Fmt.metric_label(Decode.text(worst_growth, "metric"))} n^${Fmt.fixed(exp, 2)} (${Decode.text(worst_growth, "class")})"
				} else {
					""
				}
				Err(_) => ""
			}
			warn_txt = if ["1", "true"].contains(Decode.text(quality, "machine_busy")) {
				"Noisy wall-clock timings"
			} else {
				drift = Decode.number(quality, "sentinel_drift") ?? 0
				if drift.abs() > 0.05 { "Repeat timing shifted by ${Fmt.share(drift.abs())}" } else { "" }
			}
			parts = [base_bench, growth_txt, warn_txt, caveat_note].drop_if(Str.is_empty)
			if !parts.is_empty() {
				return Str.join_with(parts, " · ")
			}
		}
		if !caveat_note.is_empty() {
			caveat_note
		} else if ["caveat", "degraded"].contains(Decode.text(record, "trust_level")) {
			SuiteView.trust(Decode.text(record, "trust_level"))
		} else {
			""
		}
	}

	Chip : { label : Str, tone : Str }

	assurance_chips : Decode.Slice, Decode.Row -> List(SuiteView.Chip)
	assurance_chips = |data, record| {
		assurance = Decode.assurance_for(data, Decode.text(record, "target_id"))
		if assurance.is_empty() {
			return []
		}
		kind = Decode.text(record, "kind")
		claim_count = Decode.uint(assurance, "claim_count")
		certifiable = match Decode.uint_opt(assurance, "certifiable_claims") {
			Ok(n) => n
			Err(_) => claim_count
		}
		certified = Decode.uint(assurance, "certified_claims")
		vac_ignored = Decode.uint(assurance, "vacuity_ignored_claims")
		max_budget = Decode.number(assurance, "max_budget_pct") ?? 0.0
		extent = Decode.text(assurance, "model_extent")
		model_mode = Decode.text(assurance, "model_mode")
		dedup = Decode.text(assurance, "dedup_mode")
		verify = Decode.text(assurance, "verify_mode")
		por = Decode.text(assurance, "por_mode")
		dead_events = Decode.uint(assurance, "dead_events")
		fuzz_attempted = Decode.uint(assurance, "fuzz_attempted")
		fuzz_acc_pct = Decode.number(assurance, "fuzz_accepted_pct")
		paired_fuzz_id = Decode.text(assurance, "paired_fuzz_id")
		paired_fuzz_status = Decode.text(assurance, "paired_fuzz_status")
		paired_spec_id = Decode.text(assurance, "paired_spec_id")
		mut_score = match Decode.number(assurance, "mutation_score_pct") {
			Ok(v) => Ok(v)
			Err(_) => Decode.number(assurance, "paired_mutation_score_pct")
		}
		caution = [
			if Decode.uint(assurance, "vacuous_claims") > 0 {
				[{ label: "Vacuous", tone: "warn" }]
			} else {
				[]
			},
			if Decode.uint(assurance, "vacuity_incomplete_claims") > 0 or Decode.uint(assurance, "capped") > 0 {
				[{ label: "Preconditions incomplete", tone: "warn" }]
			} else {
				[]
			},
			if Decode.uint(assurance, "necessity_skipped_claims") > 0 {
				[{ label: "Necessity skipped", tone: "warn" }]
			} else {
				[]
			},
			if Decode.uint(assurance, "disabled_claims") > 0 {
				[{ label: "Disabled premise", tone: "warn" }]
			} else {
				[]
			},
			if Decode.uint(assurance, "conditional_bridge") > 0 { [{ label: "Conditional bridge", tone: "warn" }] } else { [] },
			if Decode.uint(assurance, "enumeration_limit") > 0 { [{ label: "Enumeration limit", tone: "warn" }] } else { [] },
			if extent == "Conditional" {
				[{ label: "Conditional", tone: "warn" }]
			} else {
				[]
			},
			if vac_ignored > 0 { [{ label: "Preconditions ignored", tone: "warn" }] } else { [] },
			if max_budget >= 75.0 { [{ label: "Budget ≥75%", tone: "warn" }] } else { [] },
			if extent == "Bounded" { [{ label: "Bounded", tone: "warn" }] } else { [] },
			if dedup == "Fingerprint128" { [{ label: "Fingerprint128", tone: "warn" }] } else { [] },
			if dead_events > 0 { [{ label: "Dead events", tone: "warn" }] } else { [] },
			if kind == "fuzz" and fuzz_attempted > 0 and (match fuzz_acc_pct { Ok(pct) => pct < 20.0, Err(_) => False }) { [{ label: "Low accept", tone: "warn" }] } else { [] },
			if (match mut_score { Ok(pct) => pct < 100.0, Err(_) => False }) { [{ label: "Mutants <100%", tone: "warn" }] } else { [] },
		].fold([], |acc, xs| acc.concat(xs))
		positive = [
			if certifiable > 0 and certified >= certifiable { [{ label: "Proof checked", tone: "ok" }] } else { [] },
			if extent == "Exhausted" { [{ label: "All states checked", tone: "ok" }] } else { [] },
			if !paired_fuzz_id.is_empty() and ["verified", "improved", "passed_bounded"].contains(paired_fuzz_status) { [{ label: "Paired fuzz passed", tone: "ok" }] } else { [] },
			if (match mut_score { Ok(pct) => pct >= 100.0, Err(_) => False }) { [{ label: "Mutants 100%", tone: "ok" }] } else { [] },
		].fold([], |acc, xs| acc.concat(xs))
		neutral = [
			if kind == "fuzz" and !paired_spec_id.is_empty() { [{ label: "Paired", tone: "" }] } else { [] },
			if certifiable > 0 and certified < certifiable and (kind == "solve" or model_mode.starts_with("symbolic_")) { [{ label: "Uncertified", tone: "" }] } else { [] },
			if dedup == "Exact" { [{ label: "Exact", tone: "" }] } else { [] },
			if dedup == "KeyOnly" or dedup == "Key-only" { [{ label: "Key-only", tone: "" }] } else { [] },
			if verify == "EveryStep" { [{ label: "EveryStep", tone: "" }] } else { [] },
			if por == "active" { [{ label: "POR on", tone: "" }] } else { [] },
		].fold([], |acc, xs| acc.concat(xs))
		if caution.len() >= 3 { caution } else { caution.concat(positive).concat(neutral).take_first(3) }
	}

	check_row : Signal(ctx, Decode.Slice), Signal(ctx, Decode.Row), Signal(ctx, Str) -> Elem(ctx)
	check_row = |data, item, token| {
		href = item.map2(token, SuiteView.target_href)
		spark = data.map2(item, SuiteView.micro_for)
		summary_text = data.map2(item, SuiteView.check_summary)
		chips = data.map2(item, |doc, row| {
			facts = SuiteView.assurance_chips(doc, row)
			if Decode.text(row, "trust_level") == "degraded" { facts.prepend({ label: "Partial evidence", tone: "bad" }) } else { facts }
		})
		Engine.element("a", [Engine.attr_s("href", href), Engine.class_s(item.map(|r| "suite-target ${SuiteView.tone(r)}")), Engine.test_id("suite-target")], [
			Html.div("suite-target-identity", [
				Html.span_s(item.map(|row| Decode.text(row, "name")), [Engine.class("suite-target-name")]),
				Html.span_s(data.map2(item, |doc, row| {
					kind = SuiteView.kind_name(SuiteView.effective_kind(doc, row))
					module_ = Decode.text(row, "module_hint")
					if module_.is_empty() { kind } else { "${kind} · ${module_}" }
				}), [Engine.class("suite-kind")]),
			]),
			SuiteView.badge(data, item),
			Engine.element("span", [Engine.class("suite-summary")], [
				Engine.when(summary_text.map(|txt| !txt.is_empty()), || Html.span_s(summary_text, []), || Engine.text("")),
				Engine.when(
					chips.map(|cs| !cs.is_empty()),
					|| Engine.element("span", [Engine.class("suite-chip-row suite-summary-chips")], [
						Engine.each(chips.map(|cs| Engine.Rows.distinct(cs, |c| c.label)), |chip| Html.span_s(
							chip.field(|c| c.label),
							[Engine.class_s(chip.field(|c| if c.tone.is_empty() { "suite-event-chip" } else { "suite-event-chip ${c.tone}" }))],
						)),
					]),
					|| Engine.text(""),
				),
			]),
			Html.unsafe_html("span", [Engine.class("suite-micro-box"), Engine.attr_s("title", item.map(|r| match Decode.text(r, "kind") {
				"fuzz" => "Accepted inputs by sample"
				"model_explore" => "New states by search depth"
				"solve" => "Highest conflict budget usage among sampled claims"
				"profile" => "Median time by input size"
				"bench_workload" => "Median cost by case"
				"bench_scenario" => "Median cost by case"
				_ => ""
			}))], spark),
			Html.span_s(item.map(|row| "${SuiteView.row_time(row)} ›"), [Engine.class("suite-duration")]),
		])
	}

	matrix : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	matrix = |data, inventory, token| {
		modules = inventory.map(|rows| {
			named = rows.fold([], |seen, row| {
				name = Decode.text(row, "module_hint")
				if name.is_empty() or seen.contains(name) { seen } else { seen.append(name) }
			})
			has_unassigned = rows.any(|r| Decode.text(r, "module_hint").is_empty())
			if has_unassigned and !named.is_empty() { named.append("") } else { named }
		})
		debug_off = data.map(|d| Decode.text(Decode.first(d, "run_meta"), "debug_info") == "0")
		columns = SuiteView.filters.drop_first(1).keep_if(|(kind, _)| kind != "trace_replay")
		Html.div("suite-panel", [
			Html.h2("What each module is checked with", ""),
			Engine.when(
				modules.map(|names| !names.is_empty()),
				|| Html.p("Blank cells show where a module has no check of that kind yet. Click any result to open it.", "muted"),
				|| Engine.text(""),
			),
			Engine.when(
				modules.map(|names| names.is_empty()),
				|| Html.p_s(
					debug_off.map(|off| if off {
						"No Roc module names were captured because debug symbols were off. Rebuild with --debug to map checks to modules."
					} else {
						"This run has no recorded module associations."
					}),
					[Engine.class("muted")],
				),
				|| {
				Html.div("suite-table-wrap", [
					Engine.element("table", [Engine.class("suite-table")], [
						Engine.element("thead", [], [Engine.element("tr", [], [Engine.element("th", [], [Engine.text("Module")])].concat(columns.map(|(_, label)| Engine.element("th", [], [Engine.text(label)]))))]),
						Engine.element("tbody", [], [
							Engine.each(modules.map(|xs| Engine.Rows.distinct(xs, |name| name)), |module_| {
								name = module_.field(|value| value)
								entries = inventory.lift_row().map2(name, |rows, current| rows.keep_if(|r| {
									Decode.text(r, "module_hint") == current
								}))
								Engine.element("tr", [], [
									Engine.element("th", [Engine.attr("scope", "row")], [Engine.text_s(name.map(|hint| if hint.is_empty() { "No module" } else { hint }))])
								].concat(columns.map(|(kind, _)| {
									matching = entries.map(|rows| rows.keep_if(|r| Decode.text(r, "kind").starts_with(kind)))
									Engine.element("td", [], [
										Engine.when(matching.map(|rows| rows.is_empty()), || Engine.element("span", [Engine.class("muted"), Engine.attr("aria-label", "No check")], [Engine.text("·")]), || Engine.text("")),
										Engine.each(matching.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))), |target| {
											item = target.field(|r| r)
											Engine.element("a", [Engine.class("suite-matrix-check"), Engine.attr_s("href", item.map2(token.lift_row().lift_row(), SuiteView.target_href)), Engine.attr_s("title", item.map(|r| SuiteView.status(Decode.text(r, "status"))))], [
												Engine.element("span", [Engine.class_s(item.map(|r| "suite-dot ${SuiteView.tone(r)}")), Engine.attr("aria-hidden", "true")], []),
												Engine.text_s(item.map(|r| Decode.text(r, "name"))),
											])
										}),
									])
								})))
							}),
						]),
					]),
				])
			}),
		])
	}

	link_label : Str -> Str
	link_label = |kind| match kind {
		"fuzz_to_profile" => "Fuzz input profiled"
		"fuzz_to_bench" => "Fuzz input benchmarked"
		"solve_to_fuzz" => "Proof example fuzzed"
		"model_to_fuzz" => "Model witness fuzzed"
		"mutants_to_spec" => "Mutants audit spec"
		"symbolic_to_model" => "Symbolic proof checks model"
		_ => kind.replace_each("_", " ")
	}

	resolve_link : Decode.Slice, List(Decode.Row), Str, Str -> { name : Str, href : Str }
	resolve_link = |data, rows, tid, key| match rows.find_first(|t| Decode.text(t, "target_id") == tid) {
		Ok(t) => {
			kind = SuiteView.kind_name(SuiteView.effective_kind(data, t))
			{ name: "${Decode.text(t, "name")} (${kind})", href: SuiteView.target_href(t, key) }
		}
		Err(_) => { name: tid, href: "" }
	}

	link_note : Str -> Str
	link_note = |note| if note == "1 witness" {
		"1 shared input"
	} else {
		note.replace_each(" witnesses", " shared inputs")
	}

	link_cell : Signal(ctx, { name : Str, href : Str }) -> Elem(ctx)
	link_cell = |info| Engine.when(
		info.map(|x| !x.href.is_empty()),
		|| Engine.element("a", [Engine.class("suite-matrix-check"), Engine.attr_s("href", info.map(|x| x.href))], [Engine.text_s(info.map(|x| x.name))]),
		|| Engine.text_s(info.map(|x| x.name)),
	)

	related_evidence : Signal(ctx, Decode.Slice), Signal(ctx, List(Decode.Row)), Signal(ctx, List(Decode.Row)), Signal(ctx, Str) -> Elem(ctx)
	related_evidence = |data, inventory, shown, token| {
		links = data.map2(shown, |d, rows| {
			all = Decode.rows(d, "evidence_links")
			if all.is_empty() { return [] }
			ids = rows.fold(Set.empty(), |seen, row| seen.insert(Decode.text(row, "target_id")))
			all.keep_if(|r| ids.contains(Decode.text(r, "from_target_id")) or ids.contains(Decode.text(r, "to_target_id")))
		})
		Engine.when(links.map(|ls| !ls.is_empty()), || Html.div("suite-panel suite-group", [
			Html.h2("Related evidence between checks", ""),
			Html.div("suite-table-wrap", [
				Engine.element("table", [Engine.class("suite-table")], [
					Engine.element("thead", [], [Engine.element("tr", [], [
						Engine.element("th", [], [Engine.text("From")]),
						Engine.element("th", [], [Engine.text("To")]),
						Engine.element("th", [], [Engine.text("Relationship")]),
						Engine.element("th", [], [Engine.text("Note")]),
					])]),
					Engine.element("tbody", [], [
						Engine.each(links.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "link_id"))), |entry| {
							row = entry.field(|r| r)
							from_info = { doc: data.lift_row(), row, rows: inventory.lift_row(), key: token.lift_row() }.Engine.Signal.map(|x| SuiteView.resolve_link(x.doc, x.rows, Decode.text(x.row, "from_target_id"), x.key))
							to_info = { doc: data.lift_row(), row, rows: inventory.lift_row(), key: token.lift_row() }.Engine.Signal.map(|x| SuiteView.resolve_link(x.doc, x.rows, Decode.text(x.row, "to_target_id"), x.key))
							Engine.element("tr", [], [
								Engine.element("td", [], [SuiteView.link_cell(from_info)]),
								Engine.element("td", [], [SuiteView.link_cell(to_info)]),
								Engine.element("td", [], [Engine.text_s(row.map(|r| SuiteView.link_label(Decode.text(r, "link_kind"))))]),
								Engine.element("td", [], [Engine.text_s(row.map(|r| SuiteView.link_note(Decode.text(r, "note"))))]),
							])
						}),
					]),
				]),
			]),
		]), || Engine.text(""))
	}

	outcomes = ["Needs attention", "In progress", "Passed with caveats", "Passed"]

	fold_case : Str -> Str
	fold_case = |s| Str.from_utf8_lossy(s.to_utf8().map(|b| if b >= 'A' and b <= 'Z' { b + 32 } else { b }))

	visible : Decode.Slice, List(Decode.Row), Str, Str, Str -> List(Decode.Row)
	visible = |data, rows, kind, outcome, query| {
		needle = SuiteView.fold_case(query.trim())
		rows.keep_if(|r|
			(kind.is_empty() or SuiteView.effective_kind(data, r).starts_with(kind))
				and (outcome == "All outcomes" or SuiteView.group(r) == outcome)
				and (needle.is_empty()
					or SuiteView.fold_case(Decode.text(r, "name")).contains(needle)
					or SuiteView.fold_case(Decode.text(r, "module_hint")).contains(needle))
		)
	}

	Panel : { tab : Str, filter : Str, outcome : Str, query : Str }

	initial : SuiteView.Panel
	initial = { tab: "checks", filter: "", outcome: "All outcomes", query: "" }

	overview_tab : Route.Page -> Str
	overview_tab = |page| match page {
		Modules => "coverage"
		Sql => "sql"
		_ => "checks"
	}

	overview_tab_link : Route.Page, Str, Signal(ctx, Str), Signal(ctx, Str), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview_tab_link = |page, id, active_tab, token, label, go| {
		href = token.map(|tok| Route.link(page, tok))
		Engine.element("a", [
			Engine.attr_s("href", href),
			Engine.attr_s("aria-pressed", active_tab.map(|t| if t == id { "true" } else { "false" })),
			Engine.class_s(active_tab.map(|t| if t == id { "tab active" } else { "tab" })),
			Engine.on_click(Engine.handle_by(href, |url, click| if click.ctrl or click.meta or click.shift or click.alt { [] } else { go(Route.parse(url)) })),
		], [Engine.text(label)])
	}

	overview : Signal(ctx, Decode.Slice), Signal(ctx, Route.Location), Engine.State(ctx, SuiteView.Panel), Str, (Route.Location -> List(Engine.Write(st))) -> Elem(ctx)
		where [ctx.store : () -> Engine.Reach(ctx, st)]
	overview = |data, location, panel, shortcut, go| {
		inventory = data.map(|d| Decode.rows(d, "targets"))
		token = location.map(|loc| loc.token)
		active_tab = location.map(|loc| SuiteView.overview_tab(loc.page))
		state = panel.signal()
		shown = { data, inventory, state }.Engine.Signal.map(|v| SuiteView.visible(v.data, v.inventory, v.state.filter, v.state.outcome, v.state.query))
		Html.div("suite-hub", [
			Html.div("suite-run-heading", [
				Engine.element("h1", [Engine.test_id("suite-title")], [Engine.text_s(inventory.map(SuiteView.headline))]),
				Html.span_s(inventory.map(SuiteView.elapsed), [Engine.class("suite-elapsed")]),
			]),
			Html.p_s(inventory.map(SuiteView.counts), [Engine.class("suite-takeaway")]),
			Html.unsafe_html("div", [Engine.class("suite-timeline")], inventory.map2(token, SuiteView.timeline)),
			Html.div("tabs suite-lens-tabs", [
				SuiteView.overview_tab_link(Suite, "checks", active_tab, token, "Checks", go),
				SuiteView.overview_tab_link(Modules, "coverage", active_tab, token, "Checks by module", go),
				SuiteView.overview_tab_link(Sql, "sql", active_tab, token, "Query data (SQL)", go),
			]),
			Engine.switch(active_tab, ["checks", "coverage", "sql"], |tab| if tab == "sql" {
				SqlView.view(token, shortcut)
			} else if tab == "coverage" {
				SuiteView.matrix(data, inventory, token)
			} else {
				Html.div("suite-checks", [
					Engine.when(
						inventory.map(|all| all.len() > 2),
						|| Html.div("suite-check-tools", [
							Html.div("suite-filters", SuiteView.filters.map(|(kind, label)| Engine.when(
								data.map2(inventory, |d, all| kind.is_empty() or all.any(|r| SuiteView.effective_kind(d, r).starts_with(kind))),
								|| Html.button(label, [
									Engine.class_s(state.map(|s| if s.filter == kind { "active" } else { "" })),
									Engine.attr_s("aria-pressed", state.map(|s| if s.filter == kind { "true" } else { "false" })),
								], panel.update(|s| { ..s, filter: kind })),
								|| Engine.text(""),
							))),
							Html.select(
								Engine.const("Filter by outcome"), state.map(|s| s.outcome),
								Engine.const(Engine.Rows.distinct(SuiteView.outcomes.prepend("All outcomes"), |v| v)),
								{ key: |v| v, label: |v| v },
								[Engine.class("suite-outcome"), Engine.test_id("suite-outcome")],
								panel.set_value(|s, event| match event {
									Chose(outcome) => { ..s, outcome }
									NotOffered => s
								}),
							),
							Html.text_input(Engine.const("Search checks by name or module"), "search", state.map(|s| s.query), [
								Engine.class("suite-search"), Engine.test_id("suite-search"), Engine.attr("placeholder", "Search name or module"),
							], panel.set_value(|s, query| { ..s, query })),
							Html.span_s(shown.map2(inventory, |rows, all| "${rows.len().to_str()} of ${all.len().to_str()}"), [
								Engine.class("suite-match-count"), Engine.test_id("suite-match-count"), Engine.attr("role", "status"),
							]),
							Engine.when(state.map(|s| s != SuiteView.initial), || Html.button("Reset filters", [
								Engine.class("suite-reset"), Engine.test_id("suite-reset"),
							], panel.update(|_| SuiteView.initial)), || Engine.text("")),
						]),
						|| Engine.text(""),
					),
					Engine.when(shown.map2(inventory, |rows, all| rows.is_empty() and !all.is_empty()), || Html.p("No checks match these filters.", "muted"), || Engine.text("")),
					Html.div("", SuiteView.outcomes.map(|label| {
						rows = shown.map(|all| all.keep_if(|row| SuiteView.group(row) == label))
						Engine.when(rows.map(|rs| !rs.is_empty()), || Html.div("suite-group", [
							Engine.element("h2", [], [Engine.text_s(rows.map(|rs| "${label} (${rs.len().to_str()})"))]),
							Html.div("suite-ledger", [
								Engine.each(rows.map(|xs| Engine.Rows.distinct(xs, |r| Decode.text(r, "target_id"))), |r| SuiteView.check_row(data.lift_row(), r.field(|row| row), token.lift_row())),
							]),
						]), || Engine.text(""))
					})),
					SuiteView.related_evidence(data, inventory, shown, token),
				])
			}),

		])
	}
}
