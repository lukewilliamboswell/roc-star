# Builtin Oracle Hardening Candidates (`roc-lang/roc` + `roc-star 0.12.0`)

Curated registry of builtin-oracle hardening candidates for `roc-lang/roc` (`test/builtin-oracles/` + `ci/builtin_oracles.py`, PR `#14120` on `builtin-oracles-roc-star-0.11`), compiled from:

1. **596-issue `roc-lang/roc` audit (`U1`–`U10`)**: `#13372`–`#14315` (`2026-11-22` to `2026-12-22`, 160 actionable `P0`/`P1`/`P2` issues; 33 `P3` marginal and 403 `N/A` out-of-scope issues excluded from direct oracle work).
2. **`GW-Jack/roc-models` + `roc/design.md` (`RM+D` 1–8)**: high-leverage runtime, ARC, `.boxy`/`.lss` lowering, CTFE, `Dict`/`Set`, `Str`/`Iter`, and SIMD invariants.

## Status Legend & Non-Negotiable Rules

- **`already-present`**: Already covered in `test/builtin-oracles/` or already fixed/pinned on merged `origin/main` + `HEAD`.
- **`feasible-for-PR`**: Implementable in `test/builtin-oracles/` (`M1`–`M9`) and expected to pass `ci/builtin_oracles.py --opt=speed --smoke` with compositional `Fuzz.*` generators, `Fuzz.example` boundaries, `Star.mark!` + `with_goals`, and live `mutant:` witness goals.
- **`flag-gated-expensive`**: Kept out of routine `--smoke` to preserve fast PR CI feedback (`ci/builtin_oracles.py`); gated behind `--deep` (`*Deep.roc` targets), `--bench` (`Bench.workload` / `Bench.in_place`), or `--fuzz` (`explore --agent`).
- **`blocked-with-reason`**: Targets an **open** `roc-lang/roc` compiler/builtin defect that fails `--opt=speed --smoke` (or alters `.github/workflows/ci_manager.yml` to fail on open bugs). Per `test/builtin-oracles/README.md`, never weaken an assertion to pass CI; track as a blocker, use in campaign repro/minimization (`M10`), and gate landing on the upstream fix.

---

## Part 1: Priority-Ordered Upgrades (`U1`–`U10`)

### Tier P0 (Peak Score 12 — Systemic Correctness, Memory Safety & CoW Cliffs)

#### `U2` — Delivery Contexts, ARC Field-Take Borrows, `match Err(_)` Fallbacks & Cross-Module Loops (34 issues: 30 P0, 4 P1; 12 open / 22 closed)
- **Milestone / Files**: `M2` — `test/builtin-oracles/targets/ctx/{Ctx.roc, CtxCross.roc, ctxRecord.roc, ctxList.roc, ctxListStr.roc, ctxDict.roc, ctxSet.roc, Verdict.roc}`.
- **`already-present`**:
  - `Ctx.roc` already provides 41 compositional steps + 19 static compositions, including `recursive!` (`Nodes(s)`), and `ctxStr.roc` / `ctxListStr.roc` cover `Nodes(Str)` TRMC (`#13514`, `#13468`, `#13421`, `#13818`, `#14041`, `#14048`, `#14055`, `#13955`, `#13717`, `#13817` closed). Multi-thread host-visibility RC atomicity (`#13629`, closed) is outside single-threaded `roc-star` observability.
- **`feasible-for-PR`**:
  - `ctxList.roc`: In-loop conditional `Ok($list.append(x))` with `match Err(_) => $list` and `?? $list` (`#13795`, closed).
  - `ctxRecord.roc` + new `CtxCross.roc`: Two-`List` record helper called twice in a loop (`#13709`, closed); `var`-loop nominal multi-`Dict` update (`#13377`, closed); destructuring-in-`var`-loop (`#13376`, closed); cross-module record/opaque/`Try`/generic/open-row/recursive-field/tag-payload-nominal updates (`#13695`, `#13624`, `#13491`, `#13490`, `#13489`, `#13469`, closed).
  - `Ctx.roc`: `str_match` TRMC join edge (`#13512`, closed); verify tag discriminant/scalar-payload read post-move (`#13989` — move to `blocked-with-reason` if `--opt=speed` retains).
- **`flag-gated-expensive`**:
  - `--bench`: `Bench.in_place` throughput/alloc workloads on `ctxList.roc` (`match`/`??` fallback loops) and `ctxRecord.roc` (repeated multi-field record updates).
