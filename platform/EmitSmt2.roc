## Dual-rail `(val, def)` `Term -> SMT-LIB2` (`QF_BV`) serializer.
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
##
## Free of `rocsat` / `Engine` dependencies so both `Solve.to_smt2` and
## `tests/solve/validate/SmtValidate.roc` share one translator.
import Term

EmitSmt2 := [].{

	## Structural variable declaration matching `Engine.Decl`.
	Decl : { sort : [Number(U8), Flag], lo : U64, hi : U64 }

	QueryMode : [Holding, Failing]

	SmtSort : [WordSort(U8), BitSort]

	SmtRef : { val : Str, def : Str, sort : SmtSort }

	EmitState : {
		next_id : U64,
		lines : List(Str),
		decls : List(Decl),
		frame : List(SmtRef),
	}

	## Emit a complete `QF_BV` SMT-LIB2 script ending with `(check-sat)`.
	to_smt2 : List(Decl), Term, QueryMode -> Try(Str, Term.Fault)
	to_smt2 = |decls, raw, mode| emit_query(decls, raw, mode, [], Bool.False)

	## Emit a `QF_BV` query that also appends `(get-value (...))` for all declared vars + `(def, val)`.
	to_smt2_with_values : List(Decl), Term, QueryMode -> Try(Str, Term.Fault)
	to_smt2_with_values = |decls, raw, mode| emit_query(decls, raw, mode, [], Bool.True)

	## Emit a `QF_BV` query pinning all declared variables to concrete values, to verify a model.
	model_check_smt2 : List(Decl), Term, List(U64), QueryMode -> Try(Str, Term.Fault)
	model_check_smt2 = |decls, raw, concrete, mode| emit_query(decls, raw, mode, concrete, Bool.False)
}

bv_const : U64, U8 -> Str
bv_const = |value, width| "(_ bv${value.to_str()} ${width.to_str()})"

bv_sort : U8 -> Str
bv_sort = |width| "(_ BitVec ${width.to_str()})"

smt_sort_str : EmitSmt2.SmtSort -> Str
smt_sort_str = |sort| match sort {
	WordSort(w) => bv_sort(w)
	BitSort => "Bool"
}

bits_needed : U64 -> U8
bits_needed = |n| if n == 0 {
	1
} else {
	(64 - n.count_leading_zero_bits().to_u64()).to_u8_wrap()
}

zext_to : Str, U8, U8 -> Str
zext_to = |expr, from, to| if to <= from {
	expr
} else {
	"((_ zero_extend ${(to - from).to_str()}) ${expr})"
}

sext_to : Str, U8, U8 -> Str
sext_to = |expr, from, to| if to <= from {
	expr
} else {
	"((_ sign_extend ${(to - from).to_str()}) ${expr})"
}

bind_temp : EmitSmt2.EmitState, EmitSmt2.SmtSort, Str, Str -> (EmitSmt2.EmitState, EmitSmt2.SmtRef)
bind_temp = |state, sort, val_expr, def_expr| {
	id = state.next_id
	val_name = "_t${id.to_str()}_v"
	def_name = "_t${id.to_str()}_d"
	added = [
		"(declare-const ${val_name} ${smt_sort_str(sort)})",
		"(declare-const ${def_name} Bool)",
		"(assert (= ${val_name} ${val_expr}))",
		"(assert (= ${def_name} ${def_expr}))",
	]
	(
		{ ..state, next_id: id + 1, lines: state.lines.concat(added) },
		{ val: val_name, def: def_name, sort },
	)
}

bind_bv_expr : EmitSmt2.EmitState, U8, Str -> (EmitSmt2.EmitState, Str)
bind_bv_expr = |state, width, expr| {
	id = state.next_id
	name = "_h${id.to_str()}"
	added = [
		"(declare-const ${name} ${bv_sort(width)})",
		"(assert (= ${name} ${expr}))",
	]
	({ ..state, next_id: id + 1, lines: state.lines.concat(added) }, name)
}

