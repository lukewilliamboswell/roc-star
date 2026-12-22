## Structural encoding of symbolic records, tags, tuples and fixed-length lists.
## The compiler traverses every field, independent of the model's same callback.
import Term
import Engine

SymbolicShape := [].{
	Token :: [Word(Term), Bit(Term), Field(Str), Record(U64), Tuple(U64), Items(U64), Tag(Str, U64)]

	FieldSort : [Word(U8), Bit]

	FieldInfo : {
		path : Str,
		id : U64,
		leaf_slot : U64,
		token_index : U64,
		sort : FieldSort,
		lo : U64,
		hi : U64,
	}

	Schema : {
		tokens : List(Token),
		fields : Dict(Str, FieldInfo),
		paths : List(Str),
		leaf_count : U64,
	}

	ParseError : [ShapeMismatch(Str)]

	State := { tokens : List(Token), pos : U64 }

	word : Term -> Token
	word = |term| Token.(Word(term))

	bit : Term -> Token
	bit = |term| Token.(Bit(term))

	token_desc : [Word(Term), Bit(Term), Field(Str), Record(U64), Tuple(U64), Items(U64), Tag(Str, U64)] -> Str
	token_desc = |tok| match tok {
		Word(_) => "Word"
		Bit(_) => "Bit"
		Field(name) => "Field(${name})"
		Record(n) => "Record(${n.to_str()})"
		Tuple(n) => "Tuple(${n.to_str()})"
		Items(n) => "Items(${n.to_str()})"
		Tag(name, n) => "Tag(${name}, ${n.to_str()})"
	}

	take_word : State -> Try({ value : Term, rest : State }, ParseError)
	take_word = |State.(st)| match st.tokens.get(st.pos) {
		Ok(Token.(Word(t))) => Ok({ value: t, rest: State.({ ..st, pos: st.pos + 1 }) })
		Ok(Token.(other)) => Err(ShapeMismatch("expected Word at token ${st.pos.to_str()}, got ${token_desc(other)}"))
		Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Word)"))
	}

	take_bit : State -> Try({ value : Term, rest : State }, ParseError)
	take_bit = |State.(st)| match st.tokens.get(st.pos) {
		Ok(Token.(Bit(t))) => Ok({ value: t, rest: State.({ ..st, pos: st.pos + 1 }) })
		Ok(Token.(other)) => Err(ShapeMismatch("expected Bit at token ${st.pos.to_str()}, got ${token_desc(other)}"))
		Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Bit)"))
	}

	## Decode a symbolic token stream using the target type's derived `parser_for`,
	## rejecting any trailing unconsumed tokens.
	decode_tokens : List(Token) -> Try(a, ParseError)
		where [a.parser_for : Format -> (State -> Try({ value : a, rest : State }, ParseError))]
	decode_tokens = |tokens| {
		Shape : a
		parse = Shape.parser_for(Format.Default)
		read = parse(State.({ tokens, pos: 0 }))?
		State.(rest) = read.rest
		if rest.pos != tokens.len() {
			Err(ShapeMismatch("trailing tokens"))
		} else {
			Ok(read.value)
		}
	}

	skip_value : State -> Try(State, ParseError)
	skip_value = |State.(st)| match st.tokens.get(st.pos) {
		Ok(Token.(Word(_))) | Ok(Token.(Bit(_))) => Ok(State.({ ..st, pos: st.pos + 1 }))
		Ok(Token.(Record(n))) => {
			var $cur = State.({ ..st, pos: st.pos + 1 })
			var $i = 0.U64
			while $i < n {
				State.(c) = $cur
				match c.tokens.get(c.pos) {
					Ok(Token.(Field(_))) => {
						$cur = skip_value(State.({ ..c, pos: c.pos + 1 }))?
					}
					_ => return Err(ShapeMismatch("malformed token stream while skipping field"))
				}
				$i = $i + 1
			}
			Ok($cur)
		}
		Ok(Token.(Tuple(n))) | Ok(Token.(Items(n))) | Ok(Token.(Tag(_, n))) => {
			var $cur = State.({ ..st, pos: st.pos + 1 })
			var $i = 0.U64
			while $i < n {
				$cur = skip_value($cur)?
				$i = $i + 1
			}
			Ok($cur)
		}
		Ok(Token.(Field(_))) | Err(_) =>
			Err(ShapeMismatch("malformed token stream while skipping field"))
	}

	Format := [Default].{

		## Report a value that does not match the requested symbolic shape.
		invalid_value : Format, State -> ParseError
		invalid_value = |_, State.(st)| ShapeMismatch("invalid value at token ${st.pos.to_str()}")

		## Reject a symbolic record that omits a required field.
		missing_field : Format, Str -> ParseError
		missing_field = |_, name| ShapeMismatch("missing field '${name}'")

		## Preserve the source field name when encoding a symbolic record.
		rename_field : Format, Str -> Str
		rename_field = |_, name| name

		## Encode an empty record marker into the symbolic token stream.
		encode_null : List(Token) -> Try(List(Token), [])
		encode_null = |state| Ok(state.append(Token.(Record(0))))

		## Read the empty record marker from the symbolic token stream.
		parse_null : Format, State -> Try({ value : {}, rest : State }, ParseError)
		parse_null = |_, State.(st)| match st.tokens.get(st.pos) {
			Ok(Token.(Record(0))) => Ok({ value: {}, rest: State.({ ..st, pos: st.pos + 1 }) })
			Ok(Token.(other)) => Err(ShapeMismatch("expected Record(0) at token ${st.pos.to_str()}, got ${token_desc(other)}"))
			Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Record(0))"))
		}

		## Encode a fixed-length list and its elements into the symbolic token stream.
		encode_list : List(Token), U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_list = |state, count, items| items(state.append(Token.(Items(count))), |current, write| write(current))

		## Read a counted list header from the symbolic token stream.
		parse_list_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], ParseError)
		parse_list_start = |_, State.(st)| match st.tokens.get(st.pos) {
			Ok(Token.(Items(len))) => Ok(Counted({ len, rest: State.({ ..st, pos: st.pos + 1 }) }))
			Ok(Token.(other)) => Err(ShapeMismatch("expected Items at token ${st.pos.to_str()}, got ${token_desc(other)}"))
			Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Items)"))
		}

		## Reject uncounted lists; symbolic lists always declare their length.
		parse_list_next : Format, State -> Try([Item(State), Done(State)], ParseError)
		parse_list_next = |_, _| Err(ShapeMismatch("uncounted lists are not supported"))

		## Reject delimiter-driven list parsing; the item count determines completion.
		parse_list_after_item : Format, State -> Try([Continue(State), Done(State)], ParseError)
		parse_list_after_item = |_, _| Err(ShapeMismatch("uncounted lists are not supported"))

		## Encode a tuple and its elements into the symbolic token stream.
		encode_tuple : List(Token), U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_tuple = |state, count, items| items(state.append(Token.(Tuple(count))), |current, write| write(current))

		## Read a tuple header and verify its arity matches the target shape.
		parse_tuple_start : Format, State, U64 -> Try(State, ParseError)
		parse_tuple_start = |_, State.(st), count| match st.tokens.get(st.pos) {
			Ok(Token.(Tuple(n))) if n == count => Ok(State.({ ..st, pos: st.pos + 1 }))
			Ok(Token.(Tuple(n))) => Err(ShapeMismatch("tuple arity mismatch at token ${st.pos.to_str()}: expected ${count.to_str()}, got ${n.to_str()}"))
			Ok(Token.(other)) => Err(ShapeMismatch("expected Tuple at token ${st.pos.to_str()}, got ${token_desc(other)}"))
			Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Tuple)"))
		}

		## Pass the cursor to the next tuple element.
		parse_tuple_next : Format, State, U64, U64 -> Try(State, ParseError)
		parse_tuple_next = |_, state, _, _| Ok(state)

		## Return the cursor after the declared tuple elements.
		parse_tuple_end : Format, State, U64 -> Try(State, ParseError)
		parse_tuple_end = |_, state, _| Ok(state)

		## Encode a record and its named fields into the symbolic token stream.
		encode_record : List(Token), U64, (List(Token), (List(Token), Str, (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_record = |state, count, fields| fields(state.append(Token.(Record(count))), |current, name, write| write(current.append(Token.(Field(name)))))

		## Read a counted record header from the symbolic token stream.
		parse_record_start : Format, State -> Try([Counted({ len : U64, rest : State }), Uncounted(State)], ParseError)
		parse_record_start = |_, State.(st)| match st.tokens.get(st.pos) {
			Ok(Token.(Record(len))) => Ok(Counted({ len, rest: State.({ ..st, pos: st.pos + 1 }) }))
			Ok(Token.(other)) => Err(ShapeMismatch("expected Record at token ${st.pos.to_str()}, got ${token_desc(other)}"))
			Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Record)"))
		}

		## Read a record field name marker from the symbolic token stream.
		parse_record_field : Format, Encoding.FieldName.FieldNames(_shape), State -> Try([Field({ field : Encoding.FieldName(_shape), rest : State }), TryField({ name : Str, rest : State }), TryFieldCaseless({ name : Str, rest : State }), Continue(State), Done(State)], ParseError)
		parse_record_field = |_, _, State.(st)| match st.tokens.get(st.pos) {
			Ok(Token.(Field(name))) => Ok(TryField({ name, rest: State.({ ..st, pos: st.pos + 1 }) }))
			Ok(Token.(other)) => Err(ShapeMismatch("expected Field at token ${st.pos.to_str()}, got ${token_desc(other)}"))
			Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Field)"))
		}

		## Reject delimiter-driven records; the field count determines completion.
		parse_record_after_field : Format, State -> Try([Continue(State), Done(State)], ParseError)
		parse_record_after_field = |_, _| Err(ShapeMismatch("uncounted records are not supported"))

		## Skip an unknown record field's entire token subtree recursively.
		skip_record_field : Format, State -> Try(State, ParseError)
		skip_record_field = |_, state| skip_value(state)

		## Encode a tag union constructor and its payloads into the symbolic token stream.
		encode_tag : List(Token), Str, U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_tag = |state, name, count, payloads| payloads(state.append(Token.(Tag(name, count))), |current, write| write(current))

		## Match a tag constructor and decode its payloads through the derived spec.
		parse_tag_union : Format, _, State -> Try({ value : a, rest : State }, ParseError)
		parse_tag_union = |encoding, spec, State.(st)| match st.tokens.get(st.pos) {
			Ok(Token.(Tag(name, token_count))) => Encoding.ParseTagUnionSpec.parse(
				spec,
				{
					tag: name,
					encoding,
					state: State.({ ..st, pos: st.pos + 1 }),
					start_payloads: |current, count| if token_count == count {
						Ok(current)
					} else {
						Err(ShapeMismatch("tag '${name}' payload count mismatch: expected ${count.to_str()}, got ${token_count.to_str()}"))
					},
					next_payload: |current, _, _| Ok(current),
					finish_payloads: |current, _| Ok(current),
					missing: ShapeMismatch("unknown tag '${name}'"),
				},
			)
			Ok(Token.(other)) => Err(ShapeMismatch("expected Tag at token ${st.pos.to_str()}, got ${token_desc(other)}"))
			Err(_) => Err(ShapeMismatch("unexpected end of token stream at token ${st.pos.to_str()} (expected Tag)"))
		}
	}

	## Extract a flat dotted-path schema from a canonical symbolic token stream
	## and its variable declarations. Records both `leaf_slot` (position among
	## leaf terms) and `token_index` (position in the full token stream).
	extract_schema : List(Token), List(Engine.Decl) -> Try(Schema, [NonCanonicalSchema, MissingDecl(U64), BadLeafWidth(U8)])
	extract_schema = |tokens, decls| {
		if !canonical(tokens, decls.len()) {
			return Err(NonCanonicalSchema)
		}
		final = walk_schema(tokens, decls, { pos: 0, leaf_slot: 0, fields: Dict.empty(), paths: [] }, "", Bool.True)?
		if final.pos != tokens.len() {
			return Err(NonCanonicalSchema)
		}
		Ok({
			tokens,
			fields: final.fields,
			paths: final.paths,
			leaf_count: final.leaf_slot,
		})
	}

	WalkState : { pos : U64, leaf_slot : U64, fields : Dict(Str, FieldInfo), paths : List(Str) }

	walk_schema : List(Token), List(Engine.Decl), WalkState, Str, Bool -> Try(WalkState, [NonCanonicalSchema, MissingDecl(U64), BadLeafWidth(U8)])
	walk_schema = |tokens, decls, state, prefix, named| match tokens.get(state.pos) {
		Ok(Token.(Word(Var(id, w)))) => {
			if w < 1 or w > 64 {
				return Err(BadLeafWidth(w))
			}
			decl = decls.get(id).map_err(|_| MissingDecl(id))?
			if decl.sort != Number(w) {
				return Err(BadLeafWidth(w))
			}
			(fields, paths) = if named and !prefix.is_empty() {
				info : FieldInfo
				info = {
					path: prefix,
					id,
					leaf_slot: state.leaf_slot,
					token_index: state.pos,
					sort: Word(w),
					lo: decl.lo,
					hi: decl.hi,
				}
				(state.fields.insert(prefix, info), state.paths.append(prefix))
			} else {
				(state.fields, state.paths)
			}
			Ok({ pos: state.pos + 1, leaf_slot: state.leaf_slot + 1, fields, paths })
		}
		Ok(Token.(Bit(Flag(id)))) => {
			decl = decls.get(id).map_err(|_| MissingDecl(id))?
			if decl.sort != Flag {
				return Err(NonCanonicalSchema)
			}
			(fields, paths) = if named and !prefix.is_empty() {
				info : FieldInfo
				info = {
					path: prefix,
					id,
					leaf_slot: state.leaf_slot,
					token_index: state.pos,
					sort: Bit,
					lo: decl.lo,
					hi: decl.hi,
				}
				(state.fields.insert(prefix, info), state.paths.append(prefix))
			} else {
				(state.fields, state.paths)
			}
			Ok({ pos: state.pos + 1, leaf_slot: state.leaf_slot + 1, fields, paths })
		}
		Ok(Token.(Record(count))) => {
			var $st = { ..state, pos: state.pos + 1 }
			var $i = 0.U64
			while $i < count {
				match tokens.get($st.pos) {
					Ok(Token.(Field(name))) => {
						child_path = if named {
							if prefix.is_empty() {
								name
							} else {
								"${prefix}.${name}"
							}
						} else {
							""
						}
						$st = walk_schema(tokens, decls, { ..$st, pos: $st.pos + 1 }, child_path, named)?
					}
					_ => return Err(NonCanonicalSchema)
				}
				$i = $i + 1
			}
			Ok($st)
		}
		Ok(Token.(Tuple(count))) | Ok(Token.(Items(count))) | Ok(Token.(Tag(_, count))) => {
			var $st = { ..state, pos: state.pos + 1 }
			var $i = 0.U64
			while $i < count {
				$st = walk_schema(tokens, decls, $st, "", Bool.False)?
				$i = $i + 1
			}
			Ok($st)
		}
		_ => Err(NonCanonicalSchema)
	}

	## Verify a runtime token stream matches `schema` in length, container
	## structure, field names, tag constructors, and leaf kinds, returning the
	## ordered flat list of leaf `Term` values indexed by `leaf_slot`.
	check_runtime_shape : List(Token), List(Token) -> Try(List(Term), Str)
	check_runtime_shape = |schema, actual| {
		if schema.len() != actual.len() {
			return Err("expected ${schema.len().to_str()} tokens, got ${actual.len().to_str()}")
		}
		var $leaves = []
		var $idx = 0.U64
		for (Token.(s), Token.(a)) in List.map2(schema, actual, |x, y| (x, y)) {
			match (s, a) {
				(Word(_), Word(t)) => {
					$leaves = $leaves.append(t)
				}
				(Bit(_), Bit(t)) => {
					$leaves = $leaves.append(t)
				}
				(Record(sn), Record(an)) if sn == an => {}
				(Field(sf), Field(af)) if sf == af => {}
				(Tuple(sn), Tuple(an)) if sn == an => {}
				(Items(sn), Items(an)) if sn == an => {}
				(Tag(st, sn), Tag(at, an)) if st == at and sn == an => {}
				_ => return Err("token mismatch at index ${$idx.to_str()}: expected ${token_desc(s)}, got ${token_desc(a)}")
			}
			$idx = $idx + 1
		}
		Ok($leaves)
	}

	## Build a token stream choosing leafwise between `left` and `right` under `cond`.
	choose_tokens : Term, List(Token), List(Token) -> Try(List(Token), ParseError)
	choose_tokens = |cond, left, right| {
		var $out = List.with_capacity(left.len())
		for (Token.(l), Token.(r)) in List.map2(left, right, |x, y| (x, y)) {
			chosen = match (l, r) {
				(Word(x), Word(y)) => Token.(Word(Choose(cond, x, y)))
				(Bit(x), Bit(y)) => Token.(Bit(Choose(cond, x, y)))
				(Tag(lname, _), Tag(rname, _)) if lname != rname =>
					return Err(ShapeMismatch("tag mismatch in choose: ${lname} vs ${rname}"))
				_ if l == r => Token.(l)
				_ => return Err(ShapeMismatch("structural mismatch in choose"))
			}
			$out = $out.append(chosen)
		}
		if left.len() != right.len() {
			return Err(ShapeMismatch("token length mismatch in choose"))
		}
		Ok($out)
	}

	## Wrap every `Word` and `Bit` leaf in `Term.shared`, leaving container markers unchanged.
	share_tokens : List(Token) -> List(Token)
	share_tokens = |tokens| {
		var $out = List.with_capacity(tokens.len())
		for Token.(t) in tokens {
			wrapped = match t {
				Word(x) => Token.(Word(Term.shared(x)))
				Bit(x) => Token.(Bit(Term.shared(x)))
				_ => Token.(t)
			}
			$out = $out.append(wrapped)
		}
		$out
	}

	## Run every leaf of `actual`, which must have no free variables, and
	## extract the numbers as [`extract_values`](#SymbolicShape.extract_values)
	## does.
	settle : List(Token), List(Engine.Decl), List(Token) -> Try(List(U64), [Malformed])
	settle = |schema, decls, actual| {
		var $settled = List.with_capacity(actual.len())
		for Token.(token) in actual {
			$settled = $settled.append(
				match token {
					Word(term) => Token.(Word(run_leaf(term)?))
					Bit(term) => Token.(Bit(run_leaf(term)?))
					other => Token.(other)
				},
			)
		}
		extract_values(schema, decls, $settled)
	}

	run_leaf : Term -> Try(Term, [Malformed])
	run_leaf = |term| match Term.eval(Term.elaborate(term).map_err(|_| Malformed)?, []).map_err(|_| Malformed)? {
		Word(number, width) => Ok(Const(number, width))
		Bit(truth) => Ok(Truth(truth))
	}

	## Extract concrete `U64` values from `actual` by walking `schema` and `actual` in lockstep.
	extract_values : List(Token), List(Engine.Decl), List(Token) -> Try(List(U64), [Malformed])
	extract_values = |schema, decls, actual| {
		if !canonical(schema, decls.len()) or schema.len() != actual.len() {
			return Err(Malformed)
		}
		var $slots = List.repeat(0.U64, decls.len())
		var $filled = List.repeat(Bool.False, decls.len())
		for (Token.(s), Token.(a)) in List.map2(schema, actual, |x, y| (x, y)) {
			match (s, a) {
				(Word(Var(id, w)), Word(Const(n, aw))) => {
					if aw != w {
						return Err(Malformed)
					}
					decl = decls.get(id).map_err(|_| Malformed)?
					if decl.sort != Number(w) or n < decl.lo or n > decl.hi {
						return Err(Malformed)
					}
					if $filled.get(id) ?? Bool.True {
						return Err(Malformed)
					}
					$slots = $slots.set(id, n).map_err(|_| Malformed)?
					$filled = $filled.set(id, Bool.True).map_err(|_| Malformed)?
				}
				(Bit(Flag(id)), Bit(Truth(b))) => {
					n = if b {
						1.U64
					} else {
						0.U64
					}
					decl = decls.get(id).map_err(|_| Malformed)?
					if decl.sort != Flag or n < decl.lo or n > decl.hi {
						return Err(Malformed)
					}
					if $filled.get(id) ?? Bool.True {
						return Err(Malformed)
					}
					$slots = $slots.set(id, n).map_err(|_| Malformed)?
					$filled = $filled.set(id, Bool.True).map_err(|_| Malformed)?
				}
				(Word(_), _) | (Bit(_), _) => return Err(Malformed)
				_ => if s != a {
					return Err(Malformed)
				}
			}
		}
		if !$filled.all(|ok| ok) {
			return Err(Malformed)
		}
		Ok($slots)
	}

	## Return `Bool.True` when `tokens` contains no tag unions (`Tag`) or variable-length lists (`Items`).
	is_fixed_shape : List(Token) -> Bool
	is_fixed_shape = |tokens| {
		for Token.(tok) in tokens {
			match tok {
				Tag(_, _) | Items(_) => return Bool.False
				_ => {}
			}
		}
		Bool.True
	}

	## Return the sort of the first leaf token when a schema holds a single unnamed leaf.
	single_leaf_sort : List(Token) -> Try(FieldSort, [NotSingleLeaf])
	single_leaf_sort = |tokens| {
		for Token.(tok) in tokens {
			match tok {
				Word(Var(_, w)) => return Ok(Word(w))
				Bit(Flag(_)) => return Ok(Bit)
				_ => {}
			}
		}
		Err(NotSingleLeaf)
	}

	## Constructors and field order can change, numeric transformations cannot.
	canonical : List(Token), U64 -> Bool
	canonical = |schema, count| {
		var $seen = Set.empty()
		for Token.(token) in schema {
			match token {
				Word(Var(id, _)) | Bit(Flag(id)) => {
					if id >= count or $seen.contains(id) {
						return Bool.False
					}
					$seen = $seen.insert(id)
				}
				Word(_) | Bit(_) => return Bool.False
				_ => {}
			}
		}
		$seen.len() == count
	}

	## The comparisons force every leaf to be both defined and correctly typed.
	## Even a full-width field needs an explicit typed bound for this reason.
	member : List(Token), List(Engine.Decl), List(Token) -> Term
	member = |schema, decls, actual| {
		if schema.len() != actual.len() {
			return Truth(Bool.False)
		}
		var $checks = []
		for (Token.(slot), Token.(token)) in List.map2(schema, actual, |s, t| (s, t)) {
			match (slot, token) {
				(Word(Var(id, w)), Word(t)) => {
					# A bare literal borrows a width from each use. Checking it
					# against w here would leave independent rules free to
					# evaluate the same field at a different width.
					if Term.literal_only(t) {
						return Truth(Bool.False)
					}
					d = match decls.get(id) {
						Ok(decl) => decl
						Err(_) => return Truth(Bool.False)
					}
					if d.lo > 0 {
						$checks = $checks.append(Compare(Lte, Const(d.lo, w), t))
					}
					$checks = $checks.append(Compare(Lte, t, Const(d.hi, w)))
				}
				(Bit(Flag(_)), Bit(t)) => {
					$checks = $checks.append(Same(t, t))
				}
				_ => if slot != token {
					return Truth(Bool.False)
				}
			}
		}
		All($checks)
	}

	## A chosen value must be in the domain and agree with the selected
	## direct output. Keep the comparisons lazy for disabled actions. A
	## widthless direct result could borrow a width from a sibling branch
	## of Choose, then use a different width on replay.
	successor : List(Token), List(Engine.Decl), Term, List(List(Token)), List(Token) -> Term
	successor = |schema, decls, tag, branches, result| {
		if branches.is_empty() {
			return Truth(Bool.False)
		}
		in_domain = member(schema, decls, result)
		exact = selected(tag, branches, result)
		var $checks = [in_domain]
		var $i = 0.U64
		for direct in branches {
			condition = Compare(Eq, tag, Lit($i))
			if direct.any(
				|Token.(token)| match token {
					Word(t) => Term.literal_only(t)
					_ => Bool.False
				},
			) {
				$checks = $checks.append(Not(condition))
			} else if !exact {
				$checks = $checks.append(Implies(condition, equal(direct, result)))
			}
			$i = $i + 1
		}
		if $checks.len() == 1 {
			in_domain
		} else {
			All($checks)
		}
	}

	## Recognize the exact conditional expression generated by a fieldwise
	## choose, optionally wrapped in Shared. Compare whole terms, never just
	## fingerprints. A different implementation still gets a semantic check.
	selected : Term, List(List(Token)), List(Token) -> Bool
	selected = |tag, branches, result| {
		var $expected = match branches.last() {
			Ok(last) => last
			Err(_) => return Bool.False
		}
		var $i = branches.len() - 1
		while $i > 0 {
			$i = $i - 1
			then = branches.get($i) ?? crash "index inside branch list"
			if then.len() != $expected.len() {
				return Bool.False
			}
			condition = Compare(Eq, tag, Lit($i))
			var $next = List.with_capacity(then.len())
			for (Token.(a), Token.(b)) in List.map2(then, $expected, |x, y| (x, y)) {
				slot = match (a, b) {
					(Word(x), Word(y)) => Token.(Word(Choose(condition, x, y)))
					(Bit(x), Bit(y)) => Token.(Bit(Choose(condition, x, y)))
					_ if a == b => Token.(a)
					_ => return Bool.False
				}
				$next = $next.append(slot)
			}
			$expected = $next
		}
		if result.len() != $expected.len() {
			return Bool.False
		}
		for (Token.(a), Token.(b)) in List.map2($expected, result, |x, y| (x, y)) {
			match (a, b) {
				(Word(x), Word(Shared(_, y))) | (Bit(x), Bit(Shared(_, y))) if x == y => {}
				_ if a == b => {}
				_ => return Bool.False
			}
		}
		Bool.True
	}

	equal : List(Token), List(Token) -> Term
	equal = |left, right| {
		if left.len() != right.len() {
			return Truth(Bool.False)
		}
		var $checks = []
		for (Token.(a), Token.(b)) in List.map2(left, right, |s, t| (s, t)) {
			match (a, b) {
				(Word(x), Word(y)) => {
					$checks = $checks.append(Compare(Eq, x, y))
				}
				(Bit(x), Bit(y)) => {
					$checks = $checks.append(Same(x, y))
				}
				_ => if a != b {
					return Truth(Bool.False)
				}
			}
		}
		All($checks)
	}
}

