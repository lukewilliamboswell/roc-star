app [target] { star: platform "../../platform/main.roc" }

# The app whose events `TransferOrder.roc` checks. Each input byte is one
# transfer of that amount: it is reserved, then an even one is committed and
# an odd one released, and the input closes its books. Each event carries
# the transfer's number, its account and the amount. Run it as a suite to
# record its examples' events:
#
#     roc build --fuzz ledger.roc --output=ledger
#     ./ledger suite --db=ledger.sqlite --time=1
#
# `careless transfers` commits a transfer of 255 before reserving it, and
# `generous transfers` reserves 200 and releases 201. No check in either
# target notices, and the recordings show both: the first by the order of
# its events, the second only by their values.

import star.Fuzz
import star.Star

## What each event of a transfer carries.
Entry : { transfer : U64, account : U64, amount : U64 }

settle! : [Honest, Careless, Generous], List(U8) => Fuzz.Outcome
settle! = |manner, transfers| {
	# Each transfer is a measured region, and one input keeps at most 512.
	if transfers.len() > 400 {
		return Fuzz.reject
	}
	var $transfer = 0
	for byte in transfers {
		$transfer = $transfer + 1
		entry : Entry
		entry = { transfer: $transfer, account: byte.to_u64() % 4, amount: byte.to_u64() }
		_ = Star.measure!(
			"transfer",
			|| {
				if manner == Careless and byte == 255 {
					Star.event!("committed", entry)
					Star.event!("reserved", entry)
				} else if manner == Generous and byte == 200 {
					Star.event!("reserved", entry)
					Star.event!("released", { ..entry, amount: entry.amount + 1 })
				} else {
					Star.event!("reserved", entry)
					Star.event!(if (byte % 2 == 0) "committed" else "released", entry)
				}
			},
		)
	}
	# An event with no value is a mark.
	Star.mark!("closed")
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
		test!: |bytes| settle!(Honest, bytes),
		show: Str.inspect,
	}),
	Fuzz.target_with!({
		name: "careless transfers",
		examples: [Fuzz.saved({ name: "a transfer of 255", revision: "1", bytes: [2, 255] })],
		generator: Fuzz.raw_bytes,
		test!: |bytes| settle!(Careless, bytes),
		show: Str.inspect,
	}),
	Fuzz.target_with!({
		name: "generous transfers",
		examples: [Fuzz.saved({ name: "a transfer of 200", revision: "1", bytes: [2, 200] })],
		generator: Fuzz.raw_bytes,
		test!: |bytes| settle!(Generous, bytes),
		show: Str.inspect,
	}),
	# 300 transfers make 1,202 events, more than a worker keeps for one input.
	Fuzz.target_with!({
		name: "many transfers",
		examples: [Fuzz.saved({ name: "300 transfers", revision: "1", bytes: List.repeat(2, 300) })],
		generator: Fuzz.raw_bytes,
		test!: |bytes| settle!(Honest, bytes),
		show: Str.inspect,
	}),
])