and_list : List(Str) -> Str
and_list = |items| match items {
	[] => "true"
	[single] => single
	_ => "(and ${Str.join_with(items, " ")})"
}

or_list : List(Str) -> Str
or_list = |items| match items {
	[] => "false"
	[single] => single
	_ => "(or ${Str.join_with(items, " ")})"
}

in_bounds_expr : Str, U8, U64 -> Str
in_bounds_expr = |idx_val, wi, len| if len == 0 {
	"false"
} else if wi < 64 and (1.U64).shl_wrap(wi) <= len {
	"true"
} else {
	m = if wi > bits_needed(len) {
		wi
	} else {
		bits_needed(len)
	}
	"(bvult ${zext_to(idx_val, wi, m)} ${bv_const(len, m)})"
}

emit_query : List(EmitSmt2.Decl), Term, EmitSmt2.QueryMode, List(U64), Bool -> Try(Str, Term.Fault)
emit_query = |decls, raw, mode, pinned_values, with_get_values| {
	term = Term.elaborate(raw)?
	var $lines = ["(set-logic QF_BV)"]
	var $domain_checks = []
	var $var_names = []
	var $id = 0.U64
	for decl in decls {
		vname = "v${$id.to_str()}"
		$var_names = $var_names.append(vname)
		match decl.sort {
			Flag => {
				$lines = $lines.append("(declare-const ${vname} Bool)")
			}
			Number(width) => {
				Term.good_width(width)?
				if decl.lo > decl.hi or decl.hi > Term.mask(width) {
					return Err(BadRange({ lo: decl.lo, hi: decl.hi, width }))
				}
				$lines = $lines.append("(declare-const ${vname} ${bv_sort(width)})")
				if decl.lo > 0 {
					$domain_checks = $domain_checks.append("(bvule ${bv_const(decl.lo, width)} ${vname})")
				}
				if decl.hi < Term.mask(width) {
					$domain_checks = $domain_checks.append("(bvule ${vname} ${bv_const(decl.hi, width)})")
				}
			}
		}
		$id = $id + 1
	}
	if !pinned_values.is_empty() {
		if pinned_values.len() != decls.len() {
			return Err(Malformed)
		}
		var $pi = 0.U64
		for decl in decls {
			vname = "v${$pi.to_str()}"
			val = pinned_values.get($pi) ?? 0
			match decl.sort {
				Flag => {
					bstr = if val != 0 {
						"true"
					} else {
						"false"
					}
					$lines = $lines.append("(assert (= ${vname} ${bstr}))")
				}
				Number(width) => {
					$lines = $lines.append("(assert (= ${vname} ${bv_const(val.bitwise_and(Term.mask(width)), width)}))")
				}
			}
			$pi = $pi + 1
		}
	}
	init_state : EmitSmt2.EmitState
	init_state = { next_id: 0, lines: $lines, decls, frame: [] }
	(state1, root) = emit(init_state, term)?
	match root.sort {
		BitSort => {}
		WordSort(_) => return Err(Malformed)
	}
	var $out = state1.lines
	for cond in $domain_checks {
		$out = $out.append("(assert ${cond})")
	}
	$out = match mode {
		Holding => $out.append("(assert (and ${root.def} ${root.val}))")
		Failing => $out.append("(assert (not (and ${root.def} ${root.val})))")
	}
	$out = $out.append("(check-sat)")
	if with_get_values {
		val_names = $var_names.concat([root.def, root.val])
		$out = $out.append("(get-value (${Str.join_with(val_names, " ")}))")
	}
	Ok(Str.join_with($out, "\n"))
}

emit_word : EmitSmt2.EmitState, Term -> Try((EmitSmt2.EmitState, Str, Str, U8), Term.Fault)
emit_word = |state, term| {
	(s1, ref) = emit(state, term)?
	match ref.sort {
		WordSort(w) => Ok((s1, ref.val, ref.def, w))
		BitSort => Err(Malformed)
	}
}

