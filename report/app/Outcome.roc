import Clock
import Decode
import GrowthLimit
import Fmt

## The only place that turns recorded codes into words. Every page asks here
## for the badge, the colour and the sentence, so one result never reads
## differently in two places.
##
## The words follow the evidence. A result that covers part of the space is
## never "Passed", and anything this module does not recognise is
## "Not recorded".
Outcome := [].{
	Tone : [Good, Caution, Bad, Neutral]
	Reading : { is : Outcome.Group, badge : Str, tone : Outcome.Tone, sentence : Str }
	Words : { text : Str, tone : Outcome.Tone }

	## How a check ended. The badge, the filter, the counts and the headline
	## all follow from it, so a word on a row is a word in the filter.
	## `Partial` passed with part of its evidence missing. `NoRecording` is a
	## trace target without a recording, and `Nil` any other check that had
	## nothing to check. `Measured` recorded costs and judged no claim, so it is
	## never counted as passed. `NoResult` is for a run that nobody can place.
	Group : [Failed, Inconclusive, Stopped, Partial, Running, Pending, NoResult, NotRun, NoRecording, Nil, Limited, Passed, Measured, Unrecorded]

	## Whether the run can still add results. A recording marked as running may
	## belong to a run that was killed. When the server cannot tell, `Open`
	## claims neither.
	Run : [Ended, Stopped, Going, Open]

	## How much a limit matters, the most first. `Scope` is what a check of its
	## kind never covers, and does not weaken the result.
	Weight : [MayBeWrong, Distorted, Incomplete, Scope]

	## `text` is an entry of a list. `says` is the same as a sentence of its own.
	## `shared` is the part that other checks can have in common, and `figure`
	## is what is this check's own, so that a list can say `shared` once.
	Limit : { weight : Outcome.Weight, text : Str, says : Str, shared : Str, figure : Str }

	## `extent` says how much was covered. For a model it is the recorded
	## extent. For a proof it is "Proved", "ProvedUnchecked", "ListCut" or
	## "Answered". A fuzz check may have only examples or no input evidence. See
	## `Outcome.extent_of`. `reason` is the most specific sentence known; empty
	## gives a general one.
	of : { kind : Str, status : Str, trust : Str, extent : Str, reason : Str } -> Outcome.Reading
	of = |r| {
		say = |badge, tone, general| {
			is: match tone {
				Good => if Outcome.measures(r.kind) {
					Measured
				} else {
					Passed
				}
				Caution => Limited
				Bad => Failed
				Neutral => Unrecorded
			},
			badge,
			tone,
			sentence: Outcome.stop(
				if r.reason.is_empty() {
					general
				} else {
					r.reason
				},
			),
		}
		match r.status {
			"pending" => { is: NoResult, badge: "No result", tone: Neutral, sentence: "This target has not started. ${Outcome.open_run}" }
			"running" => { is: NoResult, badge: "No result", tone: Neutral, sentence: "This target has not finished. ${Outcome.open_run}" }
			"waiting" => { is: Pending, badge: "Pending", tone: Neutral, sentence: "This target has not started yet." }
			"going" => { is: Running, badge: "Running", tone: Neutral, sentence: "This target is running now." }
			"not_run" => { is: NotRun, badge: "Not run", tone: Caution, sentence: "The run ended before this target did, so it has no result." }
			"finding" => say("Failed", Bad, "This target failed. The recording does not say why")
			"error" => {
				is: Stopped,
				badge: "Stopped early",
				tone: Bad,
				sentence: if r.reason.is_empty() {
					"This target did not finish, and the recording does not say why."
				} else if ["did not run", "not run", "did not finish", "not started", "stopped when"].any(|text| r.reason.contains(text)) {
					Outcome.stop(r.reason)
				} else {
					Outcome.stop("This target did not finish: ${r.reason}")
				},
			}
			"nothing_to_check" => if r.kind == "trace_replay" {
				{ ..say("No recording to replay", Neutral, "The examples of this target hold no recording, so nothing was replayed"), is: NoRecording }
			} else {
				{ ..say("NIL targets to check", Caution, "This target had nothing to check, so nothing is known about it"), is: Nil }
			}
			"inconclusive" => { ..say("Inconclusive", Caution, "This target ended without an answer"), is: Inconclusive }
			"passed_bounded" => say("Checked in part", Caution, "No failure was found in the part that was checked. The rest was not checked")
			"verified" | "improved" => match r.trust {
				"degraded" => { ..say("Evidence incomplete", Caution, "No failure was recorded, but part of the evidence is missing"), is: Partial }
				"caveat" => if r.extent == "ExamplesOnly" {
					say("Examples only", Caution, "The declared examples passed. No other input was tried")
				} else if r.extent == "NoneKept" {
					say("Examples only", Caution, "The declared examples passed. Every random input was rejected, so none was checked")
				} else if Outcome.measures(r.kind) {
					say("Measured with limits", Caution, "The measurements were recorded, with a limit that the recording does not name")
				} else {
					say("Checked with limits", Caution, "No failure was found, but the target has a limit that the recording does not name")
				}
				"full" => Outcome.complete(r.kind, r.extent, say)
				_ => Outcome.unrecorded
			}
			_ => Outcome.unrecorded
		}
	}

	## Only a verified result with full trust reaches this.
	complete : Str, Str, (Str, Outcome.Tone, Str -> Outcome.Reading) -> Outcome.Reading
	complete = |kind, extent, say| match kind {
		"solve" => match extent {
			"Proved" => say("Proved", Good, "No input in the declared ranges breaks the claim")
			"ProvedUnchecked" => say("Checked with limits", Caution, "The claim was proved, but not whether any input meets its conditions. If none does, the proof says nothing")
			"ListCut" => say("Checked in part", Caution, "The list of solutions stopped at its limit, so there may be more")
			"Answered" => say("Answered", Good, "Every question to the solver got the expected answer")
			_ => Outcome.unrecorded
		}
		"model_explore" => match extent {
			"Exhausted" => say("Passed", Good, "Every state the model can reach was checked, and no rule was broken")
			"Proved" => say("Proved", Good, "The rules hold in every state the model can reach")
			"Bounded" => say("Checked in part", Caution, "No rule was broken in the states that were checked. The search stopped before it had checked every state")
			"Conditional" => say("Checked with limits", Caution, "No rule was broken, but the search relies on an assumption that was not checked")
			_ => Outcome.unrecorded
		}
		"fuzz" => if extent == "ExamplesOnly" {
			say("Examples only", Caution, "The declared examples passed. No other input was tried")
		} else if extent == "NoneKept" {
			say("Examples only", Caution, "The declared examples passed. Every random input was rejected, so none was checked")
		} else {
			say("Passed", Good, "No input failed in this run. Other inputs may still fail")
		}
		"trace_replay" => say("Passed", Good, "The recorded run follows the model")
		"model_mutants" | "fuzz_mutants" => say("Passed", Good, "Every deliberate fault was caught")
		"bench_workload" | "bench_scenario" | "profile" => say("Measured", Good, "The measurements were recorded")
		_ => Outcome.unrecorded
	}

	unrecorded : Outcome.Reading
	unrecorded = { is: Unrecorded, badge: "Not recorded", tone: Neutral, sentence: "The recording does not say how this target ended." }

	measures : Str -> Bool
	measures = |kind| ["bench_workload", "bench_scenario", "profile"].contains(kind)

	## The CSS class for a tone. `suite-badge`, chips and table cells share it.
	tone_class : Outcome.Tone -> Str
	tone_class = |tone| match tone {
		Good => "good"
		Caution => "limited"
		Bad => "bad"
		Neutral => "plain"
	}

	## End a sentence without adding a second full stop.
	stop : Str -> Str
	stop = |raw| {
		text = raw.trim()
		if text.is_empty() or [".", "!", "?", "…"].any(|end| text.ends_with(end)) {
			text
		} else {
			"${text}."
		}
	}

	kind_name : Str -> Str
	kind_name = |kind| match kind {
		"solve" => "Proof"
		"model_explore" => "Model"
		"model_mutants" => "Model mutants"
		"fuzz" => "Fuzz"
		"trace_replay" => "Trace"
		"fuzz_mutants" => "Fuzz mutants"
		"bench_workload" => "Benchmark"
		"bench_scenario" => "Benchmark scenario"
		"profile" => "Profile"
		_ => "Target"
	}

	# ---------------------------------------------------------------- numbers

	## The number of a target in this recording. It is the recorded id, so it
	## stays the same in every order and under every filter.
	## The CSS class of the sign beside a result. Each sign has its own shape, so
	## that a result is never told by colour alone.
	sign : Outcome.Group -> Str
	sign = |group| match group {
		Failed => "is-failed"
		Inconclusive => "is-unclear"
		Stopped => "is-stopped"
		Partial | Limited => "is-partial"
		Passed => "is-passed"
		Measured => "is-measured"
		Running | Pending => "is-open"
		NoResult | NotRun | NoRecording | Nil | Unrecorded => "is-nothing"
	}

	number : Decode.Row -> Str
	number = |row| {
		id = Decode.text(row, "target_id")
		if id.count_utf8_bytes() == 1 {
			"0${id}"
		} else {
			id
		}
	}

	numbered : Decode.Row -> Str
	numbered = |row| "Target ${Outcome.number(row)}"

	expect ["7", "12", "104"].map(|id| Outcome.numbered([("target_id", id)])) == ["Target 07", "Target 12", "Target 104"]

	# ---------------------------------------------------------------- rows

	## A trace target is recorded as a fuzz target with a note.
	kind_of : Decode.Slice, Decode.Row -> Str
	kind_of = |data, row| {
		known = Decode.text(row, "reading_kind")
		if !known.is_empty() {
			return known
		}
		id = Decode.text(row, "target_id")
		is_trace = Decode.rows(data, "notes").any(|n| Decode.text(n, "code") == "trace_target" and (Decode.text(n, "target_id") == id or Decode.text(n, "target_id").is_empty()))
		if is_trace and Decode.text(row, "kind") == "fuzz" {
			"trace_replay"
		} else {
			Decode.text(row, "kind")
		}
	}

	## The one place that says whether a run is over. `writer_gone` is 1 when
	## the run never finished and its process is gone, 0 when that process
	## still runs, and empty when the server cannot tell.
	run_of : Decode.Slice -> Outcome.Run
	run_of = |data| match Decode.text(Decode.first(data, "run_meta"), "status") {
		"" => Open
		"running" => match Decode.text(Decode.first(data, "report_file"), "writer_gone") {
			"0" => Going
			"1" => Ended
			_ => Open
		}
		"interrupted" => Stopped
		_ => Ended
	}

	open_run = "The run did not finish, or is still going."

	## The recorded status. A check without a result in a run that is over was
	## not run, and nor was one that the reader interrupted: the view
	## `v_not_run` has the same rule. Whatever else stopped a check from
	## outside, it did not finish, so it cannot count as passed.
	status_of : Decode.Slice, Decode.Row -> Str
	status_of = |data, row| {
		recorded = Decode.text(row, "status")
		cause = Decode.text(row, "stopped_by")
		if cause == "interrupted" {
			return "not_run"
		}
		if !cause.is_empty() and ["verified", "improved", "passed_bounded"].contains(recorded) {
			return "error"
		}
		if !["pending", "running"].contains(recorded) {
			return recorded
		}
		match Outcome.run_of(data) {
			Open => recorded
			Going => if recorded == "running" {
				"going"
			} else {
				"waiting"
			}
			_ => "not_run"
		}
	}

	## The answer for the whole run, with the reading of each target in its row.
	## `target` and `kind_of` find it there and do not work it out again.
	prepared : Decode.Slice -> Decode.Slice
	prepared = |data| data.map(
		|(key, rows)| if key != "targets" {
			(key, rows)
		} else {
			(
				key,
				rows.map(
					|row| {
						r = Outcome.read(data, row)
						is = Outcome.groups_known.find_first(|(_, group)| group == r.is).map_ok(|(name, _)| name) ?? ""
						[
							("reading_kind", Outcome.kind_of(data, row)),
							("reading_is", is),
							("reading_tone", Outcome.tone_class(r.tone)),
							("reading_badge", r.badge),
							("reading_sentence", r.sentence),
						].concat(row)
					},
				),
			)
		},
	)

	groups_known : List((Str, Outcome.Group))
	groups_known = [("failed", Failed), ("inconclusive", Inconclusive), ("stopped", Stopped), ("partial", Partial), ("running", Running), ("pending", Pending), ("no_result", NoResult), ("not_run", NotRun), ("no_recording", NoRecording), ("nil", Nil), ("limited", Limited), ("passed", Passed), ("measured", Measured), ("unrecorded", Unrecorded)]

	## The reading for one row of `targets`, on the overview or its own page.
	target : Decode.Slice, Decode.Row -> Outcome.Reading
	target = |data, row| match Outcome.groups_known.find_first(|(name, _)| name == Decode.text(row, "reading_is")) {
		Ok((_, is)) => {
			tone = [Good, Caution, Bad].find_first(|t| Outcome.tone_class(t) == Decode.text(row, "reading_tone")) ?? Neutral
			{ is, badge: Decode.text(row, "reading_badge"), tone, sentence: Decode.text(row, "reading_sentence") }
		}
		Err(_) => Outcome.read(data, row)
	}

	read : Decode.Slice, Decode.Row -> Outcome.Reading
	read = |data, row| {
		status = Outcome.status_of(data, row)
		recorded = Decode.text(row, "trust_level")
		passed = ["verified", "improved"].contains(status)
		weakened = passed and recorded == "full" and Outcome.limits(data, row).any(|l| Outcome.changes_result(l.weight))
		extent = Outcome.extent_of(data, row)
		trust = if passed and ["full", "caveat"].contains(recorded) and extent == "NoInputEvidence" {
			"degraded"
		} else if weakened {
			"caveat"
		} else {
			recorded
		}
		reason = Outcome.reason_of(data, row)
		kind = Outcome.kind_of(data, row)
		Outcome.of({
			kind,
			status,
			trust,
			extent,
			# These two extents have a sentence that already names the limit.
			reason: if reason.is_empty() and passed and ["caveat", "degraded"].contains(trust) and !["ExamplesOnly", "NoneKept"].contains(extent) {
				# One build limits every profile of a run in the same way, so say
				# first what this one measured.
				measured = if (kind == "profile") Outcome.how_much(data, kind) else ""
				Str.join_with([measured, Outcome.leading_limit(data, row)].drop_if(Str.is_empty), ". ")
			} else if reason.is_empty() and status == "error" {
				Outcome.stop_cause(Decode.text(row, "stopped_by"))
			} else if reason.is_empty() and passed and trust == "full" {
				Outcome.how_much(data, kind)
			} else {
				reason
			},
		})
	}

	## What ended a check from outside, when nothing says more.
	stop_cause : Str -> Str
	stop_cause = |raw| match raw {
		"deadline" => "it reached its time limit"
		"signal" => "its process was ended from outside"
		"host" => "roc-star could not run it or save its result"
		_ => ""
	}

	extent_of : Decode.Slice, Decode.Row -> Str
	extent_of = |data, row| {
		assurance = Decode.assurance_for(data, Decode.text(row, "target_id"))
		match Decode.text(row, "kind") {
			"model_explore" => {
				recorded = Decode.text(Decode.first(data, "run"), "extent")
				if recorded.is_empty() {
					Decode.text(assurance, "model_extent")
				} else {
					recorded
				}
			}
			"solve" => {
				claims = Decode.rows(data, "claims")
				if claims.is_empty() {
					count = Decode.text(assurance, "claim_count")
					if Decode.uint(assurance, "claim_count") == 0 {
						""
					} else if Decode.uint(assurance, "enumeration_limit") > 0 {
						"ListCut"
					} else if !Decode.text(assurance, "evidence_summary").starts_with("${count}/${count} proved") {
						"Answered"
					} else if Decode.uint(assurance, "vacuity_ignored_claims") > 0 {
						"ProvedUnchecked"
					} else {
						"Proved"
					}
				} else if claims.any(Outcome.list_cut) {
					"ListCut"
				} else if claims.any(|c| Decode.text(c, "vacuity_status") == "ignored") {
					"ProvedUnchecked"
				} else if claims.all(|c| Decode.text(c, "verdict") == "Proved" and Decode.text(c, "query_kind").starts_with("prove")) {
					"Proved"
				} else {
					"Answered"
				}
			}
			"fuzz" => {
				tried = Decode.uint(assurance, "fuzz_attempted")
				if Outcome.kind_of(data, row) != "fuzz" {
					""
				} else if !Outcome.input_gap(assurance).is_empty() {
					"NoInputEvidence"
				} else if tried == 0 {
					"ExamplesOnly"
				} else if Decode.uint(assurance, "fuzz_accepted") == 0 {
					"NoneKept"
				} else {
					""
				}
			}
			_ => ""
		}
	}

	## Older recordings could say "verified" even when every input was
	## rejected. Only a recorded example or a kept input supports a pass.
	input_gap : Decode.Row -> Str
	input_gap = |a| {
		examples = Decode.uint(a, "fuzz_examples_total")
		match (Decode.uint_opt(a, "fuzz_attempted"), Decode.uint_opt(a, "fuzz_accepted")) {
			(Ok(0), _) if examples > 0 => ""
			(Ok(tried), Ok(kept)) if kept <= tried and (kept > 0 or examples > 0) => ""
			(Ok(tried), Ok(0)) if tried > 0 => "The target kept no random inputs. The recording shows no examples."
			_ => "The recording does not show which inputs the target checked."
		}
	}

	## An enumeration that reached its limit. An unreadable or missing answer
	## counts as cut, because the list cannot be called complete.
	list_cut : Decode.Row -> Bool
	list_cut = |claim| Decode.text(claim, "verdict") == "Listed" and Decode.text(Decode.object_text(Decode.text(claim, "diagnostic_json")), "exhausted") != "true"

	## The most specific sentence the recording supports. `failure_reason` is
	## written by roc-star 0.12 and later. Without it, name what the detail
	## rows show, then explain the recorded code.
	reason_of : Decode.Slice, Decode.Row -> Str
	reason_of = |data, row| {
		recorded = Outcome.told(Outcome.timed(data, row, Decode.text(row, "failure_reason")))
		why_stopped = Outcome.stopped_at(data, row)
		if !why_stopped.is_empty() {
			missed = (recorded.split_first(", and the search did not cover").map_ok(|p| p.before)) ?? recorded
			return "${why_stopped}. ${missed}"
		}
		status = Decode.text(row, "status")
		sizes = Decode.rows(data, "notes").find_first(|n| Decode.text(n, "code") == "max_growth_cannot_be_checked" and Decode.text(n, "target_id") == Decode.text(row, "target_id")) ?? []
		if status == "inconclusive" and !sizes.is_empty() {
			short = GrowthLimit.short(data, Decode.text(row, "target_id"))
			return if (short.is_empty()) Decode.text(sizes, "message") else short
		}
		if !recorded.is_empty() {
			return recorded
		}
		from_rows = if ["finding", "error", "inconclusive"].contains(status) {
			Outcome.reason_from_rows(data)
		} else {
			""
		}
		if !from_rows.is_empty() {
			return from_rows
		}
		line = Outcome.plain_line(Decode.text(row, "summary_line"))
		id = Decode.text(row, "target_id")
		if ["finding", "error", "inconclusive"].contains(status) {
			if !line.is_empty() {
				return line
			}
			assurance = Decode.assurance_for(data, id)
			total = Decode.uint(assurance, "fuzz_goals_total")
			reached = Decode.uint(assurance, "fuzz_goals_reached")
			if status == "inconclusive" and total > reached {
				return "${Fmt.plural(total - reached, "required situation was", "required situations were")} never reached"
			}
			finding = Decode.first(data, "findings")
			if !finding.is_empty() {
				return Outcome.finding_reason(finding)
			}
			repair = Decode.rows(data, "repairs").find_first(|r| Decode.text(r, "target_id") == id) ?? []
			Outcome.code(Decode.text(repair, "failure_mode"))
		} else {
			""
		}
	}

	## What a measurement covered, where the page has its rows.
	how_much : Decode.Slice, Str -> Str
	how_much = |data, kind| {
		(section, one, many) = if (kind == "profile") ("inputs", "saved input", "saved inputs") else ("cases", "case", "cases")
		count = Decode.rows(data, section).count_if(|r| Decode.uint(r, "probe_seq") == 0)
		if (count == 0 or !Outcome.measures(kind)) "" else "It measured ${Fmt.plural(count, one, many)}"
	}

	## Why a search without an answer ended, and what it had found by then. Two
	## such checks differ in this first. Only what is recorded is said: the
	## number that a search was limited to may not be.
	stopped_at : Decode.Slice, Decode.Row -> Str
	stopped_at = |data, row| {
		found = Decode.assurance_for(data, Decode.text(row, "target_id"))
		cap = Outcome.limit(Decode.text(found, "bounded_reason"))
		if Decode.text(row, "status") != "inconclusive" or Decode.text(row, "kind") != "model_explore" or Outcome.extent_of(data, row) != "Bounded" or cap.is_empty() {
			return ""
		}
		states = Decode.uint(found, "total_states")
		# The depth is the bound itself only where the steps were the limit.
		depth = if (Decode.text(found, "bounded_reason") == "max_steps") Decode.uint(Decode.first(data, "run"), "max_depth_reached") else 0
		"The search stopped at ${cap}${if (depth == 0) "" else ", ${Fmt.plural(depth, "step", "steps")} from the start,"}${
			if states == 0 {
				""
			} else {
				" after finding ${Fmt.plural(states, "state", "states")}"
			}
		}"
	}

	## The reason that roc-star recorded, in the words of the report where the
	## record is a formula.
	told : Str -> Str
	told = |recorded| if recorded.starts_with("This target declares no recording;") {
		# What to do about it is under "What to do next".
		"This target declares no recording"
	} else if recorded.starts_with("Not profiled: an input crashed with") {
		recorded.replace_first("Not profiled: an input", "Profiling stopped when an input")
	} else {
		Outcome.over_budget(recorded) ?? recorded
	}

	## roc-star writes "Time grows" for each of its clocks. The fit that broke
	## the limit names the one that was compared.
	timed : Decode.Slice, Decode.Row, Str -> Str
	timed = |data, row, reason| match reason.split_first("Time grows ") {
		Ok({ before: "", after }) => {
			own = |r| ["", Decode.text(row, "target_id")].contains(Decode.text(r, "target_id"))
			over = Decode.rows(data, "growth").concat(Decode.rows(data, "bench_limits")).find_first(|r| own(r) and Decode.text(r, "max_growth_over") == "1") ?? []
			if over.is_empty() {
				reason
			} else {
				"${Fmt.metric_label(Decode.text(over, "metric"))} grows ${after}"
			}
		}
		_ => reason
	}

	expect {
		row = [("target_id", "7")]
		page = |key, metric| [(key, [[("target_id", "7"), ("metric", metric), ("max_growth_over", "1")]])]
		said = |data| Outcome.timed(data, row, "Time grows quadratically with size, over the declared Linear limit")
		said(page("growth", "cpu_ns")).starts_with("CPU time grows quadratically") and said(page("bench_limits", "ns")).starts_with("Wall time grows") and said([]).starts_with("Time grows")
	}

	## "`allocs` is 15, over its budget of 1".
	over_budget : Str -> Try(Str, [NotOne])
	over_budget = |text| {
		(name, rest) = match text.split_on("`") {
			["", metric, after] => (metric, after)
			_ => return Err(NotOne)
		}
		measured = rest.split_first(", over its budget of ") ? |_| NotOne
		value = measured.before.drop_prefix(" is ")
		per_byte = name.ends_with(" per byte")
		(verb, one, many) = match name.drop_suffix(" per byte") {
			"allocs" => ("used", "allocation", "allocations")
			"instructions" => ("ran", "instruction", "instructions")
			"alloc-bytes" => ("requested", "byte", "bytes")
			"peak-live-bytes" => ("held at most", "byte", "bytes")
			"realloc-moved-bytes" => ("copied", "byte", "bytes")
			"stack-bytes" => ("used", "byte of stack", "bytes of stack")
			"ns" => ("took", "ns", "ns")
			_ => return Err(NotOne)
		}
		Ok(
			"The input ${verb} ${value} ${
				if value == "1" {
					one
				} else {
					many
				}
			}${
				if per_byte {
					" for each byte of its size"
				} else {
					""
				}
			}. The budget was ${measured.after}",
		)
	}

	expect Outcome.told("`allocs` is 15, over its budget of 1") == "The input used 15 allocations. The budget was 1"
	expect Outcome.told("`alloc-bytes per byte` is 98.5, over its budget of 64") == "The input requested 98.5 bytes for each byte of its size. The budget was 64"
	expect ["`allocs` is over its budget of 1", "`allocs` is cheap", "A rule was broken", "`new-cost` is 3, over its budget of 1"].all(|text| Outcome.told(text) == text)

	## Runner output that is a path or a repeated status says nothing.
	plain_line : Str -> Str
	plain_line = |raw| {
		line = raw.trim()
		if line.starts_with("Report: ") or ["passed", "verified", "improved", "finding", "error", "inconclusive", "passed_bounded"].contains(line) {
			""
		} else if line == "Mutant target declared zero mutants." {
			"No mutants are declared, so nothing was tested"
		} else if line.starts_with("Baseline failed") {
			"The original code did not pass its own check, so its mutants were not run"
		} else if line.starts_with("bench: measuring ") {
			""
		} else if line == "Target exceeded its deadline" {
			"it reached its time limit"
		} else if line.contains(" mutants killed") {
			match ((line.split_first(" mutants killed").map_ok(|p| p.before)) ?? "").split_on("/") {
				[caught, total] => "${caught} of ${total} deliberate faults were caught"
				_ => ""
			}
		} else {
			line.replace_each("[roc crashed] ", "").replace_each("[roc expect failed] ", "")
		}
	}

	reason_from_rows : Decode.Slice -> Str
	reason_from_rows = |data| {
		run = Decode.first(data, "run")
		if !run.is_empty() {
			broken = Decode.rows(data, "rules").find_first(|r| ["violated", "unfulfilled", "stranded"].contains(Decode.text(r, "verdict"))) ?? []
			name = Decode.text(broken, "name")
			trace = Decode.rows(data, "traces").keep_if(|r| Decode.text(r, "trace_purpose") != "goal_witness")
			steps = trace.len().max(1) - 1
			after = if steps == 0 {
				"in a starting state"
			} else {
				"after ${Fmt.plural(steps, "step", "steps")}"
			}
			if !name.is_empty() {
				return match Decode.text(broken, "verdict") {
					"unfulfilled" => "Rule `${name}` can be put off forever"
					_ => "Rule `${name}` is broken ${after}"
				}
			}
			missed = Decode.rows(data, "rules").keep_if(|r| ["unreached", "unreached_bounded"].contains(Decode.text(r, "verdict")))
			if !missed.is_empty() {
				return "Goal `${Decode.text(missed.first() ?? [], "name")}` was not reached"
			}
			untested = Decode.rows(data, "rules").find_first(|r| Decode.text(r, "verdict") == "vacuous") ?? []
			if !untested.is_empty() {
				return "Rule `${Decode.text(untested, "name")}` was not tested, because its trigger never held"
			}
			verdict = Decode.text(run, "verdict")
			if verdict == "Vacuous" or (verdict == "Holds" and Decode.text(run, "total_steps") == "0") {
				return "No step was taken, so no rule was tested"
			}
			if verdict == "Crashed" {
				last_step = trace.last() ?? []
				event = Decode.text(last_step, "event_name")
				return if event.is_empty() {
					"The model crashed ${after}"
				} else {
					"The model crashed on event `${event}` ${after}"
				}
			}
			if verdict == "Holds" and Decode.text(run, "extent") == "Conditional" {
				return "No rule was broken, but the search relies on an assumption that was not checked"
			}
			return Outcome.code(verdict)
		}
		wrong = Decode.rows(data, "claims").find_first(
			|c| {
				words = Outcome.claim_words(c)
				words.tone == Bad
			},
		)
		unsettled = Decode.rows(data, "claims").find_first(|c| Outcome.claim_words(c).tone == Caution)
		match (wrong, unsettled) {
			(Ok(c), _) => return Outcome.claim_reason(c, Decode.rows(data, "variables"))
			(Err(_), Ok(c)) => return Outcome.claim_reason(c, [])
			_ => {}
		}
		grown = Decode.rows(data, "growth").find_first(|r| Decode.text(r, "max_growth_over") == "1") ?? []
		if !grown.is_empty() {
			return "${Fmt.metric_label(Decode.text(grown, "metric"))} grows faster than its declared limit of ${Decode.text(grown, "max_growth_declared")}. Measured growth: ${Decode.text(grown, "class")}"
		}
		failed_rule = Decode.rows(data, "trace_rules").find_first(|r| Decode.text(r, "passed") == "0") ?? []
		if !failed_rule.is_empty() {
			return Outcome.trace_rule(failed_rule, Outcome.example_name(data, failed_rule))
		}
		finding = Decode.first(data, "findings")
		if !finding.is_empty() {
			return if Outcome.bare(finding) {
				""
			} else {
				Outcome.finding_reason(finding)
			}
		}
		example = Decode.rows(data, "examples").find_first(|e| Decode.text(e, "outcome") == "failed") ?? []
		if !example.is_empty() {
			why = Outcome.code(Decode.text(example, "finding_kind"))
			return if why.is_empty() {
				"Example `${Decode.text(example, "name")}` failed"
			} else {
				"Example `${Decode.text(example, "name")}` failed. ${why}"
			}
		}
		goal = Decode.rows(data, "goals").find_first(|g| Decode.text(g, "reached") == "0") ?? []
		if !goal.is_empty() {
			"Goal `${Outcome.goal_name(Decode.text(goal, "name"))}` was not reached"
		} else {
			""
		}
	}

	example_name : Decode.Slice, Decode.Row -> Str
	example_name = |data, row| {
		id = Decode.text(row, "example_id")
		if id.is_empty() {
			""
		} else {
			Decode.text(Decode.rows(data, "examples").find_first(|e| Decode.text(e, "example_id") == id) ?? [], "name")
		}
	}

	goal_name : Str -> Str
	goal_name = |raw| raw.replace_each("crash:", "")

	## A finding whose message only repeats its code.
	bare : Decode.Row -> Bool
	bare = |finding| {
		message = Decode.text(finding, "message")
		message.is_empty() or message == Decode.text(finding, "finding_kind")
	}

	## The first line of what a failing input reported.
	finding_reason : Decode.Row -> Str
	finding_reason = |finding| {
		message = Decode.text(finding, "message")
		kind_code = Decode.text(finding, "finding_kind")
		expected = Decode.text(finding, "contract_expected")
		metric = Decode.text(finding, "budget_metric")
		if !expected.is_empty() {
			actual = Decode.text(finding, "contract_actual")
			return "A crash with `${expected}` was expected, but ${
				if actual.is_empty() {
					"there was no crash"
				} else {
					"the crash was `${actual}`"
				}
			}"
		}
		if !metric.is_empty() {
			amount = |key| match Decode.number(finding, key) {
				Ok(n) => Fmt.metric_value(n, metric)
				Err(_) => "an amount that was not recorded"
			}
			return "An input went over its budget for `${Fmt.metric_label(metric)}`: it used ${amount("budget_value")} and ${amount("budget_limit")} is allowed"
		}
		if Outcome.bare(finding) {
			Outcome.code(kind_code)
		} else {
			Outcome.plain_line(message)
		}
	}

	expect Outcome.finding_reason([("finding_kind", "roc_crash"), ("message", "Example contract failed"), ("contract_expected", "boom")]) == "A crash with `boom` was expected, but there was no crash"

	claim_reason : Decode.Row, List(Decode.Row) -> Str
	claim_reason = |claim, variables| {
		id = Decode.text(claim, "claim_id")
		name = Decode.text(claim, "name")
		inputs = variables.keep_if(|v| Decode.text(v, "claim_id") == id and ["", "0"].contains(Decode.text(v, "solution_index")) and !Decode.text(v, "value_u64").is_empty())
		shown = Str.join_with(inputs.take_first(4).map(Outcome.assignment), ", ")
		at = if shown.is_empty() {
			""
		} else {
			" for ${shown}${
				if inputs.len() > 4 {
					" and ${(inputs.len() - 4).to_str()} more"
				} else {
					""
				}
			}"
		}
		match Decode.text(claim, "verdict") {
			"Refuted" => "`${name}` is false${at}"
			"Crashes" => "`${name}` crashes or overflows${at}"
			"Found" => "`${name}` has a solution${at}, but none was expected"
			_ => {
				why = Outcome.claim_sentence(claim)
				if why.is_empty() {
					""
				} else {
					"`${name}`: ${why}"
				}
			}
		}
	}

	assignment : Decode.Row -> Str
	assignment = |v| {
		value = if Decode.text(v, "sort") == "flag" {
			if Decode.text(v, "value_u64") == "1" {
				"True"
			} else {
				"False"
			}
		} else {
			signed = Decode.text(v, "signed_i64")
			if Decode.text(v, "value_u64").is_empty() {
				"not recorded"
			} else if Decode.text(v, "range_lo").starts_with("-") and !signed.is_empty() {
				signed
			} else {
				Decode.text(v, "value_u64")
			}
		}
		"${Decode.text(v, "name")} = ${value}"
	}

	# --------------------------------------------------------------- codes

	## One sentence for a recorded verdict or finding kind. Unknown codes give
	## "", so a reader never sees the raw code as an explanation.
	code : Str -> Str
	code = |raw| match raw {
		"Violated" | "violated" => "A rule was broken"
		"Deadlock" => "The model reached a state with no further events, which a rule forbids"
		"Unfulfilled" => "Something that must happen can be put off forever"
		"Unreached" => "A required situation was never reached"
		"Stranded" => "The model can reach a state from which a required state is out of reach"
		"Crashed" => "The model crashed during a step"
		"KeyCollision" => "Two different states were given the same key, so the search may have skipped states"
		"Broken" => "The model breaks its own rules at the start"
		"Stuck" => "The proof found a state with no further events"
		"NotInductive" => "The rule holds so far but does not follow from one step to the next, so it was not proved"
		"StepCrashes" | "InductiveCrashes" | "BaseCrashes" => "A step crashes for some values"
		"WeakProgressWitness" => "The declared measure of progress does not go down on every step"
		"VacuousAction" => "An event can never happen, so proving something about it says nothing"
		"PorUnsound" => "The search was told to skip event orders that do matter"
		"Refuted" => "An input makes the claim false"
		"Crashes" => "An input makes the claim crash or overflow"
		"Vacuous" => "No input meets the claim's conditions, so proving it says nothing"
		"Found" => "A solution was found where none was expected"
		"None" => "No solution exists where one was expected"
		"GaveUp" => "The solver reached its work limit before it found an answer"
		"Incomplete" => "The claim was not broken, but its conditions could not all be checked"
		"Disabled" => "One of the claim's conditions is always false, so the claim was not checked"
		"InvalidProof" => "The solver's proof failed an independent check. This is a fault in roc-star, not in your code"
		"Disagreement" => "The solver's answer did not hold when run with real values. This is a fault in roc-star, not in your code"
		"Problem" => "The claim could not be given to the solver"
		"roc_crash" => "The code crashed or failed on an input"
		"assertion" => "An expect failed"
		"leak" => "Memory was not freed"
		"timeout" => "An input did not finish within the time limit"
		"oom" => "An input used more memory than allowed"
		"trace_violation" => "The recorded events broke a trace rule"
		"performance_budget" => "An input used more than its budget"
		"invalid_observation" => "The check used an observation in a way roc-star does not allow"
		"native_crash" => "The process crashed outside Roc code"
		"infrastructure_error" => "The check itself could not run"
		"nothing_to_check" => "The target had nothing to check"
		"survived_mutants" => "A deliberate fault was not caught"
		"dead_events" => "An event could never happen"
		"bench_case_failed" => "A benchmark case failed"
		"max_growth_exceeded" => "The cost grows faster than its declared limit"
		_ => ""
	}

	## What a finding is called in a list.
	finding_kind : Str -> Str
	finding_kind = |raw| match raw {
		"roc_crash" => "Crash"
		"assertion" => "Failed expect"
		"leak" => "Memory leak"
		"timeout" => "Time limit"
		"oom" => "Memory limit"
		"trace_violation" => "Trace rule"
		"performance_budget" => "Budget"
		"invalid_observation" => "Invalid observation"
		"native_crash" => "Native crash"
		"infrastructure_error" => "Could not run"
		"nothing_to_check" => "Nothing to check"
		_ => "Failure"
	}

	rule_kind : Str -> Str
	rule_kind = |raw| match raw {
		"always" => "Must always hold"
		"step_always" => "Must hold for every step"
		"at_rest" => "Must hold when no event is possible"
		"always_reachable" => "Must always stay reachable"
		"eventually" => "Must happen in the end"
		"leads_to" => "Must always be followed by its result"
		"weakly_fair" | "strongly_fair" => "Assumed to keep happening"
		"sometimes" => "Must be reached at least once"
		"step_sometimes" => "Must be taken at least once"
		_ => "Not recorded"
	}

	## `held` counts only after a full search. Recordings before 0.12 wrote it
	## for a bounded search too, so the extent decides.
	rule_verdict : { verdict : Str, extent : Str } -> Outcome.Words
	rule_verdict = |r| match r.verdict {
		"held" => match r.extent {
			"Exhausted" => { text: "Holds in every state", tone: Good }
			"Proved" => { text: "Proved", tone: Good }
			"Bounded" => { text: "Not broken in the part checked", tone: Caution }
			"Conditional" => { text: "Not broken, but relies on an assumption", tone: Caution }
			_ => { text: "Not broken before the search stopped", tone: Caution }
		}
		"bounded" => { text: "Not broken in the part checked", tone: Caution }
		"conditional" => { text: "Not broken, but relies on an assumption", tone: Caution }
		"reached" => { text: "Reached", tone: Good }
		"violated" => { text: "Broken", tone: Bad }
		"stranded" => { text: "Can become unreachable", tone: Bad }
		"unfulfilled" => { text: "Can be put off forever", tone: Bad }
		"unreached" => if r.extent == "Exhausted" {
			{ text: "Never reached", tone: Bad }
		} else {
			{ text: "Not reached in the part checked", tone: Caution }
		}
		"unreached_bounded" => { text: "Not reached in the part checked", tone: Caution }
		"vacuous" => { text: "Not tested: its trigger never held", tone: Caution }
		"assumption" => { text: "Assumed, not checked", tone: Neutral }
		"unchecked" => { text: "Not checked", tone: Caution }
		_ => { text: "Not recorded", tone: Neutral }
	}

	claim_words : Decode.Row -> Outcome.Words
	claim_words = |c| {
		proof = Decode.text(c, "query_kind").starts_with("prove")
		expected = Decode.text(c, "expect_mode")
		match Decode.text(c, "verdict") {
			"Proved" => if !proof {
				{ text: "Not recorded", tone: Neutral }
			} else if Decode.text(c, "vacuity_status") == "ignored" {
				{ text: "Proved, conditions not checked", tone: Caution }
			} else {
				{ text: "Proved", tone: Good }
			}
			"Refuted" => { text: "False", tone: Bad }
			"Crashes" => { text: "Crashes or overflows", tone: Bad }
			"Vacuous" => { text: "No input meets its conditions", tone: Bad }
			"Found" => if expected == "Unsatisfiable" {
				{ text: "Unexpected solution", tone: Bad }
			} else {
				{ text: "Solution found", tone: Good }
			}
			"None" => if expected == "Satisfiable" {
				{ text: "No solution, but one was expected", tone: Bad }
			} else {
				{ text: "No solution exists", tone: Good }
			}
			"Listed" => if Outcome.list_cut(c) {
				{ text: "List cut at its limit", tone: Caution }
			} else {
				{ text: "All solutions listed", tone: Good }
			}
			"GaveUp" => { text: "No answer", tone: Caution }
			"Incomplete" => { text: "Conditions not fully checked", tone: Caution }
			"Disabled" => { text: "Not checked", tone: Caution }
			"InvalidProof" | "Disagreement" => { text: "Fault in roc-star", tone: Bad }
			"Problem" => { text: "Could not be checked", tone: Bad }
			_ => { text: "Not recorded", tone: Neutral }
		}
	}

	claim_sentence : Decode.Row -> Str
	claim_sentence = |c| match Decode.text(c, "verdict") {
		"Proved" => if Decode.text(c, "vacuity_status") == "ignored" {
			"No input breaks the claim, but whether any input meets its conditions was not checked"
		} else {
			"No input in the declared ranges breaks the claim"
		}
		"Found" => if Decode.text(c, "expect_mode") == "Unsatisfiable" {
			Outcome.code("Found")
		} else {
			"The solver found the solution below"
		}
		"None" => if Decode.text(c, "expect_mode") == "Satisfiable" {
			Outcome.code("None")
		} else {
			"No input in the declared ranges is a solution"
		}
		"Listed" => if Outcome.list_cut(c) {
			"The list stopped at its limit, so there may be more solutions"
		} else {
			"The list holds every solution in the declared ranges"
		}
		"" => ""
		other => Outcome.code(other)
	}

	baseline : Str -> Outcome.Words
	baseline = |raw| match raw {
		"matched" => { text: "Same as the baseline", tone: Good }
		"improved" => { text: "Lower than the baseline", tone: Good }
		"exceeded" => { text: "Above the baseline", tone: Bad }
		"changed" => { text: "Input changed, not compared", tone: Caution }
		"unbaselined" => { text: "No baseline saved", tone: Neutral }
		_ => { text: "Not recorded", tone: Neutral }
	}

	mutant : Decode.Row -> Outcome.Words
	mutant = |m| match Decode.text(m, "outcome") {
		"Killed" => { text: "Caught", tone: Good }
		"KilledByCrash" => { text: "Caught by a crash", tone: Good }
		"Survived" => { text: "Not caught", tone: Bad }
		"BoundedMiss" => { text: "Not caught in the part checked", tone: Caution }
		"TimedOut" => { text: "Time limit", tone: Caution }
		"InvalidReduction" => { text: "Search shortcut not valid", tone: Bad }
		"Inconclusive" => { text: "No answer", tone: Caution }
		"Error" => { text: "Did not finish", tone: Bad }
		"NotTried" => { text: "Not tried", tone: Caution }
		"" => { text: "Not run", tone: Caution }
		_ => { text: "Not recorded", tone: Neutral }
	}

	## How a mutant was caught, or why its run did not finish.
	mutant_reason : Decode.Row -> Str
	mutant_reason = |m| {
		rule = Decode.text(m, "primary_rule")
		how = match Decode.text(m, "kill_kind") {
			"" => ""
			"Violated" => "Broke a rule"
			"GoalUnreached" | "Unreached" => "Missed a goal"
			"Unfulfilled" => "Put off something that must happen"
			"Deadlock" => "Reached a dead end"
			"Crashed" | "roc_crash" => "Crashed"
			other => Outcome.finding_kind(other)
		}
		if how.is_empty() or rule.is_empty() {
			how
		} else {
			"${how}: `${rule}`"
		}
	}

	## Which limit ended a search.
	limit : Str -> Str
	limit = |raw| match raw {
		"max_steps" => "its step limit"
		"max_states" => "its limit on states"
		"timeout" | "deadline" | "max_time" => "its time limit"
		"" | "None" => ""
		_ => "a limit"
	}

	region : Str -> Str
	region = |raw| if raw == "$property" {
		"Whole target"
	} else {
		raw
	}

	## Which inputs a memory reading describes.
	scope : Str -> Str
	scope = |raw| match raw {
		"example" => "Example"
		"finding" => "Failing input"
		"exploration_p50" => "Typical input"
		"exploration_p95" => "95% of inputs at or below"
		"exploration_max" => "Largest seen"
		_ => "Not recorded"
	}

	trace_rule : Decode.Row, Str -> Str
	trace_rule = |r, example| {
		a = Decode.text(r, "arg_a")
		b = Decode.text(r, "arg_b")
		expected = Decode.text(r, "expected_count")
		saw = |key| if Decode.text(r, key).is_empty() {
			"an unrecorded number of times"
		} else {
			Outcome.times(Decode.uint(r, key))
		}
		place = if example.is_empty() {
			""
		} else {
			"In example `${example}`, "
		}
		rule = match Decode.text(r, "rule_kind") {
			"before" => "`${a}` must come before `${b}`"
			"count" => "`${a}` must happen ${Outcome.times(U64.from_str(expected) ?? 0)}"
			"forbidden" => "`${a}` must never happen"
			_ => "`${a}` must follow its rule"
		}
		seen = match Decode.text(r, "rule_kind") {
			"before" => "`${a}` happened ${saw("observed_a")} and `${b}` ${saw("observed_b")}"
			_ => "it happened ${saw("observed_a")}"
		}
		if Decode.text(r, "passed") == "0" {
			if Decode.text(r, "rule_kind") == "before" and Decode.uint(r, "observed_a") > 0 and Decode.uint(r, "observed_b") > 0 {
				"${place}${rule}, but the order was wrong (${seen})"
			} else {
				"${place}${rule}, but ${seen}"
			}
		} else {
			"${place}${rule}"
		}
	}

	times : U64 -> Str
	times = |n| match n {
		0 => "0 times"
		1 => "once"
		2 => "twice"
		_ => "${Fmt.grouped(n)} times"
	}

	## Whether a note weakens the result. The others belong under Details.
	## Work that a measurement skipped is recorded as information.
	is_gap : Decode.Row -> Bool
	is_gap = |note| {
		message = Decode.text(note, "message")
		noted = !["", "info"].contains(Decode.text(note, "severity")) and Decode.text(note, "code") != "solve_redundant_given"
		noted or (Decode.text(note, "code") == "worker_note" and ["skipped: ", "failed: "].any(|start| message.starts_with(start)))
	}

	changes_result : Outcome.Weight -> Bool
	changes_result = |weight| weight == MayBeWrong or weight == Distorted

	sentence_limit : Outcome.Weight, Str -> Outcome.Limit
	sentence_limit = |weight, text| {
		parts = Outcome.percentage(text)
		{ weight, text, says: text, shared: parts.shared, figure: parts.figure }
	}

	note_limit : Decode.Row -> Outcome.Limit
	note_limit = |note| {
		text = Outcome.stop(Decode.text(note, "message").replace_first("skipped: ", "").replace_first("failed: ", ""))
		can_be_wrong = ["probabilistic_state_dedup", "symmetry_assumed", "custom_key_new_states_verify", "por_active", "solve_conditional_bridge", "solve_certify_budget_exceeded", "solve_disabled_by_truth_false", "solve_vacuity_unsupported", "solve_vacuity_check_capped", "saved_example_drift", "max_growth_not_judged", "max_growth_cannot_be_checked"]
		weight = if Decode.text(note, "severity") == "error" or can_be_wrong.contains(Decode.text(note, "code")) {
			MayBeWrong
		} else {
			Incomplete
		}
		Outcome.sentence_limit(weight, text)
	}

	## What limits every measurement of the run. A recording from an older
	## roc-star holds the build in `run_meta` only, and notes it as information.
	run_limits : Decode.Slice -> List(Outcome.Limit)
	run_limits = |data| {
		instrumented = if Decode.text(Decode.first(data, "run_meta"), "instrumented") == "1" {
			[Outcome.sentence_limit(Distorted, "Fuzzing instrumentation was on, so times and CPU figures are higher than normal.")]
		} else {
			[]
		}
		debug_host = if Decode.text(Decode.first(data, "host"), "build").ends_with("+Debug") {
			[Outcome.sentence_limit(Distorted, "roc-star itself was a debug build, so times are higher than normal.")]
		} else {
			[]
		}
		# Which clock was used does not weaken what it measured.
		notes = Decode.rows(data, "notes").keep_if(|n| Decode.text(n, "target_id").is_empty() and Outcome.is_gap(n)).map(|n| { ..Outcome.note_limit(n), weight: Scope })
		instrumented.concat(debug_host).concat(notes)
	}

	## The limits of the run in the words of one target: its clock is that of
	## its kind. A benchmark without CPU times keeps the words of its recording.
	run_limits_for : Decode.Slice, Decode.Row -> List(Outcome.Limit)
	run_limits_for = |data, row| {
		clock = Clock.note(data, row)
		recorded = Decode.rows(data, "notes").find_first(|n| Decode.text(n, "code") == "no_pmu") ?? []
		untimed = Decode.text(row, "kind").starts_with("bench") and !Decode.rows(data, "cases").any(|c| !Decode.text(c, "cpu_ns").is_empty())
		if clock.is_empty() or untimed {
			Outcome.run_limits(data)
		} else {
			was = Outcome.note_limit(recorded).text
			Outcome.run_limits(data).map(|l| if (l.text == was) { ..l, text: clock } else l)
		}
	}

	expect {
		page = |cases| [("cases", cases), ("notes", [[("note_id", "1"), ("target_id", ""), ("severity", "caveat"), ("code", "no_pmu"), ("message", "Growth is of CPU time.")]])]
		said = |kind, cases| Outcome.run_limits_for(page(cases), [("kind", kind)]).map(|l| l.text)
		said("profile", []).all(|t| t.contains("wall time") and !t.contains("rowth")) and said("bench_workload", []) == ["Growth is of CPU time."] and said("bench_workload", [[("cpu_ns", "9")]]).all(|t| t.contains("measured thread"))
	}

	## What the machine did while this measurement ran.
	machine_limits : Decode.Row -> List(Outcome.Limit)
	machine_limits = |row| {
		validity = Decode.object_text(Decode.text(row, "validity_json"))
		busy = if ["1", "true"].contains(Decode.text(validity, "machine_busy")) {
			[Outcome.sentence_limit(Distorted, "The machine looked busy during the measurement, so times are less certain.")]
		} else {
			[]
		}
		drift = (Decode.number(validity, "sentinel_drift") ?? 0).abs()
		if drift > 0.05 {
			busy.append(Outcome.sentence_limit(Distorted, "The smallest case differed by ${Fmt.fixed(drift * 100, 0)}% when it ran again at the end, so times at different sizes are hard to compare."))
		} else {
			busy
		}
	}

	## A profile that stopped before its first input. What the build does to
	## figures says nothing where there are none.
	measured_nothing : Decode.Slice, Decode.Row -> Bool
	measured_nothing = |data, row| {
		here = Decode.text(row, "kind") == "profile" and Decode.text(row, "status") == "error"
		here and Decode.missing(data, ["inputs"]).is_empty() and Decode.rows(data, "inputs").is_empty() and Decode.rows(data, "weights").is_empty()
	}

	expect {
		row = [("target_id", "19"), ("kind", "profile"), ("status", "error")]
		page = |inputs| [("run_meta", [[("instrumented", "1")]]), ("inputs", inputs)]
		distorted = |inputs| Outcome.limits(page(inputs), row).any(|l| l.weight == Distorted)
		!distorted([]) and distorted([[("input_id", "1")]])
	}

	## Every limit of one check, the most important first.
	limits : Decode.Slice, Decode.Row -> List(Outcome.Limit)
	limits = |data, row| {
		measured = if Outcome.measures(Decode.text(row, "kind")) {
			if Outcome.measured_nothing(data, row) {
				[]
			} else {
				Outcome.run_limits_for(data, row).concat(Outcome.machine_limits(row))
			}
		} else {
			[]
		}
		Outcome.by_weight(measured.concat(Outcome.own_limits(data, row)))
	}

	by_weight : List(Outcome.Limit) -> List(Outcome.Limit)
	by_weight = |all| [MayBeWrong, Distorted, Incomplete, Scope].map(|weight| all.keep_if(|l| l.weight == weight)).join()

	## The limit to name beside a result that is not complete.
	leading_limit : Decode.Slice, Decode.Row -> Str
	leading_limit = |data, row| match Outcome.limits(data, row).find_first(|l| l.weight != Scope) {
		Ok(found) => {
			# The list below has the whole diagnostic of a growth limit.
			id = Decode.text(row, "target_id")
			growth = Decode.rows(data, "notes").any(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code").starts_with("max_growth_") and Outcome.note_limit(n).says == found.says)
			short = if (growth) GrowthLimit.short(data, id) else ""
			if (short.is_empty()) found.says else short
		}
		Err(_) => {
			id = Decode.text(row, "target_id")
			Decode.text(Decode.rows(data, "notes").find_first(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code") == "solve_redundant_given") ?? [], "message")
		}
	}

	## A failure keeps its own reason. This is the limit that could change it.
	limit_beside_failure : Decode.Slice, Decode.Row -> Str
	limit_beside_failure = |data, row| if Decode.text(row, "status") == "finding" {
		Outcome.limits(data, row).find_first(|l| Outcome.changes_result(l.weight)).map_ok(|l| l.says) ?? ""
	} else {
		""
	}

	## What this recording did not check, one sentence each, without the limits
	## of the whole run.
	unchecked : Decode.Slice, Decode.Row -> List(Str)
	unchecked = |data, row| Outcome.by_weight(Outcome.own_limits(data, row)).map(|l| l.text)

	## The parts of a sentence that starts with a percentage of its own, such as
	## "Only 58% of the CPU samples have a stack", as one to share and one not.
	percentage : Str -> { shared : Str, figure : Str }
	percentage = |text| match text.split_first("% of the ") {
		Ok({ before, after }) if before.starts_with("Only ") => { shared: "Only part of the ${after}", figure: "${before.drop_prefix("Only ")}%" }
		_ => { shared: text, figure: "" }
	}

	expect Outcome.percentage("Only 58% of the CPU samples have a stack.") == { shared: "Only part of the CPU samples have a stack.", figure: "58%" }

	Shared : { limit : Outcome.Limit, checks : List({ row : Decode.Row, figure : Str }) }

	## A limit on growth that was not judged comes with a long reason, which the
	## page of the target has. A list says it as the target's own sentence does.
	in_short : Decode.Slice, Decode.Row, Outcome.Limit -> Outcome.Limit
	in_short = |data, row, gap| {
		id = Decode.text(row, "target_id")
		growth = Decode.rows(data, "notes").any(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code").starts_with("max_growth_") and Outcome.note_limit(n).text == gap.text)
		reading = Outcome.target(data, row)
		if growth and reading.is != Failed and !reading.sentence.is_empty() {
			{ ..Outcome.sentence_limit(gap.weight, reading.sentence), says: gap.says }
		} else {
			gap
		}
	}

	expect {
		row = [("target_id", "26"), ("kind", "bench_workload"), ("status", "verified"), ("trust_level", "caveat")]
		note = [("target_id", "26"), ("severity", "caveat"), ("code", "max_growth_not_judged"), ("message", "The declared Linear limit was not judged against size: the times do not settle it; more sizes may.")]
		data = [("run_meta", [[("status", "ok")]]), ("notes", [note])]
		Outcome.shared_limits(data, [row]).map(|g| g.limit.text) == [Outcome.target(data, row).sentence]
	}

	## The limits of many checks, each said once with the checks that have it.
	## A limit that only one check has keeps its full text.
	shared_limits : Decode.Slice, List(Decode.Row) -> List(Outcome.Shared)
	shared_limits = |data, rows| {
		each = rows.map(|row| Outcome.own_limits(data, row).map(|l| { row, limit: Outcome.in_short(data, row, l) })).join()
		found = each.fold(
			[],
			|out, e| {
				check = { row: e.row, figure: e.limit.figure }
				if out.any(|g| g.limit.shared == e.limit.shared) {
					out.map(
						|g| if g.limit.shared == e.limit.shared {
							{ ..g, checks: g.checks.append(check) }
						} else {
							g
						},
					)
				} else {
					out.append({ limit: e.limit, checks: [check] })
				}
			},
		)
		texts = found.map(
			|g| if g.checks.len() > 1 {
				{ ..g, limit: { ..g.limit, text: g.limit.shared } }
			} else {
				{ ..g, checks: g.checks.map(|c| { ..c, figure: "" }) }
			},
		)
		[MayBeWrong, Distorted, Incomplete, Scope].map(|weight| texts.keep_if(|g| g.limit.weight == weight)).join()
	}

	## Grouping loses no figure and no check.
	expect {
		row = |id, kind| [("target_id", id), ("kind", kind), ("status", "verified"), ("trust_level", "full")]
		tried = |id, n| [("target_id", id), ("fuzz_attempted", n), ("fuzz_accepted", "2")]
		stacks = |id, text| [("target_id", id), ("severity", "caveat"), ("code", "stacks_incomplete"), ("message", text)]
		data = [("run_meta", [[("status", "ok")]]), ("assurance", [tried("1", "10"), tried("2", "20")]), ("notes", [stacks("3", "Only 58% of the CPU samples have a stack.")])]
		groups = Outcome.shared_limits(data, [row("1", "fuzz"), row("2", "fuzz"), row("3", "profile")])
		groups.map(|g| (g.limit.text, g.checks.map(|c| c.figure))) == [("Only 58% of the CPU samples have a stack.", [""]), ("Inputs the campaign did not try.", ["tried 10 and kept 2", "tried 20 and kept 2"])]
	}

	own_limits : Decode.Slice, Decode.Row -> List(Outcome.Limit)
	own_limits = |data, row| {
		match Outcome.status_of(data, row) {
			"not_run" => return [Outcome.sentence_limit(Incomplete, "The whole target. The run ended before it did.")]
			"nothing_to_check" => return [
				Outcome.sentence_limit(
					Incomplete,
					if Outcome.kind_of(data, row) == "trace_replay" {
						"The whole target. Its goals can be judged only with a recording."
					} else {
						"The whole target. There was nothing recorded for it to check."
					},
				),
			]
			"waiting" | "going" => return [Outcome.sentence_limit(Incomplete, "Whatever has no result yet. The run is still going.")]
			"pending" | "running" => return [Outcome.sentence_limit(Incomplete, "Whatever has no result yet. ${Outcome.open_run}")]
			_ => {}
		}
		id = Decode.text(row, "target_id")
		a = Decode.assurance_for(data, id)
		status = Decode.text(row, "status")
		weigh = |yes, weight, text, says| if yes {
			[{ weight, text, says, shared: text, figure: "" }]
		} else {
			[]
		}
		# An entry that names what is missing.
		when_ = |yes, text| weigh(yes, Incomplete, text, "Not checked: ${Outcome.lower_first(text)}")
		# An entry that is a sentence.
		noted = |yes, text| weigh(yes, Incomplete, text, text)
		beyond = |yes, text| weigh(yes, Scope, text, text)
		count = |key| Decode.uint(a, key)
		notes_here = |wanted| Decode.rows(data, "notes").any(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code") == wanted)
		fingerprints = Decode.text(a, "dedup_mode") == "Fingerprint128"
		own = match Outcome.kind_of(data, row) {
			"model_explore" => {
				run = Decode.first(data, "run")
				reached = Decode.text(run, "max_depth_reached")
				cap = Outcome.limit(Decode.text(a, "bounded_reason"))
				at = if reached.is_empty() {
					""
				} else {
					" ${Fmt.plural(Decode.uint(run, "max_depth_reached"), "step", "steps")} from the start"
				}
				states = Decode.uint(a, "total_states")
				proof = Decode.text(a, "model_mode").starts_with("symbolic")
				missed = Decode.rows(data, "rules").keep_if(|r| ["unchecked"].contains(Decode.text(r, "verdict")) and !(proof and Decode.text(r, "rule_kind").ends_with("sometimes"))).map(|r| "`${Decode.text(r, "name")}`")
				goals = count("goals_total")
				[
					when_(
						Outcome.extent_of(data, row) == "Bounded",
						"Anything beyond${
							if at.is_empty() {
								" the search limit"
							} else {
								at
							}
						}. The search reached ${
							if cap.is_empty() {
								"a limit"
							} else {
								cap
							}
						}${
							if states > 0 {
								" after ${Fmt.plural(states, "state", "states")}"
							} else {
								""
							}
						}.",
					),
					if Outcome.extent_of(data, row) != "Conditional" {
						[]
					} else if fingerprints {
						weigh(True, MayBeWrong, "Whether two different states shared a 128-bit fingerprint. If they did, one was skipped.", "Two different states may have shared a 128-bit fingerprint. If they did, one was skipped.")
					} else {
						weigh(True, MayBeWrong, "The assumption the search used to skip states.", "The search used an assumption to skip states, and it was not checked.")
					},
					beyond(["finding", "error"].contains(status) and Decode.text(run, "extent") != "Exhausted" and !run.is_empty(), "States beyond the failure. The search stopped when it found one."),
					when_(
						!missed.is_empty(),
						"${Str.join_with(missed.take_first(6), ", ")}${
							if missed.len() > 6 {
								" and ${(missed.len() - 6).to_str()} more"
							} else {
								""
							}
						}: the search stopped before it could check ${
							if missed.len() == 1 {
								"this rule"
							} else {
								"these rules"
							}
						}.",
					),
					when_(Decode.rows(data, "notes").any(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code") == "symbolic_goals_unchecked") or (goals > 0 and Decode.text(a, "evidence_summary").contains("goals unchecked")), "The model's goals. A proof checks them only when `check_goals` asks for it."),
					noted(count("dead_events") > 0, "${Fmt.plural(count("dead_events"), "event was", "events were")} never possible, so what they do was not checked."),
				].join()
			}
			"solve" => [
				when_(count("vacuity_ignored_claims") > 0, "Whether any input meets the conditions of ${Fmt.plural(count("vacuity_ignored_claims"), "claim", "claims")}."),
				when_(count("vacuity_incomplete_claims") > 0, "All of the conditions of ${Fmt.plural(count("vacuity_incomplete_claims"), "claim", "claims")}. The solver reached its work limit."),
				when_(count("disabled_claims") > 0, "${Fmt.plural(count("disabled_claims"), "claim", "claims")} with a condition that is always false."),
				Outcome.cut_lists(data, count("enumeration_limit") > 0),
				when_(count("necessity_skipped_claims") > 0, "Whether every condition of ${Fmt.plural(count("necessity_skipped_claims"), "claim", "claims")} is needed."),
				when_(Decode.rows(data, "claims").any(|c| ["GaveUp"].contains(Decode.text(c, "verdict"))), "${Fmt.plural(Decode.rows(data, "claims").keep_if(|c| Decode.text(c, "verdict") == "GaveUp").len(), "claim", "claims")} the solver gave up on at its work limit."),
				when_(count("certifiable_claims") > count("certified_claims"), "${Fmt.plural(count("certifiable_claims").max(count("certified_claims")) - count("certified_claims"), "proof", "proofs")} by the independent proof checker."),
				if Outcome.ranges_hold_all(data) {
					[]
				} else {
					Outcome.uncovered(data)
				},
			].join()
			"fuzz" => {
				tried = count("fuzz_attempted")
				goals = Decode.rows(data, "goals").keep_if(|g| Decode.text(g, "reached") == "0").map(|g| "`${Outcome.goal_name(Decode.text(g, "name"))}`")
				told_by_note = notes_here("fuzz_build_required")
				gap = if (["verified", "improved"].contains(status)) Outcome.input_gap(a) else ""
				[
					noted(!gap.is_empty(), gap),
					when_(
						gap.is_empty() and tried == 0 and !["pending", "running"].contains(status) and !told_by_note,
						if ["finding", "error"].contains(status) {
							"Random inputs. The target stopped before it tried any."
						} else if count("fuzz_examples_total") == 0 {
							"The recording shows no random inputs or examples."
						} else {
							"Random inputs. Only the declared examples ran."
						},
					),
					# The target page already shows both counts. Keep them in the run summary.
					beyond(gap.is_empty() and tried > 0 and Decode.uint_opt(a, "fuzz_accepted").is_ok(), "Inputs the campaign did not try. It tried ${Fmt.grouped(tried)} and kept ${Fmt.grouped(count("fuzz_accepted"))}.").map(|l| { ..l, says: "Other inputs may still fail.", shared: "Inputs the campaign did not try.", figure: "tried ${Fmt.grouped(tried)} and kept ${Fmt.grouped(count("fuzz_accepted"))}" }),
					when_(
						!goals.is_empty(),
						"${Str.join_with(goals.take_first(6), ", ")}: no passing input reached ${
							if goals.len() == 1 {
								"this goal"
							} else {
								"these goals"
							}
						}.",
					),
					when_(goals.is_empty() and count("fuzz_goals_total") > count("fuzz_goals_reached"), "${Fmt.plural(count("fuzz_goals_total").max(count("fuzz_goals_reached")) - count("fuzz_goals_reached"), "goal", "goals")} no passing input reached."),
				].join()
			}
			"model_mutants" | "fuzz_mutants" => [
				when_(Decode.text(row, "summary_line").starts_with("Baseline failed"), "Any of the deliberate faults. None was run."),
				when_(count("total_mutants") == 0 and !a.is_empty() and !Decode.text(row, "summary_line").starts_with("Baseline failed"), "Everything. No mutants are declared, so nothing tests whether the target can fail."),
				when_(count("timeouts") > 0, "${Fmt.plural(count("timeouts"), "mutant", "mutants")} that reached the time limit."),
				when_(count("bounded_misses") > 0, "${Fmt.plural(count("bounded_misses"), "mutant", "mutants")} beyond the search limit."),
			].join()
			_ => []
		}
		# A caveat note says what weakens the result, in roc-star's own words.
		# Leave out one that an entry above already says.
		said = |raw| match raw {
			"empty_mutant_inventory" => count("total_mutants") == 0 and !a.is_empty()
			"probabilistic_state_dedup" => fingerprints and Outcome.extent_of(data, row) == "Conditional"
			"symbolic_goals_unchecked" | "model_crash_recovered" | "walk_crash_recovered" => True
			_ => False
		}
		notes = Decode.rows(data, "notes")
			.keep_if(|n| Decode.text(n, "target_id") == id and Outcome.is_gap(n) and !said(Decode.text(n, "code")))
			.map(Outcome.note_limit)
		listed = own.concat(notes.keep_if(|l| !l.text.is_empty()))
		if status == "error" and listed.is_empty() {
			weigh(
				True,
				Incomplete,
				if Decode.text(row, "kind") == "profile" and Decode.text(row, "failure_reason").starts_with("Not profiled: an input crashed") and Decode.rows(data, "inputs").is_empty() {
					"The input crashed before the profiler recorded any costs."
				} else {
					"Whatever this target had left to do when it stopped."
				},
				"",
			)
		} else {
			listed.concat(Outcome.unnamed_limit(data, row, listed))
		}
	}

	## Lists of solutions that stopped at their limit. The assurance row holds
	## only whether there is one; the limit is in the claim, when it is recorded.
	cut_lists : Decode.Slice, Bool -> List(Outcome.Limit)
	cut_lists = |data, any_cut| {
		says = "The solver stopped listing solutions at its limit, so there may be more."
		claims = Decode.rows(data, "claims").keep_if(Outcome.list_cut)
		if claims.is_empty() {
			return if any_cut {
				[Outcome.sentence_limit(Incomplete, says)]
			} else {
				[]
			}
		}
		claims.map(
			|claim| {
				id = Decode.text(claim, "claim_id")
				found = Decode.rows(data, "variables").keep_if(|v| Decode.text(v, "claim_id") == id).map(|v| Decode.uint(v, "solution_index")).fold([], |seen, i| if (seen.contains(i)) seen else seen.append(i)).len()
				cap = Decode.uint(Decode.object_text(Decode.text(claim, "diagnostic_json")), "limit")
				at = if cap == 0 {
					"its limit"
				} else {
					"its limit of ${Fmt.plural(cap, "assignment", "assignments")}"
				}
				whose = if Decode.rows(data, "claims").len() > 1 {
					" for `${Decode.text(claim, "name")}`"
				} else {
					""
				}
				text = if found == 0 {
					"No solution was recorded${whose}. The solver stopped at ${at}, so there may be some."
				} else {
					"${Fmt.plural(found, "solution", "solutions")} recorded${whose}. The solver stopped at ${at}, so there may be more."
				}
				{ weight: Incomplete, text, says, shared: text, figure: "" }
			},
		)
	}

	## Whether every input of every claim could take every value of its width.
	## The width is recorded with an answer, so a claim that has no answer to
	## show does not say.
	ranges_hold_all : Decode.Slice -> Bool
	ranges_hold_all = |data| {
		claims = Decode.rows(data, "claims")
		highest = |width| U64.highest // ((0.U64).until(64 - width).fold(1, |power, _| power * 2))
		full = |v| {
			width = Decode.uint(v, "width_bits")
			in_full = width > 0 and width <= 64 and Decode.text(v, "range_lo") == "0" and Decode.text(v, "range_hi") == highest(width).to_str()
			in_full or Decode.text(v, "sort") == "flag"
		}
		!claims.is_empty() and claims.all(
			|c| {
				inputs = Decode.rows(data, "variables").keep_if(|v| Decode.text(v, "claim_id") == Decode.text(c, "claim_id"))
				!inputs.is_empty() and inputs.all(full)
			},
		)
	}

	## What the answers of the solver do not hold for. Whether there are other
	## inputs is not known here: a proof records its ranges and no width.
	uncovered : Decode.Slice -> List(Outcome.Limit)
	uncovered = |data| {
		shared = "Values outside the declared ranges, if the inputs can have any."
		text = match Outcome.range_of_all(Decode.rows(data, "claims").map(|c| Decode.text(c, "ranges_json"))) {
			Ok(range) => "Values outside the declared range, ${range}, if the input can have any."
			Err(_) => shared
		}
		[{ weight: Scope, text, says: text, shared, figure: "" }]
	}

	## The one range that every input of every claim has. Recordings before
	## 0.12.0 have no ranges.
	range_of_all : List(Str) -> Try(Str, [Mixed])
	range_of_all = |recorded| {
		inner = |json| json.drop_prefix("[[\"").drop_suffix("\"]]")
		ranges = recorded.map(|json| if (json.starts_with("[[\"") and json.ends_with("\"]]")) inner(json).split_on("\"],[\"") else [""]).join()
		match ranges {
			[first, .. as rest] if !first.is_empty() and rest.all(|r| r == first) => Ok(Str.join_with(first.split_on("\",\""), " to "))
			_ => Err(Mixed)
		}
	}

	expect Outcome.range_of_all(["[[\"0\",\"255\"]]", "[[\"0\",\"255\"],[\"0\",\"255\"]]"]) == Ok("0 to 255")
	expect Outcome.range_of_all(["[[\"0\",\"255\"],[\"0\",\"99\"]]"]) == Err(Mixed)
	expect Outcome.range_of_all(["[[\"0\",\"255\"]]", ""]) == Err(Mixed)
	expect Outcome.range_of_all(["[]"]) == Err(Mixed)
	expect Outcome.range_of_all([]) == Err(Mixed)

	## A proof over every byte does not say that there were other inputs.
	expect {
		row = [("target_id", "3"), ("kind", "solve"), ("status", "verified"), ("trust_level", "full")]
		proof = [("claim_id", "9"), ("verdict", "Proved"), ("ranges_json", "[[\"0\",\"255\"]]")]
		Outcome.unchecked([("claims", [proof])], row) == ["Values outside the declared range, 0 to 255, if the input can have any."]
	}

	## A byte that can be any byte has no input outside its range.
	expect {
		row = [("target_id", "3"), ("kind", "solve"), ("status", "finding"), ("trust_level", "full")]
		input = |hi| ("variables", [[("claim_id", "9"), ("sort", "number"), ("width_bits", "8"), ("range_lo", "0"), ("range_hi", hi)]])
		claims = |ids| ("claims", ids.map(|id| [("claim_id", id), ("verdict", "Refuted")]))
		outside = ["Values outside the declared ranges, if the inputs can have any."]
		Outcome.unchecked([claims(["9"]), input("255")], row).is_empty()
			and Outcome.unchecked([claims(["9"]), input("254")], row) == outside
			and Outcome.unchecked([claims(["9", "8"]), input("255")], row) == outside
			and Outcome.unchecked([claims(["9"])], row) == outside
	}

	## `enumeration_limit` is a flag. It is not a number of lists or solutions.
	expect {
		row = [("target_id", "3"), ("kind", "solve"), ("status", "verified"), ("trust_level", "full")]
		flag = |on| ("assurance", [[("target_id", "3"), ("claim_count", "1"), ("enumeration_limit", on)]])
		claim = |json| ("claims", [[("claim_id", "9"), ("name", "low"), ("verdict", "Listed"), ("diagnostic_json", json)]])
		found = |n| ("variables", ["0", "1", "2"].take_first(n).map(|i| [("claim_id", "9"), ("solution_index", i)]))
		said = |data| Outcome.unchecked(data, row).first() ?? ""
		said([flag("1"), claim("{\"exhausted\":false}"), found(3.U64)]) == "3 solutions recorded. The solver stopped at its limit, so there may be more."
			and said([flag("1"), claim("{\"exhausted\":false,\"limit\":1}"), found(1)]) == "1 solution recorded. The solver stopped at its limit of 1 assignment, so there may be more."
			and said([flag("1"), claim("{\"exhausted\":false}"), found(0)]) == "No solution was recorded. The solver stopped at its limit, so there may be some."
			and said([flag("0"), claim("{\"exhausted\":true}"), found(3)]) == "Values outside the declared ranges, if the inputs can have any."
			and said([flag("1")]) == "The solver stopped listing solutions at its limit, so there may be more."
	}

	## A recording can mark a check as limited and hold no reason. The page must
	## then say so, and never that nothing was left out.
	unnamed_limit : Decode.Slice, Decode.Row, List(Outcome.Limit) -> List(Outcome.Limit)
	unnamed_limit = |data, row, listed| {
		id = Decode.text(row, "target_id")
		marked = ["caveat", "degraded"].contains(Decode.text(row, "trust_level")) and ["verified", "improved", "finding"].contains(Decode.text(row, "status"))
		run = if Outcome.measures(Decode.text(row, "kind")) {
			Outcome.run_limits(data).concat(Outcome.machine_limits(row))
		} else {
			[]
		}
		named = run.concat(listed).any(|l| l.weight != Scope) or Decode.rows(data, "notes").any(|n| Decode.text(n, "target_id") == id and Decode.text(n, "code") == "solve_redundant_given")
		if marked and !named {
			[Outcome.sentence_limit(Incomplete, "The recording marks this target as limited, but does not say why.")]
		} else {
			[]
		}
	}

	lower_first : Str -> Str
	lower_first = |text| {
		bytes = text.to_utf8()
		match bytes.first() {
			Ok(b) if b >= 'A' and b <= 'Z' => Str.from_utf8_lossy(bytes.drop_first(1).prepend(b + 32))
			_ => text
		}
	}
}

## visual/fail.sqlite target 6: the finding holds only its code, and the
## check's own line says more. The overview and the page must agree.
expect {
	row = [("target_id", "6"), ("kind", "fuzz"), ("status", "finding"), ("trust_level", "full"), ("summary_line", "row changed after split and join")]
	page = [("findings", [[("finding_kind", "roc_crash"), ("message", "roc_crash")]])]
	Outcome.target(page, row).sentence == Outcome.target([], row).sentence
}

## evidence/apps/mutants.sqlite targets 1 and 4.
expect Outcome.plain_line("3/5 mutants killed (1 errored)") == "3 of 5 deliberate faults were caught"
expect Outcome.unchecked([], [("target_id", "4"), ("kind", "model_mutants"), ("status", "error"), ("summary_line", "Baseline failed or incomplete (Violated), skipped 1 mutants")]) == ["Any of the deliberate faults. None was run."]

## A recording that counts more certified claims than certifiable ones, or more
## reached goals than goals, is still readable.
expect Outcome.unchecked([("assurance", [[("target_id", "1"), ("certified_claims", "1")]])], [("target_id", "1"), ("kind", "solve"), ("status", "verified")]) == ["Values outside the declared ranges, if the inputs can have any."]
expect Outcome.unchecked([("assurance", [[("target_id", "1"), ("fuzz_attempted", "2"), ("fuzz_accepted", "2"), ("fuzz_goals_reached", "1")]])], [("target_id", "1"), ("kind", "fuzz"), ("status", "verified")]) == ["Inputs the campaign did not try. It tried 2 and kept 2."]

## Examples can pass without a progress tick. Missing counts cannot establish a pass.
expect {
	row = [("target_id", "4"), ("kind", "fuzz"), ("status", "verified"), ("trust_level", "full")]
	read = |counts| Outcome.target([("assurance", [[("target_id", "4")].concat(counts)])], row)
	none = [("fuzz_attempted", "900"), ("fuzz_accepted", "0")]
	read(none).is == Partial and read([]).is == Partial
		and read([("fuzz_attempted", "900")]).is == Partial
		and read(none.append(("fuzz_examples_total", "1"))).badge == "Examples only"
		and read([("fuzz_attempted", "0"), ("fuzz_examples_total", "1")]).badge == "Examples only"
		and read([("fuzz_attempted", "900"), ("fuzz_accepted", "1")]).is == Passed
}

## evidence/apps/tmo.sqlite target 1: a check that hung checked nothing.
expect {
	row = [("target_id", "1"), ("kind", "model_explore"), ("status", "error"), ("summary_line", "Target exceeded its deadline")]
	Outcome.unchecked([], row) == ["Whatever this target had left to do when it stopped."] and Outcome.target([], row).sentence == "This target did not finish: it reached its time limit."
}

## What stopped a check from outside is never a pass, whatever else was saved.
expect {
	read = |status, cause| Outcome.target([("run_meta", [[("status", "findings")]])], [("target_id", "1"), ("kind", "solve"), ("status", status), ("trust_level", "full"), ("stopped_by", cause)])
	["verified", "improved", "passed_bounded", "error"].all(
		|status| read(status, "interrupted").badge == "Not run" and ["deadline", "signal", "host", "brand_new"].all(|cause| read(status, cause).badge == "Stopped early"),
	)
		and read("error", "deadline").sentence == "This target did not finish: it reached its time limit."
		and read("finding", "signal").badge == "Failed"
}

## A check that had nothing to check was not run, and did not end early.
expect {
	row = [("target_id", "1"), ("kind", "fuzz"), ("status", "nothing_to_check"), ("trust_level", "full")]
	data = [("run_meta", [[("status", "verified")]]), ("targets", [row])]
	reading = Outcome.target(data, row)
	reading.badge == "NIL targets to check"
		and reading.is == Nil
		and Outcome.limits(data, row).len() == 1
}

## A trace target without a recording says so. No other target does.
expect {
	row = [("target_id", "1"), ("kind", "fuzz"), ("status", "nothing_to_check"), ("trust_level", "full")]
	data = [("run_meta", [[("status", "verified")]]), ("targets", [row]), ("notes", [[("target_id", "1"), ("code", "trace_target"), ("severity", "info")]])]
	reading = Outcome.target(data, row)
	reading.badge == "No recording to replay" and reading.is == NoRecording
}

## Two searches that stopped differ in what stopped them.
expect {
	row = |id| [("target_id", id), ("kind", "model_explore"), ("status", "inconclusive"), ("trust_level", "full"), ("failure_reason", "Goal `nine` was not reached, and the search did not cover every state")]
	found = |id, cap, states| [("target_id", id), ("model_extent", "Bounded"), ("bounded_reason", cap), ("total_states", states)]
	data = [("assurance", [found("6", "max_steps", "7"), found("7", "max_states", "4"), found("8", "", "4")])]
	deep = data.append(("run", [[("max_depth_reached", "6")]]))
	Outcome.target(deep, row("6")).sentence.starts_with("The search stopped at its step limit, 6 steps from the start, after finding 7 states.")
		and Outcome.target(deep, row("7")).sentence == Outcome.target(data, row("7")).sentence
		and ["6", "7", "8"].map(|id| Outcome.target(data, row(id)).sentence) == [
			"The search stopped at its step limit after finding 7 states. Goal `nine` was not reached.",
			"The search stopped at its limit on states after finding 4 states. Goal `nine` was not reached.",
			"Goal `nine` was not reached, and the search did not cover every state.",
		]
}

## A row that carries its reading says the same as one that does not.
expect ["verified", "finding", "error", "inconclusive", "pending", "running", "nothing_to_check", "passed_bounded", "from_the_future"].all(
	|status| ["solve", "model_explore", "fuzz", "profile"].all(
		|kind| ["full", "caveat", "degraded", ""].all(
			|trust| {
				row = [("target_id", "1"), ("kind", kind), ("status", status), ("trust_level", trust)]
				data = [("run_meta", [[("status", "ok")]]), ("targets", [row]), ("notes", [[("code", "trace_target"), ("target_id", "1")]])]
				held = Decode.first(Outcome.prepared(data), "targets")
				Outcome.target([], held) == Outcome.target(data, row) and Outcome.kind_of([], held) == Outcome.kind_of(data, row)
			},
		),
	),
)

## A profile says what it measured, not that it did.
expect {
	row = [("target_id", "1"), ("kind", "profile"), ("status", "verified"), ("trust_level", "full")]
	said = |inputs| Outcome.target([("inputs", inputs)], row)
	said([[("input_id", "1")], [("input_id", "2")]]).sentence == "It measured 2 saved inputs." and said([]).badge == "Measured"
}

## A profile that an input ended says so, once.
expect {
	row = [("target_id", "19"), ("kind", "profile"), ("status", "error"), ("trust_level", "degraded"), ("failure_reason", "Not profiled: an input crashed with \"LET needs a name\"")]
	Outcome.target([], row).sentence == "Profiling stopped when an input crashed with \"LET needs a name\"."
		and Outcome.unchecked([], row) == ["The input crashed before the profiler recorded any costs."]
		and Outcome.unchecked([("inputs", [[("input_id", "1")]])], row) == ["Whatever this target had left to do when it stopped."]
}

## Every status a host records, for a check whose evidence is not complete.
## None of them may look like a pass.
expect ["pending", "running", "finding", "error", "nothing_to_check", "inconclusive", "passed_bounded", "", "brand_new"].all(
	|status| {
		r = Outcome.of({ kind: "fuzz", status, trust: "full", extent: "", reason: "" })
		r.tone != Good and !r.badge.contains("Pass") and !r.badge.contains("Prove") and !r.sentence.is_empty()
	},
)

expect ["caveat", "degraded", "", "brand_new"].all(
	|trust| ["solve", "model_explore", "fuzz", "fuzz_mutants", "profile", "bench_workload"].all(
		|kind| {
			r = Outcome.of({ kind, status: "verified", trust, extent: "Proved", reason: "" })
			r.tone != Good and !r.badge.contains("Pass") and !r.badge.contains("Prove")
		},
	),
)

## The host marks these verified with full trust. The extent still limits them.
expect [("model_explore", "Bounded"), ("model_explore", "Conditional"), ("model_explore", ""), ("model_explore", "Inconclusive"), ("solve", "ListCut"), ("solve", "ProvedUnchecked"), ("solve", ""), ("fuzz", "ExamplesOnly"), ("fuzz", "NoneKept"), ("new_kind", "Exhausted")].all(
	|(kind, extent)| {
		r = Outcome.of({ kind, status: "verified", trust: "full", extent, reason: "" })
		r.tone != Good and !r.badge.contains("Pass") and !r.badge.contains("Prove")
	},
)

expect Outcome.of({ kind: "brand_new", status: "verified", trust: "full", extent: "", reason: "" }) == Outcome.unrecorded
expect Outcome.of({ kind: "solve", status: "verified", trust: "full", extent: "Proved", reason: "" }).badge == "Proved"
expect Outcome.of({ kind: "solve", status: "verified", trust: "full", extent: "Answered", reason: "" }).badge == "Answered"
expect Outcome.of({ kind: "fuzz", status: "finding", trust: "full", extent: "", reason: "row changed after split and join" }) == { is: Failed, badge: "Failed", tone: Bad, sentence: "row changed after split and join." }
expect Outcome.of({ kind: "fuzz", status: "error", trust: "degraded", extent: "", reason: "roc-star: BadPathName" }).sentence == "This target did not finish: roc-star: BadPathName."

## Rows as roc-star 0.11.0 recorded them: evidence/apps/solve.sqlite targets 3 and 4.
expect {
	cut = [("target_id", "4"), ("kind", "solve"), ("status", "verified"), ("trust_level", "full"), ("summary_line", "verified")]
	data = [
		("assurance", [[("target_id", "4"), ("claim_count", "1"), ("enumeration_limit", "1"), ("evidence_summary", "1/1 passed · enumeration limit reached · 0% budget")]]),
		("claims", [[("query_kind", "enumerate"), ("verdict", "Listed"), ("diagnostic_json", "{\"exhausted\":false}")]]),
	]
	page = Outcome.target(data, cut)
	hub = Outcome.target(data.take_first(1), cut)
	page == hub and page.badge == "Checked in part" and page.tone == Caution
}

expect {
	row = [("target_id", "3"), ("kind", "solve"), ("status", "verified"), ("trust_level", "full")]
	data = [("assurance", [[("target_id", "3"), ("claim_count", "1"), ("vacuity_ignored_claims", "1"), ("certifiable_claims", "1"), ("certified_claims", "1"), ("evidence_summary", "1/1 proved · DRUP certified · vacuity ignored · 0% budget")]])]
	Outcome.target(data, row).badge == "Checked with limits" and Outcome.unchecked(data, row).any(|text| text.contains("Whether any input meets the conditions of 1 claim"))
}

## A bounded search wrote `held` before 0.12: evidence/apps/model.sqlite target 1.
expect Outcome.rule_verdict({ verdict: "held", extent: "Bounded" }) == { text: "Not broken in the part checked", tone: Caution }
expect Outcome.rule_verdict({ verdict: "held", extent: "Exhausted" }).tone == Good
expect ["unchecked", "bounded", "conditional", "vacuous", "unreached_bounded", "", "brand_new"].all(|verdict| Outcome.rule_verdict({ verdict, extent: "Exhausted" }).tone != Good)
expect Outcome.rule_verdict({ verdict: "unreached", extent: "Bounded" }).text == "Not reached in the part checked"

## The codes from the issue are never shown as they are.
expect Outcome.baseline("unbaselined").text == "No baseline saved" and Outcome.region("$property") == "Whole target"
expect Outcome.mutant([("outcome", "")]) == { text: "Not run", tone: Caution }
expect Outcome.mutant_reason([("kill_kind", "GoalUnreached"), ("primary_rule", "reaches five")]) == "Missed a goal: `reaches five`"

## The reason names the rule and its place in the trace: visual/fail.sqlite target 3.
expect {
	row = [("target_id", "3"), ("kind", "model_explore"), ("status", "finding"), ("trust_level", "full"), ("summary_line", "finding")]
	step = [("trace_purpose", "counterexample")]
	data = [
		("run", [[("verdict", "Violated")]]),
		("rules", [[("name", "at most one worker holds the lock"), ("rule_kind", "always"), ("verdict", "violated")]]),
		("traces", [[("trace_purpose", "goal_witness")], step, step, step, step, step]),
	]
	old = Outcome.target(data, row).sentence
	new = Outcome.target(data, row.append(("failure_reason", "Rule `x` is broken after 9 steps"))).sentence
	old == "Rule `at most one worker holds the lock` is broken after 4 steps." and new == "Rule `x` is broken after 9 steps."
}

## A failed trace rule names both events and its example: evidence/apps/fuzz2.sqlite rule 4.
expect Outcome.trace_rule([("rule_kind", "before"), ("arg_a", "open"), ("arg_b", "close"), ("expected_count", "0"), ("observed_a", "1"), ("observed_b", "1"), ("passed", "0")], "wrong order") == "In example `wrong order`, `open` must come before `close`, but the order was wrong (`open` happened once and `close` once)"
expect Outcome.trace_rule([("rule_kind", "count"), ("arg_a", "open"), ("expected_count", "1"), ("observed_a", "3"), ("passed", "0")], "") == "`open` must happen once, but it happened 3 times"

## A temporary path is never a reason.
expect Outcome.plain_line("Report: roc-star-suite-1357d1/5/report.json").is_empty()

## A benchmark over its limit says what grew. Its own last line is only progress.
expect {
	row = [("target_id", "1"), ("kind", "bench_workload"), ("status", "finding"), ("trust_level", "full"), ("summary_line", "bench: measuring hungry (6 cases)")]
	growth = [("metric", "ns"), ("class", "quadratic"), ("max_growth_declared", "Constant"), ("max_growth_judged", "1"), ("max_growth_over", "1")]
	reading = Outcome.target([("growth", [growth])], row)
	recorded = Outcome.target([("growth", [growth])], row.append(("failure_reason", "Wall time grows as n^2, above Constant")))
	reading.sentence == "Wall time grows faster than its declared limit of Constant. Measured growth: quadratic." and !Outcome.target([], row).sentence.contains("measuring") and recorded.sentence == "Wall time grows as n^2, above Constant."
}

## A page must not deny a limit that the recording holds: tests/dashboard/checks.roc
## target 24. The build is in `run_meta`, and the only note about it is information.
expect {
	row = [("target_id", "24"), ("kind", "bench_workload"), ("status", "verified"), ("trust_level", "caveat")]
	data = [
		("run_meta", [[("instrumented", "1")]]),
		(
			"notes",
			[
				[("note_id", "1"), ("target_id", ""), ("severity", "caveat"), ("code", "no_pmu"), ("message", "Hardware counters were unavailable.")],
				[("note_id", "2"), ("target_id", "24"), ("severity", "info"), ("code", "worker_note"), ("message", "build: instrumented (--fuzz): every number here is distorted")],
				[("note_id", "3"), ("target_id", "24"), ("severity", "caveat"), ("code", "stacks_incomplete"), ("message", "Only 58% of the CPU samples have a stack.")],
			],
		),
	]
	instrumented = "Fuzzing instrumentation was on, so times and CPU figures are higher than normal."
	failed = [("target_id", "24"), ("kind", "bench_workload"), ("status", "finding"), ("trust_level", "caveat"), ("failure_reason", "too slow")]
	Outcome.target(data, row).sentence == instrumented
		and Outcome.target(data.append(("inputs", [[("probe_seq", "0")], [("probe_seq", "0")]])), [("target_id", "24"), ("kind", "profile"), ("status", "verified"), ("trust_level", "caveat")]).sentence == "It measured 2 saved inputs. ${instrumented}"
		and Outcome.limits(data, row).map(|l| l.text) == [instrumented, "Only 58% of the CPU samples have a stack.", "Hardware counters were unavailable."]
		and Outcome.limit_beside_failure(data, failed) == instrumented
		and Outcome.limit_beside_failure(data, row).is_empty()
		and Outcome.limits(data, [("target_id", "1"), ("kind", "model_explore"), ("status", "verified"), ("trust_level", "full")]).is_empty()
}

## The build distorts a profile whose stacks are whole, and a limit that was
## never judged comes before it.
expect {
	row = [("target_id", "2"), ("kind", "profile"), ("status", "verified"), ("trust_level", "full")]
	run = ("run_meta", [[("instrumented", "1")]])
	unjudged = ("notes", [[("target_id", "2"), ("severity", "caveat"), ("code", "max_growth_not_judged"), ("message", "The Linear limit was not judged")]])
	debug = Outcome.target([("host", [[("build", "0.12.0+windows-x86_64-gnu+zig0.17.1+Debug")]])], row)
	Outcome.target([run], row).badge == "Measured with limits"
		and debug.sentence.contains("debug build")
		and Outcome.target([("host", [[("build", "0.12.0+windows-x86_64-gnu+zig0.17.1+ReleaseFast")]])], row).badge == "Measured"
		and Outcome.target([run, unjudged], row).sentence == "The Linear limit was not judged."
}

expect Outcome.machine_limits([("validity_json", "{\"machine_busy\":true,\"sentinel_drift\":-0.12}")]).len() == 2
expect Outcome.machine_limits([("validity_json", "{\"machine_busy\":false,\"sentinel_drift\":null}")]).is_empty()

## A recording that marks a check as limited and does not say why.
expect ["solve", "model_explore", "fuzz", "profile", "bench_workload", "model_mutants"].all(
	|kind| ["caveat", "degraded"].all(
		|trust| {
			row = [("target_id", "1"), ("kind", kind), ("status", "verified"), ("trust_level", trust)]
			!Outcome.unchecked([], row).is_empty() and Outcome.unchecked([], [("target_id", "1"), ("kind", "profile"), ("status", "verified"), ("trust_level", "full")]).is_empty()
		},
	),
)

## A note about a shared fingerprint is left out only when an entry says the same.
expect {
	row = [("target_id", "1"), ("kind", "model_explore"), ("status", "verified"), ("trust_level", "caveat")]
	note = ("notes", [[("target_id", "1"), ("severity", "caveat"), ("code", "probabilistic_state_dedup"), ("message", "Fingerprint128 can merge distinct states.")]])
	conditional = [("assurance", [[("target_id", "1"), ("model_extent", "Conditional"), ("dedup_mode", "Fingerprint128")]]), note]
	Outcome.unchecked([note], row) == ["Fingerprint128 can merge distinct states."] and Outcome.unchecked(conditional, row).len() == 1
}

## Work that a benchmark skipped is a limit, though it is recorded as information.
expect Outcome.unchecked([("notes", [[("target_id", "1"), ("severity", "info"), ("code", "worker_note"), ("message", "failed: sort / size 8 was not measured: out of memory")]])], [("target_id", "1"), ("kind", "bench_workload"), ("status", "verified"), ("trust_level", "full")]) == ["sort / size 8 was not measured: out of memory."]
