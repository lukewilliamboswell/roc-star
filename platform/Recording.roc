## How a recording is held as bytes, and how its rows are read into the
## caller's record. This module is the platform's own: `Model` shows none of
## it, so the form can change without a suite changing.
##
## A recording is lines of JSON. The first line is the header,
## `{"recording":{"version":1,"records":N or null,"lost":N,"ended":0 or 1,"rows":N,"meta":{"key":"text"}}}`.
## `rows` is the number of lines that follow it.
## Each line after it is one row: an object from the name of each column the
## query selected to its value, a number without a fraction or an exponent
## for INTEGER, a number with one for REAL, a string for TEXT, an array of
## the bytes for BLOB and `null` for NULL.
##
## JSON is used because a fault in the Roc compiler makes a build of a suite
## that reads rows with the roc-cbor package need more memory than a machine
## has. JSON has no bytes and no infinite numbers, which is why a BLOB is an
## array and the host refuses a query that selects an infinite REAL. A
## sequence of CBOR items would carry SQL's types as they are, bytes, exact
## integers and every float, and can replace this form by changing this
## module and the host's writer.
##
## Rows are read with Roc's derived parsers against the small format below,
## which knows the columns of SQL and nothing else, so that a reason can
## name the row, the column, the type its field has and what the column
## holds.
Recording := [].{

	## Where a row is being read: the row's line and a place in it, the
	## number of the row, the column whose value is next, and whether the
	## row's own record has begun.
	State : { bytes : List(U8), at : U64, row : U64, column : Str, in_row : Bool }

	## Why a row does not read: a reason that names its row, or the name of
	## a field the row has no column for.
	Problem : [Refused(Str), Lacks(Str)]

	## The format of a row: each field of the caller's record is read from
	## the column of its name, by the SQL type the column holds.
	Format := [Columns].{

		## Report a column value that does not match the requested field type.
		invalid_value : Format, State -> Problem
		invalid_value = |_, state| wrong(state, "a value the field's type reads")

		## Report a record field whose column name was not selected by the query.
		missing_field : Format, Str -> Problem
		missing_field = |_, name| Lacks(name)

		## Preserve the source field name when matching query columns.
		rename_field : Format, Str -> Str
		rename_field = |_, name| name

		## Read a `TEXT` column into a `Str`.
		parse_str : Format, State -> Try({ value : Str, rest : State }, Problem)
		parse_str = |_, state| match token(state.bytes, state.at) {
			Ok({ kind: Text, start, end }) => match text_of(state.bytes, start, end) {
				Ok(value) => Ok({ value, rest: { ..state, at: end } })
				Err(_) => Err(wrong(state, "Str"))
			}
			_ => Err(wrong(state, "Str"))
		}

		## Read an `INTEGER` column `0` or `1` into a `Bool`.
		parse_bool : Format, State -> Try({ value : Bool, rest : State }, Problem)
		parse_bool = |_, state| {
			read = integer(state, "Bool")?
			if read.value == 0 {
				Ok({ value: Bool.False, rest: read.rest })
			} else if read.value == 1 {
				Ok({ value: Bool.True, rest: read.rest })
			} else {
				Err(wrong(state, "Bool"))
			}
		}

		## Read a `NULL` column value for `Try(a, [Null])` fields.
		parse_null : Format, State -> Try(State, Problem)
		parse_null = |_, state| match token(state.bytes, state.at) {
			Ok({ kind: Null, end, .. }) => Ok({ ..state, at: end })
			_ => Err(wrong(state, "NULL"))
		}

		## Read an `INTEGER` column into a `U8`.
		parse_u8 : Format, State -> Try({ value : U8, rest : State }, Problem)
		parse_u8 = |_, state| {
			read = integer(state, "U8")?
			Ok({ value: I128.to_u8_try(read.value).map_err(|_| wrong(state, "U8"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into an `I8`.
		parse_i8 : Format, State -> Try({ value : I8, rest : State }, Problem)
		parse_i8 = |_, state| {
			read = integer(state, "I8")?
			Ok({ value: I128.to_i8_try(read.value).map_err(|_| wrong(state, "I8"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into a `U16`.
		parse_u16 : Format, State -> Try({ value : U16, rest : State }, Problem)
		parse_u16 = |_, state| {
			read = integer(state, "U16")?
			Ok({ value: I128.to_u16_try(read.value).map_err(|_| wrong(state, "U16"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into an `I16`.
		parse_i16 : Format, State -> Try({ value : I16, rest : State }, Problem)
		parse_i16 = |_, state| {
			read = integer(state, "I16")?
			Ok({ value: I128.to_i16_try(read.value).map_err(|_| wrong(state, "I16"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into a `U32`.
		parse_u32 : Format, State -> Try({ value : U32, rest : State }, Problem)
		parse_u32 = |_, state| {
			read = integer(state, "U32")?
			Ok({ value: I128.to_u32_try(read.value).map_err(|_| wrong(state, "U32"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into an `I32`.
		parse_i32 : Format, State -> Try({ value : I32, rest : State }, Problem)
		parse_i32 = |_, state| {
			read = integer(state, "I32")?
			Ok({ value: I128.to_i32_try(read.value).map_err(|_| wrong(state, "I32"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into a `U64`.
		parse_u64 : Format, State -> Try({ value : U64, rest : State }, Problem)
		parse_u64 = |_, state| {
			read = integer(state, "U64")?
			Ok({ value: I128.to_u64_try(read.value).map_err(|_| wrong(state, "U64"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into an `I64`.
		parse_i64 : Format, State -> Try({ value : I64, rest : State }, Problem)
		parse_i64 = |_, state| {
			read = integer(state, "I64")?
			Ok({ value: I128.to_i64_try(read.value).map_err(|_| wrong(state, "I64"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into a `U128`.
		parse_u128 : Format, State -> Try({ value : U128, rest : State }, Problem)
		parse_u128 = |_, state| {
			read = integer(state, "U128")?
			Ok({ value: I128.to_u128_try(read.value).map_err(|_| wrong(state, "U128"))?, rest: read.rest })
		}

		## Read an `INTEGER` column into an `I128`.
		parse_i128 : Format, State -> Try({ value : I128, rest : State }, Problem)
		parse_i128 = |_, state| integer(state, "I128")

		## Read a `REAL` or exact `INTEGER` column into an `F64`.
		parse_f64 : Format, State -> Try({ value : F64, rest : State }, Problem)
		parse_f64 = |_, state| {
			read = real(state, "F64")?
			Ok({ value: F64.from_str(read.text).map_err(|_| wrong(state, "F64"))?, rest: { ..state, at: read.end } })
		}

		## Read a `REAL` or exact `INTEGER` column into an `F32`.
		parse_f32 : Format, State -> Try({ value : F32, rest : State }, Problem)
		parse_f32 = |_, state| {
			read = real(state, "F32")?
			Ok({ value: F32.from_str(read.text).map_err(|_| wrong(state, "F32"))?, rest: { ..state, at: read.end } })
		}

		## Read a `REAL` or exact `INTEGER` column into a `Dec`.
		parse_dec : Format, State -> Try({ value : Dec, rest : State }, Problem)
		parse_dec = |_, state| match token(state.bytes, state.at) {
			Ok({ kind: Integer, start, end }) | Ok({ kind: Real, start, end }) => {
				text = Str.from_utf8_lossy(state.bytes.sublist({ start, len: end - start }))
				Ok({ value: Dec.from_str(text).map_err(|_| wrong(state, "Dec"))?, rest: { ..state, at: end } })
			}
			_ => Err(wrong(state, "Dec"))
		}

		## A BLOB is the one column a list reads from, and its items are its
		## bytes.
		parse_list_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], Problem)
		parse_list_start = |_, state| {
			found_at = after_spaces(state.bytes, state.at)
			if found_at.byte == '[' {
				Ok(Uncounted({ ..state, at: found_at.at + 1 }))
			} else {
				Err(wrong(state, "List(U8)"))
			}
		}

		## Step to the next byte of a `BLOB` column or finish at `]`.
		parse_list_next : Format, State -> Try([Item(State), Done(State)], Problem)
		parse_list_next = |_, state| {
			found_at = after_spaces(state.bytes, state.at)
			if found_at.byte == ']' {
				Ok(Done({ ..state, at: found_at.at + 1 }))
			} else {
				Ok(Item({ ..state, at: found_at.at }))
			}
		}

		## Advance past `,` or finish at `]` after reading a `BLOB` byte.
		parse_list_after_item : Format, State -> Try([Continue(State), Done(State)], Problem)
		parse_list_after_item = |_, state| {
			found_at = after_spaces(state.bytes, state.at)
			if found_at.byte == ',' {
				Ok(Continue({ ..state, at: found_at.at + 1 }))
			} else if found_at.byte == ']' {
				Ok(Done({ ..state, at: found_at.at + 1 }))
			} else {
				Err(cut(state))
			}
		}

		## A row is an object of its columns. A record inside a row is no
		## column.
		parse_record_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], Problem)
		parse_record_start = |_, state| {
			if state.in_row {
				return Err(unsuited(state, "a record"))
			}
			found_at = after_spaces(state.bytes, state.at)
			if found_at.byte == '{' {
				Ok(Uncounted({ ..state, at: found_at.at + 1, in_row: Bool.True }))
			} else {
				Err(Refused("row ${state.row.to_str()}: found ${value_text(state.bytes, state.at)} where a row was due"))
			}
		}

		## Read the next column name in a row object or finish at `}`.
		parse_record_field : Format, Encoding.FieldName.FieldNames(_shape), State -> Try([Field({ field : Encoding.FieldName(_shape), rest : State }), TryField({ name : Str, rest : State }), TryFieldCaseless({ name : Str, rest : State }), Continue(State), Done(State)], Problem)
		parse_record_field = |_, _, state| {
			found_at = after_spaces(state.bytes, state.at)
			if found_at.byte == '}' {
				return Ok(Done({ ..state, at: found_at.at + 1 }))
			}
			match name_at(state.bytes, found_at.at) {
				Ok({ name, value_at }) => Ok(TryField({ name, rest: { ..state, at: value_at, column: name } }))
				Err(_) => Err(cut({ ..state, column: "" }))
			}
		}

		## Advance past `,` or finish at `}` after reading a row column.
		parse_record_after_field : Format, State -> Try([Continue(State), Done(State)], Problem)
		parse_record_after_field = |_, state| {
			found_at = after_spaces(state.bytes, state.at)
			if found_at.byte == ',' {
				Ok(Continue({ ..state, at: found_at.at + 1 }))
			} else if found_at.byte == '}' {
				Ok(Done({ ..state, at: found_at.at + 1 }))
			} else {
				Err(cut(state))
			}
		}

		## Skip a selected column that the caller's row record does not name.
		skip_record_field : Format, State -> Try(State, Problem)
		skip_record_field = |_, state| match token(state.bytes, state.at) {
			Ok({ end, .. }) => Ok({ ..state, at: end })
			Err(_) => Err(cut(state))
		}

		## Reject tuples; recording columns hold SQL scalars, `List(U8)`, or `Try(a, [Null])`.
		parse_tuple_start : Format, State, U64 -> Try(State, Problem)
		parse_tuple_start = |_, state, _| Err(unsuited(state, "a tuple"))

		## Reject tuple elements; recording columns do not hold tuples.
		parse_tuple_next : Format, State, U64, U64 -> Try(State, Problem)
		parse_tuple_next = |_, state, _, _| Err(unsuited(state, "a tuple"))

		## Reject tuple endings; recording columns do not hold tuples.
		parse_tuple_end : Format, State, U64 -> Try(State, Problem)
		parse_tuple_end = |_, state, _| Err(unsuited(state, "a tuple"))

		## Reject tag unions; recording columns decode in `decode` rather than directly.
		parse_tag_union : Format, _, State -> Try({ value : a, rest : State }, Problem)
		parse_tag_union = |_, _, state| Err(unsuited(state, "a tag union"))

		## Reject dictionaries; recording columns do not hold `Dict` values.
		parse_dict_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], Problem)
		parse_dict_start = |_, state| Err(unsuited(state, "a Dict"))

		## Reject dictionary entries; recording columns do not hold `Dict` values.
		parse_dict_next : Format, State -> Try([Entry(State), Done(State)], Problem)
		parse_dict_next = |_, state| Err(unsuited(state, "a Dict"))

		## Reject dictionary keys; recording columns do not hold `Dict` values.
		parse_dict_after_key : Format, State -> Try(State, Problem)
		parse_dict_after_key = |_, state| Err(unsuited(state, "a Dict"))

		## Reject dictionary entry separators; recording columns do not hold `Dict` values.
		parse_dict_after_entry : Format, State -> Try([Continue(State), Done(State)], Problem)
		parse_dict_after_entry = |_, state| Err(unsuited(state, "a Dict"))

		## Reject duplicate dictionary keys; recording columns do not hold `Dict` values.
		parse_dict_duplicate_key : Format, State -> Try([KeepFirst(State), KeepLast(State)], Problem)
		parse_dict_duplicate_key = |_, state| Err(unsuited(state, "a Dict"))

		## Reject string dictionary keys; recording columns do not hold `Dict` values.
		parse_key_str : Format, State -> Try({ value : Str, rest : State }, Problem)
		parse_key_str = |_, state| Err(unsuited(state, "a Dict"))
	}

	## A type a row reads into.
	a.Readable : where [a.parser_for : Format -> (State -> Try({ value : a, rest : State }, Problem))]

	## What a recording states of itself, and where its rows begin. `rows`
	## is the number of rows that follow.
	Stated : { version : U64, records : Try(U64, [Null]), lost : U64, ended : U64, meta : Dict(Str, Str), rows : U64, rows_at : U64 }

	## Read the header, the first line. Keys it does not know are skipped,
	## so a later header can say more. `NoRowCount` is a header that states
	## everything but the number of its rows, as `TARGET validate` wrote
	## one before it counted them.
	stated : List(U8) -> Try(Stated, [NoHeader, NoRowCount])
	stated = |bytes| {
		end = line_end(bytes, 0)
		text = Str.from_utf8(bytes.sublist({ start: 0, len: end })).map_err(|_| NoHeader)?
		header : Try({ recording : { version : U64, records : Try(U64, [Null]), lost : U64, ended : U64, meta : Dict(Str, Str) } }, [InvalidJson(Str)])
		header = Json.parse(text)
		counted : Try({ recording : { rows : U64 } }, [InvalidJson(Str)])
		counted = Json.parse(text)
		match (header, counted) {
			(Err(_), _) => Err(NoHeader)
			(Ok(_), Err(_)) => Err(NoRowCount)
			(Ok({ recording }), Ok(count)) => Ok({
				version: recording.version,
				records: recording.records,
				lost: recording.lost,
				ended: recording.ended,
				meta: recording.meta,
				rows: count.recording.rows,
				rows_at: if (end < bytes.len()) end + 1 else end,
			})
		}
	}

	## Read every row from `at` to the end of the bytes. A reason names the
	## row, counting from 1, and the column.
	rows : List(U8), U64 -> Try(List(row), Str)
		where [row.Readable]
	rows = |bytes, at| {
		Shape : row
		read_row = Shape.parser_for(Format.Columns)
		var $rows = []
		var $at = at
		var $number = 0.U64
		while $at < bytes.len() {
			end = line_end(bytes, $at)
			line = bytes.sublist({ start: $at, len: end - $at })
			$at = end + 1
			if after_spaces(line, 0).at < line.len() {
				$number = $number + 1
				match token(line, 0) {
					Ok({ kind: Object, end: object_end, .. }) => if after_spaces(line, object_end).at < line.len() {
						return Err("row ${$number.to_str()}: text follows the row on its line, so the file was changed after it was saved")
					}
					Ok(_) => {
						return Err("row ${$number.to_str()}: found ${value_text(line, 0)} where a row was due")
					}
					Err(_) => {
						return Err("row ${$number.to_str()}: not a whole row, so the file was cut or damaged after it was saved")
					}
				}
				selected = columns(line)
				if selected == ["recording"] {
					return Err("row ${$number.to_str()}: a second header, so the file holds more than one recording")
				}
				if $number == 1 {
					match repeated(selected) {
						Ok(name) => {
							return Err("the query selects two columns named ${name}; give one another name with AS")
						}
						Err(_) => {}
					}
				}
				match read_row({ bytes: line, at: 0, row: $number, column: "", in_row: Bool.False }) {
					Ok(read) => {
						$rows = $rows.append(read.value)
					}
					Err(Refused(reason)) => {
						return Err(reason)
					}
					Err(Lacks(name)) => {
						if $number == 1 {
							return Err("the query selects no column named ${name}; it selects ${Str.join_with(selected, ", ")}")
						}
						return Err("row ${$number.to_str()}: no column named ${name}; it has ${Str.join_with(selected, ", ")}")
					}
				}
			}
		}
		Ok($rows)
	}

	## Every row from `at` as it was saved, each on a line beside its number:
	## the columns the query selected, whatever the caller reads them into.
	listing : List(U8), U64 -> List(Str)
	listing = |bytes, at| {
		var $lines = []
		var $at = at
		while $at < bytes.len() {
			end = line_end(bytes, $at)
			line = bytes.sublist({ start: $at, len: end - $at })
			$at = end + 1
			if after_spaces(line, 0).at < line.len() {
				$lines = $lines.append("${($lines.len() + 1).to_str()}: ${cells(line)}")
			}
		}
		$lines
	}
}

quote : U8
quote = 34

backslash : U8
backslash = 92

## Where the line that holds `at` ends: at its line feed, or at the end.
line_end : List(U8), U64 -> U64
line_end = |bytes, at| {
	var $end = at
	while $end < bytes.len() and bytes.get($end) != Ok('\n') {
		$end = $end + 1
	}
	$end
}

## The first byte at or after `at` that is not a space, and its place. At
## the end the byte is 0 and the place is the length.
after_spaces : List(U8), U64 -> { byte : U8, at : U64 }
after_spaces = |bytes, at| {
	var $at = at
	while $at < bytes.len() {
		byte = bytes.get($at) ?? 0
		if byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n' {
			return { byte, at: $at }
		}
		$at = $at + 1
	}
	{ byte: 0, at: $at }
}

## The value at or after `at`: what kind it is, where it starts and where
## it ends. An array or an object is followed to its close and no further.
token : List(U8), U64 -> Try({ kind : [Text, Integer, Real, Null, Array, Object, Other], start : U64, end : U64 }, [Malformed])
token = |bytes, at| {
	first = after_spaces(bytes, at)
	start = first.at
	if first.byte == quote {
		Ok({ kind: Text, start, end: text_end(bytes, start)? })
	} else if first.byte == '-' or (first.byte >= '0' and first.byte <= '9') {
		var $end = start + 1
		var $real = Bool.False
		while $end < bytes.len() {
			byte = bytes.get($end) ?? 0
			if byte == '.' or byte == 'e' or byte == 'E' or byte == '+' or byte == '-' {
				$real = Bool.True
			} else if byte < '0' or byte > '9' {
				break
			}
			$end = $end + 1
		}
		if first.byte == '-' and $end == start + 1 {
			Err(Malformed)
		} else {
			Ok({ kind: if ($real) Real else Integer, start, end: $end })
		}
	} else if first.byte == '[' or first.byte == '{' {
		var $end = start
		var $depth = 0.U64
		while $end < bytes.len() {
			byte = bytes.get($end) ?? 0
			if byte == quote {
				$end = text_end(bytes, $end)?
			} else {
				$end = $end + 1
				if byte == '[' or byte == '{' {
					$depth = $depth + 1
				} else if byte == ']' or byte == '}' {
					$depth = $depth - 1
					if $depth == 0 {
						return Ok({ kind: if (first.byte == '[') Array else Object, start, end: $end })
					}
				}
			}
		}
		Err(Malformed)
	} else if word_at(bytes, start, "null") {
		Ok({ kind: Null, start, end: start + 4 })
	} else if word_at(bytes, start, "true") {
		Ok({ kind: Other, start, end: start + 4 })
	} else if word_at(bytes, start, "false") {
		Ok({ kind: Other, start, end: start + 5 })
	} else {
		Err(Malformed)
	}
}

## Whether the bytes at `at` spell this word.
word_at : List(U8), U64, Str -> Bool
word_at = |bytes, at, word| bytes.sublist({ start: at, len: word.count_utf8_bytes() }) == word.to_utf8()

## Where the string that opens at `at` ends: after its closing quote.
text_end : List(U8), U64 -> Try(U64, [Malformed])
text_end = |bytes, at| {
	var $at = at + 1
	while $at < bytes.len() {
		byte = bytes.get($at) ?? 0
		if byte == quote {
			return Ok($at + 1)
		}
		$at = if (byte == backslash) $at + 2 else $at + 1
	}
	Err(Malformed)
}

## The text of the string from `start` to `end`, its quotes included.
text_of : List(U8), U64, U64 -> Try(Str, [Malformed])
text_of = |bytes, start, end| {
	inner = bytes.sublist({ start: start + 1, len: end - start - 2 })
	if inner.contains(backslash) {
		quoted = Str.from_utf8(bytes.sublist({ start, len: end - start })).map_err(|_| Malformed)?
		unescaped : Try(Str, [InvalidJson(Str)])
		unescaped = Json.parse(quoted)
		unescaped.map_err(|_| Malformed)
	} else {
		Str.from_utf8(inner).map_err(|_| Malformed)
	}
}

## The name at `at` in an object, and where its value starts.
name_at : List(U8), U64 -> Try({ name : Str, value_at : U64 }, [Malformed])
name_at = |bytes, at| match token(bytes, at) {
	Ok({ kind: Text, start, end }) => {
		colon = after_spaces(bytes, end)
		if colon.byte == ':' {
			Ok({ name: text_of(bytes, start, end)?, value_at: colon.at + 1 })
		} else {
			Err(Malformed)
		}
	}
	_ => Err(Malformed)
}

## Each column of a row's line with where its value starts, in order.
entries : List(U8) -> List({ name : Str, value_at : U64 })
entries = |line| {
	var $entries = []
	opening = after_spaces(line, 0)
	if opening.byte != '{' {
		return []
	}
	var $at = opening.at + 1
	while $at < line.len() {
		match name_at(line, $at) {
			Ok(entry) => {
				$entries = $entries.append(entry)
				$at = match token(line, entry.value_at) {
					Ok({ end, .. }) => after_spaces(line, end).at + 1
					Err(_) => line.len()
				}
			}
			Err(_) => {
				$at = line.len()
			}
		}
	}
	$entries
}

## The names of the columns of a row's line.
columns : List(U8) -> List(Str)
columns = |line| entries(line).map(|entry| entry.name)

## A name that is in a list twice.
repeated : List(Str) -> Try(Str, [None])
repeated = |names| {
	var $seen = []
	for name in names {
		if $seen.contains(name) {
			return Ok(name)
		}
		$seen = $seen.append(name)
	}
	Err(None)
}

## A row's line as `column: value, ...`.
cells : List(U8) -> Str
cells = |line| match token(line, 0) {
	Ok({ kind: Object, .. }) => Str.join_with(entries(line).map(|entry| "${entry.name}: ${value_text(line, entry.value_at)}"), ", ")
	Ok(_) => value_text(line, 0)
	Err(_) => "not a whole row"
}

## A column's value as SQL names it: `INTEGER 7`, `TEXT "seven"`, `NULL`.
value_text : List(U8), U64 -> Str
value_text = |bytes, at| match token(bytes, at) {
	Ok({ kind: Integer, start, end }) => "INTEGER ${Str.from_utf8_lossy(bytes.sublist({ start, len: end - start }))}"
	Ok({ kind: Real, start, end }) => "REAL ${Str.from_utf8_lossy(bytes.sublist({ start, len: end - start }))}"
	Ok({ kind: Text, start, end }) => match text_of(bytes, start, end) {
		Ok(text) => "TEXT ${quoted(text_start(text.to_utf8(), 60))}"
		Err(_) => "a text that is not whole"
	}
	Ok({ kind: Null, .. }) => "NULL"
	Ok({ kind: Array, start, end }) => match blob(bytes.sublist({ start, len: end - start })) {
		Ok(held) => if (held.len() <= 32) "BLOB x'${hex(held)}'" else "BLOB x'${hex(held.take_first(32))}...' of ${held.len().to_str()} bytes"
		Err(_) => "a value no column holds"
	}
	Ok(_) => "a value no column holds"
	Err(_) => "a value that is not whole"
}

## The bytes an array holds, when every item is one.
blob : List(U8) -> Try(List(U8), [NotBytes])
blob = |array| {
	var $held = []
	var $at = 1.U64
	while $at < array.len() {
		place = after_spaces(array, $at)
		if place.byte == ']' {
			return Ok($held)
		}
		match token(array, place.at) {
			Ok({ kind: Integer, start, end }) => {
				item = I128.from_str(Str.from_utf8_lossy(array.sublist({ start, len: end - start }))).map_err(|_| NotBytes)?
				$held = $held.append(I128.to_u8_try(item).map_err(|_| NotBytes)?)
				after = after_spaces(array, end)
				$at = if (after.byte == ',') after.at + 1 else after.at
			}
			_ => {
				return Err(NotBytes)
			}
		}
	}
	Err(NotBytes)
}

## Where a reason points: the row, and the column once one is being read.
place_of : Recording.State -> Str
place_of = |state| if (state.column.is_empty()) "row ${state.row.to_str()}" else "row ${state.row.to_str()}, column ${state.column}"

## The reason a column's value does not read into its field.
wrong : Recording.State, Str -> Recording.Problem
wrong = |state, expected| {
	held = value_text(state.bytes, state.at)
	if held == "NULL" {
		Refused("${place_of(state)}: expected ${expected}, found NULL; a column that can be NULL has the type Try(${expected}, [Null])")
	} else {
		Refused("${place_of(state)}: expected ${expected}, found ${held}")
	}
}

## The reason a field's type reads no column at all.
unsuited : Recording.State, Str -> Recording.Problem
unsuited = |state, kind| Refused("${place_of(state)}: the field's type is ${kind}, and a column holds a number, text, bytes or NULL; read the column as Str or List(U8) and decode it")

## The reason a row stops where more of it was due.
cut : Recording.State -> Recording.Problem
cut = |state| Refused("${place_of(state)}: not a whole value, so the file was cut or damaged after it was saved")

## An INTEGER, for a field of an integer type.
integer : Recording.State, Str -> Try({ value : I128, rest : Recording.State }, Recording.Problem)
integer = |state, expected| match token(state.bytes, state.at) {
	Ok({ kind: Integer, start, end }) => {
		text = Str.from_utf8_lossy(state.bytes.sublist({ start, len: end - start }))
		Ok({ value: I128.from_str(text).map_err(|_| wrong(state, expected))?, rest: { ..state, at: end } })
	}
	_ => Err(wrong(state, expected))
}

## The text of a REAL, or of an INTEGER that a float holds exactly, for a
## field of a float type, and where it ends.
real : Recording.State, Str -> Try({ text : Str, end : U64 }, Recording.Problem)
real = |state, expected| match token(state.bytes, state.at) {
	Ok({ kind: Real, start, end }) => Ok({ text: Str.from_utf8_lossy(state.bytes.sublist({ start, len: end - start })), end })
	Ok({ kind: Integer, start, end }) => {
		text = Str.from_utf8_lossy(state.bytes.sublist({ start, len: end - start }))
		whole = I128.from_str(text).map_err(|_| wrong(state, expected))?
		if whole >= -9_007_199_254_740_992 and whole <= 9_007_199_254_740_992 {
			Ok({ text, end })
		} else {
			Err(wrong(state, expected))
		}
	}
	_ => Err(wrong(state, expected))
}

## A text in quotes on one line, whatever it holds.
quoted : Str -> Str
quoted = |text| {
	var $out = [quote]
	for byte in text.to_utf8() {
		if byte == quote or byte == backslash {
			$out = $out.append(backslash).append(byte)
		} else if byte == '\n' {
			$out = $out.append(backslash).append('n')
		} else if byte == '\r' {
			$out = $out.append(backslash).append('r')
		} else if byte == '\t' {
			$out = $out.append(backslash).append('t')
		} else if byte < 32 {
			$out = $out.concat("\\u(${hex([byte])})".to_utf8())
		} else {
			$out = $out.append(byte)
		}
	}
	Str.from_utf8_lossy($out.append(quote))
}

## Bytes as lowercase hexadecimal digits, two for each.
hex : List(U8) -> Str
hex = |bytes| {
	digits = "0123456789abcdef".to_utf8()
	var $out = List.with_capacity(bytes.len() * 2)
	for byte in bytes {
		$out = $out.append(digits.get((byte // 16).to_u64()) ?? '?').append(digits.get((byte % 16).to_u64()) ?? '?')
	}
	Str.from_utf8_lossy($out)
}

## The start of a text, for a message that quotes it: at most `limit` bytes,
## cut back to an ASCII character so that none is split.
text_start : List(U8), U64 -> Str
text_start = |text, limit| {
	if text.len() <= limit {
		return Str.from_utf8_lossy(text)
	}
	var $kept = text.take_first(limit)
	while ($kept.last() ?? 0) >= 128 {
		$kept = $kept.drop_last(1)
	}
	"${Str.from_utf8_lossy($kept)}..."
}

expect hex([]) == ""
expect hex([0, 9, 10, 255]) == "00090aff"

# A message quotes the start of a long text and never splits a character.
expect text_start("short".to_utf8(), 160) == "short"
expect text_start(Str.repeat("a", 159).concat("\u(e9)tail").to_utf8(), 160) == Str.repeat("a", 159).concat("...")
expect text_start(Str.repeat("a", 158).concat("\u(e9)tail").to_utf8(), 160) == Str.repeat("a", 158).concat("...")

told : Str -> Str
told = |text| value_text(text.to_utf8(), 0)

# Each kind of value, as a reason names it.
expect told("7") == "INTEGER 7"
expect told(" -25,") == "INTEGER -25"
expect told("1.5") == "REAL 1.5"
expect told("2.0") == "REAL 2.0"
expect told("1e+16") == "REAL 1e+16"
expect told("null") == "NULL"
expect told("\"seven\"") == "TEXT \"seven\""
expect told("\"a \\\"quoted\\\" caf\\u00e9\"") == "TEXT \"a \\\"quoted\\\" caf\u(e9)\""
expect told("\"two\\nlines\\tand a \\u0001 and a \\\\\"") == "TEXT \"two\\nlines\\tand a \\u(01) and a \\\\\""
expect told("[]") == "BLOB x''"
expect told("[0, 255,16]") == "BLOB x'00ff10'"
expect told("[0,256]") == "a value no column holds"
expect told("[\"a\"]") == "a value no column holds"
expect told("{\"a\":1}") == "a value no column holds"
expect told("true") == "a value no column holds"
expect told("\"cut") == "a value that is not whole"
expect told("[1,2") == "a value that is not whole"
expect told("-") == "a value that is not whole"
expect told("") == "a value that is not whole"

# A value ends where it ends, whatever it holds.
expect token("{\"a\":[1,{\"b\":\"]}\"}],\"c\":null} x".to_utf8(), 0) == Ok({ kind: Object, start: 0, end: 29 })
expect token("  \"a\\\"b\" ".to_utf8(), 0) == Ok({ kind: Text, start: 2, end: 8 })
expect token("nul".to_utf8(), 0) == Err(Malformed)
expect columns("{\"seq\":1,\"op\":\"a,b\",\"data\":[1,2],\"none\":null}".to_utf8()) == ["seq", "op", "data", "none"]
expect cells("{\"seq\": 1, \"op\": \"up\"}".to_utf8()) == "seq: INTEGER 1, op: TEXT \"up\""
expect repeated(["a", "b", "a"]) == Ok("a")
expect repeated(["a", "b"]) == Err(None)