emit_words : EmitSmt2.EmitState, Term, Term -> Try((EmitSmt2.EmitState, Str, Str, Str, Str, U8), Term.Fault)
emit_words = |state, a, b| {
	(s1, va, da, wa) = emit_word(state, a)?
	(s2, vb, db, wb) = emit_word(s1, b)?
	if wa == wb {
		Ok((s2, va, da, vb, db, wa))
	} else {
		Err(WidthMismatch({ left: wa, right: wb }))
	}
}

emit_bit : EmitSmt2.EmitState, Term -> Try((EmitSmt2.EmitState, Str, Str), Term.Fault)
emit_bit = |state, term| {
	(s1, ref) = emit(state, term)?
	match ref.sort {
		BitSort => Ok((s1, ref.val, ref.def))
		WordSort(_) => Err(Malformed)
	}
}

emit_uniform_words : EmitSmt2.EmitState, List(Term) -> Try((EmitSmt2.EmitState, List((Str, Str)), U8), Term.Fault)
emit_uniform_words = |state, items| {
	var $s = state
	var $refs = List.with_capacity(items.len())
	var $has_w = Bool.False
	var $w = 0.U8
	for item in items {
		(s1, v, d, w) = emit_word($s, item)?
		$s = s1
		if !$has_w {
			$has_w = Bool.True
			$w = w
		} else if w != $w {
			return Err(WidthMismatch({ left: $w, right: w }))
		}
		$refs = $refs.append((v, d))
	}
	Ok(($s, $refs, $w))
}

