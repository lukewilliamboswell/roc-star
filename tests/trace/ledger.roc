app [target] { star: platform "../../platform/main.roc" }

# The app whose marks `TransferOrder.roc` checks. Each input byte is one
# transfer: it is reserved, then an even one is committed and an odd one
# released. Run it as a suite to record its examples' events:
#
#     roc build --fuzz ledger.roc --output=ledger
#     ./ledger suite --db=ledger.sqlite --time=1
#
# `careless transfers` commits a transfer of 255 before reserving it. No
# check in the target notices, and the recording shows it.

import star.Fuzz
import star.Star

settle! : Bool, List(U8) => Fuzz.Outcome
settle! = |careless, transfers| {
	for amount in transfers {
		_ = Star.measure!(
			"transfer",
			|| {
				if careless and amount == 255 {
					Star.mark!("committed")
					Star.mark!("reserved")
				} else {
					Star.mark!("reserved")
					Star.mark!(if (amount % 2 == 0) "committed" else "released")
				}
			},
		)
	}
	Fuzz.keep
}

target = Star.suite([
	Fuzz.target_with!({
		name: "transfers",
		examples: [
			Fuzz.saved({ name: "three transfers", revision: "1", bytes: [2, 3, 4] }),
			Fuzz.saved({ name: "no transfer", revision: "1", bytes: [] }),
		],
		generator: Fuzz.raw_bytes,
		test!: |bytes| settle!(Bool.False, bytes),
		show: Str.inspect,
	}),
	Fuzz.target_with!({
		name: "careless transfers",
		examples: [Fuzz.saved({ name: "a transfer of 255", revision: "1", bytes: [2, 255] })],
		generator: Fuzz.raw_bytes,
		test!: |bytes| settle!(Bool.True, bytes),
		show: Str.inspect,
	}),
	# 300 transfers make 1,200 events, more than a worker keeps for one input.
	Fuzz.target_with!({
		name: "many transfers",
		examples: [Fuzz.saved({ name: "300 transfers", revision: "1", bytes: List.repeat(2, 300) })],
		generator: Fuzz.raw_bytes,
		test!: |bytes| settle!(Bool.False, bytes),
		show: Str.inspect,
	}),
])
