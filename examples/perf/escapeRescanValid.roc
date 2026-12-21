app [target] { star: platform "../../platform/main.roc" }

# Validated variant of escapeRescan.roc: rejects non-printable-ASCII inputs,
# checks the rescanning implementation against a single-pass linear reference
# scanner, and declares a per-byte instruction budget so worst-case search and
# `--minimize --keep-cost` stay on valid inputs.
#
#     roc build --fuzz examples/perf/escapeRescanValid.roc --output=escape-rescan-valid
#     ./escape-rescan-valid explore --maximize=instructions --per-byte --time=30

import star.Fuzz

backslash : U8
backslash = '\\'

letter_u : U8
letter_u = 'u'

hash : U8
hash = '#'

is_valid_input : List(U8) -> Bool
is_valid_input = |bytes| bytes.all(|b| b >= 32 and b <= 126)

## Comment markers before `end`: the planted quadratic rescan.
comments_before : List(U8), U64 -> U64
comments_before = |bytes, end| bytes.take_first(end).fold(0, |n, b| if (b == hash) n + 1 else n)

scan_rescan : List(U8) -> U64
scan_rescan = |bytes| {
	n = bytes.len()
	var $i = 0
	var $escapes = 0
	while $i + 1 < n {
		if bytes.get($i) == Ok(backslash) and bytes.get($i + 1) == Ok(letter_u) {
			if comments_before(bytes, $i) % 2 == 0 {
				$escapes = $escapes + 1
			}
			$i = $i + 2
		} else {
			$i = $i + 1
		}
	}
	$escapes
}

## Single-pass O(n) reference scanner with identical escape semantics.
scan_reference : List(U8) -> U64
scan_reference = |bytes| {
	n = bytes.len()
	var $i = 0
	var $hashes = 0
	var $escapes = 0
	while $i + 1 < n {
		b = bytes.get($i) ?? 0
		if b == backslash and bytes.get($i + 1) == Ok(letter_u) {
			if $hashes % 2 == 0 {
				$escapes = $escapes + 1
			}
			$i = $i + 2
		} else {
			if b == hash {
				$hashes = $hashes + 1
			}
			$i = $i + 1
		}
	}
	$escapes
}

expect is_valid_input(Str.to_utf8("a\\ub#\\u#\\u"))
expect !is_valid_input([0, 92, 117])
expect scan_rescan(Str.to_utf8("a\\ub#\\u#\\u")) == scan_reference(Str.to_utf8("a\\ub#\\u#\\u"))
expect scan_rescan(Str.to_utf8("\\u\\u#\\u\\u#\\u")) == 3
expect scan_reference(Str.to_utf8("\\u\\u#\\u\\u#\\u")) == 3

target = Fuzz.target_with({
	name: "escape-rescan-valid",
	examples: [Fuzz.example({ name: "one escape", revision: "1", make: || [97, 92, 117, 98] })],
	generator: Fuzz.bytes,
	valid: is_valid_input,
	test: |input| {
		got = scan_rescan(input)
		want = scan_reference(input)
		if got != want {
			crash "escape count mismatch: got ${got.to_str()}, want ${want.to_str()}"
		}
		Fuzz.keep
	},
	show: |input| Str.from_utf8_lossy(input),
}).with_budget([MaxInstructionsPerByte(40)])
