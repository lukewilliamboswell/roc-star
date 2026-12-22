app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz
import star.Model
import Counter
import "traces/valid.itf.json" as valid_itf : Str
import "traces/bare_int.itf.json" as bare_int_itf : Str
import "traces/float.itf.json" as float_itf : Str
import "traces/unknown_tag.itf.json" as unknown_tag_itf : Str
import "traces/invalid_loop.itf.json" as invalid_loop_itf : Str
import "traces/reserved_meta.itf.json" as reserved_meta_itf : Str
import "traces/empty_states.itf.json" as empty_states_itf : Str

read_quoted_after : Str, Str -> Try(Str, Str)
read_quoted_after = |haystack, marker| {
	h = Str.to_utf8(haystack)
	m = Str.to_utf8(marker)
	if m.is_empty() or h.len() < m.len() {
		return Err("marker not found: ${marker}")
	}
	var $i = 0
	var $found = h.len()
	while $i + m.len() <= h.len() and $found == h.len() {
		if h.sublist({ start: $i, len: m.len() }) == m {
			$found = $i + m.len()
		}
		$i = $i + 1
	}
	if $found == h.len() {
		return Err("marker not found: ${marker}")
	}
	var $end = $found
	while $end < h.len() {
		match h.get($end) {
			Ok('"') => return Str.from_utf8(h.sublist({ start: $found, len: $end - $found })).map_err(|_| "invalid UTF-8 after ${marker}")
			Ok(_) => {
				$end = $end + 1
			}
			Err(_) => return Err("unterminated string after ${marker}")
		}
	}
	Err("unterminated string after ${marker}")
}

decode_state : Model.ItfRow -> Try(Counter.State, Str)
decode_state = |row| {
	bal_str = read_quoted_after(row.state, "\"balance\":{\"#bigint\":\"")?
	cap_str = read_quoted_after(row.state, "\"limits\":{\"#map\":[[\"max\",{\"#bigint\":\"")?
	index_str = read_quoted_after(row.state, "\"cursor\":{\"#tup\":[{\"#bigint\":\"")?
	tag = read_quoted_after(row.state, "\"cursor\":{\"#tup\":[{\"#bigint\":\"${index_str}\"},\"")?
	balance = match Model.itf_bigint_i128(bal_str) {
		Ok(v) => v
		Err(_) => return Err("row ${row.seq.to_str()}: invalid balance #bigint")
	}
	cap = match Model.itf_bigint_i128(cap_str) {
		Ok(v) => v
		Err(_) => return Err("row ${row.seq.to_str()}: invalid cap #bigint")
	}
	Ok({ balance, cap, tag })
}

machine : Model.Machine(Counter.State, Model.ObservedEvent(Counter.Action, Counter.Output))
machine = Model.observed_machine({
	init: { balance: 0, cap: 9007199254740995, tag: "ok" },
	enabled: |_| [],
	step: Counter.apply_step,
	expected: Counter.expected_output,
	equivalent: |a, b| a == b,
	rules: [
		Model.always("balance never exceeds cap", |state| state.balance <= state.cap),
		Model.step_always("balance moves by +1", |{ before, event: Step(_), after }| after.balance == before.balance + 1),
		Model.sometimes("reaches cap", |state| state.tag == "cap"),
	],
})

valid_bytes : List(U8)
valid_bytes = match Model.from_itf(valid_itf) {
	Ok(bytes) => bytes
	Err(msg) => crash "valid.itf.json failed conversion: ${msg}"
}

target = Model.trace_target_from_snapshot({
	name: "quint-counter",
	machine,
	needs: [("driver", ["quint"]), ("itf_format", ["adr-015"])],
	sync_from_snapshot: decode_state,
	decode: |{ meta: _, rows }| Model.map_rows(
		rows,
		|row| {
			s = decode_state(row)?
			Ok({ action: Step(s.balance), observed: { balance: s.balance, tag: s.tag } })
		},
	),
	allows: |_, _| Ok({}),
	finished: |_| Bool.True,
	examples: [Fuzz.saved({ name: "rolling window from 9007199254740993", revision: "1", bytes: valid_bytes })],
})

expect Model.itf_bigint_i128("9007199254740993") == Ok(9007199254740993)
expect Model.itf_bigint_i128("9007199254740993") != Model.itf_bigint_i128("9007199254740992")
expect Model.from_itf(bare_int_itf).is_err()
expect Model.from_itf(float_itf).is_err()
expect Model.from_itf(unknown_tag_itf).is_err()
expect Model.from_itf(invalid_loop_itf).is_err()
expect Model.from_itf(reserved_meta_itf).is_err()
expect Model.from_itf(empty_states_itf).is_err()

## Snapshot-only trace (1 state, 0 transitions) is rejected as unreadable.
expect {
	one_state_bytes = match Model.from_itf("{\"vars\":[\"balance\",\"limits\",\"cursor\"],\"states\":[{\"balance\":{\"#bigint\":\"1\"},\"limits\":{\"#map\":[[\"max\",{\"#bigint\":\"5\"}]]},\"cursor\":{\"#tup\":[{\"#bigint\":\"0\"},\"ok\"]}}]}") {
		Ok(b) => b
		Err(msg) => crash "unexpected conversion failure: ${msg}"
	}
	match Model.check_recording(
		{
			name: "quint-counter",
			machine,
			needs: [("driver", ["quint"])],
			snapshot_sync: FromSnapshot(decode_state),
			decode: |{ meta: _, rows }| Model.map_rows(
				rows,
				|row| {
					s = decode_state(row)?
					Ok({ action: Step(s.balance), observed: { balance: s.balance, tag: s.tag } })
				},
			),
			allows: |_, _| Ok({}),
			finished: |_| Bool.True,
		},
		one_state_bytes,
	) {
		Unreadable(_) => Bool.True
		_ => Bool.False
	}
}