- **`blocked-with-reason`**:
  - Removing `BorrowAcross` waivers in `ctxListStr.roc`: blocked on open `#13590` (component borrow crossing mutation) and `#13586` (pure borrow hoisting).
  - `ctxRecord.roc` `SetItemFallback` (`p = rec.items` + sibling reread) & `SetThenReadSibling`: blocked on open `#13861`, `#13702`, `#13589`, `#13725`.
  - `ctxList.roc` `last()` element bound across `drop_last(1)`: blocked on open `#13793`.
  - Loop-branch join UAF (`#14092`), tag-union early field release (`#14025`), `known_tag_jump` (`#13513`), and `--opt=dev` absent committed place (`#13736`): open bugs; stage as campaign repros only.

#### `U3` — `List` Mutation, Slice Aliasing, Closure-Element `map` Reuse & Capacity Overflow (16 issues: 12 P0, 4 P1; 2 open / 14 closed)
- **Milestone / Files**: `M3` — `test/builtin-oracles/targets/listmut/{ListMut.roc, listMutPoint.roc, listMutBuild.roc, listMutWithin.roc, listMutGrow.roc}`, `targets/{listAliasing.roc, listConcat.roc}`, `targets/listho/{listHoMap.roc, listHoKeep.roc, listHoFold.roc, listHoTry.roc}`.
- **`already-present`**:
  - `listMutGrow.roc`: `SharedSpare(k)` `Reserve(0)` (`#13719`, closed) already covered.
- **`feasible-for-PR`**:
  - `ListMut.roc` / `listMutPoint.roc`: `.rodata` static literal shape verifying `result_unique` never mutates static memory (`#13532`, closed). Probe chained OOB `List.set` -> `List.append` (`#14089`, open — move to `blocked-with-reason` if `--opt=speed` crashes).
  - `listMutBuild.roc`: Verify 0-alloc `Insert` / `Rev` on unique/spare inputs and tighten `calls` (`#13591`, closed).
  - `listConcat.roc`: Empty-receiver reserved capacity preservation `List.with_capacity(n).concat(xs)` (`#13607`, closed).
  - `listMutGrow.roc`: `Star.expect_crash!` probes for non-ZST `List.with_capacity(U64.highest - 8)` / `List.repeat(0.U8, U64.highest - 8)` (`#13448`, closed; avoid ZST `List.repeat({}, U64.highest)` which loops `2^64` times) and top-level `List((I64 -> I64))` `with_capacity` (`#13718`, closed).
  - `listMutWithin.roc`: `List.append_range_within` count-overflow `Star.expect_crash!` probe (`#13648`, closed).
  - `listAliasing.roc`: Dying-unique self-slice (`unique_dst.append_sublist(unique_dst.sublist(...), ...)`) + non-inlined `f(owned, borrowed)` aliasing call (`#13447`, closed), plus overlapping-buffer `append_sublist` (`#13882`, closed).
  - `listHoMap.roc`: `[Text(Str), Button(Str, ({} -> Str))]` closure-element reuse (`#13391`, closed) and `List(a -> a)` mapping (`#13896`, closed).
  - `listHoKeep.roc`: Provably-unique seamless slice `keep_if` with refcounted elements (`#14044`, closed).
  - `listHoFold.roc`: Integer-backed nominal fold (`#13737`, closed) and cross-module generic fold (`#13667`, closed).
  - `listHoTry.roc`: Unannotated `?` helper returning multiple error tags (`#13665`, closed).
- **`blocked-with-reason`**:
  - `listMutPoint.roc` `GetMutateSet` (`list_get_unsafe` -> mutate -> `list_set` 0-alloc assertion): blocked on open `#13595` (`rc == 2` copy).