emit : EmitSmt2.EmitState, Term -> Try((EmitSmt2.EmitState, EmitSmt2.SmtRef), Term.Fault)
emit = |state, term| match term {
	Lit(_) => Err(Malformed)
	Const(value, width) => {
		Term.good_width(width)?
		Ok((state, { val: bv_const(value.bitwise_and(Term.mask(width)), width), def: "true", sort: WordSort(width) }))
	}
	Var(id, width) => match state.decls.get(id) {
		Ok(decl) => match decl.sort {
			Number(dw) => if dw == width {
				Ok((state, { val: "v${id.to_str()}", def: "true", sort: WordSort(width) }))
			} else {
				Err(Malformed)
			}
			Flag => Err(Malformed)
		}
		Err(_) => Err(Unbound(id))
	}
	Flag(id) => match state.decls.get(id) {
		Ok(decl) => match decl.sort {
			Flag => Ok((state, { val: "v${id.to_str()}", def: "true", sort: BitSort }))
			Number(_) => Err(Malformed)
		}
		Err(_) => Err(Unbound(id))
	}
	Truth(b) => Ok((
		state,
		{
			val: if b {
				"true"
			} else {
				"false"
			},
			def: "true",
			sort: BitSort,
		},
	))
	Arith(op, a, b) => {
		(s1, va, da, vb, db, w) = emit_words(state, a, b)?
		both = "(and ${da} ${db})"
		match op {
			PlusWrap => Ok(bind_temp(s1, WordSort(w), "(bvadd ${va} ${vb})", both))
			MinusWrap => Ok(bind_temp(s1, WordSort(w), "(bvsub ${va} ${vb})", both))
			TimesWrap => Ok(bind_temp(s1, WordSort(w), "(bvmul ${va} ${vb})", both))
			BitAnd => Ok(bind_temp(s1, WordSort(w), "(bvand ${va} ${vb})", both))
			BitOr => Ok(bind_temp(s1, WordSort(w), "(bvor ${va} ${vb})", both))
			BitXor => Ok(bind_temp(s1, WordSort(w), "(bvxor ${va} ${vb})", both))
			Plus => {
				(s2, sum_v) = bind_bv_expr(s1, w, "(bvadd ${va} ${vb})")
				Ok(bind_temp(s2, WordSort(w), sum_v, "(and ${both} (bvuge ${sum_v} ${va}))"))
			}
			Minus => Ok(bind_temp(s1, WordSort(w), "(bvsub ${va} ${vb})", "(and ${both} (bvuge ${va} ${vb}))"))
			Times => {
				w2 = 2 * w
				(s2, prod) = bind_bv_expr(s1, w2, "(bvmul ${zext_to(va, w, w2)} ${zext_to(vb, w, w2)})")
				val_e = "((_ extract ${(w - 1).to_str()} 0) ${prod})"
				hi_e = "((_ extract ${(w2 - 1).to_str()} ${w.to_str()}) ${prod})"
				Ok(bind_temp(s2, WordSort(w), val_e, "(and ${both} (= ${hi_e} ${bv_const(0, w)}))"))
			}
			Div => Ok(bind_temp(s1, WordSort(w), "(bvudiv ${va} ${vb})", "(and ${both} (not (= ${vb} ${bv_const(0, w)})))"))
			Rem => Ok(bind_temp(s1, WordSort(w), "(bvurem ${va} ${vb})", "(and ${both} (not (= ${vb} ${bv_const(0, w)})))"))
		}
	}
	BitNot(a) => {
		(s1, va, da, w) = emit_word(state, a)?
		Ok(bind_temp(s1, WordSort(w), "(bvnot ${va})", da))
	}
	Shift(dir, a, count) => {
		(s1, va, da, w) = emit_word(state, a)?
		by = count.to_u64() % w.to_u64()
		expr = match dir {
			Left => "(bvshl ${va} ${bv_const(by, w)})"
			Right => "(bvlshr ${va} ${bv_const(by, w)})"
			RightSigned => "(bvashr ${va} ${bv_const(by, w)})"
		}
		Ok(bind_temp(s1, WordSort(w), expr, da))
	}
	Resize(mode, a, to) => {
		Term.good_width(to)?
		(s1, va, da, wa) = emit_word(state, a)?
		if to == wa {
			Ok((s1, { val: va, def: da, sort: WordSort(to) }))
		} else if to > wa {
			Ok(bind_temp(s1, WordSort(to), zext_to(va, wa, to), da))
		} else {
			kept = "((_ extract ${(to - 1).to_str()} 0) ${va})"
			def_e = match mode {
				Wrap => da
				Checked => "(and ${da} (= ((_ extract ${(wa - 1).to_str()} ${to.to_str()}) ${va}) ${bv_const(0, wa - to)}))"
			}
			Ok(bind_temp(s1, WordSort(to), kept, def_e))
		}
	}
	Overflows(op, a, b) => {
		(s1, va, da, vb, db, w) = emit_words(state, a, b)?
		both = "(and ${da} ${db})"
		val_e = match op {
			Plus => "(not (bvuge (bvadd ${va} ${vb}) ${va}))"
			Minus => "(bvult ${va} ${vb})"
			Times => {
				w2 = 2 * w
				hi = "((_ extract ${(w2 - 1).to_str()} ${w.to_str()}) (bvmul ${zext_to(va, w, w2)} ${zext_to(vb, w, w2)}))"
				"(not (= ${hi} ${bv_const(0, w)}))"
			}
		}
		Ok(bind_temp(s1, BitSort, val_e, both))
	}
	Compare(op, a, b) => {
		(s1, va, da, vb, db, _) = emit_words(state, a, b)?
		both = "(and ${da} ${db})"
		val_e = match op {
			Eq => "(= ${va} ${vb})"
			Lt => "(bvult ${va} ${vb})"
			Lte => "(bvule ${va} ${vb})"
		}
		Ok(bind_temp(s1, BitSort, val_e, both))
	}
	Signed(op, a, b) => {
		(s1, va, da, vb, db, w) = emit_words(state, a, b)?
		(s2, val_v, ov_e) = emit_signed_op(s1, op, va, vb, w)
		Ok(bind_temp(s2, WordSort(w), val_v, "(and ${da} ${db} (not ${ov_e}))"))
	}
	SignedOverflows(op, a, b) => {
		(s1, va, da, vb, db, w) = emit_words(state, a, b)?
		(s2, _, ov_e) = emit_signed_op(s1, op, va, vb, w)
		Ok(bind_temp(s2, BitSort, ov_e, "(and ${da} ${db})"))
	}
	SignedCompare(op, a, b) => {
		(s1, va, da, vb, db, _) = emit_words(state, a, b)?
		both = "(and ${da} ${db})"
		val_e = match op {
			Lt => "(bvslt ${va} ${vb})"
			Lte => "(bvsle ${va} ${vb})"
		}
		Ok(bind_temp(s1, BitSort, val_e, both))
	}
	SignedResize(a, to) => {
		Term.good_width(to)?
		(s1, va, da, wa) = emit_word(state, a)?
		if to == wa {
			Ok((s1, { val: va, def: da, sort: WordSort(to) }))
		} else if to > wa {
			Ok(bind_temp(s1, WordSort(to), sext_to(va, wa, to), da))
		} else {
			(s2, kept) = bind_bv_expr(s1, to, "((_ extract ${(to - 1).to_str()} 0) ${va})")
			fits = "(= ${sext_to(kept, to, wa)} ${va})"
			Ok(bind_temp(s2, WordSort(to), kept, "(and ${da} ${fits})"))
		}
	}
	Not(a) => {
		(s1, va, da) = emit_bit(state, a)?
		Ok(bind_temp(s1, BitSort, "(not ${va})", da))
	}
	All(items) => if items.is_empty() {
		Ok((state, { val: "true", def: "true", sort: BitSort }))
	} else {
		var $s = state
		var $vals = List.with_capacity(items.len())
		var $defs = List.with_capacity(items.len())
		for item in items {
			(next, v, d) = emit_bit($s, item)?
			$s = next
			$vals = $vals.append(v)
			$defs = $defs.append(d)
		}
		var $rest = "true"
		var $i = items.len()
		while $i > 0 {
			$i = $i - 1
			vi = $vals.get($i) ?? "false"
			di = $defs.get($i) ?? "false"
			$rest = if $rest == "true" {
				di
			} else {
				"(and ${di} (or (not ${vi}) ${$rest}))"
			}
		}
		Ok(bind_temp($s, BitSort, and_list($vals), $rest))
	}
	Any(items) => if items.is_empty() {
		Ok((state, { val: "false", def: "true", sort: BitSort }))
	} else {
		var $s = state
		var $vals = List.with_capacity(items.len())
		var $defs = List.with_capacity(items.len())
		for item in items {
			(next, v, d) = emit_bit($s, item)?
			$s = next
			$vals = $vals.append(v)
			$defs = $defs.append(d)
		}
		var $rest = "true"
		var $i = items.len()
		while $i > 0 {
			$i = $i - 1
			vi = $vals.get($i) ?? "false"
			di = $defs.get($i) ?? "false"
			$rest = if $rest == "true" {
				di
			} else {
				"(and ${di} (or ${vi} ${$rest}))"
			}
		}
		Ok(bind_temp($s, BitSort, or_list($vals), $rest))
	}
	Implies(a, b) => {
		(s1, va, da) = emit_bit(state, a)?
		(s2, vb, db) = emit_bit(s1, b)?
		Ok(bind_temp(s2, BitSort, "(=> ${va} ${vb})", "(and ${da} (or (not ${va}) ${db}))"))
	}
	Same(a, b) => {
		(s1, va, da) = emit_bit(state, a)?
		(s2, vb, db) = emit_bit(s1, b)?
		Ok(bind_temp(s2, BitSort, "(= ${va} ${vb})", "(and ${da} ${db})"))
	}
	Choose(c, a, b) => {
		(s1, vc, dc) = emit_bit(state, c)?
		(s2, ra) = emit(s1, a)?
		(s3, rb) = emit(s2, b)?
		if ra.sort != rb.sort {
			return Err(Malformed)
		}
		Ok(bind_temp(s3, ra.sort, "(ite ${vc} ${ra.val} ${rb.val})", "(and ${dc} (ite ${vc} ${ra.def} ${rb.def}))"))
	}
	Select(items, idx) => if items.is_empty() {
		Err(Malformed)
	} else {
		(s1, v_idx, d_idx, wi) = emit_word(state, idx)?
		(s2, pairs, w) = emit_uniform_words(s1, items)?
		in_b = in_bounds_expr(v_idx, wi, items.len())
		(picked_val, picked_def) = mux_table_smt(pairs, v_idx, wi)
		Ok(bind_temp(s2, WordSort(w), picked_val, "(and ${d_idx} ${in_b} ${picked_def})"))
	}
	SelectOr(items, idx, fallback) => {
		(s1, v_idx, d_idx, wi) = emit_word(state, idx)?
		(s2, v_fb, d_fb, wf) = emit_word(s1, fallback)?
		if items.is_empty() {
			Ok(bind_temp(s2, WordSort(wf), v_fb, "(and ${d_idx} ${d_fb})"))
		} else {
			(s3, pairs, w) = emit_uniform_words(s2, items)?
			if w != wf {
				Err(WidthMismatch({ left: w, right: wf }))
			} else {
				in_b = in_bounds_expr(v_idx, wi, items.len())
				(picked_val, picked_def) = mux_table_smt(pairs, v_idx, wi)
				Ok(bind_temp(s3, WordSort(w), "(ite ${in_b} ${picked_val} ${v_fb})", "(and ${d_idx} (ite ${in_b} ${picked_def} ${d_fb}))"))
			}
		}
	}
	Update(items, idx, val_term, slot) => if items.is_empty() or slot >= items.len() {
		Err(Malformed)
	} else {
		(s1, v_idx, d_idx, wi) = emit_word(state, idx)?
		(s2, v_val, d_val, wv) = emit_word(s1, val_term)?
		slot_item = items.get(slot) ?? Lit(0)
		(s3, v_slot, d_slot, ws) = emit_word(s2, slot_item)?
		if ws != wv {
			Err(WidthMismatch({ left: ws, right: wv }))
		} else {
			in_b = in_bounds_expr(v_idx, wi, items.len())
			eq_slot = if wi < 64 and slot >= (1.U64).shl_wrap(wi) {
				"false"
			} else {
				"(and ${in_b} (= ${v_idx} ${bv_const(slot, wi)}))"
			}
			out_val = "(ite ${eq_slot} ${v_val} ${v_slot})"
			out_def = "(and ${d_idx} (or (not ${in_b}) ${d_val}) (or ${eq_slot} ${d_slot}))"
			Ok(bind_temp(s3, WordSort(ws), out_val, out_def))
		}
	}
	ShiftBy(dir, a, count) => {
		(s1, va, da, w) = emit_word(state, a)?
		(s2, vc, dc, wc) = emit_word(s1, count)?
		both = "(and ${da} ${dc})"
		if w == 1 {
			Ok(bind_temp(s2, WordSort(1), va, both))
		} else {
			by_expr = if w.to_u64().bitwise_and(w.to_u64() - 1) == 0 {
				k = w.to_u64().count_trailing_zero_bits().to_u8_wrap()
				low = if wc >= k {
					"((_ extract ${(k - 1).to_str()} 0) ${vc})"
				} else {
					zext_to(vc, wc, k)
				}
				zext_to(low, k, w)
			} else {
				m = U8.max(wc, 7)
				rem_wide = "(bvurem ${zext_to(vc, wc, m)} ${bv_const(w.to_u64(), m)})"
				if w == m {
					rem_wide
				} else if w < m {
					"((_ extract ${(w - 1).to_str()} 0) ${rem_wide})"
				} else {
					zext_to(rem_wide, m, w)
				}
			}
			(s3, by) = bind_bv_expr(s2, w, by_expr)
			val_e = match dir {
				Left => "(bvshl ${va} ${by})"
				Right => "(bvlshr ${va} ${by})"
				RotateLeft => "(ite (= ${by} ${bv_const(0, w)}) ${va} (bvor (bvshl ${va} ${by}) (bvlshr ${va} (bvsub ${bv_const(w.to_u64(), w)} ${by}))))"
				RotateRight => "(ite (= ${by} ${bv_const(0, w)}) ${va} (bvor (bvlshr ${va} ${by}) (bvshl ${va} (bvsub ${bv_const(w.to_u64(), w)} ${by}))))"
			}
			Ok(bind_temp(s3, WordSort(w), val_e, both))
		}
	}
	Bits(a, lo, hi) => if lo >= hi {
		Err(BadWidth(0))
	} else {
		(s1, va, da, wa) = emit_word(state, a)?
		if hi > wa {
			Err(BadWidth(hi))
		} else {
			out_w = hi - lo
			Ok(bind_temp(s1, WordSort(out_w), "((_ extract ${(hi - 1).to_str()} ${lo.to_str()}) ${va})", da))
		}
	}
	Concat(hi, lo) => {
		(s1, vhi, dhi, wh) = emit_word(state, hi)?
		(s2, vlo, dlo, wl) = emit_word(s1, lo)?
		total = wh.to_u16() + wl.to_u16()
		if total > 64 {
			Err(BadWidth(wh.plus_wrap(wl)))
		} else {
			Ok(bind_temp(s2, WordSort(wh + wl), "(concat ${vhi} ${vlo})", "(and ${dhi} ${dlo})"))
		}
	}
	BitCount(op, a) => {
		(s1, va, da, w) = emit_word(state, a)?
		(s2, cnt_e) = emit_bitcount(s1, op, va, w)
		Ok(bind_temp(s2, WordSort(w), cnt_e, da))
	}
	SignedDiv(op, a, b) => {
		(s1, va, da, vb, db, w) = emit_words(state, a, b)?
		i_min = if w == 1 {
			"(_ bv1 1)"
		} else {
			"(bvshl ${bv_const(1, w)} ${bv_const((w - 1).to_u64(), w)})"
		}
		neg_one = "(bvnot ${bv_const(0, w)})"
		zero = bv_const(0, w)
		defined_args = "(and ${da} ${db} (not (= ${vb} ${zero})))"
		def_e = match op {
			Div => "(and ${defined_args} (not (and (= ${va} ${i_min}) (= ${vb} ${neg_one}))))"
			Rem => defined_args
		}
		val_e = match op {
			Div => "(bvsdiv ${va} ${vb})"
			Rem => "(bvsrem ${va} ${vb})"
		}
		Ok(bind_temp(s1, WordSort(w), val_e, def_e))
	}
	Shared(_, inner) => emit(state, inner)
	Given(defs, body) => {
		saved_frame = state.frame
		var $s = { ..state, frame: [] }
		for def in defs {
			(next, ref) = emit($s, def)?
			$s = { ..next, frame: next.frame.append(ref) }
		}
		(after_body, root) = emit($s, body)?
		Ok(({ ..after_body, frame: saved_frame }, root))
	}
	Ref(index) => match state.frame.get(index) {
		Ok(ref) => Ok((state, ref))
		Err(_) => Err(Malformed)
	}
}

