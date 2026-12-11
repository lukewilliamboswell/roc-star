# Review a proof rule

Run `blueprint run lean` from the repository root. The theorems in
[Assurance.lean](Assurance.lean) use Lean's standard library. Each theorem
takes its assumptions as arguments. To assess a change, check how the Roc
implementation discharges each argument and replay a regression that would
fail if the corresponding check were removed.

## Match premises to queries

| Lean theorem | What to inspect in the Roc implementation |
| --- | --- |
| `induction_closed`, `enabled_steps_defined` | In `SymbolicModel.validate_domains`, require canonical variables and an initial state in the declared domain. Check the initial invariants separately. In `prove_inductive_with_metrics`, quantify over declared states and events. Given the invariants and enabled guard, demand membership of the successor before evaluating state and step rules. Membership must force every field even when no rule reads it. |
| `k_induction` | Apply the theorem to each finite trace. The base queries cover every earlier index. In the step query, check intermediate links with `checked_successor` and demand the final link in the conclusion. The latter must compare the selected result with the direct action. A faulty last link in the hypotheses could make the proof vacuous. |
| `shortest_has_no_repeat` | Check that `Model.lower_machine` uses structural state equality for simple paths. The splice argument applies to a bad state with a fixed transition relation. For a bad outgoing edge, shorten the path to its source and keep the failing edge. History-dependent properties require the history in the state. |
| `rest_sound`, `guarded_rest` | In `is_at_rest_claim`, a witness can show progress only when it belongs to the event domain, passes the guard and changes the state. A missed move can trigger a candidate failure. Check `confirm_at_rest` before reporting a concrete deadlock. |
| `transfer`, `transfer_substitute` | Changing quantifiers requires the image premise in `transfer`. In `Solve.transfer`, inspect the alternative proof by substitution. Every later stage must use `map(chain.vars, mapper)` so it still quantifies over the original declarations. Equal widths alone give no image guarantee. |
| `bridge_total`, `raw_bridge` | In `Solve.bridge`, check the raw witness against target bounds. In `check_link_witness`, require the link when the raw target matches that witness. Instantiate this universal query at the witness for every prior frontier value. The pair query establishes the postcondition on related pairs. A conditional bridge supplies only that second premise. |
| `ordered_minimal` | In `Solve.ordered_core`, delete selectors from right to left and preserve short-circuit order. Each deletion needs a valid trial and each retention needs a counterexample. Use a constantly false goal to check vacuity. The conclusion is inclusion minimality among order-preserving subsequences. Unknown queries must abort. |
| `exhausted` | For exact breadth-first search, inspect the initial visited set, rule checks and `process_transition`. Each successor must be inserted or equal to its stored representative. A key collision, skipped frontier or assumed quotient leaves a premise open. |
| `swap_pair` | Check enabledness preservation and commutation in `check_transition_independence`. Equal keys justify a swap only under faithful equality. This lemma addresses an adjacent pair and its suffix. It does not establish correctness of the sleep-set algorithm, liveness or fairness. |
| `simulation` | In `Model.cross_check_explore`, compare the lifted initial state, check enabled events against their domains and compare the lifted successor with the symbolic step. Transferring safety also requires agreement on the property. Finite probes alone cannot discharge universal coverage or establish the reverse direction. |
| `signed_min` | Set `m` to the magnitude of the most negative signed value. Check that `Term` and `Blast` use separate quotient and remainder validity conditions from `Circuit.divide_signed`. Division by zero remains a fault for both. |
| `certified` | `Engine.compile` must encode every legal failing assignment, including crashes. `Engine.clauses` asserts the domain and negative truth literal for a failing query. For a certified query check the assumptions and the refutation supplied to `RupCheck`. The theorem assumes encoding completeness and unsatisfiability. |

## Test the translation

Run `blueprint run z3`. The strict harness in
`tests/solve/validate/run_z3_diff.py` reads actual input wires, domain,
truth literal and clauses exported by `z3_diff_runner.roc --circuits`.
For each selected pair of operands it tests whether each truth polarity
of `operation(x,y) == z` is possible and asks whether any model contradicts
an independent Python integer calculation. A fault must admit only the
failing polarity. The two existence checks catch an inconsistent circuit
that could pass a disagreement query alone.

The operand pairs are exhaustive at 1 and 3 bits. At 8, 16, 32 and 64 bits
they sample boundaries including both signed extrema and shift counts
around the width. The check does not require every possible unequal value
of `z` to have a model. The higher-level differential corpus separately
compares both query directions and replays SAT models in each evaluator.

Use the public Model and Solve regression tests to check construction of
the queries. The Lean proofs do not extract code from Roc. The declaration
encoder, query builders, compiler, SAT encoding, certificate checker and
runtime still need independent review. A pass covers the tested operators,
models and compiler configuration.