#### `U4` — Closures, Higher-Order Dispatch, Tag/Box & `.lss`/`.boxy` Specialization (31 issues: 12 P0, 19 P1; 12 open / 19 closed)
- **Milestone / Files**: `M4` — `test/builtin-oracles/targets/elems/{boxOps.roc, boolOps.roc, tryPure.roc, tryEffect.roc, closureOps.roc}` (new).
- **`feasible-for-PR`**:
  - `boxOps.roc`: `Box(ZST) -> Box(NonZST)` widening (`#13533`, closed) and `box_reuse` across joins (`#13516`, closed).
  - `boolOps.roc`, `tryPure.roc`, `tryEffect.roc`: `Bool` destructured binder vs bare `False` join (`#13812`, closed), unannotated inferred multi-tag `Try` (`#13467`, closed), mixed bare/qualified nominal match (`#13427`, closed).
  - New `closureOps.roc` (registered in `inventory.txt` & `coverage/` in `M9`): Self-tail-call arg swaps in `==` (`#13635`), erased self-rebuilding closure (`#13374`), 0-arg polymorphic closures (`#13834`), generalized local alias of polymorphic constant (`#13749`), multi-binder top-level destructuring (`#13740`, `#13735`, `#13800`, `#13750`), `{ ..rest }` on `{}` (`#13752`), nested closure over generic constant (`#13714`), non-diverging polymorphic lift (`#13859`, `#13686`), match-capture tag-return (`#13428`), and omitted closure default (`#13713`, verify against open `#13898`).
- **`blocked-with-reason`**:
  - Open closure/ARC/Boxy/LSS issues (use in `--fuzz` / standalone repros only): `#14142`, `#14093`, `#13911`, `#14026`, `#13898`, `#14306`, `#14303`, `#14018`, `#13835`, `#13822`, `#13727`, `#13570`.

#### `U5` — Derived Codecs, Equality/Hash/Inspect & `Json`/`HttpHeader` Protocols (32 issues: 8 P0, 23 P1, 1 P2; 12 open / 20 closed)
- **Milestone / Files**: `M5` — `test/builtin-oracles/targets/hashenc/{heCodecDispatch.roc, heJsonDoc.roc, JsonDoc.roc, heFieldNames.roc, heHttpHeader.roc}`, `targets/elems/{dictHash.roc, setCodec.roc, tryCodec.roc}`, `targets/str/strEqHash.roc`.
- **`feasible-for-PR`**:
  - `heCodecDispatch.roc`: `.procedure` / `.local_proc` / `.callable_binding` constraint-dict forwarding (`#14053`, closed), multi-`Dict` & phantom-nominal role-cursor checks (`#14052`, `#14021`, closed), out-of-order `parser_for` (`#13477`, closed).
  - `heJsonDoc.roc` & `JsonDoc.roc`: 2-field scalar+`Str` record (`#13720`, closed), canonical `Dict` JSON encoding without bucket exposure (`#14058`, closed), `Try(tuple)` (`#13431`, closed), multi-ZST tag (`#13430`, closed), 256+ tag union (`#13653`, closed), skipped deep JSON arrays (`#13918`, closed), `null` for `Try(_, [Missing])` (`#13616`, closed), tighten `"Invalid JSON"` fallback to descriptive `InvalidJson` type mismatches (`#13670`, closed).
  - `heFieldNames.roc`: Closed `FieldNames`/`FieldName` storage/freeze boundaries and phantom `_shape` (`#14047`, `#14043`, closed).
  - `heHttpHeader.roc`: Strict RFC 9110 `1*DIGIT` `U64` rejection of `2_7`, `+1`, `0x1`, `1e2` (`#14054`, closed).
  - `strEqHash.roc` / `dictHash.roc` / `setCodec.roc` / `tryCodec.roc`: Custom `to_inspect` via `Str.inspect` (`#13732`, closed) and structural value holding recursive nominal `is_eq` (`#13429`, closed).
- **`flag-gated-expensive` / `blocked-with-reason`**:
  - Deep tag-union JSON quadratic encoding (`#14135`, open) and deep recursive JSON/`is_eq`/`to_hash`/`Str.inspect` stack overflow (`#14132`, open): probe strictly in `--bench` / campaign repros (`M10`), never weakening `--smoke` with artificial depth caps.
  - Other open codec/method issues (campaign repros only): `#13613`, `#14308`, `#14292`, `#14281`, `#14274`, `#13585`, `#14074`, `#14280`, `#14173`, `#13633`.

#### `U6` — CTFE & Constant-Image Aliasing / Polymorphic Constants / ZST (11 issues: 3 P0, 8 P1; 6 open / 5 closed)
- **Milestone / Files**: `M6` — `test/builtin-oracles/targets/ctfeConstants.roc` (new), `targets/numconv/convNumeral.roc`.
- **`feasible-for-PR`**:
  - `ctfeConstants.roc`: Aggregate record/tuple constants combining distinct same-length `List(Record)` constants (`#13618`, closed — keep distinct from open `#13625`), unannotated `Try({}, _)` carrying a `Str` literal through a method (`#13960`, closed), recursive tag union inside function-holding constant (`#13687`, closed), chained polymorphic constants (`#13598`, closed), function-local ZST struct literal (`#13423`, closed).
