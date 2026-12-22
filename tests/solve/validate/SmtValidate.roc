## Test-only `Term -> SMT-LIB2` (`QF_BV`) serializer and 8/16/32/64-bit
## differential test corpus.
##
## Every numeric term translates to `(val_bv, def_bool)` and every claim to
## `(val_bool, def_bool)` matching `Term.eval` / `Blast.holds` semantics:
## - `Div`, `Rem`, `SignedDiv` gate `def` on `divisor != 0` (and not `I_MIN / -1`).
## - `Shift` reduces fixed shift counts modulo width (`count % W`).
## - `ShiftBy` reduces variable shift counts modulo `W` in `max(W, Wc, 7)` bits.
## - `All`, `Any`, `Implies`, `Choose`, `Select`, `SelectOr`, `Update` preserve
##   exact short-circuiting definedness.
## - Subterms are SSA-bound (`declare-const` + `assert (= ...)`) to keep DAGs
##   linear for Z3 / Bitwuzla.
import solver.Term
import solver.Engine
import solver.EmitSmt2

SmtValidate := [].{
	QueryMode : EmitSmt2.QueryMode

	Case : {
		name : Str,
		width : U8,
		decls : List(Engine.Decl),
		term : Term,
		budget : U64,
		allow_gave_up : Bool,
	}

	## Emit a complete `QF_BV` SMT-LIB2 script ending with `(check-sat)`.
	to_smt2 : List(Engine.Decl), Term, QueryMode -> Try(Str, Term.Fault)
	to_smt2 = |decls, raw, mode| EmitSmt2.to_smt2(decls, raw, mode)

	## Emit a `QF_BV` query that also appends `(get-value (...))` for all declared vars + `(def, val)`.
	to_smt2_get_values : List(Engine.Decl), Term, QueryMode -> Try(Str, Term.Fault)
	to_smt2_get_values = |decls, raw, mode| EmitSmt2.to_smt2_with_values(decls, raw, mode)

	## Emit a `QF_BV` query pinning all declared variables to concrete values, to verify a model.
	model_check_smt2 : List(Engine.Decl), Term, List(U64), QueryMode -> Try(Str, Term.Fault)
	model_check_smt2 = |decls, raw, concrete, mode| EmitSmt2.model_check_smt2(decls, raw, concrete, mode)

	# -- 8 / 16 / 32 / 64-bit Differential Corpus & Generator -----------------

	step_rng : U64 -> U64
	step_rng = |seed| {
		a = seed.bitwise_xor(seed.shl_wrap(13))
		b = a.bitwise_xor(a.shr_wrap(7))
		b.bitwise_xor(b.shl_wrap(17))
	}

	pick_rng : U64, U64 -> U64
	pick_rng = |seed, bound| seed.shr_wrap(24) % bound

	## Targeted differential cases at width `w` (8, 16, 32, 64) covering every
	## `Term` operator, signed edge case, shift/rotate, bit count, slice/concat,
	## table select/update, short-circuiting, and `Given` sharing.
	targeted_cases : U8 -> List(Case)
	targeted_cases = |w| {
		top = Term.mask(w)
		sign_b = (1.U64).shl_wrap(w - 1)
		d1 = [{ sort: Number(w), lo: 0, hi: top }]
		d2 = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		d3 = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		x = Term.Var(0, w)
		y = Term.Var(1, w)
		z = Term.Var(2, w)
		half_w = w // 2
		narrow_idx_w = 2.U8
		narrow_decls = [
			{ sort: Number(narrow_idx_w), lo: 0, hi: Term.mask(narrow_idx_w) },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		wide_idx_decls = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
		]
		range_decls = [
			{ sort: Number(w), lo: 3, hi: U64.min(top, 250) },
			{ sort: Number(w), lo: 1, hi: U64.min(top, 100) },
			{ sort: Flag, lo: 0, hi: 1 },
		]
		w8 = 8.U8
		[
			# 1. Checked midpoint (Proved) & naive midpoint (Crashes)
			{
				name: "safe_midpoint",
				width: w,
				decls: d2,
				term: Implies(
					Compare(Lte, x, y),
					{
						mid = Term.shared(Arith(Plus, x, Arith(Div, Arith(Minus, y, x), Const(2, w))))
						All([Compare(Lte, x, mid), Compare(Lte, mid, y)])
					},
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "naive_midpoint_crashes",
				width: w,
				decls: d2,
				term: Implies(
					Compare(Lte, x, y),
					{
						mid = Arith(Div, Arith(Plus, x, y), Const(2, w))
						All([Compare(Lte, x, mid), Compare(Lte, mid, y)])
					},
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 2. Unsigned checked vs wrap & overflows identities
			{
				name: "unsigned_overflow_identities",
				width: w,
				decls: d2,
				term: All([
					Same(Overflows(Plus, x, y), Compare(Lt, Arith(PlusWrap, x, y), x)),
					Same(Overflows(Minus, x, y), Compare(Lt, x, y)),
					Implies(Not(Overflows(Plus, x, y)), Compare(Eq, Arith(Plus, x, y), Arith(PlusWrap, x, y))),
					Implies(Not(Overflows(Minus, x, y)), Compare(Eq, Arith(Minus, x, y), Arith(MinusWrap, x, y))),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 3. Signed add/sub overflow & compare identities
			{
				name: "signed_add_sub_identities",
				width: w,
				decls: d2,
				term: All([
					Implies(Not(SignedOverflows(Plus, x, y)), Compare(Eq, Signed(Plus, x, y), Arith(PlusWrap, x, y))),
					Implies(Not(SignedOverflows(Minus, x, y)), Compare(Eq, Signed(Minus, x, y), Arith(MinusWrap, x, y))),
					Same(SignedCompare(Lt, x, y), Not(SignedCompare(Lte, y, x))),
					Same(SignedOverflows(Minus, Const(0, w), x), Compare(Eq, x, Const(sign_b, w))),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 4. Signed multiplication: exact on small ranges at all widths 8..64, refutable counterexample
			{
				name: "signed_mul_bounded",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: U64.min(top, 15) }, { sort: Number(w), lo: 0, hi: U64.min(top, 15) }],
				term: Implies(
					Not(SignedOverflows(Times, x, y)),
					Compare(Eq, Signed(Times, x, y), Arith(TimesWrap, x, y)),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 5. Unsigned & signed resize roundtrips
			{
				name: "resize_roundtrip",
				width: w,
				decls: d1,
				term: {
					wide_w = if w < 64 {
						w + 1
					} else {
						64
					}
					All([
						Compare(Eq, Resize(Checked, Resize(Checked, x, wide_w), w), x),
						Compare(Eq, SignedResize(SignedResize(x, wide_w), w), x),
						Compare(Eq, Resize(Wrap, Resize(Checked, x, wide_w), w), x),
						Compare(Eq, Resize(Wrap, x, half_w), Bits(x, 0, half_w)),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 6. Narrowing checked resize crashes outside bounds
			{
				name: "narrow_checked_crashes",
				width: w,
				decls: d1,
				term: Compare(Lte, Resize(Checked, x, half_w), Const(Term.mask(half_w), half_w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 7. Narrowing signed resize crashes outside signed range
			{
				name: "narrow_signed_crashes",
				width: w,
				decls: d1,
				term: SignedCompare(Lte, SignedResize(x, half_w), Const(Term.mask(half_w - 1), half_w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 8. Fixed shifts (including count >= w) and bit tricks
			{
				name: "bit_tricks_and_fixed_shift",
				width: w,
				decls: d2,
				term: All([
					Compare(Eq, Arith(PlusWrap, x, BitNot(x)), Const(top, w)),
					Compare(Eq, Arith(PlusWrap, Arith(BitAnd, x, y), Arith(BitXor, x, y)), Arith(BitOr, x, y)),
					Compare(Eq, Shift(Left, x, w + 3), Shift(Left, x, 3)),
					Compare(Eq, Shift(Right, x, w + 1), Shift(Right, x, 1)),
					Compare(Eq, Shift(RightSigned, x, w + 1), Shift(RightSigned, x, 1)),
					Implies(Not(Compare(Eq, x, Const(0, w))), Compare(Lte, Arith(BitAnd, x, Arith(Minus, x, Const(1, w))), x)),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 9. Variable shifts & rotations (`ShiftBy`) with independent count width (8-bit count on W-bit word)
			{
				name: "shift_by_rotates",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: top }, { sort: Number(w8), lo: 0, hi: 255 }],
				term: All([
					Compare(Eq, ShiftBy(RotateLeft, ShiftBy(RotateRight, x, Var(1, w8)), Var(1, w8)), x),
					Implies(
						Compare(Eq, Arith(Rem, Var(1, w8), Const(w.to_u64(), w8)), Const(2, w8)),
						All([
							Compare(Eq, ShiftBy(Left, x, Var(1, w8)), Shift(Left, x, 2)),
							Compare(Eq, ShiftBy(Right, x, Var(1, w8)), Shift(Right, x, 2)),
						]),
					),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 10. Non-power-of-two ShiftBy (`w - 1`, e.g. 7/15/31/63 bits)
			{
				name: "shift_by_non_pow2",
				width: w,
				decls: [{ sort: Number(w - 1), lo: 0, hi: Term.mask(w - 1) }, { sort: Number(w8), lo: 0, hi: 255 }],
				term: {
					xw = Term.Var(0, w - 1)
					cw = Term.Var(1, w8)
					Compare(Eq, ShiftBy(RotateRight, ShiftBy(RotateLeft, xw, cw), cw), xw)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 11. `Bits` & `Concat` roundtrip
			{
				name: "bits_concat_roundtrip",
				width: w,
				decls: d1,
				term: Compare(Eq, Concat(Bits(x, half_w, w), Bits(x, 0, half_w)), x),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 12. `BitCount` (`Clz`, `Ctz`, `Popcount`) identities
			{
				name: "bit_counts",
				width: w,
				decls: d1,
				term: All([
					Compare(Lte, BitCount(Popcount, x), Const(w.to_u64(), w)),
					Compare(Eq, Arith(Plus, BitCount(Popcount, x), BitCount(Popcount, BitNot(x))), Const(w.to_u64(), w)),
					Same(Compare(Eq, x, Const(0, w)), Compare(Eq, BitCount(Clz, x), Const(w.to_u64(), w))),
					Same(Compare(Eq, x, Const(0, w)), Compare(Eq, BitCount(Ctz, x), Const(w.to_u64(), w))),
					Implies(Not(Compare(Eq, Arith(BitAnd, x, Const(1, w)), Const(0, w))), Compare(Eq, BitCount(Ctz, x), Const(0, w))),
					Implies(Not(Compare(Eq, Arith(BitAnd, x, Const(sign_b, w)), Const(0, w))), Compare(Eq, BitCount(Clz, x), Const(0, w))),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 13. `Div` / `Rem` by power-of-two (full width) & bounded general `Div`/`Rem` + guard
			{
				name: "div_rem_pow2_and_guard",
				width: w,
				decls: d2,
				term: All([
					Implies(
						Not(Compare(Eq, y, Const(0, w))),
						Compare(Lte, Arith(Div, x, Const(4, w)), x),
					),
					Compare(Eq, Arith(Plus, Arith(Times, Arith(Div, x, Const(4, w)), Const(4, w)), Arith(Rem, x, Const(4, w))), x),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "div_rem_bounded_general",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: U64.min(top, 31) }, { sort: Number(w), lo: 0, hi: U64.min(top, 15) }],
				term: All([
					Compare(Eq, Arith(Plus, Arith(Times, Arith(Div, x, Const(5, w)), Const(5, w)), Arith(Rem, x, Const(5, w))), x),
					Any([Compare(Eq, y, Const(0, w)), Compare(Lte, Arith(Div, x, y), x)]),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 14. `SignedDiv` (`Div`, `Rem`): power-of-2 & `-1` (`I_MIN / -1` crashes) + 4-sign bounded identity
			{
				name: "signed_div_rem_pow2_and_neg1",
				width: w,
				decls: d1,
				term: All([
					Compare(
						Eq,
						Arith(PlusWrap, Arith(TimesWrap, SignedDiv(Div, x, Const(4, w)), Const(4, w)), SignedDiv(Rem, x, Const(4, w))),
						x,
					),
					Implies(
						Not(Compare(Eq, x, Const(sign_b, w))),
						Compare(Eq, SignedDiv(Div, x, Const(top, w)), Signed(Minus, Const(0, w), x)),
					),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "signed_div_min_neg1_crashes",
				width: w,
				decls: d1,
				term: Compare(Eq, SignedDiv(Div, x, Const(top, w)), Arith(PlusWrap, x, Const(0, w))),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "signed_div_four_signs_bounded",
				width: w,
				decls: [
					{ sort: Number(w), lo: 0, hi: U64.min(top, 31) },
					{ sort: Number(w), lo: 1, hi: U64.min(top, 7) },
					{ sort: Flag, lo: 0, hi: 1 },
					{ sort: Flag, lo: 0, hi: 1 },
				],
				term: {
					sx = Term.shared(Choose(Flag(2), Signed(Minus, Const(0, w), x), x))
					sy = Term.shared(Choose(Flag(3), Signed(Minus, Const(0, w), y), y))
					Compare(
						Eq,
						Arith(PlusWrap, Arith(TimesWrap, SignedDiv(Div, sx, sy), sy), SignedDiv(Rem, sx, sy)),
						sx,
					)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 15. `Select`, `SelectOr`, `Update` (narrow & wide index, OOB, short-circuiting, sequential updates)
			{
				name: "select_narrow_short_circuit",
				width: w,
				decls: narrow_decls,
				term: {
					idx2 = Term.Var(0, narrow_idx_w)
					a1 = Term.Var(1, w)
					a2 = Term.Var(2, w)
					crash_div = Arith(Div, Const(1, w), Const(0, w))
					tbl = [a1, a2, crash_div, Const(7, w)]
					picked = Select(tbl, idx2)
					Implies(
						Not(Compare(Eq, idx2, Const(2, narrow_idx_w))),
						All([
							Implies(Compare(Eq, idx2, Const(0, narrow_idx_w)), Compare(Eq, picked, a1)),
							Implies(Compare(Eq, idx2, Const(1, narrow_idx_w)), Compare(Eq, picked, a2)),
							Implies(Compare(Eq, idx2, Const(3, narrow_idx_w)), Compare(Eq, picked, Const(7, w))),
						]),
					)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "select_oob_crashes",
				width: w,
				decls: wide_idx_decls,
				term: Compare(Lte, Select([y, z, Const(5, w)], x), Const(top, w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "select_or_and_empty",
				width: w,
				decls: wide_idx_decls,
				term: {
					crash_div = Arith(Div, Const(1, w), Const(0, w))
					s1 = SelectOr([y, crash_div, z], x, Const(42, w))
					s2 = SelectOr([], Arith(PlusWrap, x, Const(1, w)), y)
					All([
						Implies(Compare(Eq, x, Const(0, w)), Compare(Eq, s1, y)),
						Implies(Compare(Lte, Const(3, w), x), Compare(Eq, s1, Const(42, w))),
						Compare(Eq, s2, y),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "update_read_over_write",
				width: w,
				decls: d3,
				term: {
					crash_div = Arith(Div, Const(1, w), Const(0, w))
					tbl0 = [Const(10, w), crash_div, y, Const(30, w)]
					tbl1 = Term.update(tbl0, x, z)
					Implies(
						All([Compare(Lt, x, Const(4, w)), Not(Compare(Eq, x, Const(1, w)))]),
						Compare(Eq, Select(tbl1, x), z),
					)
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 16. Range bounds + Flag + nested/sibling `Given` + `Choose`
			{
				name: "range_flag_given_choose",
				width: w,
				decls: range_decls,
				term: {
					f = Term.Flag(2)
					g1 = Given([Arith(PlusWrap, x, Const(1, w))], Term.shared(Arith(PlusWrap, Ref(0), Const(2, w))))
					g2 = Given([Arith(PlusWrap, y, Const(4, w))], Term.shared(Arith(PlusWrap, Ref(0), Const(2, w))))
					chosen = Choose(f, g1, g2)
					All([
						Compare(Lte, Const(3, w), x),
						Compare(Lte, y, Const(U64.min(top, 100), w)),
						Implies(f, Compare(Eq, chosen, Arith(PlusWrap, x, Const(3, w)))),
						Implies(Not(f), Compare(Eq, chosen, Arith(PlusWrap, y, Const(6, w)))),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 17. Refutable claim (Finding mode SAT, Proving mode Refuted)
			{
				name: "refutable_inequality",
				width: w,
				decls: d2,
				term: Implies(Compare(Lt, x, y), Compare(Lt, Arith(PlusWrap, x, Const(1, w)), y)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 18. Unsatisfiable claim (Finding mode None, Proving mode Refuted)
			{
				name: "unsatisfiable_lt_cycle",
				width: w,
				decls: d2,
				term: All([Compare(Lt, x, y), Compare(Lt, y, x)]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 19. `SignedDiv` edge cases: `I_MIN / 2`, `I_MIN / -2`, `I_MIN / I_MIN`, `Rem(I_MIN, -1)`
			{
				name: "signed_div_imin_edges",
				width: w,
				decls: d1,
				term: {
					i_min = Const(sign_b, w)
					neg_two = Const(top - 1, w)
					half_neg = Const(sign_b.bitwise_or(sign_b.shr_wrap(1)), w)
					half_pos = Const(sign_b.shr_wrap(1), w)
					All([
						Compare(Eq, SignedDiv(Div, i_min, Const(2, w)), half_neg),
						Compare(Eq, SignedDiv(Rem, i_min, Const(2, w)), Const(0, w)),
						Compare(Eq, SignedDiv(Div, i_min, neg_two), half_pos),
						Compare(Eq, SignedDiv(Rem, i_min, neg_two), Const(0, w)),
						Compare(Eq, SignedDiv(Div, i_min, i_min), Const(1, w)),
						Compare(Eq, SignedDiv(Rem, i_min, i_min), Const(0, w)),
						Implies(Compare(Eq, x, i_min), Compare(Eq, SignedDiv(Div, x, Const(2, w)), half_neg)),
						Implies(Compare(Eq, x, i_min), Compare(Eq, SignedDiv(Div, x, neg_two), half_pos)),
						Implies(Compare(Eq, x, i_min), Compare(Eq, SignedDiv(Div, x, x), Const(1, w))),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "signed_rem_imin_neg1_zero",
				width: w,
				decls: d1,
				term: Compare(Eq, SignedDiv(Rem, x, Const(top, w)), Const(0, w)),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 20. `SignedDiv` at odd widths (7, 15, 31) including `I_MIN` edges & `Rem(I_MIN, -1)`
			{
				name: "signed_div_odd_width",
				width: w,
				decls: {
					ow = if w == 64 {
						31.U8
					} else {
						w - 1
					}
					ow_top = Term.mask(ow)
					[
						{ sort: Number(ow), lo: 0, hi: U64.min(ow_top, 31) },
						{ sort: Number(ow), lo: 1, hi: U64.min(ow_top, 7) },
						{ sort: Flag, lo: 0, hi: 1 },
						{ sort: Flag, lo: 0, hi: 1 },
					]
				},
				term: {
					ow = if w == 64 {
						31.U8
					} else {
						w - 1
					}
					ow_top = Term.mask(ow)
					ow_sign = (1.U64).shl_wrap(ow - 1)
					ow_imin = Const(ow_sign, ow)
					ow_half_neg = Const(ow_sign.bitwise_or(ow_sign.shr_wrap(1)), ow)
					ow_half_pos = Const(ow_sign.shr_wrap(1), ow)
					sx = Term.shared(Choose(Flag(2), Signed(Minus, Const(0, ow), Var(0, ow)), Var(0, ow)))
					sy = Term.shared(Choose(Flag(3), Signed(Minus, Const(0, ow), Var(1, ow)), Var(1, ow)))
					All([
						Compare(Eq, SignedDiv(Div, ow_imin, Const(2, ow)), ow_half_neg),
						Compare(Eq, SignedDiv(Div, ow_imin, Const(ow_top - 1, ow)), ow_half_pos),
						Compare(Eq, SignedDiv(Div, ow_imin, ow_imin), Const(1, ow)),
						Compare(
							Eq,
							Arith(PlusWrap, Arith(TimesWrap, SignedDiv(Div, sx, sy), sy), SignedDiv(Rem, sx, sy)),
							sx,
						),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "signed_rem_odd_imin_neg1_crashes",
				width: w,
				decls: {
					ow = if w == 64 {
						31.U8
					} else {
						w - 1
					}
					[{ sort: Number(ow), lo: 0, hi: Term.mask(ow) }]
				},
				term: {
					ow = if w == 64 {
						31.U8
					} else {
						w - 1
					}
					Compare(Eq, SignedDiv(Rem, Var(0, ow), Const(Term.mask(ow), ow)), Const(0, ow))
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 21. `ShiftBy` with 64-bit count and `count.len() > width` (including odd widths)
			{
				name: "shift_by_count_64",
				width: w,
				decls: [{ sort: Number(w), lo: 0, hi: top }, { sort: Number(64), lo: 0, hi: U64.highest }],
				term: {
					c64 = Term.Var(1, 64)
					All([
						Compare(Eq, ShiftBy(RotateLeft, ShiftBy(RotateRight, x, c64), c64), x),
						Implies(
							Compare(Eq, Arith(Rem, c64, Const(w.to_u64(), 64)), Const(3, 64)),
							All([
								Compare(Eq, ShiftBy(Left, x, c64), Shift(Left, x, 3)),
								Compare(Eq, ShiftBy(Right, x, c64), Shift(Right, x, 3)),
							]),
						),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "shift_by_wider_count_odd",
				width: w,
				decls: {
					ow = if w == 64 {
						31.U8
					} else {
						w - 1
					}
					[{ sort: Number(ow), lo: 0, hi: Term.mask(ow) }, { sort: Number(64), lo: 0, hi: U64.highest }]
				},
				term: {
					ow = if w == 64 {
						31.U8
					} else {
						w - 1
					}
					xw = Term.Var(0, ow)
					c64 = Term.Var(1, 64)
					hi_rem = (U64.highest % ow.to_u64()).to_u8_wrap()
					All([
						Implies(
							Compare(Eq, c64, Const(ow.to_u64() + 2, 64)),
							All([
								Compare(Eq, ShiftBy(Left, xw, c64), Shift(Left, xw, 2)),
								Compare(Eq, ShiftBy(Right, xw, c64), Shift(Right, xw, 2)),
								Compare(Eq, ShiftBy(RotateLeft, xw, c64), ShiftBy(RotateRight, xw, Const((ow - 2).to_u64(), 64))),
							]),
						),
						Implies(
							Compare(Eq, c64, Const(U64.highest, 64)),
							All([
								Compare(Eq, ShiftBy(Left, xw, c64), Shift(Left, xw, hi_rem)),
								Compare(Eq, ShiftBy(Right, xw, c64), Shift(Right, xw, hi_rem)),
							]),
						),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 22. `Update` with narrow index (unreachable upper slots) and 1-element table
			{
				name: "update_narrow_index",
				width: w,
				decls: [
					{ sort: Number(1), lo: 0, hi: 1 },
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Number(w), lo: 0, hi: top },
				],
				term: {
					idx1 = Term.Var(0, 1)
					a1 = Term.Var(1, w)
					v1 = Term.Var(2, w)
					tbl1 = Term.update([Const(10, w), a1, Const(30, w), Const(40, w)], idx1, v1)
					All([
						Compare(Eq, Select(tbl1, idx1), v1),
						Compare(Eq, tbl1.get(2) ?? Const(0, w), Const(30, w)),
						Compare(Eq, tbl1.get(3) ?? Const(0, w), Const(40, w)),
						Implies(Compare(Eq, idx1, Const(0, 1)), Compare(Eq, tbl1.get(1) ?? Const(0, w), a1)),
						Implies(Compare(Eq, idx1, Const(1, 1)), Compare(Eq, tbl1.get(0) ?? Const(0, w), Const(10, w))),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "update_single_element",
				width: w,
				decls: d3,
				term: {
					tbl1 = Term.update([y], x, z)
					crash_upd = Term.update([y], x, Arith(Div, Const(1, w), Const(0, w)))
					All([
						Implies(Compare(Eq, x, Const(0, w)), Compare(Eq, tbl1.get(0) ?? y, z)),
						Implies(Not(Compare(Eq, x, Const(0, w))), Compare(Eq, tbl1.get(0) ?? y, y)),
						Implies(Not(Compare(Eq, x, Const(0, w))), Compare(Eq, crash_upd.get(0) ?? y, y)),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 23. `SolveDsl`-lowered shapes: chained comparison `Given`/`Ref`, `let` DAG + `if`, flex literals
			{
				name: "dsl_chained_cmp_given",
				width: w,
				decls: d2,
				term: Given(
					[Arith(Plus, x, Arith(Div, Arith(Minus, y, x), Lit(2)))],
					Implies(Compare(Lte, x, y), All([Compare(Lte, x, Ref(0)), Compare(Lte, Ref(0), y)])),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "dsl_let_dag_and_if",
				width: w,
				decls: d2,
				term: Given(
					[
						Arith(PlusWrap, x, x),
						Arith(PlusWrap, Ref(0), Ref(0)),
						Choose(Overflows(Plus, x, y), Ref(1), Arith(Plus, x, y)),
					],
					All([
						Compare(Eq, Ref(1), Shift(Left, x, 2)),
						Implies(Not(Overflows(Plus, x, y)), All([Compare(Lte, x, Ref(2)), Compare(Lte, y, Ref(2))])),
					]),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "dsl_flex_lit_and_select_or",
				width: w,
				decls: d3,
				term: {
					c = Arith(Plus, Lit(1), Lit(2))
					picked = SelectOr([Arith(PlusWrap, x, c), Arith(MinusWrap, x, c)], z, Arith(PlusWrap, x, Lit(0)))
					All([
						Compare(Eq, Concat(Bits(x, half_w, w), Bits(x, 0, half_w)), x),
						Implies(Compare(Eq, z, Lit(0)), Compare(Eq, picked, Arith(PlusWrap, x, Lit(3)))),
						Implies(Compare(Eq, z, Lit(1)), Compare(Eq, picked, Arith(MinusWrap, x, Lit(3)))),
						Implies(Compare(Lte, Lit(2), z), Compare(Eq, picked, x)),
					])
				},
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			# 24. Eager user `let` forcing in dead branches vs lazy raw `Term.Given`/`Ref`
			{
				name: "dsl_eager_let_dead_div",
				width: w,
				decls: [
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Flag, lo: 0, hi: 1 },
				],
				term: Given(
					[Arith(Div, x, y)],
					Compare(Eq, Choose(Compare(Eq, Ref(0), Ref(0)), Choose(Flag(2), Const(0, w), Ref(0)), Const(0, w)), Const(0, w)),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "dsl_eager_let_wrapped_div",
				width: w,
				decls: [
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Flag, lo: 0, hi: 1 },
				],
				term: All([
					Given(
						[Compare(Eq, Arith(Div, x, y), Const(0, w))],
						All([Same(Ref(0), Ref(0)), Choose(Flag(2), Truth(Bool.True), Ref(0))]),
					),
					Given(
						[Arith(Div, x, y), Arith(PlusWrap, Ref(0), Ref(0))],
						Compare(Eq, Choose(Compare(Eq, Ref(1), Ref(1)), Choose(Flag(2), Const(0, w), Ref(1)), Const(0, w)), Const(0, w)),
					),
				]),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "dsl_eager_let_dead_select",
				width: w,
				decls: [
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Flag, lo: 0, hi: 1 },
				],
				term: Given(
					[Select([x, y], z)],
					Compare(Eq, Choose(Compare(Eq, Ref(0), Ref(0)), Choose(Flag(3), Const(0, w), Ref(0)), Const(0, w)), Const(0, w)),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
			{
				name: "dsl_lazy_given_sibling",
				width: w,
				decls: [
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Number(w), lo: 0, hi: top },
					{ sort: Flag, lo: 0, hi: 1 },
				],
				term: Given(
					[Arith(Div, x, y)],
					Choose(Flag(2), Truth(Bool.True), Compare(Eq, Ref(0), Ref(0))),
				),
				budget: 200_000,
				allow_gave_up: Bool.False,
			},
		]
	}

	## Seeded random `Term` generator at width `w` (8, 16, 32, 64), avoiding
	## nonlinear `Times`/`Div`/`Rem` blowup at 32/64 bits so solver & Z3 stay fast.
	rand_num : U64, U64, U8 -> (Term, U64)
	rand_num = |seed0, depth, w| {
		seed = step_rng(seed0)
		limit = if depth == 0 {
			4
		} else {
			19
		}
		choice = pick_rng(seed, limit)
		x0 = Term.Var(0, w)
		x1 = Term.Var(1, w)
		top = Term.mask(w)
		if choice == 0 {
			(x0, seed)
		} else if choice == 1 {
			(x1, seed)
		} else if choice == 2 {
			s1 = step_rng(seed)
			(Const(pick_rng(s1, U64.min(top, 255) + 1), w), s1)
		} else if choice == 3 {
			s1 = step_rng(seed)
			(Lit(pick_rng(s1, 16)), s1)
		} else if choice < 10 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			op = match choice {
				4 => Plus
				5 => Minus
				6 => PlusWrap
				7 => MinusWrap
				8 => BitAnd
				_ => BitXor
			}
			(Arith(op, a, b), s2)
		} else if choice == 10 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			(Arith(BitOr, a, b), s2)
		} else if choice == 11 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(BitNot(a), s1)
		} else if choice == 12 {
			(a, s1) = rand_num(seed, depth - 1, w)
			s2 = step_rng(s1)
			cnt = pick_rng(s2, w.to_u64() + 3).to_u8_wrap()
			dir = if pick_rng(step_rng(s2), 2) == 0 {
				Left
			} else {
				Right
			}
			(Shift(dir, a, cnt), s2)
		} else if choice == 13 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			op = match pick_rng(step_rng(s2), 2) {
				0 => Plus
				_ => Minus
			}
			(Signed(op, a, b), s2)
		} else if choice == 14 {
			(a, s1) = rand_num(seed, depth - 1, w)
			dir = match pick_rng(step_rng(s1), 4) {
				0 => Left
				1 => Right
				2 => RotateLeft
				_ => RotateRight
			}
			(ShiftBy(dir, a, Term.Var(2, 8)), s1)
		} else if choice == 15 {
			(a, s1) = rand_num(seed, depth - 1, w)
			op = match pick_rng(step_rng(s1), 3) {
				0 => Clz
				1 => Ctz
				_ => Popcount
			}
			(BitCount(op, a), s1)
		} else if choice == 16 {
			(a, s1) = rand_num(seed, depth - 1, w)
			half = w // 2
			(Concat(Bits(a, 0, half), Bits(a, half, w)), s1)
		} else if choice == 17 {
			(a, s1) = rand_num(seed, depth - 1, w)
			(b, s2) = rand_num(s1, depth - 1, w)
			if pick_rng(step_rng(s2), 2) == 0 {
				(Select([a, b, Const(5, w)], Term.Var(2, 8)), s2)
			} else {
				(SelectOr([a, b], Term.Var(2, 8), Const(9, w)), s2)
			}
		} else {
			(c, s1) = rand_claim(seed, depth - 1, w)
			(a, s2) = rand_num(s1, depth - 1, w)
			(b, s3) = rand_num(s2, depth - 1, w)
			(Choose(c, a, b), s3)
		}
	}

	rand_claim : U64, U64, U8 -> (Term, U64)
	rand_claim = |seed0, depth, w| {
		seed = step_rng(seed0)
		limit = if depth == 0 {
			6
		} else {
			14
		}
		choice = pick_rng(seed, limit)
		below = if depth == 0 {
			0
		} else {
			depth - 1
		}
		if choice == 0 {
			(Flag(3), seed)
		} else if choice == 1 {
			(Truth(pick_rng(step_rng(seed), 2) == 0), step_rng(seed))
		} else if choice < 4 {
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			op = match pick_rng(step_rng(s2), 3) {
				0 => Eq
				1 => Lt
				_ => Lte
			}
			(Compare(op, a, b), s2)
		} else if choice == 4 {
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			op = if pick_rng(step_rng(s2), 2) == 0 {
				Lt
			} else {
				Lte
			}
			(SignedCompare(op, a, b), s2)
		} else if choice == 5 {
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			op = if pick_rng(step_rng(s2), 2) == 0 {
				Plus
			} else {
				Minus
			}
			if pick_rng(step_rng(s1), 2) == 0 {
				(Overflows(op, a, b), s2)
			} else {
				(SignedOverflows(op, a, b), s2)
			}
		} else if choice == 6 {
			(a, s1) = rand_claim(seed, below, w)
			(Not(a), s1)
		} else if choice < 9 {
			(a, s1) = rand_claim(seed, below, w)
			(b, s2) = rand_claim(s1, below, w)
			if choice == 7 {
				(All([a, b]), s2)
			} else {
				(Any([a, b]), s2)
			}
		} else if choice < 11 {
			(a, s1) = rand_claim(seed, below, w)
			(b, s2) = rand_claim(s1, below, w)
			if choice == 9 {
				(Implies(a, b), s2)
			} else {
				(Same(a, b), s2)
			}
		} else if choice == 11 {
			(c, s1) = rand_claim(seed, below, w)
			(a, s2) = rand_claim(s1, below, w)
			(b, s3) = rand_claim(s2, below, w)
			(Choose(c, a, b), s3)
		} else {
			# Wrap in a `Given` + `Term.shared` subterm (ensure def has known width `w`)
			(a, s1) = rand_num(seed, below, w)
			(b, s2) = rand_num(s1, below, w)
			s_a = Term.shared(a)
			b_sized = Arith(BitOr, b, Const(0, w))
			(Given([b_sized], Compare(Lte, Arith(BitAnd, s_a, Ref(0)), Arith(BitOr, s_a, Ref(0)))), s2)
		}
	}

	random_cases : U8, U64 -> List(Case)
	random_cases = |w, count| {
		top = Term.mask(w)
		decls = [
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(w), lo: 0, hi: top },
			{ sort: Number(8), lo: 0, hi: 255 },
			{ sort: Flag, lo: 0, hi: 1 },
		]
		var $cases = List.with_capacity(count)
		var $i = 0.U64
		while $i < count {
			seed = ($i + 1).times_wrap(0x9E3779B97F4A7C15).bitwise_xor(w.to_u64().times_wrap(0xBF58476D1CE4E5B9))
			(term, _) = rand_claim(seed, 3, w)
			$cases = $cases.append({
				name: "rand_${w.to_str()}_${$i.to_str()}",
				width: w,
				decls,
				term,
				budget: 25_000,
				allow_gave_up: Bool.True,
			})
			$i = $i + 1
		}
		$cases
	}

	## Full 8, 16, 32, and 64-bit corpus: all targeted cases + `per_width` random cases per width.
	full_corpus : U64 -> List(Case)
	full_corpus = |per_width| {
		var $out = []
		for w in [8.U8, 16.U8, 32.U8, 64.U8] {
			$out = $out.concat(targeted_cases(w))
			$out = $out.concat(random_cases(w, per_width))
		}
		$out
	}
}

# -- Unit tests for SMT-LIB2 emission & corpus compilation --------------------

## SMT-LIB2 emission handles `QF_BV` division guards and rejects non-claim root terms.
expect {
	decls = [
		{ sort: Number(8), lo: 0, hi: 255 },
		{ sort: Number(8), lo: 0, hi: 255 },
	]
	div_term = Implies(Not(Compare(Eq, Var(1, 8), Const(0, 8))), Compare(Lte, Arith(Div, Var(0, 8), Var(1, 8)), Var(0, 8)))
	match (SmtValidate.to_smt2(decls, div_term, Failing), SmtValidate.to_smt2(decls, Shift(Left, Var(0, 8), 11), Holding)) {
		(Ok(s1), Err(Malformed)) =>
			s1.contains("(set-logic QF_BV)")
				and s1.contains("bvudiv")
				and s1.contains("(not (= v1 (_ bv0 8)))")
				and s1.contains("(assert (not (and")
		_ => Bool.False
	}
}

## Fixed shifts reduce shift count modulo width and emit variable domain bounds.
expect {
	decls = [{ sort: Number(64), lo: 1, hi: 1000 }]
	sh = Compare(Eq, Shift(Left, Var(0, 64), 67), Const(8, 64))
	match SmtValidate.to_smt2(decls, sh, Holding) {
		Ok(s) => s.contains("(_ bv3 64)") and s.contains("(bvule (_ bv1 64) v0)") and s.contains("(bvule v0 (_ bv1000 64))")
		Err(_) => Bool.False
	}
}

## Every targeted case across 8, 16, 32, and 64 bits compiles cleanly in both
## `Engine` and `SmtValidate.to_smt2`.
expect {
	cases = SmtValidate.full_corpus(5)
	cases.all(
		|c| match (Engine.compile(c.decls, c.term), SmtValidate.to_smt2(c.decls, c.term, Failing), SmtValidate.to_smt2(c.decls, c.term, Holding)) {
			(Ok(_), Ok(f_smt), Ok(h_smt)) => f_smt.contains("(check-sat)") and h_smt.contains("(check-sat)")
			_ => Bool.False
		},
	)
}
