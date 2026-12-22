app [target] { star: platform "../platform/main.roc" }

# Prove that a binary search never picks a middle outside its range, for every
# range there is.
#
# `(lo + hi) // 2` is the famous mistake. It is right for every list anybody
# tests with and overflows once the numbers are large, so no reasonable set of
# examples finds it. There are 2^64 pairs of `U32`s, too many to try. A solver
# needs no list of inputs: it answers for all of them, or gives you one that
# fails.
#
# Run these from this directory:
#
#     roc test midpoint.roc                the proof, in a moment
#     roc build --fuzz --debug midpoint.roc
#     ./midpoint suite --time=10 --db=midpoint.sqlite
#                                          the proof, and the compiled code
#
# To see it catch the bug, write `middle = |lo, hi| (lo + hi) // 2`. `roc test`
# then answers with a range whose sum does not fit in a `U32`:
#
#     Ok(Crashes({ hi: 4294967295, lo: 1 }))
#
# To prove something about your own arithmetic, replace `middle`, declare its
# inputs in `vars`, and say what must hold. The solver handles whole numbers
# of a fixed width: `+`, `-`, `*`, `//`, `%`, shifts and comparisons.

import star.Solve

## The middle of a range. It has no type annotation on purpose. `+`, `-` and
## `//` are method calls in Roc, so this one definition runs on ordinary `U32`s
## and on the solver's symbolic numbers: what is proved is the code you ship,
## not a copy of it.
middle = |lo, hi| lo + (hi - lo) // 2

## The inputs: any two `U32`s.
range : Solve.Vars({ lo : Solve.Uint, hi : Solve.Uint })
range = { lo: Solve.u32, hi: Solve.u32 }.Solve

## What the caller promises: the range is not backwards.
in_order = |{ lo, hi }| lo.lte(hi)

## What the caller gets: a middle that is inside the range.
inside = |{ lo, hi }, mid| Solve.all([lo.lte(mid), mid.lte(hi)])

## The proof. Overflow counts as a failure too: Roc crashes on it, and
## `Crashes` is the answer that names the input. Anything but `Proved` crashes
## here as well, so that `roc test` prints the answer.
expect match Solve.prove(range, |v| in_order(v).implies(inside(v, middle(v.lo, v.hi)))) {
	Ok(Proved) => Bool.True
	other => crash Str.inspect(other)
}

## The same proof as a target, paired with a check of the compiled code. The
## proof is about `middle` on symbolic numbers; the check runs `middle` on real
## `U32`s that the solver and the fuzzer choose, and compares the two.
target = Solve.prove_and_check_derived({
	name: "midpoint",
	vars: range,
	given: in_order,
	symbolic: |v| middle(v.lo, v.hi),
	claim: inside,
	concrete: |v| middle(v.lo.value().to_u32_wrap(), v.hi.value().to_u32_wrap()).to_u64(),
})
