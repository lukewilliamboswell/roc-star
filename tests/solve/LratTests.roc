## 21-vector adversarial test suite for `platform/LratCheck.roc`.
## Uses only `platform/checker.roc` (zero `rocsat` dependency).
package [] { checker: "../../platform/checker.roc" }

import checker.CnfCompile
import checker.LratCheck
import checker.Term

cnf4 : List(I32)
cnf4 = [1, 2, 0, 1, -2, 0, -1, 2, 0, -1, -2, 0]

valid_proof4 : List(U8)
valid_proof4 = [
	0x61,
	0x0A,
	0x02,
	0x00,
	0x02,
	0x04,
	0x00,
	0x64,
	0x02,
	0x04,
	0x00,
	0x61,
	0x0C,
	0x00,
	0x0A,
	0x06,
	0x08,
	0x00,
]

write_u32_le : List(U8), U32 -> List(U8)
write_u32_le = |buf, v|
	buf
		.append(v.to_u8_wrap())
		.append(v.shr_wrap(8).to_u8_wrap())
		.append(v.shr_wrap(16).to_u8_wrap())
		.append(v.shr_wrap(24).to_u8_wrap())

encode_cnf_bytes : U32, List(I32) -> List(U8)
encode_cnf_bytes = |num_vars, flat| {
	num_clauses = flat.count_if(|l| l == 0).to_u32_wrap()
	var $buf = List.with_capacity(8 + flat.len() * 4)
	$buf = write_u32_le($buf, num_vars)
	$buf = write_u32_le($buf, num_clauses)
	for lit in flat {
		$buf = write_u32_le($buf, lit.to_u32_wrap())
	}
	$buf
}

append_uleb : List(U8), U64 -> List(U8)
append_uleb = |buf, value| {
	var $out = buf
	var $v = value
	var $done = Bool.False
	while !$done {
		low = ($v.bitwise_and(0x7F)).to_u8_wrap()
		$v = $v.shr_wrap(7)
		if $v == 0 {
			$out = $out.append(low)
			$done = Bool.True
		} else {
			$out = $out.append(low.bitwise_or(0x80))
		}
	}
	$out
}

## Derive a genuine Binary LRAT proof for any level-0 unit-propagation UNSAT
## flat CNF, used to round-trip real bit-blasted formulas without `rocsat`.
derive_l0_lrat : U64, List(I32) -> Try(List(U8), [NotL0Unsat])
derive_l0_lrat = |num_vars, flat| {
	var $clauses = []
	var $cur = []
	for lit in flat {
		if lit == 0 {
			$clauses = $clauses.append($cur)
			$cur = []
		} else {
			$cur = $cur.append(lit)
		}
	}
	lit_idx = |lit| {
		base = (lit.abs().to_u64_wrap() - 1) * 2
		if lit > 0 {
			base
		} else {
			base + 1
		}
	}
	# Map each literal to the clause ID that forced it true at level 0 (0 = unset).
	var $reason_cid = List.repeat(0.U64, num_vars * 2)
	var $proof = []
	var $next_id = $clauses.len() + 1

	# Seed original unit clauses using their original 1-based clause IDs.
	var $cid = 1.U64
	for cl in $clauses {
		match cl {
			[] => {
				$proof = append_uleb($proof.append(0x61), $next_id * 2).append(0x00)
				$proof = append_uleb($proof, $cid * 2).append(0x00)
				return Ok($proof)
			}
			[u] => {
				ui = lit_idx(u)
				ni = ui.bitwise_xor(1)
				clash = $reason_cid.get(ni) ?? 0
				if clash != 0 {
					$proof = append_uleb($proof.append(0x61), $next_id * 2).append(0x00)
					$proof = append_uleb(append_uleb($proof, clash * 2), $cid * 2).append(0x00)
					return Ok($proof)
				}
				if ($reason_cid.get(ui) ?? 0) == 0 {
					$reason_cid = $reason_cid.set(ui, $cid) ?? $reason_cid
				}
			}
			_ => {}
		}
		$cid = $cid + 1
	}

	var $changed = Bool.True
	while $changed {
		$changed = Bool.False
		var $i = 0.U64
		while $i < $clauses.len() {
			cl = $clauses.get($i) ?? []
			src_id = $i + 1
			var $satisfied = Bool.False
			var $unassigned = 0.U64
			var $unit = 0.I32
			var $hints = []
			for lit in cl {
				li = lit_idx(lit)
				ni = li.bitwise_xor(1)
				if ($reason_cid.get(li) ?? 0) != 0 {
					$satisfied = Bool.True
				} else {
					rc = $reason_cid.get(ni) ?? 0
					if rc != 0 {
						if !$hints.contains(rc) {
							$hints = $hints.append(rc)
						}
					} else {
						$unassigned = $unassigned + 1
						$unit = lit
					}
				}
			}
			if !$satisfied and $unassigned == 0 {
				$proof = append_uleb($proof.append(0x61), $next_id * 2).append(0x00)
				for h in $hints {
					$proof = append_uleb($proof, h * 2)
				}
				$proof = append_uleb($proof, src_id * 2).append(0x00)
				return Ok($proof)
			} else if !$satisfied and $unassigned == 1 {
				$proof = append_uleb($proof.append(0x61), $next_id * 2)
				lit_u = if $unit > 0 {
					$unit.to_u64_wrap() * 2
				} else {
					(0.I64 - $unit.to_i64()).to_u64_wrap() * 2 + 1
				}
				$proof = append_uleb($proof, lit_u).append(0x00)
				for h in $hints {
					$proof = append_uleb($proof, h * 2)
				}
				$proof = append_uleb($proof, src_id * 2).append(0x00)
				$reason_cid = $reason_cid.set(lit_idx($unit), $next_id) ?? $reason_cid
				$next_id = $next_id + 1
				$changed = Bool.True
			}
			$i = $i + 1
		}
	}
	Err(NotL0Unsat)
}

