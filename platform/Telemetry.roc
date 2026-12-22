## Structured records sent from suite verification workers to the native host.
Telemetry := [].{
	emit! : U32, List(U8) => {}

	diagnostic_mode! : () => Bool

	row! : U32, List((Str, Str)) => {}
	row! = |tag, columns| emit!(tag, object(columns).to_utf8())

	## Name the check that is about to crash, without the values it failed on.
	## `minimize` uses the name to tell whether a smaller input fails for the
	## same reason. Call it right before the `crash`.
	failed_check! : Str => {}
	failed_check! = |name| emit!(64, name.to_utf8())

	object : List((Str, Str)) -> Str
	object = |fields| {
		body = Str.join_with(fields.map(|(key, value)| "${string(key)}:${value}"), ",")
		"{${body}}"
	}

	## A crash from here on belongs to a compiled function that is run on the
	## counterexample to a proof. It becomes a note with this code, whose
	## message is `before` and what the crash said. The finding stands.
	replay! : { code : Str, before : Str } => {}
	replay! = |{ code, before }| row!(65, [("code", string(code)), ("before", string(before))])

	## The compiled function returned.
	replay_done! : () => {}
	replay_done! = || emit!(65, [])

	array : List(Str) -> Str
	array = |items| "[${Str.join_with(items, ",")}]"

	boolean : Bool -> Str
	boolean = |value| if (value) "true" else "false"

	## SQLite's INTEGER is signed. Preserve full unsigned ranges as exact decimal
	## strings when SQLite cannot represent them as integers.
	unsigned : U64 -> Str
	unsigned = |value| if (value > 9_223_372_036_854_775_807) string(value.to_str()) else value.to_str()

	string : Str -> Str
	string = |value| {
		var $encoded = List.with_capacity(value.count_utf8_bytes() + 2).append('"')
		for byte in value.to_utf8() {
			$encoded = if byte == '"' or byte == '\\' {
				$encoded.append('\\').append(byte)
			} else if byte < 32 {
				$encoded.concat(['\\', 'u', '0', '0', hex(byte // 16), hex(byte % 16)])
			} else {
				$encoded.append(byte)
			}
		}
		match Str.from_utf8($encoded.append('"')) {
			Ok(escaped) => escaped
			Err(_) => crash "Telemetry.string: escaped UTF-8 was invalid"
		}
	}
}

hex : U8 -> U8
hex = |digit| if (digit < 10) digit + '0' else digit - 10 + 'a'

## JSON string escaping encodes quotes, backslashes, and control bytes while preserving UTF-8.
expect Telemetry.string("a\n\"\\é") == "\"a\\u000a\\\"\\\\é\""
