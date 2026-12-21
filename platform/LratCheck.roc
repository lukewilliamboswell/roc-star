## Pure-Roc Binary LRAT proof checker.
## Uses flat `List(U32)`/`List(U8)` storage, epoch-stamped marks, contiguous
## dense clause IDs, and pre-allocation limits (never `Dict`).

LratCheck := [].{
	Limits := {
		max_proof_bytes : U64 ?? 64 * 1024 * 1024,
		max_vars : U64 ?? 2_000_000,
		max_clauses : U64 ?? 4_000_000,
		max_added_clauses : U64 ?? 1_000_000,
		max_clause_id : U64 ?? 8_000_000,
		max_clause_lits : U64 ?? 65_536,
		max_hints_per_step : U64 ?? 65_536,
		step_fuel : U64 ?? 50_000_000,
	}

	Err : [
		LimitExceeded([ProofBytes, Vars, Clauses, AddedClauses, ClauseId, ClauseLits, HintsPerStep, PoolOffset]),
		FuelExhausted(U64),
		MalformedCnf(U64),
		BadTag(U64, U8),
		TruncatedVarint(U64),
		VarintOverflow(U64),
		NonCanonicalVarint(U64),
		BadLiteral(U64, U64),
		BadId(U64, U64),
		BadHint(U64, U64),
		BadDelete(U64, U64),
		DuplicateClauseId(U64, U64),
		MissingHint(U64, U64),
		DeletedHint(U64, U64),
		RatUnsupported(U64, I64),
		NotRup(U64),
		MissingEmptyClause(U64),
		TrailingBytes(U64),
	]

	## Verify a Binary LRAT proof against a compact binary CNF header
	## `[num_vars: u32_le, num_clauses: u32_le]` followed by zero-terminated
	## `i32_le` clauses. Returns the count of verified `0x61` (`'a'`) records.
	verify_bytes : List(U8), List(U8), Limits -> Try(U64, Err)
	verify_bytes = |cnf_bytes, proof_bytes, limits| {
		if proof_bytes.len() > limits.max_proof_bytes {
			return Err(LimitExceeded(ProofBytes))
		}
		cnf_len = cnf_bytes.len()
		if cnf_len < 8 {
			return Err(MalformedCnf(cnf_len))
		}
		if (cnf_len - 8) % 4 != 0 {
			return Err(MalformedCnf(cnf_len))
		}
		header_vars = read_u32_le(cnf_bytes, 0).to_u64()
		num_clauses = read_u32_le(cnf_bytes, 4).to_u64()
		if header_vars > limits.max_vars {
			return Err(LimitExceeded(Vars))
		}
		if num_clauses > limits.max_clauses {
			return Err(LimitExceeded(Clauses))
		}
		if num_clauses > (cnf_len - 8) / 4 {
			return Err(MalformedCnf(4))
		}

		max_pool_slots = (cnf_len - 8) / 4
		var $lit_pool = List.with_capacity(max_pool_slots)
		var $clause_off = List.with_capacity(num_clauses + 1)
		var $clause_len = List.with_capacity(num_clauses + 1)
		var $alive = List.with_capacity(num_clauses + 1)
		$clause_off = $clause_off.append(0.U32)
		$clause_len = $clause_len.append(0.U32)
		$alive = $alive.append(0.U8)

		var $cpos = 8.U64
		var $orig_read = 0.U64
		var $num_vars = 0.U64
		while $orig_read < num_clauses {
			start = $lit_pool.len()
			if start > U32.highest.to_u64() {
				return Err(LimitExceeded(PoolOffset))
			}
			var $clen = 0.U64
			var $closed = Bool.False
			while !$closed {
				if $cpos + 4 > cnf_len {
					return Err(MalformedCnf($cpos))
				}
				raw_i32 = read_u32_le(cnf_bytes, $cpos).to_i32_wrap()
				if raw_i32 == I32.lowest {
					return Err(MalformedCnf($cpos))
				}
				$cpos = $cpos + 4
				if raw_i32 == 0 {
					$closed = Bool.True
				} else {
					v = raw_i32.abs().to_u64_wrap()
					if v > header_vars {
						return Err(MalformedCnf($cpos - 4))
					}
					if v > $num_vars {
						$num_vars = v
					}
					$clen = $clen + 1
					if $clen > limits.max_clause_lits {
						return Err(LimitExceeded(ClauseLits))
					}
					if $lit_pool.len() >= U32.highest.to_u64() {
						return Err(LimitExceeded(PoolOffset))
					}
					$lit_pool = $lit_pool.append(i32_to_enc(raw_i32))
				}
			}
			$clause_off = $clause_off.append(start.to_u32_wrap())
			$clause_len = $clause_len.append($clen.to_u32_wrap())
			$alive = $alive.append(1.U8)
			$orig_read = $orig_read + 1
		}
		if $cpos != cnf_len {
			return Err(MalformedCnf($cpos))
		}

		verify_core($lit_pool, $clause_off, $clause_len, $alive, $num_vars, num_clauses, proof_bytes, limits, 2.U32)
	}

	## Verify a Binary LRAT proof against a flat zero-terminated `List(I32)` CNF.
	## Returns the count of verified `0x61` (`'a'`) records.
	verify_flat : List(I32), List(U8), Limits -> Try(U64, Err)
	verify_flat = |flat, proof_bytes, limits| verify_flat_from_epoch(flat, proof_bytes, limits, 2.U32)

	## Variant of `verify_flat` that initializes the even epoch counter to
	## `initial_epoch` (clamped to even values >= 2) to test `U32` wraparound.
	verify_flat_from_epoch : List(I32), List(U8), Limits, U32 -> Try(U64, Err)
	verify_flat_from_epoch = |flat, proof_bytes, limits, initial_epoch| {
		if proof_bytes.len() > limits.max_proof_bytes {
			return Err(LimitExceeded(ProofBytes))
		}
		flat_len = flat.len()
		if flat_len > 0 and (flat.get(flat_len - 1) ?? 0) != 0 {
			return Err(MalformedCnf(flat_len))
		}

		var $lit_pool = List.with_capacity(flat_len)
		var $clause_off = List.with_capacity(16)
		var $clause_len = List.with_capacity(16)
		var $alive = List.with_capacity(16)
		$clause_off = $clause_off.append(0.U32)
		$clause_len = $clause_len.append(0.U32)
		$alive = $alive.append(0.U8)

		var $idx = 0.U64
		var $num_vars = 0.U64
		var $num_orig = 0.U64
		var $clause_start = 0.U64
		var $clen = 0.U64
		while $idx < flat_len {
			lit = flat.get($idx) ?? 0
			if lit == 0 {
				$num_orig = $num_orig + 1
				if $num_orig > limits.max_clauses {
					return Err(LimitExceeded(Clauses))
				}
				if $clause_start > U32.highest.to_u64() {
					return Err(LimitExceeded(PoolOffset))
				}
				$clause_off = $clause_off.append($clause_start.to_u32_wrap())
				$clause_len = $clause_len.append($clen.to_u32_wrap())
				$alive = $alive.append(1.U8)
				$clause_start = $lit_pool.len()
				$clen = 0
			} else if lit == I32.lowest {
				return Err(MalformedCnf($idx))
			} else {
				v = lit.abs().to_u64_wrap()
				if v > limits.max_vars {
					return Err(LimitExceeded(Vars))
				}
				if v > $num_vars {
					$num_vars = v
				}
				$clen = $clen + 1
				if $clen > limits.max_clause_lits {
					return Err(LimitExceeded(ClauseLits))
				}
				if $lit_pool.len() >= U32.highest.to_u64() {
					return Err(LimitExceeded(PoolOffset))
				}
				$lit_pool = $lit_pool.append(i32_to_enc(lit))
			}
			$idx = $idx + 1
		}

		start_epoch = if initial_epoch < 2 {
			2.U32
		} else {
			initial_epoch.bitwise_and(0xFFFF_FFFE.U32)
		}
		verify_core($lit_pool, $clause_off, $clause_len, $alive, $num_vars, $num_orig, proof_bytes, limits, start_epoch)
	}
}