## Check the fast path independently of solver simplification.
expect {
	tag = Var(0, 8)
	left = Const(1, 8)
	right = Const(2, 8)
	branches = [[SymbolicShape.word(left)], [SymbolicShape.word(right)]]
	test = Compare(Eq, tag, Lit(0))
	correct = Term.shared(Choose(test, left, right))
	swapped = Term.shared(Choose(test, right, left))
	SymbolicShape.selected(tag, branches, [SymbolicShape.word(correct)])
		and !SymbolicShape.selected(tag, branches, [SymbolicShape.word(swapped)])
		and !SymbolicShape.selected(tag, branches, [SymbolicShape.word(left)])
}

## `share_tokens(choose_tokens(...))` preserves the `SymbolicShape.selected` fast path.
expect {
	tag = Var(0, 8)
	left = [SymbolicShape.word(Const(1, 8)), SymbolicShape.bit(Truth(Bool.True))]
	right = [SymbolicShape.word(Const(2, 8)), SymbolicShape.bit(Truth(Bool.False))]
	cond = Compare(Eq, tag, Lit(0))
	arity_mismatch = match SymbolicShape.choose_tokens(
		cond,
		[SymbolicShape.Token.(Tag("Idle", 0))],
		[SymbolicShape.Token.(Tag("Active", 1)), SymbolicShape.word(Const(1, 16))],
	) {
		Err(ShapeMismatch("tag mismatch in choose: Idle vs Active")) => Bool.True
		_ => Bool.False
	}
	len_mismatch = match SymbolicShape.choose_tokens(cond, left, left.take_first(1)) {
		Err(ShapeMismatch("token length mismatch in choose")) => Bool.True
		_ => Bool.False
	}
	match SymbolicShape.choose_tokens(cond, left, right) {
		Ok(chosen) => SymbolicShape.selected(tag, [left, right], SymbolicShape.share_tokens(chosen)) and arity_mismatch and len_mismatch
		Err(_) => Bool.False
	}
}