emit_signed_op : EmitSmt2.EmitState, [Plus, Minus, Times], Str, Str, U8 -> (EmitSmt2.EmitState, Str, Str)
emit_signed_op = |state, op, va, vb, w| match op {
	Plus => {
		(s1, val_v) = bind_bv_expr(state, w, "(bvadd ${va} ${vb})")
		(s2, ext_v) = bind_bv_expr(s1, w + 1, "(bvadd ${sext_to(va, w, w + 1)} ${sext_to(vb, w, w + 1)})")
		(s2, val_v, "(not (= ${ext_v} ${sext_to(val_v, w, w + 1)}))")
	}
	Minus => {
		(s1, val_v) = bind_bv_expr(state, w, "(bvsub ${va} ${vb})")
		(s2, ext_v) = bind_bv_expr(s1, w + 1, "(bvsub ${sext_to(va, w, w + 1)} ${sext_to(vb, w, w + 1)})")
		(s2, val_v, "(not (= ${ext_v} ${sext_to(val_v, w, w + 1)}))")
	}
	Times => {
		w2 = 2 * w
		(s1, wide_p) = bind_bv_expr(state, w2, "(bvmul ${sext_to(va, w, w2)} ${sext_to(vb, w, w2)})")
		(s2, low_v) = bind_bv_expr(s1, w, "((_ extract ${(w - 1).to_str()} 0) ${wide_p})")
		(s2, low_v, "(not (= ${wide_p} ${sext_to(low_v, w, w2)}))")
	}
}