read_u32_le : List(U8), U64 -> U32
read_u32_le = |bytes, pos| {
	b0 = (bytes.get(pos) ?? 0).to_u32()
	b1 = (bytes.get(pos + 1) ?? 0).to_u32()
	b2 = (bytes.get(pos + 2) ?? 0).to_u32()
	b3 = (bytes.get(pos + 3) ?? 0).to_u32()
	b0.bitwise_or(b1.shl_wrap(8)).bitwise_or(b2.shl_wrap(16)).bitwise_or(b3.shl_wrap(24))
}

## Encode signed non-zero, non-`I32.lowest` DIMACS literal to `0 ..< 2 * num_vars`.
i32_to_enc : I32 -> U32
i32_to_enc = |lit| {
	abs_minus_1 = (lit.abs().to_u64_wrap() - 1).to_u32_wrap()
	if lit > 0 {
		abs_minus_1 * 2
	} else {
		abs_minus_1 * 2 + 1
	}
}

## Decode canonical ULEB128 varint. Literal varints cap at 5 bytes with
## `byte4 <= 0x0F`; clause/hint ID varints cap at 10 bytes with `byte9 <= 0x01`.
read_varint : List(U8), U64, Bool -> Try({ val : U64, next : U64 }, LratCheck.Err)
read_varint = |bytes, start, is_lit| {
	len = bytes.len()
	max_idx = if is_lit {
		4.U8
	} else {
		9.U8
	}
	max_last = if is_lit {
		0x0F.U8
	} else {
		0x01.U8
	}
	var $pos = start
	var $val = 0.U64
	var $shift = 0.U8
	var $i = 0.U8
	while $pos < len {
		b = bytes.get($pos) ?? 0
		$pos = $pos + 1
		if $i == max_idx and b > max_last {
			return Err(VarintOverflow(start))
		}
		cont = b.bitwise_and(0x80) != 0
		low = b.bitwise_and(0x7F)
		if !cont and $i > 0 and low == 0 {
			return Err(NonCanonicalVarint(start))
		}
		$val = $val.bitwise_or(low.to_u64().shl_wrap($shift))
		if !cont {
			return Ok({ val: $val, next: $pos })
		}
		$i = $i + 1
		$shift = $shift + 7
	}
	Err(TruncatedVarint(start))
}