- **`blocked-with-reason`**:
  - List-of-same-length-lists constant aliasing (`#13625`), polymorphic closure-record lift CTFE (`#13708`), `where`-constrained polymorphic-constant lookup (`#13605`), indirect recursive nominal in `ConstStore` (`#13592`), default field lambda (`#14307`), custom `from_interpolation` (`#14299`): open bugs; stage as campaign repros only.

#### `U8` — `Str` Capacity Overflow, Guarded Pattern Match & Two-Way Search (4 issues: 3 P0, 1 P1; 1 open / 3 closed)
- **Milestone / Files**: `M8` — `test/builtin-oracles/targets/str/{strCapacity.roc, strSearch.roc, strLiteral.roc, strBytes.roc}`, `targets/strSplit.roc`.
- **`already-present`**:
  - `strSearch.roc` already includes periodic-needle Two-Way `Bench.workload` gates (`#14057`, open — caught under `--bench`, not `--smoke`).
- **`feasible-for-PR`**:
  - `strCapacity.roc`: `Star.expect_crash!` probes for `Str.with_capacity(U64.highest - 8)` and `reserve(I64.highest)` (`#13448`, closed).
  - `strSearch.roc` / `strLiteral.roc` / `strBytes.roc`: Overlapping guarded string-pattern `match` differential check against sequential `if`/`else` (`#13425`, closed), and unannotated `Str.inspect(iter_utf8().collect())` (`#13705`, closed).
- **`flag-gated-expensive`**:
  - `--bench`: Existing `strSearch.roc` Two-Way periodic-needle scaling gate (`#14057`).

#### `U1` — Multi-Mode Policy Matrix & `.boxy` Waivers (14 issues: 9 P0, 5 P1; 7 open / 7 closed)
- **Milestone / Files**: `M1`, `M8`, `M10` — `.github/workflows/ci_manager.yml`, `ci/builtin_oracles.py`, `test/builtin-oracles/targets/OraclePolicy.roc`, `targets/ctx/{Verdict.roc, ctxListStr.roc}`, `targets/{intarith/intRange.roc, str/strBytes.roc, listho/listHoIter.roc}`.
- **`already-present`**:
  - `ci/builtin_oracles.py` supports `--opt speed|size|dev`, `--specialize yes|no`, `OraclePolicy.roc` staging, and `--bench`; `intRange.roc`, `strBytes.roc`, `listHoIter.roc` already test `0..<n`, `Str.iter_utf8()`, and `List` loops (`#14045`, `#13674`, `#13505`, `#13568`, `#14042`, `#13547`, `#14049` closed).
- **`feasible-for-PR`**:
  - `intRange.roc` / `strBytes.roc` / `listHoIter.roc`: Direct `for`-loop `Star.start_measure!` / `finish!` `allocs == 0` assertions (avoiding closure capture allocation) where clean under `--opt=speed` (`M8`).
- **`flag-gated-expensive`**:
  - Local campaign matrix (`M10`): Run full 6-cell `(speed|dev|size) x (yes|no)` Debug `--smoke` sweep (`--roc-star ../roc-fuzz/platform/main.roc`) and final `ReleaseFast` matrix verification.
- **`blocked-with-reason`**:
  - Adding `--opt=dev`, `--specialize=no`, `--opt=size`, or `--bench` to `.github/workflows/ci_manager.yml`: blocked on open `#14077`, `#14071`, `#14079`, `#14078`, `#14072`, `#13588`, `#13840`.
  - Removing `OraclePolicy.when_boxy` / `lss_violated` / `allows_in_place` waivers in `OraclePolicy.roc`, `Verdict.roc`, `ctxListStr.roc`: blocked on open `.boxy` bugs (`#13588`, `#14072`, `#14079`) and intentional `src/cli/lowering_policy.zig` differences (`in_place_list_map == false` under `--opt=dev --specialize=yes`, `+16B` dev capture prefix, Boxy closure allocation in `Star.measure!`).