## Vectors 1-3: empty proof on SAT, empty proof on UNSAT, and derivation missing empty clause.
expect {
	sat_cnf = [1, 2, 0]
	partial = [0x61, 0x0A, 0x02, 0x00, 0x02, 0x04, 0x00]
	LratCheck.verify_flat(sat_cnf, [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
		and LratCheck.verify_flat([0], [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
		and LratCheck.verify_flat(cnf4, [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
		and LratCheck.verify_flat(cnf4, partial, LratCheck.Limits.{}) == Err(MissingEmptyClause(1))
}

## Vector 4: `I32.lowest` and missing trailing `0` in `verify_flat`, plus malformed `verify_bytes`.
expect {
	short_hdr = [1, 0, 0]
	unaligned = [1, 0, 0, 0, 1, 0, 0, 0, 0]
	lying_count = [1, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0]
	oob_var = [1, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0]
	trailing_cnf = [1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
	lowest_bytes = [1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0x80, 0, 0, 0, 0]
	LratCheck.verify_flat([I32.lowest, 0], valid_proof4, LratCheck.Limits.{}) == Err(MalformedCnf(0))
		and LratCheck.verify_flat([1, 2], valid_proof4, LratCheck.Limits.{}) == Err(MalformedCnf(2))
		and LratCheck.verify_bytes(short_hdr, [], LratCheck.Limits.{}) == Err(MalformedCnf(3))
		and LratCheck.verify_bytes(unaligned, [], LratCheck.Limits.{}) == Err(MalformedCnf(9))
		and LratCheck.verify_bytes(lying_count, [], LratCheck.Limits.{}) == Err(MalformedCnf(4))
		and LratCheck.verify_bytes(oob_var, [], LratCheck.Limits.{}) == Err(MalformedCnf(8))
		and LratCheck.verify_bytes(trailing_cnf, [], LratCheck.Limits.{}) == Err(MalformedCnf(16))
		and LratCheck.verify_bytes(lowest_bytes, [], LratCheck.Limits.{}) == Err(MalformedCnf(8))
}

## Vector 5: varint encoding `I32.lowest` (`byte4 = 0x10`) rejected; `-I32.highest` (`byte4 = 0x0F`) decoded.
expect {
	i32_lowest_lit = [0x61, 0x0A, 0x81, 0x80, 0x80, 0x80, 0x10, 0x00, 0x02, 0x00]
	neg_i32_max_lit = [0x61, 0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F, 0x00, 0x02, 0x00]
	LratCheck.verify_flat(cnf4, i32_lowest_lit, LratCheck.Limits.{}) == Err(VarintOverflow(2))
		and LratCheck.verify_flat(cnf4, neg_i32_max_lit, LratCheck.Limits.{}) == Err(BadLiteral(0, 0xFFFF_FFFF))
}

## Vector 6: `"-0"` (`0x01`) rejected as literal, clause ID, hint, and delete ID, plus bad tag.
expect {
	neg0_id = [0x61, 0x01, 0x00, 0x00]
	neg0_lit = [0x61, 0x0A, 0x01, 0x00, 0x00]
	neg0_hint = [0x61, 0x0A, 0x02, 0x00, 0x01, 0x00]
	neg0_del = [0x64, 0x01, 0x00]
	bad_tag = [0x78, 0x00]
	LratCheck.verify_flat(cnf4, neg0_id, LratCheck.Limits.{}) == Err(BadId(0, 1))
		and LratCheck.verify_flat(cnf4, neg0_lit, LratCheck.Limits.{}) == Err(BadLiteral(0, 1))
		and LratCheck.verify_flat(cnf4, neg0_hint, LratCheck.Limits.{}) == Err(BadHint(0, 1))
		and LratCheck.verify_flat(cnf4, neg0_del, LratCheck.Limits.{}) == Err(BadId(0, 1))
		and LratCheck.verify_flat(cnf4, bad_tag, LratCheck.Limits.{}) == Err(BadTag(0, 0x78))
}

## Vector 7: truncated varint at EOF in every record position.
expect {
	LratCheck.verify_flat(cnf4, [0x61, 0x8A], LratCheck.Limits.{}) == Err(TruncatedVarint(1))
		and LratCheck.verify_flat(cnf4, [0x61, 0x0A, 0x82], LratCheck.Limits.{}) == Err(TruncatedVarint(2))
		and LratCheck.verify_flat(cnf4, [0x61, 0x0A, 0x00, 0x82], LratCheck.Limits.{}) == Err(TruncatedVarint(3))
		and LratCheck.verify_flat(cnf4, [0x64, 0x82], LratCheck.Limits.{}) == Err(TruncatedVarint(1))
}

## Vector 8: non-canonical trailing `0x00`, >5-byte literal, and >10-byte / `byte9 > 0x01` ID.
expect {
	nc_zero_id = [0x61, 0x80, 0x00, 0x00]
	nc_lit = [0x61, 0x0A, 0x82, 0x80, 0x00, 0x00, 0x00]
	nc_hint = [0x61, 0x0A, 0x02, 0x00, 0x82, 0x80, 0x00, 0x00]
	lit_6b = [0x61, 0x0A, 0x82, 0x80, 0x80, 0x80, 0x80, 0x01, 0x00, 0x00]
	id_byte9_2 = [0x61, 0x82, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02, 0x00, 0x00]
	id_11b = [0x61, 0x82, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01, 0x00, 0x00]
	LratCheck.verify_flat(cnf4, nc_zero_id, LratCheck.Limits.{}) == Err(NonCanonicalVarint(1))
		and LratCheck.verify_flat(cnf4, nc_lit, LratCheck.Limits.{}) == Err(NonCanonicalVarint(2))
		and LratCheck.verify_flat(cnf4, nc_hint, LratCheck.Limits.{}) == Err(NonCanonicalVarint(4))
		and LratCheck.verify_flat(cnf4, lit_6b, LratCheck.Limits.{}) == Err(VarintOverflow(2))
		and LratCheck.verify_flat(cnf4, id_byte9_2, LratCheck.Limits.{}) == Err(VarintOverflow(1))
		and LratCheck.verify_flat(cnf4, id_11b, LratCheck.Limits.{}) == Err(VarintOverflow(1))
}

## Vector 9: duplicate and non-monotonic `clause_id`.
expect {
	dup_orig = [0x61, 0x02, 0x02, 0x00, 0x02, 0x04, 0x00]
	dup_added = [
		0x61,
		0x0A,
		0x02,
		0x00,
		0x02,
		0x04,
		0x00,
		0x61,
		0x0A,
		0x00,
		0x0A,
		0x06,
		0x08,
		0x00,
	]
	non_mono_deleted = [
		0x64,
		0x02,
		0x00,
		0x61,
		0x02,
		0x02,
		0x00,
		0x04,
		0x00,
	]
	zero_id = [0x61, 0x00, 0x00, 0x00]
	LratCheck.verify_flat(cnf4, dup_orig, LratCheck.Limits.{}) == Err(DuplicateClauseId(0, 1))
		and LratCheck.verify_flat(cnf4, dup_added, LratCheck.Limits.{}) == Err(DuplicateClauseId(1, 5))
		and LratCheck.verify_flat(cnf4, non_mono_deleted, LratCheck.Limits.{}) == Err(BadId(1, 1))
		and LratCheck.verify_flat(cnf4, zero_id, LratCheck.Limits.{}) == Err(BadId(0, 0))
}

## Vector 10: sparse `clause_id = 8_000_000` on 4-clause CNF rejected pre-alloc.
expect {
	# u = 2 * 8_000_000 = 16_000_000 -> ULEB128 [0x80, 0xC8, 0xD0, 0x07].
	sparse = [0x61, 0x80, 0xC8, 0xD0, 0x07, 0x00, 0x00]
	LratCheck.verify_flat(cnf4, sparse, LratCheck.Limits.{}) == Err(BadId(0, 8_000_000))
}

## Vector 11: non-existent and self-referencing hints.
expect {
	future_hint = [0x61, 0x0A, 0x02, 0x00, 0x0C, 0x00]
	self_hint = [0x61, 0x0A, 0x02, 0x00, 0x0A, 0x00]
	LratCheck.verify_flat(cnf4, future_hint, LratCheck.Limits.{}) == Err(MissingHint(0, 6))
		and LratCheck.verify_flat(cnf4, self_hint, LratCheck.Limits.{}) == Err(MissingHint(0, 5))
}

## Vector 12: deleted hint and invalid `0x64` deletes (`> last_id`, gap, already dead, odd).
expect {
	del_hint = [
		0x61,
		0x0A,
		0x02,
		0x00,
		0x02,
		0x04,
		0x00,
		0x64,
		0x02,
		0x04,
		0x00,
		0x61,
		0x0C,
		0x00,
		0x02,
		0x06,
		0x08,
		0x00,
	]
	del_past_last = [0x64, 0x0A, 0x00]
	del_gap = [0x64, 0xC6, 0x01, 0x00]
	del_twice = [0x64, 0x02, 0x02, 0x00]
	del_odd = [0x64, 0x03, 0x00]
	LratCheck.verify_flat(cnf4, del_hint, LratCheck.Limits.{}) == Err(DeletedHint(2, 1))
		and LratCheck.verify_flat(cnf4, del_past_last, LratCheck.Limits.{}) == Err(BadDelete(0, 5))
		and LratCheck.verify_flat(cnf4, del_gap, LratCheck.Limits.{}) == Err(BadDelete(0, 99))
		and LratCheck.verify_flat(cnf4, del_twice, LratCheck.Limits.{}) == Err(BadDelete(0, 1))
		and LratCheck.verify_flat(cnf4, del_odd, LratCheck.Limits.{}) == Err(BadId(0, 3))
}

## Vector 13: forward/self hint, satisfied hint after early conflict, and multi-unassigned hint after conflict.
expect {
	sat_after_conflict = [0x61, 0x0A, 0x02, 0x00, 0x02, 0x04, 0x06, 0x00]
	extra_cnf = [1, 0, -1, 0, 2, 3, 0]
	two_open_after_conflict = [0x61, 0x08, 0x00, 0x02, 0x04, 0x06, 0x00]
	forward = [0x61, 0x0A, 0x02, 0x00, 0x0E, 0x00]
	LratCheck.verify_flat(cnf4, forward, LratCheck.Limits.{}) == Err(MissingHint(0, 7))
		and LratCheck.verify_flat(cnf4, sat_after_conflict, LratCheck.Limits.{}) == Err(NotRup(0))
		and LratCheck.verify_flat(extra_cnf, two_open_after_conflict, LratCheck.Limits.{}) == Err(NotRup(0))
}

## Vector 14: negative RAT hints (odd varint >= 3).
expect {
	rat_1 = [0x61, 0x0A, 0x02, 0x00, 0x03, 0x00]
	rat_5 = [
		0x61,
		0x0A,
		0x02,
		0x00,
		0x02,
		0x04,
		0x00,
		0x64,
		0x02,
		0x04,
		0x00,
		0x61,
		0x0C,
		0x00,
		0x0B,
		0x06,
		0x08,
		0x00,
	]
	LratCheck.verify_flat(cnf4, rat_1, LratCheck.Limits.{}) == Err(RatUnsupported(0, -1))
		and LratCheck.verify_flat(cnf4, rat_5, LratCheck.Limits.{}) == Err(RatUnsupported(2, -5))
}

## Vector 15: duplicate-literal unit hint `[1, 1]` stays unit and propagates cleanly.
expect {
	dup_unit_cnf = [1, 1, 0, -1, 2, 0, -1, -2, 0]
	proof = [0x61, 0x08, 0x00, 0x02, 0x04, 0x06, 0x00]
	LratCheck.verify_flat(dup_unit_cnf, proof, LratCheck.Limits.{}) == Ok(1)
}

## Vector 16: tautological original clause preserved/deletable; tautological add still validates hint syntax.
expect {
	taut_cnf = [1, -1, 0, 2, 0, -2, 0]
	taut_ok_proof = [
		0x64,
		0x02,
		0x00,
		0x61,
		0x08,
		0x00,
		0x04,
		0x06,
		0x00,
	]
	taut_add_ok = [
		0x61,
		0x0A,
		0x02,
		0x03,
		0x00,
		0x02,
		0x00,
		0x64,
		0x0A,
		0x00,
		0x61,
		0x0C,
		0x02,
		0x00,
		0x02,
		0x04,
		0x00,
		0x61,
		0x0E,
		0x00,
		0x0C,
		0x06,
		0x08,
		0x00,
	]
	taut_bad_rat = [0x61, 0x0A, 0x02, 0x03, 0x00, 0x03, 0x00]
	taut_bad_neg0 = [0x61, 0x0A, 0x02, 0x03, 0x00, 0x01, 0x00]
	taut_bad_self = [0x61, 0x0A, 0x02, 0x03, 0x00, 0x0A, 0x00]
	taut_bad_del = [
		0x64,
		0x02,
		0x00,
		0x61,
		0x0A,
		0x02,
		0x03,
		0x00,
		0x02,
		0x00,
	]
	LratCheck.verify_flat(taut_cnf, taut_ok_proof, LratCheck.Limits.{}) == Ok(1)
		and LratCheck.verify_flat(cnf4, taut_add_ok, LratCheck.Limits.{}) == Ok(3)
		and LratCheck.verify_flat(cnf4, taut_bad_rat, LratCheck.Limits.{}) == Err(RatUnsupported(0, -1))
		and LratCheck.verify_flat(cnf4, taut_bad_neg0, LratCheck.Limits.{}) == Err(BadHint(0, 1))
		and LratCheck.verify_flat(cnf4, taut_bad_self, LratCheck.Limits.{}) == Err(MissingHint(0, 5))
		and LratCheck.verify_flat(cnf4, taut_bad_del, LratCheck.Limits.{}) == Err(DeletedHint(1, 1))
}

## Vector 17: trailing garbage bytes after deriving empty clause.
expect {
	LratCheck.verify_flat(cnf4, valid_proof4.append(0x00), LratCheck.Limits.{}) == Err(TrailingBytes(18))
		and LratCheck.verify_flat(cnf4, valid_proof4.concat([0x64, 0x00]), LratCheck.Limits.{}) == Err(TrailingBytes(18))
}

## Vector 18: epoch wraparound initialized at even `epoch = U32.highest - 5`.
expect {
	LratCheck.verify_flat_from_epoch(cnf4, valid_proof4, LratCheck.Limits.{}, U32.highest - 5) == Ok(2)
		and LratCheck.verify_flat_from_epoch(cnf4, valid_proof4, LratCheck.Limits.{}, U32.highest - 3) == Ok(2)
}

## Vector 19: `step_fuel` exhaustion.
expect {
	LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ step_fuel: 0 }) == Err(FuelExhausted(0))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ step_fuel: 2 }) == Err(FuelExhausted(0))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ step_fuel: 4 }) == Err(FuelExhausted(2))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ step_fuel: 8 }) == Ok(2)
}

