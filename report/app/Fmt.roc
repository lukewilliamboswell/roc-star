## Number formatting for the report: fixed decimals, grouped thousands,
## percentages, and units (bytes, nanoseconds, samples).
Fmt := [].{

	## `n` with commas every three digits.
	grouped : U64 -> Str
	grouped = |n| {
		ds = n.to_str().to_utf8()
		len = ds.len()
		var $out = []
		var $i = 0
		for d in ds {
			if $i > 0 and (len - $i) % 3 == 0 {
				$out = $out.append(',')
			}
			$out = $out.append(d)
			$i = $i + 1
		}
		Str.from_utf8_lossy($out)
	}

	## `x` with exactly `places` decimals, rounded half away from zero. The
	## whole and fractional parts are scaled apart, so neither a large value
	## nor many places can overflow. Places past the fifteenth are zeros: an
	## F64 holds no more digits than that.
	fixed : F64, U64 -> Str
	fixed = |x, places| {
		if !x.is_finite() {
			return "–"
		}
		mag = x.abs()
		held = places.min(15)
		scale = Fmt.power10(held)
		match mag.floor_to_u64_try() {
			Err(_) => x.to_str()
			Ok(floor) => {
				part = ((mag - floor.to_f64()) * scale.to_f64()).round_to_u64_try() ?? 0
				whole = if part >= scale {
					floor + 1
				} else {
					floor
				}
				frac = if part >= scale {
					part - scale
				} else {
					part
				}
				sign = if (x < 0 and (whole > 0 or frac > 0)) "-" else ""
				if places == 0 {
					"${sign}${Fmt.grouped(whole)}"
				} else {
					lead = Str.repeat("0", held - Fmt.digits(frac).min(held))
					"${sign}${Fmt.grouped(whole)}.${lead}${frac.to_str()}${Str.repeat("0", places - held)}"
				}
			}
		}
	}

	power10 : U64 -> U64
	power10 = |n| if n == 0 {
		1
	} else {
		10 * Fmt.power10(n - 1)
	}

	## `x` with at most `places` decimals, without trailing zeros.
	trimmed : F64, U64 -> Str
	trimmed = |x, places| {
		full = Fmt.fixed(x, places)
		if places == 0 or !full.ends_with("0") {
			full
		} else {
			Fmt.trimmed(x, places - 1)
		}
	}

	digits : U64 -> U64
	digits = |n| if (n < 10) 1 else 1 + Fmt.digits(n // 10)

	## `part` as a percentage of `whole`, one decimal.
	pct : U64, U64 -> Str
	pct = |part, whole| if (whole == 0) "–" else "${Fmt.fixed(part.to_f64() * 100 / whole.to_f64(), 1)}%"

	## A value in a unit: bytes as KiB/MiB, nanoseconds as µs/ms/s, others
	## grouped.
	unit : F64, Str -> Str
	unit = |x, u|
		if u == "bytes" or u.ends_with("bytes") {
			if x >= 1048576 {
				"${Fmt.fixed(x / 1048576, 1)} MiB"
			} else if x >= 1024 {
				"${Fmt.fixed(x / 1024, 1)} KiB"
			} else {
				"${Fmt.small(x)} B"
			}
		} else if u == "ns" {
			if x >= 1000000000 {
				"${Fmt.fixed(x / 1000000000, 2)} s"
			} else if x >= 1000000 {
				"${Fmt.fixed(x / 1000000, 2)} ms"
			} else if x >= 1000 {
				"${Fmt.fixed(x / 1000, 1)} µs"
			} else {
				"${Fmt.small(x)} ns"
			}
		} else {
			Fmt.fixed(x, if (Fmt.is_whole(x) or x.abs() >= 100) 0 else 2)
		}

	## A value below a thousand: whole when it is, else with enough places to
	## show its first three digits, so `0.0042` never reads as `0`.
	small : F64 -> Str
	small = |x| {
		a = x.abs()
		if Fmt.is_whole(x) or a >= 100 {
			Fmt.fixed(x, 0)
		} else if a >= 10 {
			Fmt.trimmed(x, 1)
		} else if a >= 1 {
			Fmt.trimmed(x, 2)
		} else {
			var $places = 3.U64
			var $scaled = a
			while $scaled < 0.1 and $places < 12 {
				$scaled = $scaled * 10
				$places = $places + 1
			}
			Fmt.trimmed(x, $places)
		}
	}

	is_whole : F64 -> Bool
	is_whole = |x| match x.round_to_i64_try() {
		Ok(i) => i.to_f64() == x
		Err(_) => True
	}

	## A count in three significant digits with a k/M/G/T suffix: `296M`,
	## `35.5k`, `7.84k`; below a thousand as is.
	compact : F64 -> Str
	compact = |x| {
		a = x.abs()
		scaled = |v, s| "${Fmt.fixed(v, if (v.abs() < 9.995) 2 else if (v.abs() < 99.95) 1 else 0)}${s}"
		if !x.is_finite() {
			"–"
		} else if a >= 999500000000 {
			scaled(x / 1000000000000, "T")
		} else if a >= 999500000 {
			scaled(x / 1000000000, "G")
		} else if a >= 999500 {
			scaled(x / 1000000, "M")
		} else if a >= 999.5 {
			scaled(x / 1000, "k")
		} else {
			if a < 1 {
				Fmt.small(x)
			} else {
				Fmt.fixed(x, if (Fmt.is_whole(x) or a >= 100) 0 else if (a < 10) 2 else 1)
			}
		}
	}

	## A bench metric's value as a headline shows it: time in its unit,
	## bytes in KiB/MiB, counts compact.
	metric_value : F64, Str -> Str
	metric_value = |x, key| {
		u = Fmt.field_unit(key)
		if (u.is_empty()) Fmt.compact(x) else Fmt.unit(x, u)
	}

	## A fraction (0..1) as a percentage, one decimal.
	share : F64 -> Str
	share = |f| if (f.is_finite()) "${Fmt.fixed(f * 100, 1)}%" else "–"

	## The unit a per-input field is measured in, from its name.
	field_unit : Str -> Str
	field_unit = |key|
		if key == "ns" or key == "ns_median" or key.ends_with("_ns") {
			"ns"
		} else if key.ends_with("bytes") or key == "size" {
			"bytes"
		} else {
			""
		}

	## Human-readable name for a metric or series key.
	metric_label : Str -> Str
	metric_label = |key| match key {
		"ns" | "ns_median" => "Wall time"
		"cpu_ns" => "CPU time"
		"instructions" | "insns_median" => "Instructions"
		"instructions-per-byte" | "instructions_per_byte" => "Instructions per byte"
		"cycles" => "CPU cycles"
		"ipc" => "Instructions per cycle"
		"effective_ghz" => "Effective frequency (GHz)"
		"alloc_bytes" | "requested_bytes" => "Requested bytes"
		"realloc_moved_bytes" | "moved_bytes" => "Copied on grow"
		"peak_live_bytes" => "Peak live bytes"
		"allocs" => "Allocation calls"
		"short_lived_allocs" => "Short-lived allocations"
		"cpu" => "CPU"
		"cpu_uninstrumented" => "CPU (uninstrumented)"
		_ => key.replace_each("_", " ").replace_each("-", " ")
	}

	## Compiler-generated anonymous functions `module:line#hash` read as `lambda at module:line`.
	pretty_fn : Str -> Str
	pretty_fn = |name| match name.split_first("#") {
		Ok({ before, after }) if before.contains(":") and !after.is_empty() and !after.contains(" ") => "lambda at ${before.replace_each("~", "")}"
		_ => name
	}

	## Singular or plural label with grouped count.
	plural : U64, Str, Str -> Str
	plural = |n, one, many| "${Fmt.grouped(n)} ${
		if n == 1 {
			one
		} else {
			many
		}
	}"

	## Ordinal suffix (`1st`, `2nd`, `3rd`, `11th`, `21st`).
	ordinal : U64 -> Str
	ordinal = |n| {
		mod100 = n % 100
		suffix = if mod100 >= 11 and mod100 <= 13 {
			"th"
		} else {
			match n % 10 {
				1 => "st"
				2 => "nd"
				3 => "rd"
				_ => "th"
			}
		}
		"${Fmt.grouped(n)}${suffix}"
	}

	## Escape text for XML (SVG) content and attributes.
	xml : Str -> Str
	xml = |s| s.replace_each("&", "&amp;").replace_each("<", "&lt;").replace_each(">", "&gt;").replace_each("\"", "&quot;")

	## An input name as tables show it: its last two path segments
	## (`corpus_x/3a9dd3…`), since inputs of one corpus share the rest.
	short_name : Str -> Str
	short_name = |s| {
		parts = s.split_on("/")
		n = parts.len()
		if (n <= 2) s else Str.join_with(parts.drop_first(n - 2), "/")
	}

	## At most `n` characters of `s`, with an ellipsis when cut.
	clip : Str, U64 -> Str
	clip = |s, n| {
		bytes = s.to_utf8()
		# A character starts at every byte that does not continue one.
		starts = bytes.map_with_index(|b, i| { b, i }).keep_if(|e| e.b < 0x80 or e.b >= 0xC0).map(|e| e.i)
		if starts.len() <= n {
			s
		} else if n < 2 {
			""
		} else {
			"${Str.from_utf8_lossy(bytes.take_first(starts.get(n - 1) ?? 0))}…"
		}
	}
}

