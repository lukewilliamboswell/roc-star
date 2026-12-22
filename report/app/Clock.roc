import Decode

## Which clock the times of one target come from, where the hardware counters of
## the processor were not available.
Clock := [].{

	## The note of the run in the words of this target, or nothing when the run
	## had counters. `row` is the target.
	note : Decode.Slice, Decode.Row -> Str
	note = |data, row| if !Decode.rows(data, "notes").any(|n| Decode.text(n, "code") == "no_pmu") {
		""
	} else {
		kind = Decode.text(row, "kind")
		without = "Hardware counters were unavailable"
		if kind.starts_with("bench") {
			"${without}. The growth is that of the CPU time of the measured thread. Other times are wall times, which include waits."
		} else if kind == "profile" {
			"${without}. The time of an input is wall time, which includes waits."
		} else {
			"${without}, so instructions were not counted."
		}
	}
}

expect {
	said = |code, kind| Clock.note([("notes", [[("code", code)]])], [("kind", kind)])
	said("no_pmu", "profile").contains("wall time") and !said("no_pmu", "profile").contains("growth") and said("no_pmu", "bench_workload").contains("CPU time") and !said("no_pmu", "fuzz").contains("time") and said("other", "profile").is_empty()
}
