import star.Model

## The liveness search against a slow answer worked out another way, on many
## small random graphs.
##
## A graph has 6 states and events 0..3. Event 1 is weakly fair and event 2
## strongly fair. `violated` tries every subset of the states as the set that
## a run visits for ever, which the search never does, so the two share no
## code and a mistake in one shows as a seed in `wrong`.
LivenessOracleTests := [].{}

## A pseudo-random sequence that every machine repeats.
next : U64 -> U64
next = |x| (x * 1103515245 + 12345) % 2147483648

Edge : { from : U64, event : U64, to : U64 }

Graph : { edges : List(Edge), trig : U64, resp : U64 }

graph : U64 -> Graph
graph = |seed| {
	var $r = next(next(seed * 7919 + 17))
	var $edges = []
	for from in 0..<6 {
		for event in 0..<4 {
			$r = next($r)
			if ($r // 1024) % 5 < 2 {
				$r = next($r)
				$edges = $edges.append({ from, event, to: ($r // 1024) % 6 })
			}
		}
	}
	$r = next($r)
	trig = ($r // 1024) % 64
	$r = next($r)
	resp = ($r // 1024) % 64
	$r = next($r)
	{ edges: $edges, trig, resp: resp.bitwise_and(($r // 1024) % 64) }
}

holds : U64, U64 -> Bool
holds = |set, n| (set // bit(n)) % 2 == 1

closure : List(Edge), U64, U64 -> U64
closure = |edges, start, within| {
	var $set = start.bitwise_and(within)
	for _ in 0..<6 {
		for e in edges {
			if holds($set, e.from) and holds(within, e.to) {
				$set = $set.bitwise_or(bit(e.to))
			}
		}
	}
	$set
}

bit : U64 -> U64
bit = |n| [1, 2, 4, 8, 16, 32].get(n) ?? 0

## Whether some fair run breaks the rule: `eventually resp`, or `trig leads
## to resp`.
violated : Graph, Bool -> Bool
violated = |g, eventually| {
	all = closure(g.edges, 1, 63)
	not_resp = (63.U64).bitwise_xor(g.resp)
	starts = if (eventually) 1.U64 else all.bitwise_and(g.trig)
	live = closure(g.edges, starts, not_resp)
	var $bad = Bool.False
	for s in 0..<6 {
		if holds(live, s) and !g.edges.any(|e| e.from == s) {
			$bad = Bool.True
		}
	}
	for set in 1..<64 {
		if !$bad and set.bitwise_and(live) == set {
			inner = g.edges.keep_if(|e| holds(set, e.from) and holds(set, e.to))
			strong = !inner.is_empty() and List.repeat(0, 6).map_with_index(|_, i| i).all(|s| !holds(set, s) or closure(inner, bit(s), set) == set)
			on = |s, ev| g.edges.any(|e| e.from == s and e.event == ev)
			members = List.repeat(0, 6).map_with_index(|_, i| i).keep_if(|s| holds(set, s))
			wf = inner.any(|e| e.event == 1) or members.any(|s| !on(s, 1))
			sf = inner.any(|e| e.event == 2) or members.all(|s| !on(s, 2))
			if strong and wf and sf {
				$bad = Bool.True
			}
		}
	}
	$bad
}

machine : Graph, Bool -> Model.Machine(U64, U64)
machine = |g, eventually| {
	init: 0,
	enabled: |s| g.edges.keep_if(|e| e.from == s).map(|e| e.event),
	step: |s, ev| (g.edges.find_first(|e| e.from == s and e.event == ev) ?? { from: 0, event: 0, to: 0 }).to,
	rules: [
		if (eventually) Model.eventually("p", |s| holds(g.resp, s)) else Model.leads_to("p", |s| holds(g.trig, s), |s| holds(g.resp, s)),
		Model.weakly_fair("wf", |e| e == 1),
		Model.strongly_fair("sf", |e| e == 2),
	],
}

## Whether a reported lasso is a fair run of the graph that avoids `resp`.
lasso_ok : Graph, List(U64), List(U64) -> Bool
lasso_ok = |g, stem, cycle| {
	m = machine(g, Bool.True)
	to = Model.replay({ ..m, rules: [] }, stem)
	if to.verdict != Completed {
		return Bool.False
	}
	if cycle.is_empty() {
		return (m.enabled)(to.state).is_empty() and !holds(g.resp, to.state)
	}
	var $s = to.state
	var $seen = []
	for e in cycle {
		if !(m.enabled)($s).contains(e) or holds(g.resp, $s) {
			return Bool.False
		}
		$seen = $seen.append($s)
		$s = (m.step)($s, e)
	}
	wf = cycle.contains(1) or $seen.any(|s| !(m.enabled)(s).contains(1))
	sf = cycle.contains(2) or $seen.all(|s| !(m.enabled)(s).contains(2))
	$s == to.state and wf and sf
}

## Whether the rule was not tested: no event is enabled at the start, or no
## reachable state holds the trigger.
idle : Graph, Bool -> Bool
idle = |g, eventually| !g.edges.any(|e| e.from == 0) or (!eventually and closure(g.edges, 1, 63).bitwise_and(g.trig) == 0)

tally : Bool -> { bad : U64, good : U64, idle : U64, wrong : List(U64) }
tally = |eventually| {
	var $t = { bad: 0, good: 0, idle: 0, wrong: [] }
	for seed in 0..<1500 {
		g = graph(seed)
		truth = violated(g, eventually)
		untested = !truth and idle(g, eventually)
		verdict = Model.explore(machine(g, eventually), { depth: 50, key: |s| s }).verdict
		agree = match verdict {
			Unfulfilled({ rule: _, stem, cycle }) => truth and lasso_ok(g, stem, cycle)
			Holds(Exhausted) => !truth and !untested
			Vacuous(_) => untested
			_ => Bool.False
		}
		$t = {
			bad: $t.bad + (if (truth) 1 else 0),
			good: $t.good + (if (truth or untested) 0 else 1),
			idle: $t.idle + (if (untested) 1 else 0),
			wrong: if (agree) $t.wrong else $t.wrong.append(seed),
		}
	}
	$t
}

# Each answer is common enough that agreement means something.
expect {
	found = tally(Bool.True)
	found.wrong == [] and found.bad > 100 and found.good > 100
}

expect {
	found = tally(Bool.False)
	found.wrong == [] and found.bad > 100 and found.good > 100 and found.idle > 20
}