## Recursive `skip_record_field` skips nested `Record`, `Tuple`, `Items`, and `Tag` subtrees accurately.
expect {
	toks = [
		SymbolicShape.Token.(Record(2)),
		SymbolicShape.Token.(Field("unknown")),
		SymbolicShape.Token.(Record(2)),
		SymbolicShape.Token.(Field("tup")),
		SymbolicShape.Token.(Tuple(2)),
		SymbolicShape.word(Const(1, 8)),
		SymbolicShape.Token.(Items(2)),
		SymbolicShape.word(Const(2, 8)),
		SymbolicShape.bit(Truth(Bool.True)),
		SymbolicShape.Token.(Field("tag")),
		SymbolicShape.Token.(Tag("Pair", 2)),
		SymbolicShape.word(Const(3, 8)),
		SymbolicShape.bit(Truth(Bool.False)),
		SymbolicShape.Token.(Field("keep")),
		SymbolicShape.word(Const(42, 8)),
	]
	start = SymbolicShape.State.({ tokens: toks, pos: 2 })
	match SymbolicShape.Format.skip_record_field(Default, start) {
		Ok(SymbolicShape.State.({ tokens: _, pos: 13 })) => Bool.True
		_ => Bool.False
	}
}

## `extract_values` rejects width mismatches, `Lit`, `Shared`, open variables, and container mismatches.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }, { sort: Flag, lo: 0, hi: 1 }]
	schema = [SymbolicShape.Token.(Record(2)), SymbolicShape.Token.(Field("n")), SymbolicShape.word(Var(0, 8)), SymbolicShape.Token.(Field("f")), SymbolicShape.bit(Flag(1))]
	mk = |n_tok, f_tok| [SymbolicShape.Token.(Record(2)), SymbolicShape.Token.(Field("n")), n_tok, SymbolicShape.Token.(Field("f")), f_tok]
	good = mk(SymbolicShape.word(Const(7, 8)), SymbolicShape.bit(Truth(Bool.True)))
	bad_width = mk(SymbolicShape.word(Const(7, 16)), SymbolicShape.bit(Truth(Bool.True)))
	bad_lit = mk(SymbolicShape.word(Lit(7)), SymbolicShape.bit(Truth(Bool.True)))
	bad_shared = mk(SymbolicShape.word(Term.shared(Const(7, 8))), SymbolicShape.bit(Truth(Bool.True)))
	bad_open = mk(SymbolicShape.word(Var(0, 8)), SymbolicShape.bit(Truth(Bool.True)))
	bad_container = [SymbolicShape.Token.(Tuple(2)), SymbolicShape.word(Const(7, 8)), SymbolicShape.bit(Truth(Bool.True))]
	SymbolicShape.extract_values(schema, decls, good) == Ok([7, 1])
		and SymbolicShape.extract_values(schema, decls, bad_width) == Err(Malformed)
		and SymbolicShape.extract_values(schema, decls, bad_lit) == Err(Malformed)
		and SymbolicShape.extract_values(schema, decls, bad_shared) == Err(Malformed)
		and SymbolicShape.extract_values(schema, decls, bad_open) == Err(Malformed)
		and SymbolicShape.extract_values(schema, decls, bad_container) == Err(Malformed)
}

## Records nested inside unnamed containers (`Tuple`, `Items`, `Tag`) stay omitted from `fields` and `paths`.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }, { sort: Number(16), lo: 0, hi: 65_535 }]
	toks = [
		SymbolicShape.Token.(Tuple(2)),
		SymbolicShape.Token.(Record(1)),
		SymbolicShape.Token.(Field("x")),
		SymbolicShape.word(Var(0, 8)),
		SymbolicShape.Token.(Record(1)),
		SymbolicShape.Token.(Field("x")),
		SymbolicShape.word(Var(1, 16)),
	]
	match SymbolicShape.extract_schema(toks, decls) {
		Ok(sc) => sc.paths.is_empty() and sc.fields.is_empty() and sc.leaf_count == 2
		Err(_) => Bool.False
	}
}