verify_core : List(U32), List(U32), List(U32), List(U8), U64, U64, List(U8), LratCheck.Limits, U32 -> Try(U64, LratCheck.Err)
verify_core = |init_pool, init_off, init_len, init_alive, num_vars, num_orig, proof_bytes, limits, start_epoch| {
	mark_len = 2 * num_vars
	var $lit_pool = init_pool
	var $clause_off = init_off
	var $clause_len = init_len
	var $alive = init_alive
	var $marks = List.repeat(0.U32, mark_len)
	var $epoch = start_epoch
	var $last_id = num_orig
	var $add_steps = 0.U64
	var $step = 0.U64
	var $ppos = 0.U64
	var $fuel = limits.step_fuel
	var $derived_empty = Bool.False
	plen = proof_bytes.len()

	while $ppos < plen {
		if $fuel == 0 {
			return Err(FuelExhausted($step))
		}
		$fuel = $fuel - 1
		tag_offset = $ppos
		tag = proof_bytes.get($ppos) ?? 0
		$ppos = $ppos + 1

		if tag == 0x64 {
			while Bool.True {
				r_del = read_varint(proof_bytes, $ppos, Bool.False)?
				$ppos = r_del.next
				if r_del.val == 0 {
					break
				}
				if r_del.val == 1 or r_del.val.bitwise_and(1) == 1 {
					return Err(BadId($step, r_del.val))
				}
				cid = r_del.val.shr_wrap(1)
				if cid > $last_id or ($alive.get(cid) ?? 0) == 0 {
					return Err(BadDelete($step, cid))
				}
				$alive = match $alive.set(cid, 0.U8) {
					Ok(next) => next
					Err(_) => return Err(BadDelete($step, cid))
				}
			}
			$step = $step + 1
		} else if tag == 0x61 {
			r_id = read_varint(proof_bytes, $ppos, Bool.False)?
			$ppos = r_id.next
			if r_id.val == 0 or r_id.val == 1 or r_id.val.bitwise_and(1) == 1 {
				return Err(BadId($step, r_id.val))
			}
			new_id = r_id.val.shr_wrap(1)
			if new_id <= $last_id {
				if ($alive.get(new_id) ?? 0) == 1 {
					return Err(DuplicateClauseId($step, new_id))
				} else {
					return Err(BadId($step, new_id))
				}
			}
			if new_id > $last_id + 1 {
				return Err(BadId($step, new_id))
			}
			if $add_steps >= limits.max_added_clauses {
				return Err(LimitExceeded(AddedClauses))
			}
			if new_id > limits.max_clause_id {
				return Err(LimitExceeded(ClauseId))
			}

			if $epoch >= U32.highest - 3 {
				$marks = List.repeat(0.U32, mark_len)
				$epoch = 2.U32
			}
			true_mark = $epoch
			false_mark = $epoch + 1

			new_start = $lit_pool.len()
			if new_start > U32.highest.to_u64() {
				return Err(LimitExceeded(PoolOffset))
			}
			var $new_len = 0.U64
			var $tautology = Bool.False
			while Bool.True {
				r_lit = read_varint(proof_bytes, $ppos, Bool.True)?
				$ppos = r_lit.next
				if r_lit.val == 0 {
					break
				}
				if r_lit.val == 1 {
					return Err(BadLiteral($step, 1))
				}
				v = r_lit.val.shr_wrap(1)
				if v > 2_147_483_647 {
					return Err(VarintOverflow($ppos))
				}
				if v > num_vars {
					return Err(BadLiteral($step, r_lit.val))
				}
				$new_len = $new_len + 1
				if $new_len > limits.max_clause_lits {
					return Err(LimitExceeded(ClauseLits))
				}
				if $lit_pool.len() >= U32.highest.to_u64() {
					return Err(LimitExceeded(PoolOffset))
				}
				enc = (r_lit.val - 2).to_u32_wrap()
				neg_enc = enc.bitwise_xor(1)
				enc_idx = enc.to_u64()
				neg_idx = neg_enc.to_u64()
				if !$tautology {
					if ($marks.get(enc_idx) ?? 0) == true_mark {
						$tautology = Bool.True
					} else {
						$marks = match $marks.set(enc_idx, false_mark) {
							Ok(next) => next
							Err(_) => return Err(BadLiteral($step, r_lit.val))
						}
						$marks = match $marks.set(neg_idx, true_mark) {
							Ok(next) => next
							Err(_) => return Err(BadLiteral($step, r_lit.val))
						}
					}
				}
				$lit_pool = $lit_pool.append(enc)
			}

			var $hint_count = 0.U64
			var $conflict = Bool.False
			while Bool.True {
				r_hint = read_varint(proof_bytes, $ppos, Bool.False)?
				$ppos = r_hint.next
				if r_hint.val == 0 {
					break
				}
				if $fuel == 0 {
					return Err(FuelExhausted($step))
				}
				$fuel = $fuel - 1
				$hint_count = $hint_count + 1
				if $hint_count > limits.max_hints_per_step {
					return Err(LimitExceeded(HintsPerStep))
				}
				if r_hint.val == 1 {
					return Err(BadHint($step, 1))
				}
				if r_hint.val.bitwise_and(1) == 1 {
					neg_id = 0.I64 - r_hint.val.shr_wrap(1).to_i64_wrap()
					return Err(RatUnsupported($step, neg_id))
				}
				hid = r_hint.val.shr_wrap(1)
				if hid >= new_id {
					return Err(MissingHint($step, hid))
				}
				if ($alive.get(hid) ?? 0) == 0 {
					return Err(DeletedHint($step, hid))
				}
				if !$tautology {
					h_start = ($clause_off.get(hid) ?? 0).to_u64()
					h_end = h_start + ($clause_len.get(hid) ?? 0).to_u64()
					var $hi = h_start
					var $unassigned = 0.U32
					var $unit_enc = 0.U32
					while $hi < h_end {
						hl = $lit_pool.get($hi) ?? 0
						m = $marks.get(hl.to_u64()) ?? 0
						if m == true_mark {
							return Err(NotRup($step))
						} else if m != false_mark {
							if $unassigned == 0 {
								$unassigned = 1
								$unit_enc = hl
							} else if hl != $unit_enc {
								return Err(NotRup($step))
							}
						}
						$hi = $hi + 1
					}
					if $unassigned == 0 {
						$conflict = Bool.True
					} else {
						u_idx = $unit_enc.to_u64()
						nu_idx = $unit_enc.bitwise_xor(1).to_u64()
						$marks = match $marks.set(u_idx, true_mark) {
							Ok(next) => next
							Err(_) => return Err(NotRup($step))
						}
						$marks = match $marks.set(nu_idx, false_mark) {
							Ok(next) => next
							Err(_) => return Err(NotRup($step))
						}
					}
				}
			}

			if !$tautology and !$conflict {
				return Err(NotRup($step))
			}
			$add_steps = $add_steps + 1
			$step = $step + 1
			if $new_len == 0 {
				if $ppos < plen {
					return Err(TrailingBytes($ppos))
				}
				$derived_empty = Bool.True
				break
			}
			$clause_off = $clause_off.append(new_start.to_u32_wrap())
			$clause_len = $clause_len.append($new_len.to_u32_wrap())
			$alive = $alive.append(1.U8)
			$last_id = new_id
			$epoch = $epoch + 2
		} else {
			return Err(BadTag(tag_offset, tag))
		}
	}

	if !$derived_empty {
		return Err(MissingEmptyClause($step))
	}
	Ok($add_steps)
}

