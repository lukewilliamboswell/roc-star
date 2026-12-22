import star.Model

AssuranceTests := [].{}

workers : Model.Machine(List(U64), [StartA, StartB, Toggle, FinishA, FinishB])
workers = {
	init: [0, 0],
	enabled: |s| match s {
		[0, 0] => [StartA, StartB]
		[0, 1] => [Toggle, FinishB]
		[1, 0] => [Toggle, FinishA]
		_ => []
	},
	step: |s, e| match e {
		StartA => [1, 0]
		StartB => [0, 1]
		Toggle => if (s == [0, 1]) [1, 0] else [0, 1]
		_ => [1, 1]
	},
	rules: [
		Model.eventually("done", |s| s == [1, 1]),
		Model.weakly_fair("A", |e| e == FinishA),
		Model.weakly_fair("B", |e| e == FinishB),
	],
}

expect match Model.check(workers, { depth: 8 }).verdict {
	Unfulfilled({ cycle, .. }) => cycle == [Toggle, Toggle]
	_ => Bool.False
}

expect Model.explore(workers, { depth: 8, key_mode: AssumeSymmetry, key: |s| Model.canonical_bag(s, 2, |x| x) }).verdict == KeyCollision({ trace: [StartB] })

line : U64 -> Model.Machine(U64, [Next])
line = |jump| {
	init: 0,
	enabled: |s| if (s < 2) [Next] else [],
	step: |s, _| s + jump,
	rules: [Model.sometimes("done", |s| s == 2)],
}
expect {
	report = Model.check_mutants(line(2), [{ name: "slow", machine: line(1) }], { depth: 1, key: |s| s })
	!report.all_killed and report.killed == 0 and !report.baseline_ok and report.results.map(|r| r.outcome) == [BoundedMiss({ rule: "done", extent: Bounded })]
}
expect !Model.check_mutants(line(2), [{ name: "slow", machine: line(1) }], { depth: 3, key: |s| s }).all_killed
expect !Model.check_mutants(line(2), [], { depth: 3, key: |s| s }).all_killed

fork : Model.Machine(U64, [Next, A, B])
fork = {
	init: 0,
	enabled: |s| if (s < 65) [Next] else if (s == 65) [A, B] else if (s == 66) [B] else if (s == 67) [A] else [],
	step: |s, e| match e {
		Next => s + 1
		A => if (s == 65) 66 else 69
		B => if (s == 65) 67 else 68
	},
	rules: [Model.always("never 69", |s| s != 69)],
}

indep : [Next, A, B], [Next, A, B] -> Bool
indep = |a, b| (a == A and b == B) or (a == B and b == A)
expect match Model.check(fork, { depth: 80 }).verdict {
	Violated({ trace, .. }) => trace.len() == 67
	_ => Bool.False
}
expect match Model.explore(fork, { depth: 80, key: |s| s, independent: Independent(indep) }).verdict {
	PorUnsound({ kind: NonCommuting, trace, .. }) => trace.len() == 65
	_ => Bool.False
}
expect match Model.explore(fork, { depth: 80, key: |s| s, independent: ValidateIndependent(indep) }).verdict {
	PorUnsound({ kind: NonCommuting, trace, .. }) => trace.len() == 65
	_ => Bool.False
}
expect match Model.check_independence(fork, { depth: 80, key: |s| s, independent: indep }) {
	Unsound({ kind: NonCommuting, .. }) => Bool.True
	_ => Bool.False
}
rest : Model.Machine(U64, [Next])
rest = {
	init: 0,
	enabled: |s| if (s == 0) [Next] else [],
	step: |s, _| s + 1,
	rules: [Model.at_rest("only end at two", |s| s == 2)],
}
expect Model.check(rest, { depth: 1 }).verdict == Deadlock({ rule: "only end at two", trace: [Next] })
expect Model.replay(rest, [Next]).verdict == Deadlock({ rule: "only end at two" })
expect Model.apply(rest, [Next, Next]).verdict == Deadlock({ rule: "only end at two" })

twogoals : Model.Machine(U64, [Next])
twogoals = { ..rest, rules: [Model.sometimes("x", |s| s == 1), Model.sometimes("x", |s| s == 2)] }
expect Model.apply(twogoals, [Next]).unreached == ["x [rule 2]"]
expect Model.explore(twogoals, { depth: 4, key: |s| s }).unreached == ["x [rule 2]"]

# Merging the intermediate state stops the search before a second Next.
expect {
	m = { ..line(1), rules: [Model.always("safe", |s| s < 2)] }
	match (Model.check(m, { depth: 4 }).verdict, Model.explore(m, { depth: 4, key: |_| 0.U64 }).verdict) {
		(Violated({ trace: [Next, Next], .. }), KeyCollision({ trace: [Next] })) => Bool.True
		_ => Bool.False
	}
}

expect Model.explore(rest, { depth: 8, max_states: 2, key: |s| s }).verdict == Deadlock({ rule: "only end at two", trace: [Next] })

expect {
	split = {
		init: 0.U64,
		enabled: |s| if (s == 0) [A, B] else if (s == 1) [A] else [],
		step: |s, e| if (e == A) s + 1 else 3,
		rules: [Model.at_rest("avoid three", |s| s != 3)],
	}
	Model.explore(split, { depth: 8, max_states: 4, key: |s| s }).verdict == Deadlock({ rule: "avoid three", trace: [B] })
}

expect {
	reserved = { ..twogoals, rules: twogoals.rules.append(Model.sometimes("x [rule 2]", |_| Bool.True)) }
	Model.apply(reserved, [Next]).unreached == ["x [rule 2]#"]
}

expect Model.explore(workers, { depth: 8, key: |s| s, dedup: Fingerprint128(|_| (0, 0)) }).verdict == KeyCollision({ trace: [StartA] })

# A bounded preflight cannot validate pruning beyond its frontier.
expect {
	report = Model.explore(fork, { depth: 64, key: |s| s, independent: ValidateIndependent(indep) })
	report.verdict == Holds(Conditional) and report.bounded_reason == Depth
}
expect match Model.check_independence(fork, { depth: 80, key: |_| 0.U64, independent: indep }) {
	Unsound({ kind: KeyCollision, .. }) => Bool.True
	_ => Bool.False
}

# A reduction rejected only by the mutant is not a kill.
expect {
	baseline = { ..fork, enabled: |s| if (s < 65) [Next] else [] }
	report = Model.check_mutants(baseline, [{ name: "fork", machine: fork }], { depth: 80, key: |s| s, independent: ValidateIndependent(indep) })
	report.baseline_ok and !report.all_killed and report.killed == 0 and Model.mutant_trace(report, "fork") == Err(InvalidReduction)
}

expect {
	initial = { ..rest, init: 1 }
	Model.check(initial, { depth: 0 }).verdict == Deadlock({ rule: "only end at two", trace: [] }) and Model.apply(initial, [Next]).verdict == Deadlock({ rule: "only end at two" })
}
