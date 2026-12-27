import star.Model

## The search that skips one of two orders of independent events
## (`independent`) against the full search, on many small random machines. The
## two must give the same verdict, a trace of the same length, and the same
## number of states.
ReductionOracleTests := [].{}

## A pseudo-random sequence that every machine repeats.

next : U64 -> U64
next = |x| (x * 1103515245 + 12345) % 2147483648

S : { x : U64, y : U64 }

## Events 0..2 read and write only `x`, 3..5 only `y`, and 6 and 7 both. An
## event's row holds 0 where it is disabled, and otherwise 1 + what it writes.
tables : U64 -> List(List(U64))
tables = |seed| {
	var $r = next(next(seed * 6007 + 5))
	var $out = []
	for ev in 0..<8 {
		var $row = []
		for _ in 0..<16 {
			$r = next($r)
			on = ($r // 1024) % 10 < (if (ev < 6) 5 else 1)
			$r = next($r)
			$row = $row.append(if (on) 1 + ($r // 1024) % 16 else 0)
		}
		$out = $out.append($row)
	}
	$out
}

cell : List(List(U64)), S, U64 -> U64
cell = |t, s, ev| {
	at = if (ev < 3) s.x else if (ev < 6) s.y else s.x * 4 + s.y
	(t.get(ev) ?? []).get(at) ?? 0
}

machine : U64 -> Model.Machine(S, U64)
machine = |seed| {
	t = tables(seed)
	bad = next(seed + 99) // 1024 % 16
	goal = next(seed + 777) // 1024 % 16
	{
		init: { x: 0, y: 0 },
		enabled: |s| [0, 1, 2, 3, 4, 5, 6, 7].keep_if(|ev| cell(t, s, ev) > 0),
		step: |s, ev| {
			c = cell(t, s, ev) - 1
			if (ev < 3) { ..s, x: c % 4 } else if (ev < 6) { ..s, y: c % 4 } else { x: c // 4, y: c % 4 }
		},
		rules: [
			Model.always("safe", |s| seed % 2 == 0 or s.x * 4 + s.y != bad),
			Model.at_rest("rests well", |s| seed % 3 != 0 or s.x * 4 + s.y == goal),
			Model.sometimes("goal", |s| s.x * 4 + s.y == goal),
		],
	}
}

## Events that touch different halves of the state.
indep : U64, U64 -> Bool
indep = |a, b| (a < 3 and b >= 3 and b < 6) or (b < 3 and a >= 3 and a < 6)

## Wrong: events 0 and 6 both write `x`.
overclaimed : U64, U64 -> Bool
overclaimed = |a, b| a != b and (a < 3 or b < 3)

shape = |r| match r.verdict {
	Holds(_) => ("holds", 0, r.states)
	Violated({ trace, .. }) => ("violated", trace.len(), 0)
	Deadlock({ trace, .. }) => ("deadlock", trace.len(), 0)
	Unreached(_) => ("unreached", 0, r.states)
	_ => ("other", 0, 0)
}

compare : U64, (U64, U64 -> Bool) -> { wrong : List((U64, U64)), holds : U64, broken : U64, unreached : U64, fewer_steps : U64 }
compare = |seeds, independent| {
	var $t = { wrong: [], holds: 0, broken: 0, unreached: 0, fewer_steps: 0 }
	for seed in 0..<seeds {
		for depth in [2, 4, 60] {
			m = machine(seed)
			full = Model.explore(m, { depth, key: |s| s })
			cut = Model.explore(m, { depth, key: |s| s, independent: Independent(independent) })
			$t = { ..$t, fewer_steps: $t.fewer_steps + (if (cut.steps < full.steps) 1 else 0) }
			$t = if (shape(full) == shape(cut)) $t else { ..$t, wrong: $t.wrong.append((seed, depth)) }
			$t = match full.verdict {
				Holds(_) => { ..$t, holds: $t.holds + 1 }
				Unreached(_) => { ..$t, unreached: $t.unreached + 1 }
				Violated(_) | Deadlock(_) => { ..$t, broken: $t.broken + 1 }
				_ => $t
			}
		}
	}
	$t
}

# Each answer is common enough, and the reduction does enough, that
# agreement means something.
expect {
	found = compare(600, indep)
	found.wrong == [] and found.holds > 100 and found.broken > 100 and found.unreached > 100 and found.fewer_steps > 100
}

# The comparison can fail: a false claim of independence loses states.
expect !compare(100, overclaimed).wrong.is_empty()