mux_table_smt : List((Str, Str)), Str, U8 -> (Str, Str)
mux_table_smt = |pairs, v_idx, wi| {
	n = pairs.len()
	limit = if wi < 63 and (1.U64).shl_wrap(wi) < n {
		(1.U64).shl_wrap(wi)
	} else {
		n
	}
	(last_v, last_d) = pairs.get(limit - 1) ?? ("", "false")
	var $val = last_v
	var $def = last_d
	var $k = limit - 1
	while $k > 0 {
		$k = $k - 1
		(kv, kd) = pairs.get($k) ?? ("", "false")
		cond = "(= ${v_idx} ${bv_const($k, wi)})"
		$val = "(ite ${cond} ${kv} ${$val})"
		$def = "(ite ${cond} ${kd} ${$def})"
	}
	($val, $def)
}

emit_bitcount : EmitSmt2.EmitState, [Clz, Ctz, Popcount], Str, U8 -> (EmitSmt2.EmitState, Str)
emit_bitcount = |state, op, va, w| match op {
	Clz => {
		var $acc = bv_const(w.to_u64(), w)
		var $i = 0.U8
		while $i < w {
			bit_i = "((_ extract ${$i.to_str()} ${$i.to_str()}) ${va})"
			$acc = "(ite (= ${bit_i} #b1) ${bv_const((w - 1 - $i).to_u64(), w)} ${$acc})"
			$i = $i + 1
		}
		(state, $acc)
	}
	Ctz => {
		var $acc = bv_const(w.to_u64(), w)
		var $i = w
		while $i > 0 {
			$i = $i - 1
			bit_i = "((_ extract ${$i.to_str()} ${$i.to_str()}) ${va})"
			$acc = "(ite (= ${bit_i} #b1) ${bv_const($i.to_u64(), w)} ${$acc})"
		}
		(state, $acc)
	}
	Popcount => if w == 1 {
		(state, va)
	} else {
		var $bits = List.with_capacity(w.to_u64())
		var $i = 0.U8
		while $i < w {
			$bits = $bits.append("((_ extract ${$i.to_str()} ${$i.to_str()}) ${va})")
			$i = $i + 1
		}
		(s_end, top_sum, top_w) = popcount_tree_smt(state, $bits)
		(s_end, zext_to(top_sum, top_w, w))
	}
}

popcount_tree_smt : EmitSmt2.EmitState, List(Str) -> (EmitSmt2.EmitState, Str, U8)
popcount_tree_smt = |state, bits| {
	n = bits.len()
	if n == 0 {
		(state, bv_const(0, 1), 1)
	} else if n == 1 {
		(state, bits.get(0) ?? bv_const(0, 1), 1)
	} else {
		mid = n // 2
		(s1, l_e, l_w) = popcount_tree_smt(state, bits.take_first(mid))
		(s2, r_e, r_w) = popcount_tree_smt(s1, bits.drop_first(mid))
		need = bits_needed(n)
		(s3, sum_node) = bind_bv_expr(s2, need, "(bvadd ${zext_to(l_e, l_w, need)} ${zext_to(r_e, r_w, need)})")
		(s3, sum_node, need)
	}
}
