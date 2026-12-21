app [target] { star: platform "../platform/main.roc" }

import star.Fuzz
import star.Solve
import star.Star

## The midpoint of a binary search, two ways. Neither has a type annotation:
## `+`, `-` and `//` are method calls, so the same definition runs on `U32`s
## and builds a term on `Solve.Uint`s. The function that is fuzzed below is
## the function that is proved.
naive = |lo, hi| (lo + hi) // 2

careful = |lo, hi| lo + (hi - lo) // 2

Bounds : { lo : Solve.Uint, hi : Solve.Uint }

Answer : Try([Proved, Refuted(Bounds), Crashes(Bounds)], Solve.Problem)

## For every pair of `U32`s with `lo <= hi`, does `middle` stay between them
## without crashing?
stays_between : (Solve.Uint, Solve.Uint -> Solve.Uint) -> Answer
stays_between = |middle| Solve.prove(
	{ lo: Solve.u32, hi: Solve.u32 }.Solve,
	|v| {
		mid = middle(v.lo, v.hi)
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
)

## The obvious version crashes, and the answer says where: the sum of 1 and
## the largest `U32` does not fit.
expect stays_between(naive) == Ok(Crashes({ lo: 1, hi: 4_294_967_295 }))

## The careful version is proved for all 2^64 pairs: nothing overflows and the
## result is in range.
expect stays_between(careful) == Ok(Proved)

## The paired `Solve.prove_and_check_derived` target derives its generator,
## assignment, witness seed, and domain guard directly from `vars`.
midpoint_pair = Solve.prove_and_check_derived({
	name: "midpoint",
	vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
	given: |v| v.lo.lte(v.hi),
	symbolic: |v| careful(v.lo, v.hi),
	claim: |v, mid| Solve.all([v.lo.lte(mid), mid.lte(v.hi)]),
	concrete: |v| careful(v.lo.value().to_u32_wrap(), v.hi.value().to_u32_wrap()).to_u64(),
})

## Freeze the same symbolic computation over the declared variables, then
## evaluate it on every accepted pair and compare with compiled U32 code.
midpoint_roundtrip = Solve.cross_check_target({
	name: "midpoint-examples",
	vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
	given: |v| v.lo.lte(v.hi),
	symbolic: |v| careful(v.lo, v.hi),
	assignment: |{ lo, hi }| [lo.to_u64(), hi.to_u64()],
	concrete: |{ lo, hi }| careful(lo, hi).to_u64(),
	examples: [
		Fuzz.example({ name: "equal", revision: "1", make: || { lo: 7, hi: 7 } }),
		Fuzz.example({ name: "top-of-range", revision: "1", make: || { lo: 1, hi: U32.highest } }),
	],
	generator: { lo: Fuzz.u32, hi: Fuzz.u32 }.Fuzz,
	show: Str.inspect,
})

target = Star.spec_suite({
	name: "midpoint-suite",
	proofs: [midpoint_pair],
	properties: [midpoint_roundtrip],
	budgets: [MaxInstructionsPerByte(2_000), MaxAllocs(16)],
})

expect {
	m0 = target.get(0)
	m1 = target.get(1)
	m2 = target.get(2)
	match (m0, m1, m2) {
		(Ok(proof), Ok(check), Ok(roundtrip)) =>
			target.count() == 3
				and proof.name() == "midpoint-proof"
				and proof.kind() == Solve
				and proof.paired_target() == "midpoint-suite"
				and proof.budgets().is_empty()
				and check.name() == "midpoint-check"
				and check.kind() == Property
				and check.paired_target() == "midpoint-proof"
				and check.budgets() == [MaxInstructionsPerByte(2_000), MaxAllocs(16)]
				and roundtrip.name() == "midpoint-examples"
				and roundtrip.kind() == Property
				and roundtrip.paired_target() == "midpoint-suite"
				and roundtrip.budgets() == [MaxInstructionsPerByte(2_000), MaxAllocs(16)]
		_ => Bool.False
	}
}
