## What a suite says about proofs, in pairs: a claim that must pass beside one
## that must not. `scripts/test_targets.roc` runs this suite and reads the line
## printed for each member.
app [target] { star: platform "../../../platform/main.roc" }

import star.Solve
import star.Star

x_only : Solve.Vars({ x : Solve.Uint })
x_only = Solve.map(Solve.u8, |x| { x: x })

pair : Solve.Vars({ lo : Solve.Uint, hi : Solve.Uint })
pair = { lo: Solve.u8, hi: Solve.u8 }.Solve

factors : Solve.Vars({ a : Solve.Uint, b : Solve.Uint })
factors = { a: Solve.uint(4), b: Solve.uint(4) }.Solve

prove = |name, claim| Solve.prove_target({ name, vars: x_only, claim, variable_names: ["x"] })

## No number is below 5 and above 10.
impossible = |v| v.x.lt(5).both(v.x.gt(10))

possible = |v| v.x.gt(5).both(v.x.lt(10))

check = |name, symbolic, concrete| Solve.prove_and_check_derived({
	name,
	vars: pair,
	given: |_| Solve.truth(Bool.True),
	symbolic: |v| symbolic(v.lo, v.hi),
	claim: |v, out| out.lte(255).both(v.lo.lte(255)),
	concrete: |v| concrete(v.lo.value().to_u8_wrap(), v.hi.value().to_u8_wrap()).to_u64(),
	variable_names: ["lo", "hi"],
})

## The value that is never used is computed all the same, and overflows when
## `hi` is below `lo`. The term has no trace of it.
gap = |lo, hi| {
	_span = hi - lo
	lo
}

gap_fixed = |lo, hi| {
	_span = hi.minus_wrap(lo)
	lo
}

## The sum is only needed on one side of the `if`. A Roc function that binds it
## first computes it always.
sum_when_small = |lo, hi| Solve.if_else(lo.lt(10).both(hi.eq(3)), lo + hi, lo)

sum_bound_first : U8, U8 -> U8
sum_bound_first = |lo, hi| {
	sum = lo + hi
	if lo < 10 and hi == 3 {
		sum
	} else {
		lo
	}
}

sum_when_needed : U8, U8 -> U8
sum_when_needed = |lo, hi| if lo < 10 and hi == 3 {
	lo + hi
} else {
	lo
}

## These proofs fail. The function fails on the same input, by its value or by
## a crash, or only its symbolic copy is wrong.
one_more = |name, copy, function| Solve.prove_and_check_derived({
	name,
	vars: pair,
	given: |v| v.lo.gte(100).both(v.lo.lt(v.hi)),
	symbolic: |v| copy(v.lo),
	claim: |v, out| out.gt(v.lo).both(out.lte(v.hi)),
	concrete: |v| function(v.lo.value().to_u8_wrap()).to_u64(),
	variable_names: ["lo", "hi"],
})

two_more : U8 -> U8
two_more = |n| n.plus_wrap(2)

target = Star.suite([
	one_more("function-wrong", |n| n.plus_wrap(2), two_more),
	one_more("function-crashes", |n| n + 200, |n| n + 200),
	one_more("copy-wrong", |n| n.plus_wrap(2), |n| n + 1),
	one_more("copy-crashes", |n| n + 200, |n| n + 1),
	one_more("both-right", |n| n + 1, |n| n + 1),
	prove("premise holds for some", |v| possible(v).implies(v.x.neq(99))),
	prove("premise never holds", |v| impossible(v).implies(v.x.eq(99))),
	prove("premise holds, written with not", |v| possible(v).not().either(v.x.neq(99))),
	prove("premise never holds, written with not", |v| impossible(v).not().either(v.x.eq(99))),
	prove("side of an or is always true", |v| v.x.to_width(16).neq(300).either(v.x.eq(99))),
	prove("compared with itself", |v| v.x.eq(v.x)),
	prove("skips an addition that overflows", |v| Solve.if_else(v.x.lt(9), v.x + 200, v.x).lte(255)),
	Solve.enumerate_target({
		name: "every factor of 12",
		vars: factors,
		claim: |v| v.a.to_width(8).times_wrap(v.b.to_width(8)).eq(12),
		limit: 100,
		variable_names: ["a", "b"],
	}),
	check("gap", gap, gap),
	check("gap-fixed", gap_fixed, gap_fixed),
	check("sum-bound-first", sum_when_small, sum_bound_first),
	check("sum-when-needed", sum_when_small, sum_when_needed),
])
