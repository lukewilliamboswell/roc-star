app [target] { pf: platform "../../../platform/main.roc" }

import pf.Fuzz
import pf.Star

contracts_target =
	Fuzz.target_with!({
		name: "crash-contracts",
		examples: [
			Fuzz.example({ name: "u8 plus overflow", revision: "1", make: || 0.U8 }),
			Fuzz.example({ name: "i8 negate lowest", revision: "1", make: || 1.U8 }),
			Fuzz.example({ name: "i8 abs lowest", revision: "1", make: || 2.U8 }),
			Fuzz.example({ name: "i64 div lowest by -1", revision: "1", make: || 3.U8 }),
			Fuzz.example({ name: "expect_crash_report replay", revision: "1", make: || 4.U8 }),
			Fuzz.example({ name: "roc_dbg isolation", revision: "1", make: || 5.U8 }),
		],
		generator: Fuzz.u8,
		test!: |selector| {
			match selector % 6 {
				0 => {
					Star.expect_crash_matching!("u8_plus_overflow", "overflow", || U8.highest.plus(1))
				}
				1 => {
					Star.expect_crash_matching!("i8_negate_lowest", "overflow", || I8.lowest.negate())
				}
				2 => {
					Star.expect_crash_matching!("i8_abs_lowest", "overflow", || I8.lowest.abs())
				}
				3 => {
					Star.expect_crash_matching!("i64_div_lowest_neg1", "overflow", || I64.lowest.div_by(-1))
				}
				4 => {
					first = Star.expect_crash_report!("no_crash_first", "boom", || 42.U64)
					match first.outcome {
						DidNotCrash => {
							second = Star.expect_crash_report!(
								"wrong_msg_second",
								"absent",
								|| {
									dbg "dbg noise in probe"
									crash "actual crash message"
								},
							)
							if second.outcome != CrashedWrongMessage {
								crash "expected CrashedWrongMessage for second probe"
							}
							third = Star.expect_crash_report!("match_third", "actual crash", || crash "actual crash message")
							if third.outcome != CrashedMatched {
								crash "expected CrashedMatched for third probe"
							}
						}
						SkippedInExplore => {}
						_ => crash "expected DidNotCrash or SkippedInExplore for first probe"
					}
				}
				_ => {
					Star.expect_crash!(
						"any_crash_dbg",
						|| {
							dbg "noisy debug output"
							crash "clean boom"
						},
					)
				}
			}
			Fuzz.keep
		},
		show: Str.inspect,
	}).with_goals([
		"crash:u8_plus_overflow",
		"crash:i8_negate_lowest",
		"crash:i8_abs_lowest",
		"crash:i64_div_lowest_neg1",
		"crash:match_third",
		"crash:any_crash_dbg",
	])

did_not_crash_target =
	Fuzz.target_with!({
		name: "crash-did-not-crash",
		examples: [Fuzz.example({ name: "returns normally", revision: "1", make: || 0.U8 })],
		generator: Fuzz.u8,
		test!: |_| {
			Star.expect_crash_matching!("should_crash", "boom", || 1.U8)
			Fuzz.keep
		},
		show: Str.inspect,
	})

wrong_message_target =
	Fuzz.target_with!({
		name: "crash-wrong-message",
		examples: [Fuzz.example({ name: "wrong text", revision: "1", make: || 0.U8 })],
		generator: Fuzz.u8,
		test!: |_| {
			Star.expect_crash_matching!("wrong_msg", "expected-needle", || crash "different-text")
			Fuzz.keep
		},
		show: Str.inspect,
	})

target = Star.suite([contracts_target, did_not_crash_target, wrong_message_target])
