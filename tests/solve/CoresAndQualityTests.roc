## Comprehensive tests for `Solve` public APIs (#135, #138, #139, #140, #141,
## and `SymbolicModel` helpers).
import star.Fuzz
import star.Solve
import star.Target

CoresAndQualityTests := [].{
	# -- #135 helpers --------------------------------------------------------

	table_read_over_write : U8 -> Try(Solve.Verdict({ items : List(Solve.Uint), idx : Solve.Uint, other : Solve.Uint, val : Solve.Uint }), Solve.Problem)
	table_read_over_write = |len| {
		vars = {
			items: Solve.several(Solve.uint(4), len.to_u64()),
			idx: Solve.uint(3),
			other: Solve.uint(3),
			val: Solve.uint(4),
		}.Solve
		Solve.prove(
			vars,
			|v| {
				updated = Solve.update(v.items, v.idx, v.val)
				Solve.all([
					v.idx.lt(Solve.num(len.to_u64())).implies(Solve.select(updated, v.idx).eq(v.val)),
					v.other.lt(Solve.num(len.to_u64())).both(v.other.neq(v.idx)).implies(Solve.select(updated, v.other).eq(Solve.select(v.items, v.other))),
				])
			},
		)
	}

	# -- #138 protocol / window fixtures -------------------------------------

	ProtoVars : {
		acked : Solve.Uint,
		got : Solve.Uint,
		sent : Solve.Uint,
		window : Solve.Uint,
		mtu : Solve.Uint,
		in_flight_bytes : Solve.Uint,
		rtt_ms : Solve.Uint,
	}

	proto_vars : Solve.Vars(ProtoVars)
	proto_vars = {
		acked: Solve.u64_in(0, 999_999),
		got: Solve.u64_in(0, 999_999),
		sent: Solve.u64_in(0, 999_999),
		window: Solve.u64_in(0, 64),
		mtu: Solve.u64_in(0, 2048),
		in_flight_bytes: Solve.u64_in(0, 1_000_000),
		rtt_ms: Solve.u64_in(0, 10_000),
	}.Solve

	proto_rules : List(Solve.NamedRule(ProtoVars))
	proto_rules = [
		{ name: "acked <= got", rule: |v| v.acked.lte(v.got) },
		{ name: "got <= sent", rule: |v| v.got.lte(v.sent) },
		{ name: "window >= 1", rule: |v| v.window.gte(1) },
		{ name: "window <= 8", rule: |v| v.window.lte(8) },
		{ name: "in-flight fits in window", rule: |v| v.sent.lte(v.acked + v.window) },
		{ name: "mtu >= 64", rule: |v| v.mtu.gte(64) },
		{ name: "mtu <= 1500", rule: |v| v.mtu.lte(1500) },
		{ name: "bytes == packets * 128", rule: |v| v.in_flight_bytes.eq((v.sent.minus_wrap(v.acked)).shl_wrap(7)) },
		{ name: "rtt <= 500ms", rule: |v| v.rtt_ms.lte(500) },
		{ name: "burst needs >= 12 in flight", rule: |v| v.sent.gte(v.acked + 12) },
	]

	LinkVars : { acked : Solve.Uint, got : Solve.Uint, sent : Solve.Uint }
	LinkState : { acked : U64, got : U64, sent : U64 }

	link_vars : Solve.Vars(LinkVars)
	link_vars = {
		acked: Solve.u64_in(0, 999_999),
		got: Solve.u64_in(0, 999_999),
		sent: Solve.u64_in(0, 999_999),
	}.Solve

	link_ready : Try(Solve.Prepared(LinkVars), Solve.Problem)
	link_ready = Solve.prepare_named(
		link_vars,
		|v| Solve.all([v.acked.lte(v.got), v.got.lte(v.sent), v.sent.lte(v.acked + 8)]),
		[
			{ name: "window crosses wrap", rule: |v| (v.sent % 65_536).lt(v.acked % 65_536) },
			{ name: "window full", rule: |v| v.sent.eq(v.acked + 8) },
			{ name: "all received", rule: |v| v.got.eq(v.sent) },
			{ name: "ack pending", rule: |v| v.acked.lt(v.got) },
			{ name: "window idle", rule: |v| v.acked.eq(v.sent) },
		],
	)

	extract_link : LinkVars -> LinkState
	extract_link = |v| { acked: v.acked.value(), got: v.got.value(), sent: v.sent.value() }

	fast_link_generator : Fuzz.Generator(LinkState)
	fast_link_generator = |state0| {
		a = Fuzz.u64_in(0, 999_991)(state0)
		d_got = Fuzz.u64_in(0, 8)(a.state)
		d_sent = Fuzz.u64_in(d_got.value, 8)(d_got.state)
		{
			value: { acked: a.value, got: a.value + d_got.value, sent: a.value + d_sent.value },
			state: d_sent.state,
		}
	}

	# -- #140 helpers --------------------------------------------------------

	careful_mid = |lo, hi| lo + (hi - lo) // 2
	naive_mid = |lo, hi| (lo + hi) // 2
	drifted_mid : U32, U32 -> U32
	drifted_mid = |lo, hi| lo + (hi - lo) // 2 + (if (lo == 10 and hi == 20) 1 else 0)

	u32_gen : Fuzz.Generator(U32)
	u32_gen = Fuzz.u32
}

# ===========================================================================
# #135: select, select_or, update, shifts/rotates, bits/concat/bitcount, signed div/rem, lemmas
# ===========================================================================

expect CoresAndQualityTests.table_read_over_write(4) == Ok(Proved)

