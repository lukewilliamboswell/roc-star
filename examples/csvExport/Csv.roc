## One row of a CSV file, written and read back.
Csv := [].{

	## Write a row. A field that holds a comma, a quote or a line break is
	## wrapped in quotes, and the quotes inside it are doubled.
	encode : List(Str) -> Str
	encode = |fields| Str.join_with(fields.map(encode_field), ",")

	## Read a row written by any CSV program. Between quotes, a comma or a line
	## break is part of the field, and two quotes stand for one.
	parse : Str -> Try(List(Str), [UnclosedQuote])
	parse = |text| {
		var $fields = []
		var $field = []
		var $quoted = Bool.False
		bytes = text.to_utf8()
		var $i = 0
		while $i < bytes.len() {
			byte = bytes.get($i) ?? 0
			next = bytes.get($i + 1)
			if $quoted and byte == '"' and next == Ok('"') {
				$field = $field.append('"')
				$i = $i + 1
			} else if byte == '"' {
				$quoted = !$quoted
			} else if byte == ',' and !$quoted {
				$fields = $fields.append(Str.from_utf8_lossy($field))
				$field = []
			} else {
				$field = $field.append(byte)
			}
			$i = $i + 1
		}
		if ($quoted) Err(UnclosedQuote) else Ok($fields.append(Str.from_utf8_lossy($field)))
	}
}

encode_field : Str -> Str
encode_field = |field| if needs_quotes(field) {
	"\"${Str.join_with(field.split_on("\""), "\"\"")}\""
} else {
	field
}

needs_quotes : Str -> Bool
needs_quotes = |field| [",", "\"", "\n", "\r"].any(|special| field.contains(special))

expect Csv.encode(["Ada", "Lovelace, Ada"]) == "Ada,\"Lovelace, Ada\""
expect Csv.parse("Ada,\"Lovelace, Ada\"") == Ok(["Ada", "Lovelace, Ada"])