## Example 1 from PD-03: 18-byte 4-clause Binary LRAT proof passes via both entry points.
expect {
	cnf = [1, 2, 0, 1, -2, 0, -1, 2, 0, -1, -2, 0]
	cnf_bytes = [
		2,
		0,
		0,
		0,
		4,
		0,
		0,
		0,
		1,
		0,
		0,
		0,
		2,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		1,
		0,
		0,
		0,
		0xFE,
		0xFF,
		0xFF,
		0xFF,
		0,
		0,
		0,
		0,
		0xFF,
		0xFF,
		0xFF,
		0xFF,
		2,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		0xFF,
		0xFF,
		0xFF,
		0xFF,
		0xFE,
		0xFF,
		0xFF,
		0xFF,
		0,
		0,
		0,
		0,
	]
	proof = [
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
	tampered = [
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
	rat_tampered = [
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
	LratCheck.verify_flat(cnf, proof, Limits.{}) == Ok(2)
		and LratCheck.verify_bytes(cnf_bytes, proof, Limits.{}) == Ok(2)
		and LratCheck.verify_flat(cnf, tampered, Limits.{}) == Err(DeletedHint(2, 1))
		and LratCheck.verify_flat(cnf, rat_tampered, Limits.{}) == Err(RatUnsupported(2, -5))
}