#### `U7` — `Dict` & `Set` Aliasing, Shrunk Buckets, ZST & Parallel Consistency (8 issues: 5 P0, 3 P1; 2 open / 6 closed)
- **Milestone / Files**: `M7` — `test/builtin-oracles/targets/{dictOps.roc, dictInsertAlias.roc, dictCollisions.roc}`, `targets/elems/{dictApi.roc, DictModel.roc, setBuild.roc}`, `targets/setCollisions/main.roc`, `targets/ctx/ctxDict.roc`.
- **`already-present`**:
  - `dictApi.roc` already covers `Dict.clear` and `Dict.update` (`List(Str)` `Bench.in_place`); `#13968`, `#13587`, `#13814`, `#14056`, `#13748`, `#13722` are closed.
- **`feasible-for-PR`**:
  - `dictApi.roc` / `dictOps.roc` / `dictInsertAlias.roc`: `MatchGetThenInsert` (`Dict.get` match followed by `Dict.insert`, `#13968`), dead-binding shared-dict mutation with `List(U64)` keys (`#13722`), ZST `Dict({}, {})` (`#13748`), and `--smoke` `Dict.update` inner `List(Str)` 0-alloc check (`#13587`).
  - `setBuild.roc` / `setOps`: `Set.reserve` -> `ReserveAgain` list-header uniqueness check (`#14056`) and ZST `Set({})` (`#13748`).
- **`blocked-with-reason`**:
  - Enforcing shrunk-bucket release on `Dict.keep_if` / `Set.intersection` (`#14081`, open) or zero-alloc `Dict.clear` when `entries` is unique and `buckets` is shared (`#14086`, open) in `--smoke`: blocked on `Builtin.roc`; record via `--bench`/repros until fixed.

#### `U9` — `Iter` Concat Depth, Length-Hint Overflow & Custom Fusion (4 issues: 1 P0, 3 P1; 4 open / 0 closed)
- **Milestone / Files**: `M8` — `test/builtin-oracles/targets/elems/{iterPipeline.roc, IterModel.roc}`, `targets/iterCustom.roc`.
- **`already-present`**:
  - `#14179` merged on `origin/main`, adding `Iter.join_map` and `Bench.workload` `"Iter.join_map over many pieces"` to `iterPipeline.roc` while keeping `Iter.concat` recursive (`#13839`).
- **`flag-gated-expensive`**:
  - `iterPipeline.roc` / `iterCustom.roc` (`--bench`): Verify right-nested `Iter.concat` depth-cost (`#13839`, open) and `Iter.custom` fusion (`#13841`, open) strictly under `--bench`, without slowing `--smoke`.
- **`blocked-with-reason`**:
  - `Iter.prepended` `U64.highest` length-hint overflow check (`#14163`, open) and `for` loop over custom type with unannotated `iter` (`#14293`, open): crash/segfault until fixed in `Builtin.roc` / `.boxy`.

#### `U10` — Float `min`/`max` NaN Semantics & `Dec` Overflow / Conversions (6 issues: 2 P0, 3 P1, 1 P2; 3 open / 3 closed)
- **Milestone / Files**: `M8` — `test/builtin-oracles/targets/floatdec/{FloatOrder.roc, fdDecArith.roc, fdDecDivFloor.roc}`, `targets/listho/listHoReduce.roc`, `targets/numconv/{convDecToFloat.roc, convFloatRound.roc}`, `targets/strToDec.roc`.
- **`already-present`**:
  - `fdDecDivFloor.roc` (`"fraction-beyond-18-places"`, `#13689` closed), `convDecToFloat.roc` double rounding (`#13919` closed), and `convFloatRound.roc` (`#13823` closed).
- **`feasible-for-PR`**:
  - `convDecToFloat.roc`: Add non-power-of-two `Dec.to_f64` boundary example `4027` (`#13919`) and verify sub-atto `fdDecDivFloor.roc` edges (`#13689`).
- **`blocked-with-reason`**:
  - IEEE-754 commutative NaN semantics for `F64.max` / `F32.max` / `min`: blocked on open `#13844` (`Builtin.roc` implements `if a > b then a else b`, pinned by `FloatOrder.roc` and `listHoReduce.roc` `mutant:max-propagates-first-nan`).
  - `Star.expect_crash!` probes for `Dec.negate(Dec.lowest)` and `Dec.abs_diff` overflow wrap in `fdDecArith.roc`: blocked on open `#13843`.
  - `strToDec.roc` `"0x10"` hex acceptance: blocked on open `#13614`.