## Vector 20: all 7 non-fuel pre-alloc `Limits` guards.
expect {
	LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_proof_bytes: 17 }) == Err(LimitExceeded(ProofBytes))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_vars: 1 }) == Err(LimitExceeded(Vars))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_clauses: 3 }) == Err(LimitExceeded(Clauses))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_added_clauses: 1 }) == Err(LimitExceeded(AddedClauses))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_clause_id: 5 }) == Err(LimitExceeded(ClauseId))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_clause_lits: 1 }) == Err(LimitExceeded(ClauseLits))
		and LratCheck.verify_flat(cnf4, valid_proof4, LratCheck.Limits.{ max_hints_per_step: 2 }) == Err(LimitExceeded(HintsPerStep))
}

## Vector 21: real bit-blasted CNFs from `Midpoint` and `ExifWalker` via `CnfCompile`.
## NOTE: Full `rocsat 0.1.0` LRAT proof cross-checks against `lrat-check` / `cake_lpr`
## await M3 (`rocsat 0.1.0`). Here we compile the real `Midpoint` and `ExifWalker`
## bit-blasted CNFs, confirm both `verify_flat` and `verify_bytes` parse them cleanly,
## and round-trip a genuine Binary LRAT proof derived for a level-0 UNSAT bit-blasted claim.
expect {
	# 8-bit Midpoint safety claim.
	mp_decls = [{ sort: Number(8), lo: 0, hi: 255 }, { sort: Number(8), lo: 0, hi: 255 }]
	lo = Var(0, 8)
	hi = Var(1, 8)
	mid = Arith(Plus, lo, Arith(Div, Arith(Minus, hi, lo), Const(2, 8)))
	mp_claim = Implies(Compare(Lte, lo, hi), All([Compare(Lte, lo, mid), Compare(Lte, mid, hi)]))

	# ExifWalker header stage safety claim (64-bit segment_lies_inside -> passes implies reads & after_header).
	ex_decls = [{ sort: Number(64), lo: 0, hi: U64.highest }, { sort: Number(64), lo: 0, hi: U64.highest }, { sort: Number(64), lo: 0, hi: U64.highest }]
	start = Var(0, 64)
	length = Var(1, 64)
	blen = Var(2, 64)
	tiff = Arith(Plus, start, Const(6, 64))
	end = Arith(Plus, start, length)
	passes = Compare(Lte, Const(8, 64), Arith(Minus, end, tiff))
	reads = Compare(Lt, Arith(Plus, tiff, Const(7, 64)), blen)
	after_header = All([Compare(Lte, tiff, end), Compare(Lte, end, blen)])
	seg_inside = Compare(Lte, Arith(Plus, start, length), blen)
	ex_claim = Implies(seg_inside, All([Implies(passes, reads), after_header]))

	# Level-0 UNSAT bit-blasted claim: `x < x` on 8-bit `x`.
	l0_decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	l0_claim = Compare(Lt, Var(0, 8), Var(0, 8))

	mp_ok = match CnfCompile.compile(mp_decls, mp_claim) {
		Ok(c) => {
			flat = CnfCompile.clauses(c, Failing)
			nvars = CnfCompile.size(c).solver_variables.to_u32_wrap()
			LratCheck.verify_flat(flat, [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
				and LratCheck.verify_bytes(encode_cnf_bytes(nvars, flat), [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
		}
		Err(_) => Bool.False
	}
	ex_ok = match CnfCompile.compile(ex_decls, ex_claim) {
		Ok(c) => {
			flat = CnfCompile.clauses(c, Failing)
			nvars = CnfCompile.size(c).solver_variables.to_u32_wrap()
			LratCheck.verify_flat(flat, [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
				and LratCheck.verify_bytes(encode_cnf_bytes(nvars, flat), [], LratCheck.Limits.{}) == Err(MissingEmptyClause(0))
		}
		Err(_) => Bool.False
	}
	l0_ok = match CnfCompile.compile(l0_decls, l0_claim) {
		Ok(c) => {
			flat = CnfCompile.clauses(c, Holding)
			nvars = CnfCompile.size(c).solver_variables
			match derive_l0_lrat(nvars, flat) {
				Ok(proof) => {
					bad = proof.set(proof.len() - 2, 0x03) ?? proof
					match (
						LratCheck.verify_flat(flat, proof, LratCheck.Limits.{}),
						LratCheck.verify_bytes(encode_cnf_bytes(nvars.to_u32_wrap(), flat), proof, LratCheck.Limits.{}),
						LratCheck.verify_flat(flat, bad, LratCheck.Limits.{}),
					) {
						(Ok(s1), Ok(s2), Err(_)) => s1 > 0 and s1 == s2
						_ => Bool.False
					}
				}
				Err(_) => Bool.False
			}
		}
		Err(_) => Bool.False
	}
	mp_ok and ex_ok and l0_ok
}