# Untaken crashing slot in select/select_or never faults; out-of-bounds select reports OutOfBounds.
expect {
	vars = { idx: Solve.uint(2), x: Solve.u8, y: Solve.u8 }.Solve
	ok_untaken = Solve.prove(
		vars,
		|v| v.idx.lt(2).implies(Solve.select([v.x, v.x // v.y, v.x, v.x], Solve.Uint.of_width(0, 2)).eq(v.x)),
	)
	oob_select = Solve.prove(
		vars,
		|v| Solve.select([v.x, v.x, v.x], v.idx).eq(v.x),
	)
	oob_eval = Solve.evaluate(
		vars,
		|v| Solve.select([v.x, v.y, v.x], v.idx).eq(v.x),
		[3, 0, 0],
	)
	sel_or_fb = Solve.prove(
		vars,
		|v| v.idx.eq(3).implies(Solve.select_or([v.x, v.x // v.y, v.x], v.idx, v.y).eq(v.y)),
	)
	empty_sel_or_crash = Solve.select_or([], Solve.Uint.from_u8(1) // Solve.Uint.from_u8(0), Solve.Uint.from_u8(42)).eval()
	empty_sel = Solve.select([], Solve.Uint.from_u8(0)).eval()
	empty_upd = (Solve.update([], Solve.Uint.from_u8(0), Solve.Uint.from_u8(1)).first() ?? Solve.Uint.from_u8(0)).eval()
	ok_untaken == Ok(Proved)
		and oob_select == Ok(Crashes({ idx: 3, x: 0, y: 0 }))
		and oob_eval == Err(OutOfBounds)
		and sel_or_fb == Ok(Proved)
		and empty_sel_or_crash == Err(DivByZero)
		and empty_sel == Err(Malformed)
		and empty_upd == Err(Malformed)
}

# Out-of-bounds update preserves items and skips checking `val`'s definedness.
expect {
	vars = { a: Solve.u8, b: Solve.u8, idx: Solve.u8 }.Solve
	Solve.prove(
		vars,
		|v| {
			updated = Solve.update([v.a, v.b], v.idx, v.a // 0)
			v.idx.gte(2).implies(
				Solve.all([
					(updated.get(0) ?? v.a).eq(v.a),
					(updated.get(1) ?? v.b).eq(v.b),
				]),
			)
		},
	) == Ok(Proved)
}

# Variable shifts and rotations, including non-power-of-two width.
expect {
	pair = { x: Solve.uint(4), k: Solve.u8 }.Solve
	rot_roundtrip = Solve.prove(pair, |v| v.x.rotl_by(v.k).rotr_by(v.k).eq(v.x))
	non_pow2_shift = Solve.Uint.of_width(0b10110, 5).shl_by(Solve.Uint.from_u8(6)).eval()
	non_pow2_shr = Solve.Uint.of_width(0b10110, 5).shr_by(Solve.Uint.from_u8(6)).eval()
	rot_roundtrip == Ok(Proved) and non_pow2_shift == Ok(0b01100) and non_pow2_shr == Ok(0b01011)
}

# Zero-clause `bits` & `concat` and bit-counting `clz` / `ctz` / `popcount`.
expect {
	roundtrip = Solve.prove(
		Solve.map(Solve.u16, |x| { x: x }),
		|v| v.x.bits(8, 16).concat(v.x.bits(0, 8)).eq(v.x),
	)
	clz_ctz_bound = Solve.prove(
		Solve.map(Solve.u8, |x| { x: x }),
		|v| v.x.neq(0).implies((v.x.clz() + v.x.ctz()).lte(7)),
	)
	pop_bound = Solve.prove(
		Solve.map(Solve.u8, |x| { x: x }),
		|v| v.x.popcount().lte(8),
	)
	bad_slice = Solve.Uint.from_u8(1).bits(4, 4).eval()
	bad_hi = Solve.Uint.from_u8(1).bits(0, 9).eval()
	bad_concat = Solve.Uint.from_u32(1).concat(Solve.Uint.of_width(2, 33)).eval()
	clz_1bit = Solve.Uint.of_width(0, 1).clz().eval()
	roundtrip == Ok(Proved)
		and clz_ctz_bound == Ok(Proved)
		and pop_bound == Ok(Proved)
		and bad_slice == Err(BadWidth(0))
		and bad_hi == Err(BadWidth(9))
		and bad_concat == Err(BadWidth(65))
		and clz_1bit == Ok(1)
}

# Signed division & remainder match Roc I8..I64 truncation & overflow rules.
expect {
	vars = { a: Solve.uint(4), b: Solve.uint(4) }.Solve
	identity = Solve.prove(
		vars,
		|v| {
			guard = v.b.neq(0).both((v.a.eq(8).both(v.b.eq(15))).not())
			q = v.a.div_signed(v.b)
			r = v.a.rem_signed(v.b)
			guard.implies(q.times_signed(v.b).plus_signed(r).eq(v.a))
		},
	)
	neg_div = Solve.Uint.from_i8(-7).div_signed(Solve.Uint.from_i8(2)).eval_signed()
	neg_rem = Solve.Uint.from_i8(-7).rem_signed(Solve.Uint.from_i8(2)).eval_signed()
	pos_neg_rem = Solve.Uint.from_i8(7).rem_signed(Solve.Uint.from_i8(-2)).eval_signed()
	min_div_neg1 = Solve.Uint.from_i8(-128).div_signed(Solve.Uint.from_i8(-1)).eval_signed()
	identity == Ok(Proved)
		and neg_div == Ok(-3)
		and neg_rem == Ok(-1)
		and pos_neg_rem == Ok(1)
		and min_div_neg1 == Err(Overflow)
}

## Frontier-typed `LemmaChain` (`start_lemma`, `then_lemma`, `bridge`, `transfer`, `lemmas_target`) composes stages across heterogeneous records.
expect {
	stage1 = Solve.start_lemma({
		name: "stage-1-header",
		vars: { start: Solve.u16, len: Solve.u16 }.Solve,
		assumes: |v| v.start.plus_overflows(6).not().both((v.start + 6).lte(v.len)),
		proves: |v| v.start.plus_overflows(6).not().both((v.start + 6).lte(v.len)),
		variable_names: ["start", "len"],
	})
	stage1b = Solve.then_lemma(
		stage1,
		{
			name: "stage-1b-len",
			proves: |v| v.len.gte(6),
		},
	)
	bridged = Solve.bridge(
		stage1b,
		{
			name: "header-to-entries",
			vars: { base: Solve.u16_in(0, 1000), count: Solve.u16_in(0, 10) }.Solve,
			link: |a, b| a.len.gte(b.base),
			proves: |b| b.base.lte(1000).both(b.count.lte(10)),
			variable_names: ["base", "count"],
		},
	)
	stage2 = Solve.then_lemma(
		bridged,
		{
			name: "stage-2-entries",
			proves: |b| (b.base + b.count * 12).lte(1120),
		},
	)
	transferred = Solve.transfer(
		stage2,
		{
			name: "entries-to-end",
			vars: Solve.u16,
			map: |b| b.base + b.count * 12,
			proves: |end_pos| end_pos.lte(1120),
			variable_names: ["end_pos"],
			certify: Always,
		},
	)
	staged = Solve.lemmas_target("staged-pipeline", transferred)
	staged.name() == "staged-pipeline" and staged.kind() == Solve and staged.count() == 1
}

# ===========================================================================
# #139: Opt-in LRAT Certification API
# ===========================================================================

expect {
	safe_mid = Solve.prove_certified({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		claim: |v| {
			mid = v.lo + (v.hi - v.lo) // 2
			v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
		},
	})
	comm5 = Solve.prove_certified({
		vars: { a: Solve.uint(5), b: Solve.uint(5) }.Solve,
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
	})
	refuted = Solve.prove_certified({
		vars: Solve.map(Solve.u8, |x| { x: x }),
		claim: |v| v.x.lt(200),
	})
	crashes = Solve.prove_certified({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		claim: |v| {
			mid = (v.lo + v.hi) // 2
			v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
		},
	})
	gave_up = Solve.prove_certified({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		budget: 40,
	})
	ok_mid = match safe_mid {
		Ok(Proved({ proof_steps })) => proof_steps > 0
		_ => Bool.False
	}
	ok_comm5 = match comm5 {
		Ok(Proved({ proof_steps })) => proof_steps > 0
		_ => Bool.False
	}
	ok_mid
		and ok_comm5
		and refuted == Ok(Refuted({ x: 200 }))
		and crashes == Ok(Crashes({ lo: 1, hi: 255 }))
		and (
			match gave_up {
				Ok(GaveUp(eff)) => eff.conflicts == 40
				_ => Bool.False
			}
		)
}

# ===========================================================================
# #138: QuickXplain UNSAT Cores, Crash-Sound Hypothesis Audit, Goal Seeding
# ===========================================================================

expect {
	diagnosis = Solve.find_or_core({
		vars: CoresAndQualityTests.proto_vars,
		base: |_| Solve.truth(Bool.True),
		rules: CoresAndQualityTests.proto_rules,
		budget: 10_000,
	})
	sat_case = Solve.find_or_core({
		vars: CoresAndQualityTests.proto_vars,
		base: |_| Solve.truth(Bool.True),
		rules: CoresAndQualityTests.proto_rules.take_first(9),
		budget: 10_000,
	})
	empty_rules = Solve.find_or_core({
		vars: Solve.map(Solve.u8, |x| { x: x }),
		base: |v| v.x.lt(0),
		rules: [],
		budget: 1_000,
	})
	base_unsat = Solve.find_or_core({
		vars: Solve.map(Solve.u8, |x| { x: x }),
		base: |v| v.x.lt(0),
		rules: [{ name: "x > 5", rule: |v| v.x.gt(5) }],
		budget: 1_000,
	})
	core_ok = match diagnosis {
		Ok(UnsatCore({ core, core_indices, calls, .. })) =>
			core == ["window <= 8", "in-flight fits in window", "burst needs >= 12 in flight"]
				and core_indices == [3, 4, 9]
				and calls == 16
		_ => Bool.False
	}
	sat_ok = match sat_case {
		Ok(Satisfiable(v)) =>
			v.acked.value() <= v.got.value()
				and v.got.value() <= v.sent.value()
				and v.window.value() >= 1
				and v.window.value() <= 8
				and v.sent.value() <= v.acked.value() + v.window.value()
		_ => Bool.False
	}
	empty_ok = match empty_rules {
		Ok(UnsatCore({ core: [], core_indices: [], calls: 1, .. })) => Bool.True
		_ => Bool.False
	}
	base_ok = match base_unsat {
		Ok(UnsatCore({ core: [], core_indices: [], calls: 2, .. })) => Bool.True
		_ => Bool.False
	}
	core_ok and sat_ok and empty_ok and base_ok
}

# Crash-sound `Solve.audit_hypotheses`:
# - Dropping a guard `y != 0` that protects `x // y == 1` causes a crash (`Failing` = SAT),
#   so `y != 0` MUST be retained in `used`!
# - Unused independent hypotheses go into `unused`.
# - Vacuous hypotheses extract exact conflicting core (even with crash guards).
expect {
	mid_audit = Solve.audit_hypotheses({
		vars: { lo: Solve.u16, hi: Solve.u16, stride: Solve.u16 }.Solve,
		hypotheses: [
			{ name: "lo <= hi", rule: |v| v.lo.lte(v.hi) },
			{ name: "hi <= 1000", rule: |v| v.hi.lte(1000) },
			{ name: "lo is even", rule: |v| (v.lo % 2).eq(0) },
			{ name: "stride > 0", rule: |v| v.stride.gt(0) },
		],
		claim: |v| {
			mid = v.lo.plus_wrap(v.hi.minus_wrap(v.lo) // 2)
			Solve.all([v.lo.lte(mid), mid.lte(v.hi)])
		},
		budget: 10_000,
	})
	guard_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8, z: Solve.u8 }.Solve,
		hypotheses: [
			{ name: "y != 0", rule: |v| v.y.neq(0) },
			{ name: "x // y == 1", rule: |v| (v.x // v.y).eq(1) },
			{ name: "z > 0", rule: |v| v.z.gt(0) },
		],
		claim: |v| v.y.lte(v.x),
		budget: 10_000,
	})
	vac_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		hypotheses: [
			{ name: "y != 0", rule: |v| v.y.neq(0) },
			{ name: "x // y == 1", rule: |v| (v.x // v.y).eq(1) },
			{ name: "x // y == 2", rule: |v| (v.x // v.y).eq(2) },
		],
		claim: |v| v.x.eq(99),
		budget: 10_000,
	})
	crash_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		hypotheses: [{ name: "unguarded div", rule: |v| (v.x // v.y).eq(1) }],
		claim: |v| v.y.lte(v.x),
		budget: 10_000,
	})
	ok_mid = match mid_audit {
		Ok(Proved({ used, unused, witness, .. })) =>
			used == ["lo <= hi"] and unused == ["hi <= 1000", "lo is even", "stride > 0"] and witness.lo.value() <= witness.hi.value()
		_ => Bool.False
	}
	ok_guard = match guard_audit {
		Ok(Proved({ used, unused, witness, .. })) =>
			used == ["y != 0", "x // y == 1"] and unused == ["z > 0"] and witness.y.value() != 0 and witness.y.value() <= witness.x.value()
		_ => Bool.False
	}
	ok_vac = match vac_audit {
		Ok(Vacuous({ conflicting, conflicting_indices, .. })) =>
			conflicting == ["y != 0", "x // y == 1", "x // y == 2"] and conflicting_indices == [0, 1, 2]
		_ => Bool.False
	}
	ok_crash = match crash_audit {
		Ok(Crashes({ witness, .. })) => witness.y.value() == 0
		_ => Bool.False
	}
	ok_mid and ok_guard and ok_vac and ok_crash
}

# Lazy `Solve.mint_examples` + `Solve.prepare_named`:
# - Does not crash eagerly even on `Err(...)`.
# - Mints wrap-boundary seeds lazily when `Target.example` runs.
expect {
	lazy_err = Solve.mint_examples(
		Err(Malformed),
		[{ name: "deferred", revision: "1", assuming: [], extract: |v| v }],
	)
	seeds = Solve.mint_examples(
		CoresAndQualityTests.link_ready,
		[
			{ name: "wrap-first", revision: "1", assuming: [0], near: [0, 0, 0], within: 10_000, extract: CoresAndQualityTests.extract_link },
			{ name: "wrap-full", revision: "1", assuming: [0, 1], near: [500_000, 500_004, 500_008], within: 10_000, extract: CoresAndQualityTests.extract_link },
			{ name: "wrap-pending", revision: "1", assuming: [0, 2, 3], near: [999_999, 999_999, 999_999], within: 10_000, extract: CoresAndQualityTests.extract_link },
		],
	)
	t = Fuzz.target_with({
		name: "sliding-window-minted",
		examples: seeds,
		generator: CoresAndQualityTests.fast_link_generator,
		test: |s| if s.acked <= s.got and s.got <= s.sent and s.sent <= s.acked + 8 {
			Fuzz.keep
		} else {
			Fuzz.reject
		},
		show: Str.inspect,
	})
	e0 = Target.example(t, 0)
	e1 = Target.example(t, 1)
	e2 = Target.example(t, 2)
	lazy_err.len() == 1
		and Target.example_count(t) == 3
		and Target.show(t, e0.bytes) == "{ acked: 65528, got: 65528, sent: 65536 }"
		and Target.show(t, e1.bytes) == "{ acked: 524280, got: 524284, sent: 524288 }"
		and Target.show(t, e2.bytes) == "{ acked: 983039, got: 983047, sent: 983047 }"
}

## `FindTarget` and `AskTarget` expose `expect_mode`, `extra_names`, and `Certify`.
expect {
	ft = Solve.find_target({
		name: "find-unsat-certified",
		vars: Solve.u8,
		claim: |x| x.gt(200).both(x.lt(100)),
		expect_mode: Unsatisfiable,
		certify: Always,
	})
	at = Solve.ask_target({
		name: "ask-sat-core",
		vars: Solve.u8,
		claim: |x| x.lt(100),
		extras: |x| [x.eq(5), x.gt(10)],
		query: { near: [], assuming: [0, 1], within: 10_000 },
		expect_mode: Satisfiable,
		extra_names: ["x == 5", "x > 10"],
		certify: Auto,
	})
	ft.name() == "find-unsat-certified" and ft.kind() == Solve
		and at.name() == "ask-sat-core" and at.kind() == Solve
}

# ===========================================================================
# #140: Spec Quality Checks (`prove_when`, `cross_check*`, `prove_and_check`)
# ===========================================================================

expect {
	bounds = { lo: Solve.u32, hi: Solve.u32 }.Solve
	in_range = |v, f| {
		mid = f(v.lo, v.hi)
		Solve.all([v.lo.lte(mid), mid.lte(v.hi)])
	}
	proved_ok = match Solve.prove_when({
		vars: bounds,
		given: |v| v.lo.lte(v.hi),
		claim: |v| in_range(v, CoresAndQualityTests.careful_mid),
	}) {
		Ok(Proved({ witness, .. })) => witness.lo.value() <= witness.hi.value()
		_ => Bool.False
	}
	crashes_ok = Solve.prove_when({
		vars: bounds,
		given: |v| v.lo.lte(v.hi),
		claim: |v| in_range(v, CoresAndQualityTests.naive_mid),
	}) == Ok(Crashes({ lo: 1, hi: 4_294_967_295 }))
	vacuous_ok = match Solve.prove_when({
		vars: bounds,
		given: |v| v.lo.gt(v.hi).both(v.lo.lt(v.hi)),
		claim: |_| Solve.truth(Bool.False),
	}) {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	given_crash_ok = match Solve.prove_when({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		given: |v| (v.lo - v.hi).eq(0),
		claim: |v| v.lo.eq(v.hi),
	}) {
		Ok(Crashes(v)) => v.lo.value() < v.hi.value()
		_ => Bool.False
	}
	gave_up_ok = match Solve.prove_when({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		given: |v| v.a.gt(0).both(v.b.gt(0)),
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		budget: 50,
	}) {
		Ok(GaveUp(eff)) => eff.conflicts == 50
		_ => Bool.False
	}
	proved_ok and crashes_ok and vacuous_ok and given_crash_ok and gave_up_ok
}

expect {
	assign_u32 = |{ lo, hi }| [lo.to_u64(), hi.to_u64()]
	samples = [{ lo: 0.U32, hi: 0.U32 }, { lo: 10, hi: 20 }, { lo: 9, hi: 3 }]
	ok_u = Solve.cross_check({
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.lte(v.hi),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		assignment: assign_u32,
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		inputs: samples,
	}) == Agreed({ checked: 2, rejected: 1 })
	disagreed_u = Solve.cross_check({
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.lte(v.hi),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		assignment: assign_u32,
		concrete: |{ lo, hi }| CoresAndQualityTests.drifted_mid(lo, hi).to_u64(),
		inputs: samples,
	}) == Disagreed({ input: { lo: 10, hi: 20 }, symbolic: 15, concrete: 16 })
	all_rej = Solve.cross_check({
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.gt(v.hi).both(v.lo.lt(v.hi)),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		assignment: assign_u32,
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		inputs: samples,
	}) == AllRejected({ rejected: 3 })
	ok_s = Solve.cross_check_signed({
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.plus_signed(v.b),
		assignment: |{ a, b }| [a.to_u8_wrap().to_u64(), b.to_u8_wrap().to_u64()],
		concrete: |{ a, b }| (a + b).to_i64(),
		inputs: [{ a: 10.I8, b: -3.I8 }, { a: -5.I8, b: -7.I8 }],
	}) == Agreed({ checked: 2, rejected: 0 })
	ok_c = Solve.cross_check_claim({
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.lt_signed(v.b),
		assignment: |{ a, b }| [a.to_u8_wrap().to_u64(), b.to_u8_wrap().to_u64()],
		concrete: |{ a, b }| a < b,
		inputs: [{ a: -10.I8, b: 3.I8 }, { a: 5.I8, b: -2.I8 }],
	}) == Agreed({ checked: 2, rejected: 0 })
	ok_u and disagreed_u and all_rej and ok_s and ok_c
}

## Structurally bound `prove_and_check*` triad binds `symbolic(v)` into
## `claim(v, out)`, supports partial-operation short-circuiting under `given`,
## and preserves `solve_to_fuzz` pairing and lazy `Seeded` witness minting.
expect {
	paired = Solve.prove_and_check({
		name: "midpoint",
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.lte(v.hi),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		claim: |v, mid| Solve.all([v.lo.lte(mid), mid.lte(v.hi)]),
		generator: { lo: CoresAndQualityTests.u32_gen, hi: CoresAndQualityTests.u32_gen }.Fuzz,
		assignment: |{ lo, hi }| [lo.to_u64(), hi.to_u64()],
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		show: Str.inspect,
		seed: Seeded(|v| { lo: v.lo.value().to_u32_wrap(), hi: v.hi.value().to_u32_wrap() }),
	})
	partial_div = Solve.prove_and_check({
		name: "guarded-div",
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		given: |v| v.b.neq(0),
		symbolic: |v| v.a // v.b,
		claim: |v, q| q.lte(v.a),
		generator: { a: Fuzz.u8, b: Fuzz.u8 }.Fuzz,
		assignment: |{ a, b }| [a.to_u64(), b.to_u64()],
		concrete: |{ a, b }| (a // b).to_u64(),
		show: Str.inspect,
		seed: Seeded(|v| { a: v.a.value().to_u8_wrap(), b: v.b.value().to_u8_wrap() }),
		check_necessity: Bool.True,
	})
	signed_pc = Solve.prove_and_check_signed({
		name: "signed-add",
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		given: |v| v.a.plus_overflows_signed(v.b).not(),
		symbolic: |v| v.a.plus_signed(v.b),
		claim: |v, sum| sum.eq(v.b.plus_signed(v.a)),
		generator: { a: Fuzz.i8, b: Fuzz.i8 }.Fuzz,
		assignment: |{ a, b }| [a.to_u8_wrap().to_u64(), b.to_u8_wrap().to_u64()],
		concrete: |{ a, b }| (a + b).to_i64(),
		show: Str.inspect,
		certify: Always,
	})
	claim_pc = Solve.prove_and_check_claim({
		name: "signed-lt",
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		given: |v| v.a.lt_signed(v.b),
		symbolic: |v| v.a.lt_signed(v.b),
		claim: |_v, is_lt| is_lt,
		generator: { a: Fuzz.i8, b: Fuzz.i8 }.Fuzz,
		assignment: |{ a, b }| [a.to_u8_wrap().to_u64(), b.to_u8_wrap().to_u64()],
		concrete: |{ a, b }| a < b,
		show: Str.inspect,
		certify: Auto,
	})
	m0 = paired.get(0)
	m1 = paired.get(1)
	div_check = partial_div.get(1)
	signed_check = signed_pc.get(1)
	claim_check = claim_pc.get(1)
	match (m0, m1, div_check, signed_check, claim_check) {
		(Ok(p), Ok(c), Ok(dc), Ok(sc), Ok(cc)) =>
			paired.count() == 2
				and p.name() == "midpoint-proof" and p.kind() == Solve
				and c.name() == "midpoint-check" and c.kind() == Property
				and c.paired_target() == "midpoint-proof"
				and c.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
				# The witness, then the four corners of two ranges.
				and c.example_count() == 5
				and c.example(0).name == "midpoint-witness"
				and c.example(4).name == "midpoint-boundary-4"
				and [0, 1, 2, 3, 4].all(|i| c.show(c.example(i).bytes) != "")
				and dc.example_count() == 5
				# Corners with `b` at 0 were moved to values that meet `given`.
				and [0, 1, 2, 3, 4].all(|i| !dc.show(dc.example(i).bytes).contains("b: 0"))
				and sc.name() == "signed-add-check" and sc.paired_target() == "signed-add-proof"
				and cc.name() == "signed-lt-check" and cc.paired_target() == "signed-lt-proof"
		_ => Bool.False
	}
}

# ===========================================================================
# #141 & SymbolicModel helpers: `diagnose_gave_up`, `pure`, `has_bounded_decls`,
# `prove_detailed`, `find_detailed`
# ===========================================================================

expect {
	diag_mul = Solve.diagnose_gave_up(
		{ a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		|v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		Prove,
	)
	diag_bad = Solve.diagnose_gave_up(
		{ a: Solve.u8, b: Solve.u16 }.Solve,
		|v| v.a.eq(v.b),
		Prove,
	)
	ok_mul = match diag_mul {
		Ok(d) =>
			d.kind == NonlinearArithmetic
				and d.nonlinear_share_pct >= 40
				and d.total_clauses > 0
				and (d.hotspots.first().map_ok(|h| h.op_name) == Ok("multiply_wrap"))
				and !d.suggestions.is_empty()
		Err(_) => Bool.False
	}
	ok_mul and diag_bad == Err(WidthMismatch({ left: 8, right: 16 }))
}

expect {
	unbounded_pure = Solve.pure(42)
	unbounded_vars = { x: Solve.u8, y: Solve.u16, b: Solve.bool }.Solve
	bounded_vars = Solve.u64_in(0, 100)
	pd = Solve.prove_detailed(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| {
			s = (v.x.plus_wrap(v.y)).shared()
			s.eq(v.y.plus_wrap(v.x))
		},
		10_000,
	)
	fd = Solve.find_detailed(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| (v.x + v.y).eq(44),
		10_000,
	)
	ok_pd = match pd {
		Ok(r) => r.outcome == Proved and r.bits == 16 and r.vars > 0 and r.clauses > 0 and r.definitions == 1
		Err(_) => Bool.False
	}
	ok_fd = match fd {
		Ok(r) => match r.outcome {
			Found(v) => v.x.value() + v.y.value() == 44 and r.bits == 16 and r.definitions == 0 and r.clauses > 0
			_ => Bool.False
		}
		Err(_) => Bool.False
	}
	!Solve.has_bounded_decls(unbounded_pure)
		and !Solve.has_bounded_decls(unbounded_vars)
		and Solve.has_bounded_decls(bounded_vars)
		and ok_pd
		and ok_fd
}

# Additional coverage: budget exhaustion in find_or_core & audit_hypotheses,
# cross_check crash branches, target constructors, prove_and_check Unseeded/Seeded.
expect {
	hard_core = Solve.find_or_core({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		base: |v| v.a.times_wrap(v.b).neq(v.b.times_wrap(v.a)),
		rules: [{ name: "a > 0", rule: |v| v.a.gt(0) }],
		budget: 20,
	})
	hard_audit = Solve.audit_hypotheses({
		vars: { a: Solve.uint(10), b: Solve.uint(10) }.Solve,
		hypotheses: [{ name: "a > 0", rule: |v| v.a.gt(0) }],
		claim: |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)),
		budget: 20,
	})
	refuted_audit = Solve.audit_hypotheses({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		hypotheses: [{ name: "x < 10", rule: |v| v.x.lt(10) }],
		claim: |v| v.x.lt(5),
		budget: 1_000,
	})
	(
		match hard_core {
			Ok(GaveUp({ calls: 1, effort })) => effort.conflicts == 20
			_ => Bool.False
		}
	)
		and (
			match hard_audit {
				Ok(GaveUp({ calls: 1, effort })) => effort.conflicts == 20
				_ => Bool.False
			}
		)
		and (
			match refuted_audit {
				Ok(Refuted({ witness, .. })) => witness.x.value() >= 5 and witness.x.value() < 10
				_ => Bool.False
			}
		)
}

expect {
	assign_u8 = |{ x, y }| [x.to_u64(), y.to_u64()]
	given_crash = Solve.cross_check({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		given: |v| (v.x // v.y).eq(1),
		symbolic: |v| v.x + v.y,
		assignment: assign_u8,
		concrete: |{ x, y }| (x + y).to_u64(),
		inputs: [{ x: 1.U8, y: 0.U8 }],
	})
	sym_crash = Solve.cross_check({
		vars: { x: Solve.u8, y: Solve.u8 }.Solve,
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.x // v.y,
		assignment: assign_u8,
		concrete: |{ x, y }| x.to_u64() + y.to_u64(),
		inputs: [{ x: 1.U8, y: 0.U8 }],
	})
	unsigned_t = Solve.cross_check_target({
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		name: "unsigned-cc",
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.plus_wrap(v.b),
		generator: { a: Fuzz.u8, b: Fuzz.u8 }.Fuzz,
		assignment: |{ a, b }| [a.to_u64(), b.to_u64()],
		concrete: |{ a, b }| a.plus_wrap(b).to_u64(),
		show: Str.inspect,
		paired_target_name: "unsigned-proof",
	})
	signed_t = Solve.cross_check_signed_target({
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		name: "signed-cc",
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.plus_signed(v.b),
		generator: { a: Fuzz.i8, b: Fuzz.i8 }.Fuzz,
		assignment: |{ a, b }| [a.to_u8_wrap().to_u64(), b.to_u8_wrap().to_u64()],
		concrete: |{ a, b }| a.to_i64() + b.to_i64(),
		show: Str.inspect,
		paired_target_name: "signed-proof",
	})
	claim_t = Solve.cross_check_claim_target({
		vars: { a: Solve.u8, b: Solve.u8 }.Solve,
		name: "claim-cc",
		given: |_| Solve.truth(Bool.True),
		symbolic: |v| v.a.lt_signed(v.b),
		generator: { a: Fuzz.i8, b: Fuzz.i8 }.Fuzz,
		assignment: |{ a, b }| [a.to_u8_wrap().to_u64(), b.to_u8_wrap().to_u64()],
		concrete: |{ a, b }| a < b,
		show: Str.inspect,
	})
	pt = Solve.prove_target({
		name: "pt-cert-vac",
		vars: Solve.u8,
		claim: |x| x.lt(10).implies(x.lt(20)),
		certify: Always,
		vacuity: Check,
	})
	pwt = Solve.prove_when_target({
		name: "pwt-cert-nec",
		vars: Solve.u8,
		given: |x| x.lt(10),
		claim: |x| x.plus_wrap(1).eq(Solve.Uint.from_u8(1).plus_wrap(x)),
		certify: Auto,
		check_necessity: Bool.True,
	})
	suite_t = Solve.suite_target({
		name: "spec-suite",
		claims: [
			Solve.prove_when_spec({
				name: "pws-1",
				vars: Solve.u8,
				given: |x| x.lt(10),
				claim: |x| x.lt(20),
				certify: Always,
				check_necessity: Bool.True,
			}),
		],
	})
	unseeded_pc = Solve.prove_and_check({
		name: "mid-unseeded",
		vars: { lo: Solve.u32, hi: Solve.u32 }.Solve,
		given: |v| v.lo.lte(v.hi),
		symbolic: |v| CoresAndQualityTests.careful_mid(v.lo, v.hi),
		claim: |v, mid| Solve.all([v.lo.lte(mid), mid.lte(v.hi)]),
		generator: { lo: CoresAndQualityTests.u32_gen, hi: CoresAndQualityTests.u32_gen }.Fuzz,
		assignment: |{ lo, hi }| [lo.to_u64(), hi.to_u64()],
		concrete: |{ lo, hi }| CoresAndQualityTests.careful_mid(lo, hi).to_u64(),
		show: Str.inspect,
		certify: Off,
	})
	(
		match given_crash {
			GivenCrashed({ problem: DivByZero, .. }) => Bool.True
			_ => Bool.False
		}
	)
		and (
			match sym_crash {
				SymbolicCrashed({ problem: DivByZero, .. }) => Bool.True
				_ => Bool.False
			}
		)
		and unsigned_t.paired_target() == "unsigned-proof"
		and unsigned_t.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
		and signed_t.paired_target() == "signed-proof"
		and signed_t.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
		and claim_t.goals() == ["precondition satisfied", "symbolic and concrete agreed"]
		and pt.name() == "pt-cert-vac"
		and pwt.name() == "pwt-cert-nec"
		and suite_t.name() == "spec-suite"
		and unseeded_pc.count() == 2
		and (unseeded_pc.get(1).map_ok(|t| t.example_count()) == Ok(0))
}

## `diagnose_gave_up` classifies linear search-budget exhaustion as `SearchBudget`.
expect {
	diag_search = Solve.diagnose_gave_up(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| v.x.lt(v.y),
		Find,
	)
	match diag_search {
		Ok(d) => d.kind == SearchBudget and d.total_clauses > 0 and !d.suggestions.is_empty()
		Err(_) => Bool.False
	}
}

## Public Wave 1B helpers: `prove_checked`, `prove_detailed_with`, `find_detailed_with`,
## `extract_pure`, `let_`, `let_claim`, and `Target.verification_certify`.
expect {
	checked_ok = Solve.prove_checked({
		vars: { lo: Solve.u8, hi: Solve.u8 }.Solve,
		claim: |v| v.lo.lte(v.hi).implies((v.lo + (v.hi - v.lo) // 2).lte(v.hi)),
		certify: Auto,
	})
	checked_vac = Solve.prove_checked({
		vars: Solve.u8,
		claim: |x| Solve.all([x.lt(10).implies(x.lt(20)), Solve.if_else_claim(x.lte(255), Solve.truth(Bool.True), x.eq(0))]),
	})
	checked_top_false = Solve.prove_checked({
		vars: Solve.u8,
		claim: |x| Solve.truth(Bool.False).implies(x.eq(42)),
	})
	pd_cert = Solve.prove_detailed_with(
		{ a: Solve.u8, b: Solve.u8 }.Solve,
		|v| Solve.let_(v.a.plus_wrap(v.b), |sum| Solve.let_claim(sum.eq(v.b.plus_wrap(v.a)), |ok| ok.both(ok))),
		{ budget: 10_000, certify: Always },
	)
	fd_cert = Solve.find_detailed_with(
		Solve.u8,
		|x| x.lt(5).both(x.gt(10)),
		{ budget: 10_000, certify: Auto },
	)
	ok_checked = match checked_ok {
		Ok(Proved({ witness: Witness(v), certified: Bool.True, proof_steps: Ok(steps), .. })) =>
			v.lo.value() <= v.hi.value() and steps > 0
		_ => Bool.False
	}
	ok_vac = match checked_vac {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	ok_top_false = match checked_top_false {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	ok_pd = match pd_cert {
		Ok(r) => r.outcome == Proved and r.certified and (r.proof_steps.map_ok(|s| s > 0) ?? Bool.False) and r.definitions == 2
		Err(_) => Bool.False
	}
	ok_fd = match fd_cert {
		Ok(r) => r.outcome == None and r.certified and (r.proof_steps.map_ok(|s| s > 0) ?? Bool.False)
		Err(_) => Bool.False
	}
	ok_pure = Solve.extract_pure(Solve.pure("unit")) == Ok("unit")
		and Solve.extract_pure(Solve.u8) == Err(Malformed)
	ok_flags = Target.verification_certify([1]) == Forced
		and Target.verification_certify([]) == Default
	ok_checked and ok_vac and ok_top_false and ok_pd and ok_fd and ok_pure and ok_flags
}

## A symbolic callback inspecting a free variable through eval must never
## be invoked a second time on constants while checking concrete inputs.
expect {
	branch = |v| match v.eval() {
		Ok(0) => Solve.Uint.from_u8(1)
		_ => v
	}
	out = Solve.cross_check({
		vars: Solve.u8,
		symbolic: branch,
		given: |_| Solve.truth(Bool.True),
		assignment: |x| [x.to_u64()],
		concrete: |x| if x == 0 {
			1
		} else {
			x.to_u64()
		},
		inputs: [0.U8],
	})
	premise = Solve.cross_check({
		vars: Solve.u8,
		symbolic: |v| v,
		given: |v| Solve.truth(v.eval() != Ok(0)),
		assignment: |x| [x.to_u64()],
		concrete: |x| x.to_u64(),
		inputs: [0.U8],
	})
	out == Disagreed({ input: 0, symbolic: 0, concrete: 1 })
		and premise == Agreed({ checked: 1, rejected: 0 })
}

## Width, lower and upper bounds, flag and arity must match before
## evaluating a premise, including a premise that rejects all inputs.
expect {
	check = |values| Solve.cross_check({
		vars: { x: Solve.u8_in(1, 8), ready: Solve.bool }.Solve,
		symbolic: |v| v.x,
		given: |_| Solve.truth(Bool.False),
		assignment: |_| values,
		concrete: |x| x,
		inputs: [0.U64],
	})
	check([1, 1]) == AllRejected({ rejected: 1 }) and [[0, 0], [9, 0], [1, 2], [1], [1, 0, 1], [256, 1]].all(|xs| check(xs) == InvalidAssignment(0))
}

## Disjunction and cap coverage cannot be reported as fully witnessed.
expect {
	check = |n| Solve.prove_checked({
		vars: Solve.u8,
		certify: Always,
		claim: |x| {
			var $i = 0.U64
			var $paths = []
			while $i < n {
				h = x.eq(Solve.num($i))
				$paths = $paths.append(h.implies(h))
				$i = $i + 1
			}
			Solve.all($paths.append(x.neq(x).implies(x.neq(x))))
		},
	})
	nested = Solve.prove_checked({
		vars: Solve.u8,
		claim: |x| Solve.any([x.neq(x).implies(x.neq(x)).shared(), x.eq(0)]),
	})
	match (check(31), check(32), nested) {
		(Ok(Vacuous(_)), Ok(Incomplete({ checked_paths: 32, capped: Bool.True, .. })), Ok(Incomplete({ unsupported: ["any"], checked_paths: 0, .. }))) => Bool.True
		_ => Bool.False
	}
}

## Different raw assignments can map to identical values. Hitting the limit
## cannot establish exhaustion, even when it equals the true model count.
expect {
	check = |limit| Solve.enumerate_detailed(Solve.map(Solve.uint(2), |x| x.minus_wrap(x)), |x| x.eq(0), limit, 10_000)
	match (check(0), check(4), check(5)) {
		(Ok({ stopped: Limit, .. }), Ok({ stopped: Limit, .. }), Ok({ stopped: Exhausted, assignments, values, .. })) =>
			assignments.len() == 4 and [[0], [1], [2], [3]].all(|a| assignments.contains(a)) and values.all(|x| x.eval() == Ok(0))
		_ => Bool.False
	}
}

## The protected division can be removed even though removing the guard
## alone introduces a crash. The guard is sufficient and is necessary.
expect {
	h = { name: "nonzero", rule: |x| x.neq(0) }
	d = { name: "division", rule: |x| (x // x).eq(1) }
	good = Solve.audit_hypotheses({ vars: Solve.u8, hypotheses: [h, d], claim: |x| x.neq(0) })
	bad = Solve.audit_hypotheses({ vars: Solve.u8, hypotheses: [d, h], claim: |x| x.neq(0) })
	match (good, bad) {
		(Ok(Proved({ used: ["nonzero"], unused: ["division"], .. })), Ok(Crashes(_))) => Bool.True
		_ => Bool.False
	}
}

## Unused declarations still have to describe a legal assignment.
expect {
	check = |vars| Solve.cross_check({
		vars,
		symbolic: |_| Solve.Uint.from_u8(1),
		given: |_| Solve.truth(Bool.True),
		assignment: |_| [0],
		concrete: |_| 1,
		inputs: [0.U64],
	})
	check(Solve.u8_in(0, 256)) == InvalidAssignment(0)
		and check(Solve.uint(0)) == InvalidAssignment(0)
		and check(Solve.uint(65)) == InvalidAssignment(0)
}

# ===========================================================================
# What `Proved` promises: premises that can hold, and only what a term runs
# ===========================================================================

below_and_above = |v| v.x.lt(5).both(v.x.gt(10))

between = |v| v.x.gt(5).both(v.x.lt(10))

is_vacuous = |answer| match answer {
	Ok(Vacuous(_)) => Bool.True
	_ => Bool.False
}

is_incomplete = |answer| match answer {
	Ok(Incomplete(_)) => Bool.True
	_ => Bool.False
}

proved_byte = |claim| Solve.prove(Solve.map(Solve.u8, |x| { x: x }), claim)

## Every way to say "p implies q" gives the same answer.
expect is_vacuous(proved_byte(|v| below_and_above(v).implies(v.x.eq(99))))
expect is_vacuous(proved_byte(|v| below_and_above(v).not().either(v.x.eq(99))))
expect is_vacuous(proved_byte(|v| v.x.eq(99).either(below_and_above(v).not())))
expect is_vacuous(proved_byte(|v| Solve.any([v.x.lt(5).not(), v.x.gt(10).not(), v.x.eq(99)])))
expect is_vacuous(proved_byte(|v| Solve.all([v.x.lt(5), v.x.gt(10), v.x.neq(99)]).not()))
expect is_vacuous(proved_byte(|v| below_and_above(v).shared().not().either(v.x.eq(99))))
expect is_vacuous(proved_byte(|v| "not (${v.x} < 5 and ${v.x} > 10) or ${v.x} == 99"))
expect proved_byte(|v| between(v).implies(v.x.neq(99))) == Ok(Proved)
expect proved_byte(|v| between(v).not().either(v.x.neq(99))) == Ok(Proved)
expect proved_byte(|v| Solve.any([v.x.lte(5), v.x.gte(10), v.x.neq(99)])) == Ok(Proved)

## A counterexample comes before an impossible premise elsewhere in the claim.
expect proved_byte(|v| below_and_above(v).implies(v.x.eq(99)).both(v.x.neq(7))) == Ok(Refuted({ x: 7 }))

## `x.neq(y)` may be a premise written with `not` or a plain side of an `or`.
## When it is always true, the answer says that instead of guessing.
expect is_incomplete(Solve.prove(Solve.map(Solve.u8_in(10, 20), |x| { x: x }), |v| v.x.neq(5).either(v.x.eq(99))))
expect Solve.prove(Solve.map(Solve.u8_in(10, 20), |x| { x: x }), |v| v.x.neq(15).either(v.x.eq(15))) == Ok(Proved)

## Two things that never happen together are not a premise and a conclusion.
expect proved_byte(|v| v.x.lt(5).both(v.x.gt(10)).not()) == Ok(Proved)

## An impossible premise around such a side is still impossible.
expect is_vacuous(proved_byte(|v| below_and_above(v).implies(v.x.neq(1).either(v.x.eq(99)))))

## The other forms of `prove` answer alike.
expect {
	vars = Solve.map(Solve.u8, |x| { x: x })
	claim = |v| below_and_above(v).implies(v.x.eq(99))
	within = match Solve.prove_within(vars, claim, 1_000) {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	certified = match Solve.prove_certified({ vars, claim }) {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	detailed = match Solve.prove_detailed(vars, claim, 1_000) {
		Ok({ outcome: Vacuous(_), .. }) => Bool.True
		_ => Bool.False
	}
	unchecked = match Solve.prove_detailed_with(vars, claim, { check_premises: Bool.False }) {
		Ok({ outcome: Proved, .. }) => Bool.True
		_ => Bool.False
	}
	within and certified and detailed and unchecked
}

## `folded` marks a claim that never reached the solver.
expect {
	folded = |claim| match Solve.prove_checked({ vars: Solve.map(Solve.u8, |x| { x: x }), claim }) {
		Ok(Proved(found)) => found.folded
		_ => Bool.False
	}
	folded(|v| v.x.eq(v.x)) and !folded(|v| v.x.plus_wrap(1).minus_wrap(1).eq(v.x))
}