---

## Part 2: Selected Candidates from `GW-Jack/roc-models` & `roc/design.md` (`RM+D` 1–8)

1. **`RM+D 1` — No-op `result_unique = true` & CoW aliasing** (`roc-models/models/builtins-contract`, `design.md` "Uniqueness Inference"):
   - **Priority / Status**: `P0` / `feasible-for-PR` (`M3`, `M8`).
   - **Targets**: `listMutPoint.roc`, `listMutBuild.roc`, `listConcat.roc`, `strCapacity.roc`, `strAsciiCase.roc`.
   - **Checks**: Early-return / no-op paths (`List.swap(i == j)`, `List.reserve(_, 0)`, `List.concat` with `[]`, `List.release_excess_capacity`, `List.clear` on shared/empty/`with_capacity(n)`, `List.rev` on 0/1-item lists; `Str.concat` with `""`, `Str.reserve(_, 0)`, `Str.with_ascii_lowercased`/`uppercased` on already-cased inputs) followed by in-place mutation (`set`, `append`, `rev`, `Str.concat`) with live aliases & static constants retained.

2. **`RM+D 2` — `List.update` & `List.sort_with` uniqueness/permutation invariants** (`design.md` "In-Place List Transforms", "List Sorting"):
   - **Priority / Status**: `P0` / `feasible-for-PR` (`M3`).
   - **Targets**: `listMutPoint.roc`, `listSortAliasing.roc`, `listSortWideElements.roc`, `listSortWith.roc`.
   - **Checks**: `List.update` moves refcounted inner elements uniquely (0-alloc inner update when unique, intact alias when shared); `List.sort_with` on shared lists, unique seamless slices, and >96-byte wide structs (`list_item_size_at_most`) preserves exact item refcounts and permutation invariants.

3. **`RM+D 3` — `Dict`/`Set` static seed-0 constants, zero-len capacity `insert_all` & `CollKey` churn** (`roc-models/models/dict-set-contract`, `design.md`):
   - **Priority / Status**: `P0` / `feasible-for-PR` (with conditional `blocked-with-reason` check) (`M7`).
   - **Targets**: `dictApi.roc`, `dictCollisions.roc`, `setBuild.roc`, `targets/setCollisions/main.roc`.
   - **Checks**: >6-entry seed-0 static `Dict`/`Set` constants branched into runtime inserts/removes (`STATIC-SEED`), colliding custom keys (`CollKey` `id % 3`) with `List(U64)` values under delete/reinsert churn, bidirectional `from_list(to_list(w)) == w`, and `Dict.with_capacity(24)` -> `remove_all`/`drop_if` -> `insert_all(d, d)` (block `--smoke` if `reallocateFresh of an allocated list requested a zero new_length` fires on `origin/main`).

4. **`RM+D 4` — Computed/polymorphic method aliases & non-`"{}"` structural `Str.inspect`** (`roc-models/models/static-dispatch-methods`, `codec-roundtrip`):
   - **Priority / Status**: `P1` / `feasible-for-PR` (block `--smoke` if open lowering ICE fires) (`M2`, `M4`, `M5`).
   - **Targets**: `CtxCross.roc`, `closureOps.roc`, `heCodecDispatch.roc`, `strEqHash.roc`.
   - **Checks**: Cross-module polymorphic & computed callable method bindings (`is_eq = poly_eq`, `to_inspect = poly_show`, `make_eq_by_score(1)`), non-empty nominals/records never inspect as `"{}"`, and unwritten tail-padding structural `==` on mixed-payload nested tag unions.

5. **`RM+D 5` — `.boxy` `box_reuse`, `erased_callable` repack, `dyn_adapt`, Loop Step Slots & `--deep` Queued Teardown** (`roc-models/models/{box-reuse, boxy-arc, trmc-tailcall}`, `design.md` "Dynamic Values In LIR"):
   - **Priority / Status**: `P0` / split `feasible-for-PR` + `flag-gated-expensive` (`M4`, `M8`, `M9`).
   - **Targets**: `boxOps.roc`, `boolOps.roc`, `closureOps.roc`, `iterPipeline.roc`, plus `targets/elems/queuedTeardownDeep.roc` (`elemsQueuedTeardownDeep`).
   - **Checks**:
     - `feasible-for-PR`: `Box.box(f(Box.unbox(boxed)))` across joins for flat vs nested RC payloads (`Box(Str)`, `Box(Box(U64))`, recursive `Node`), erased-callable repack reuse, `for`-loop iterator step-slot 0/constant closure allocs, and `Bool` <-> `[False, True]` `dyn_adapt` coercion.
     - `flag-gated-expensive` (`--deep`): Deep recursive `Box`/`List` queued teardown stack-safety ($N \ge 5{,}000$) isolated strictly in `queuedTeardownDeep.roc` (never run in routine `--smoke`).

