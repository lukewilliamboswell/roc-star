import Scan

## Report slices use named rows. Preserve SQLite integer text exactly so a
## 64-bit counterexample never transits a floating point number.
Decode := [].{
	Row : List((Str, Str))
	Slice : List((Str, List(Decode.Row)))
	Sql : Decode.SqlResult(Str)
	SqlCell : [Null, Value(Str)]
	SqlResult(a) : { columns : List(Str), rows : List(List(a)), elapsed_ms : U64, truncated : Bool }
	RelatedLink : {
		link_id : Str,
		link_kind : Str,
		direction : Str,
		note : Str,
		peer_target_id : U64,
		peer_name : Str,
		peer_kind : Str,
		peer_status : Str,
		peer_trust_level : Str,
		peer_mutation_score_pct : Try(F64, [Missing]),
	}

	text : Decode.Row, Str -> Str
	text = |row, key| row.find_first(|(k, _)| k == key).map_ok(|(_, value)| value) ?? ""

	number : Decode.Row, Str -> Try(F64, [Missing])
	number = |row, key| F64.from_str(Decode.text(row, key)).map_err(|_| Missing)

	uint : Decode.Row, Str -> U64
	uint = |row, key| U64.from_str(Decode.text(row, key)) ?? 0

	uint_opt : Decode.Row, Str -> Try(U64, [Missing])
	uint_opt = |row, key| U64.from_str(Decode.text(row, key)).map_err(|_| Missing)

	rows : Decode.Slice, Str -> List(Decode.Row)
	rows = |data, key| data.find_first(|(k, _)| k == key).map_ok(|(_, list)| list) ?? []

	## Sections this page needs that the server did not send. The server sends
	## every section, empty when the recording has no such data, so an absent
	## one is a fault to show and never the same as "none".
	missing : Decode.Slice, List(Str) -> List(Str)
	missing = |data, keys| keys.keep_if(|key| data.find_first(|(k, _)| k == key).is_err())

	expect Decode.missing([("target", []), ("claims", [])], ["target", "claims", "commands"]) == ["commands"]

	## A column written only by newer versions of roc-star.
	recorded : Decode.Row, Str -> Str
	recorded = |row, key| {
		value = Decode.text(row, key)
		if value.is_empty() {
			"Not recorded"
		} else {
			value
		}
	}

	first : Decode.Slice, Str -> Decode.Row
	first = |data, key| Decode.rows(data, key).first() ?? []

	assurance_for : Decode.Slice, Str -> Decode.Row
	assurance_for = |data, target_id| {
		entries = Decode.rows(data, "assurance")
		if target_id.is_empty() {
			entries.first() ?? []
		} else {
			entries.find_first(|r| Decode.text(r, "target_id") == target_id) ?? []
		}
	}

	related_links : Decode.Slice -> List(Decode.RelatedLink)
	related_links = |data| Decode.rows(data, "related_links").map(
		|row| {
			link_id: Decode.text(row, "link_id"),
			link_kind: Decode.text(row, "link_kind"),
			direction: Decode.text(row, "direction"),
			note: Decode.text(row, "note"),
			peer_target_id: Decode.uint(row, "peer_target_id"),
			peer_name: Decode.text(row, "peer_name"),
			peer_kind: Decode.text(row, "peer_kind"),
			peer_status: Decode.text(row, "peer_status"),
			peer_trust_level: Decode.text(row, "peer_trust_level"),
			peer_mutation_score_pct: Decode.number(row, "peer_mutation_score_pct"),
		},
	)

	## The links of one check. The answer for the whole run, which mutants use,
	## has every link once and leaves the other end to be looked up.
	links_of : Decode.Slice, Decode.Row -> List(Decode.RelatedLink)
	links_of = |data, row| {
		if Decode.missing(data, ["related_links"]).is_empty() {
			return Decode.related_links(data)
		}
		id = Decode.text(row, "target_id")
		Decode.rows(data, "evidence_links").keep_if(|l| [Decode.text(l, "from_target_id"), Decode.text(l, "to_target_id")].contains(id)).map(
			|l| {
				outgoing = Decode.text(l, "from_target_id") == id
				peer_id = Decode.text(
					l,
					if outgoing {
						"to_target_id"
					} else {
						"from_target_id"
					},
				)
				peer = Decode.rows(data, "targets").find_first(|t| Decode.text(t, "target_id") == peer_id) ?? []
				{
					link_id: Decode.text(l, "link_id"),
					link_kind: Decode.text(l, "link_kind"),
					direction: if outgoing {
						"outgoing"
					} else {
						"incoming"
					},
					note: Decode.text(l, "note"),
					peer_target_id: Decode.uint(peer, "target_id"),
					peer_name: Decode.text(peer, "name"),
					peer_kind: Decode.text(peer, "kind"),
					peer_status: Decode.text(peer, "status"),
					peer_trust_level: Decode.text(peer, "trust_level"),
					peer_mutation_score_pct: Err(Missing),
				}
			},
		)
	}

	expect {
		data = [("targets", [[("target_id", "4"), ("name", "lock"), ("kind", "model_explore")]]), ("evidence_links", [[("link_id", "1"), ("from_target_id", "8"), ("to_target_id", "4"), ("link_kind", "mutants_to_spec")], [("link_id", "2"), ("from_target_id", "3"), ("to_target_id", "4")]])]
		Decode.links_of(data, [("target_id", "8")]).map(|l| (l.direction, l.peer_name)) == [("outgoing", "lock")]
	}

	describe : Scan.Problem -> Str
	describe = |Bad(at, why)| "Invalid response at byte ${at.to_str()}. ${why}."

	read_value : List(U8), U64 -> Try({ value : Str, at : U64 }, Scan.Problem)
	read_value = |src, pos| {
		start = Scan.ws(src, pos)
		if Scan.peek(src, start) == '"' {
			Scan.str(src, start)
		} else {
			end = Scan.skip(src, start)?
			value = Str.from_utf8_lossy(src.sublist({ start, len: end - start }))
			Ok({ at: end, value: if (value == "null") "" else value })
		}
	}

	read_row : List(U8), U64 -> Try({ value : Decode.Row, at : U64 }, Scan.Problem)
	read_row = |src, at| Scan.object(
		src,
		at,
		[],
		|fields, name, b, i| {
			v = Decode.read_value(b, i)?
			Ok({ value: fields.append((name, v.value)), at: v.at })
		},
	)

	slice : Str -> Try(Decode.Slice, Str)
	slice = |body| Scan.object(
		body.to_utf8(),
		0,
		[],
		|sections, name, src, at| {
			rs = Scan.array(
				src,
				at,
				[],
				|list, b, i| {
					r = Decode.read_row(b, i)?
					Ok({ value: list.append(r.value), at: r.at })
				},
			)?
			Ok({ value: sections.append((name, rs.value)), at: rs.at })
		},
	).map_ok(|decoded| decoded.value).map_err(Decode.describe)

	values : List(U8), U64 -> Try({ value : List(Str), at : U64 }, Scan.Problem)
	values = |src, at| Scan.array(
		src,
		at,
		[],
		|xs, b, i| {
			v = Decode.read_value(b, i)?
			Ok({ value: xs.append(v.value), at: v.at })
		},
	)

	list_text : Str -> List(Str)
	list_text = |json| (Decode.values(json.to_utf8(), 0).map_ok(|r| r.value)) ?? []

	object_text : Str -> Decode.Row
	object_text = |json| (Decode.read_row(json.to_utf8(), 0).map_ok(|r| r.value)) ?? []

	sql : Str -> Try(Decode.Sql, Str)
	sql = |body| Decode.sql_with(body, |value, _| value)

	## Only the query editor needs to distinguish a null from an empty string.
	## Named report rows retain their usual empty-field convention.
	sql_cells : Str -> Try(Decode.SqlResult(Decode.SqlCell), Str)
	sql_cells = |body| Decode.sql_with(
		body,
		|value, is_null| if is_null {
			Null
		} else {
			Value(value)
		},
	)

	sql_with : Str, (Str, Bool -> a) -> Try(Decode.SqlResult(a), Str)
	sql_with = |body, cell| {
		blank = { columns: [], rows: [], elapsed_ms: 0, truncated: False }
		read_field = |result, name, src, at| match name {
			"columns" => Decode.values(src, at).map_ok(|v| { value: { ..result, columns: v.value }, at: v.at })
			"rows" => Scan.array(
				src,
				at,
				[],
				|list, b, i| {
					row_ = Scan.array(
						b,
						i,
						[],
						|cells, bytes, j| {
							v = Decode.read_value(bytes, j)?
							is_null = Scan.peek(bytes, Scan.ws(bytes, j)) == 'n'
							Ok({ value: cells.append(cell(v.value, is_null)), at: v.at })
						},
					)?
					Ok({ value: list.append(row_.value), at: row_.at })
				},
			).map_ok(|v| { value: { ..result, rows: v.value }, at: v.at })
			"elapsed_ms" => Scan.uint(src, at).map_ok(|v| { value: { ..result, elapsed_ms: v.value }, at: v.at })
			"truncated" => Scan.bool(src, at).map_ok(|v| { value: { ..result, truncated: v.value }, at: v.at })
			_ => Scan.skip(src, at).map_ok(|end| { value: result, at: end })
		}
		decoded = Scan.object(body.to_utf8(), 0, blank, read_field).map_err(Decode.describe)?
		data = decoded.value
		if data.columns.is_empty() or data.rows.any(|row| row.len() != data.columns.len()) {
			Err("The SQL response has missing or mismatched columns.")
		} else {
			Ok(data)
		}
	}

	error_message : Str -> Str
	error_message = |body|
		(
			Scan.object(
				body.to_utf8(),
				0,
				"",
				|message, name, src, at|
					if name == "error" {
						Scan.str(src, at)
					} else {
						Scan.skip(src, at).map_ok(|end| { value: message, at: end })
					},
			).map_ok(|result| result.value)
		) ?? ""

	expect Decode.slice("{\"t\":[{\"value\":\"18446744073709551615\",\"empty\":null}]}") == Ok([("t", [[("value", "18446744073709551615"), ("empty", "")]])])
	expect Decode.sql("{\"columns\":[\"x\"],\"rows\":[[0]],\"elapsed_ms\":1,\"truncated\":true}") == Ok({ columns: ["x"], rows: [["0"]], elapsed_ms: 1, truncated: True })

	## Keep database nulls separate from empty strings and literal text.
	expect Decode.sql_cells("{\"columns\":[\"x\"],\"rows\":[[null],[\"\"],[\"NULL\"],[9223372036854775807]]}").map_ok(|d| d.rows) == Ok([[Null], [Value("")], [Value("NULL")], [Value("9223372036854775807")]])

	## A missing column must never shift the values under the wrong headings.
	expect Decode.sql_cells("{\"columns\":[\"x\",\"y\"],\"rows\":[[0]]}").is_err()

	## Decodes assurance rows and bidirectional related links with optional mutation scores.
	expect {
		parsed = Decode.slice("{\"assurance\":[{\"target_id\":2,\"evidence_summary\":\"Exhausted (10 states)\"}],\"related_links\":[{\"link_id\":7,\"link_kind\":\"mutants_to_spec\",\"direction\":\"incoming\",\"note\":\"mutants\",\"peer_target_id\":6,\"peer_name\":\"SpecMutants\",\"peer_kind\":\"model_mutants\",\"peer_status\":\"verified\",\"peer_trust_level\":\"full\",\"peer_mutation_score_pct\":100.0}]}") ?? []
		row = Decode.assurance_for(parsed, "2")
		links = Decode.related_links(parsed)
		first_link = links.first()
		Decode.text(row, "evidence_summary") == "Exhausted (10 states)"
			and match first_link {
				Ok(lnk) => lnk.link_kind == "mutants_to_spec" and lnk.peer_target_id == 6 and lnk.peer_mutation_score_pct == Ok(100.0)
				Err(_) => False
			}
	}
}