expect Fmt.grouped(1234567) == "1,234,567"
expect Fmt.grouped(12) == "12"
expect Fmt.fixed(3.14159, 2) == "3.14"
expect Fmt.fixed(0.05, 1) == "0.1"
expect Fmt.fixed(-2.0, 1) == "-2.0"
expect Fmt.fixed(1234.5, 0) == "1,235"
expect Fmt.fixed(1.005, 3) == "1.005"
expect Fmt.pct(1, 3) == "33.3%"

## Every number of places keeps its scale: the stack-quality meter needs five.
expect [0, 1, 2, 3, 4, 5, 6].map(|n| Fmt.fixed(0.98, n)) == ["1", "1.0", "0.98", "0.980", "0.9800", "0.98000", "0.980000"]
expect [Fmt.fixed(0.0098, 5), Fmt.fixed(0.000004, 5), Fmt.fixed(0.999999, 5), Fmt.fixed(-0.25, 8)] == ["0.00980", "0.00000", "1.00000", "-0.25000000"]
expect [Fmt.fixed(2, 20), Fmt.fixed(-0.0001, 2)] == ["2.00000000000000000000", "0.00"]

## Values past the old scale limit used to print as 0.
expect Fmt.fixed(50000000000000000, 3) == "50,000,000,000,000,000.000"
expect [Fmt.trimmed(2.5, 3), Fmt.trimmed(200, 2), Fmt.trimmed(0.125, 3)] == ["2.5", "200", "0.125"]
expect Fmt.unit(2048, "bytes") == "2.0 KiB"
expect Fmt.compact(0.0031) == "0.0031"
expect Fmt.unit(1500000, "ns") == "1.50 ms"
expect [Fmt.unit(0.0042, "ns"), Fmt.unit(2.5, "ns"), Fmt.unit(42.34, "ns"), Fmt.unit(500, "ns"), Fmt.unit(0, "bytes")] == ["0.0042 ns", "2.5 ns", "42.3 ns", "500 ns", "0 B"]
expect [Fmt.compact(295902485), Fmt.compact(35533.5), Fmt.compact(7838), Fmt.compact(942), Fmt.compact(0.25), Fmt.compact(999999)] == ["296M", "35.5k", "7.84k", "942", "0.25", "1.00M"]
expect Fmt.metric_value(35533574, "ns") == "35.53 ms"
expect Fmt.share(0.9978) == "99.8%"
expect Fmt.clip("abcdef", 4) == "abc…"
expect Fmt.clip("abc", 4) == "abc"
expect Fmt.clip("100 µs", 6) == "100 µs"
expect Fmt.clip("µµµµ", 3) == "µµ…"
expect Fmt.short_name("../host/corpus_q/3a9d") == "corpus_q/3a9d"
expect Fmt.short_name("example/empty") == "example/empty"
expect Fmt.xml("a<b&\"c\"") == "a&lt;b&amp;&quot;c&quot;"
expect Fmt.metric_label("alloc_bytes") == "Requested bytes"
expect Fmt.metric_label("cpu_uninstrumented") == "CPU (uninstrumented)"
expect Fmt.metric_label("instructions-per-byte") == "Instructions per byte"
expect Fmt.pretty_fn("Queue:19#1") == "lambda at Queue:19"
expect Fmt.pretty_fn("Queue.push") == "Queue.push"
expect Fmt.plural(1, "input", "inputs") == "1 input"
expect Fmt.plural(3, "input", "inputs") == "3 inputs"
expect [Fmt.ordinal(1), Fmt.ordinal(2), Fmt.ordinal(3), Fmt.ordinal(11), Fmt.ordinal(22)] == ["1st", "2nd", "3rd", "11th", "22nd"]