6. **`RM+D 6` — CTFE guarded roots & static capacity preservation** (`roc-models/models/boxy-ctfe`, `design.md` "Static Lists And Strings Keep Their Capacity", "Literal Arguments"):
   - **Priority / Status**: `P0` / `feasible-for-PR` (`M6`, `M3`, `M8`).
   - **Targets**: `ctfeConstants.roc`, `listMutGrow.roc`, `strCapacity.roc`.
   - **Checks**: Differential probes for guarded hoisted CTFE roots (`if z != 0 crash else E`) vs runtime expressions, static `List.with_capacity(N)` / `Str.with_capacity(N)` retaining recorded capacity on first runtime CoW write while doing 0 allocs on read, and sealed undefaulted polymorphic literal roots.

7. **`RM+D 7` — `Str`/`Iter` branching DAGs, UTF-8 kernel parity & SIMD pinned edges** (`roc-models/models/{str-iter-contract, simd-float-contract}`, `design.md` "UTF-8 validation"):
   - **Priority / Status**: `P1` / `already-present` + `feasible-for-PR` (`M8`).
   - **Targets**: `strBytes.roc`, `iterPipeline.roc`, `targets/simd/{simdU8x16.roc, simdI16x8.roc}`, `targets/floatdec/fdDecArith.roc`.
   - **Checks**:
     - `already-present`: `fdDecArith.roc:231,329` already pins `Dec.times_saturated(Dec.lowest, -1) == Dec.highest`; `simdI16x8.roc` already names Q15 `(-32768, -32768)` and `simdU8x16.roc` already declares `table_lookup` and `concat_shift_bytes` (`verify` deterministic `VecCheck.examples` coverage of index >= 16 and shift `0`/`16`).
     - `feasible-for-PR`: Branching `Iter` pipelines (`Iter.first` + `Iter.collect` / `Iter.next` `rest`) with heap-capturing closures over 23/24B boundary & seamless-sliced `Str`, plus pinned deterministic SIMD boundary examples if missing from `VecCheck.examples`.

8. **`RM+D 8` — `roc-star` (`roc-fuzz`) & `roc-models` cross-validation** (`M10`):
   - **Priority / Status**: `P1` / `flag-gated-expensive` (`M10` campaign & `roc-fuzz` integration).
   - **Scope**: Exercise `roc-star 0.12.0` (`../roc-fuzz/platform/main.roc`) across all 194+ targets (`--smoke`, `--deep --smoke`, `--fuzz`, `--bench --fail-on max-growth`); compare `Fuzz.shrink` and `Target.Budget` against `roc-models` AST-pruning / `ROC_OBSERVE` structural checks; use `roc-models` (`boxy-arc`, `box-reuse`, `fbip-uniqueness`, `llvm-codegen-diff`, `static-dispatch-methods`) for white-box triage of subtle `.boxy`/ARC/LLVM bugs.

---

## Part 3: Suite Speed Budget & `--deep` Gate Contract

- **Routine `--smoke` discipline (`ci/builtin_oracles.py`, `test/builtin-oracles/README.md`)**: Keep default `Fuzz.example` and property generators small, linear, and bounded (no $O(N^2)$ reference loops, no $N \ge 5{,}000$ teardown chains, no $N = 50{,}000$ recursion chains).
- **Modifier flag `--deep`**: Excludes `name.endswith("Deep")` targets from default `--smoke` / `--fuzz` / `--bench` runs when `args.targets` is empty; runs them when `--deep` is passed or named explicitly.
- **Per-target timing audit (`timings.tsv`)**: `ci/builtin_oracles.py` records per-target `build_s`, `check_s`, `replay_s`, `total_s` into `timings.tsv` (strictly inspected/reported under `ReleaseFast` per `AGENTS.md`, never from Debug compiler builds).
