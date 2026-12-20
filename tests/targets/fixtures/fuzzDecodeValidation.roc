app [target] { star: platform "../../../platform/main.roc" }

import star.Fuzz

BoundedItem := { values : List(U8), label : Str, minimum : U8, maximum : U8 }.{
	parser_for : _
	encoder_for : _
	is_eq : _

	generator_for = |_| {
		values: Fuzz.list(Fuzz.u8, 8),
		label: Fuzz.map(Fuzz.u8_in(0, 4), |len| Str.repeat("a", U8.to_u64(len))),
		minimum: Fuzz.u8_in(0, 50),
		maximum: Fuzz.u8_in(50, 100),
	}.Fuzz
}

LargeList := { items : List(U8) }.{
	parser_for : _
	encoder_for : _
	is_eq : _
}

show_large_list : LargeList -> Str
show_large_list = Str.inspect

is_valid_item : BoundedItem -> Bool
is_valid_item = |item| item.minimum <= item.maximum and item.values.len() <= 8 and item.label.count_utf8_bytes() <= 32

target = Fuzz.target({
	name: "fuzz-decode-validation",
	examples: [
		Fuzz.example({ name: "valid-encoded", revision: "1", make: || BoundedItem.{ values: [1, 2, 3], label: "ok", minimum: 10, maximum: 20 } }),
		Fuzz.saved({ name: "valid-entropy", revision: "1", bytes: [1, 2, 3, 4, 5, 6, 7, 8] }),
	],
	valid: is_valid_item,
	decode_limits: Fuzz.DecodeLimits.{ max_list_len: 8, max_str_bytes: 32 },
	test: |item| {
		if !is_valid_item(item) {
			crash "invalid decoded input bypassed Fuzz validation"
		}
		Fuzz.keep
	},
	show: Str.inspect,
})

default_list_target = Fuzz.target_with({
	name: "default-list",
	examples: [],
	generator: Fuzz.map(Fuzz.list(Fuzz.u8, 8), |items| LargeList.{ items }),
	test: |_| Fuzz.keep,
	show: show_large_list,
})

large_list_target = Fuzz.target_with({
	name: "large-list",
	examples: [],
	generator: Fuzz.map(Fuzz.list(Fuzz.u8, 8), |items| LargeList.{ items }),
	decode_limits: Fuzz.DecodeLimits.{ max_list_len: 5000, max_nodes: 10000 },
	test: |_| Fuzz.keep,
	show: show_large_list,
})

## Valid examples render cleanly while encoded inputs violating valid or decode_limits are rejected.
expect {
	valid_encoded = target.example(0).bytes
	invalid_domain = Fuzz.encode(BoundedItem.{ values: [1], label: "ok", minimum: 90, maximum: 10 })
	oversized_list = Fuzz.encode(BoundedItem.{ values: List.repeat(1.U8, 9), label: "ok", minimum: 10, maximum: 20 })
	oversized_str = Fuzz.encode(BoundedItem.{ values: [1], label: Str.repeat("x", 33), minimum: 10, maximum: 20 })
	oversized_unknown_str = Fuzz.encode({ values: [1.U8], label: "ok", minimum: 10.U8, maximum: 20.U8, unknown_extra: Str.repeat("z", 33) })
	allowed_unknown_str = Fuzz.encode({ values: [1.U8], label: "ok", minimum: 10.U8, maximum: 20.U8, unknown_extra: "ok" })
	rejected = "<rejected: malformed input or decoding budget exceeded>"
	target.example_count() == 2
		and target.show(valid_encoded) == Str.inspect(BoundedItem.{ values: [1, 2, 3], label: "ok", minimum: 10, maximum: 20 })
		and target.show(allowed_unknown_str) == Str.inspect(BoundedItem.{ values: [1], label: "ok", minimum: 10, maximum: 20 })
		and target.show(invalid_domain) == rejected
		and target.show(oversized_list) == rejected
		and target.show(oversized_str) == rejected
		and target.show(oversized_unknown_str) == rejected
}

## Raised DecodeLimits allow decoding lists above the default 4,096 budget while default limits reject them.
expect {
	big = LargeList.{ items: List.repeat(1.U8, 4097) }
	encoded = Fuzz.encode(big)
	rejected = "<rejected: malformed input or decoding budget exceeded>"
	default_list_target.show(encoded) == rejected
		and large_list_target.show(encoded) == Str.inspect(big)
}
