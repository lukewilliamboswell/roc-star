## Structural encoding of symbolic records, tags, tuples and fixed-length lists.
## The compiler traverses every field, independent of the model's same callback.
import Term
import Engine

SymbolicShape := [].{
	Token : [Word(Term), Bit(Term), Field(Str), Record(U64), Tuple(U64), Items(U64), Tag(Str, U64)]

	Format := [Default].{
		rename_field : Format, Str -> Str
		rename_field = |_, name| name

		encode_null : List(Token) -> Try(List(Token), [])
		encode_null = |state| Ok(state.append(Record(0)))

		encode_list : List(Token), U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_list = |state, count, items| items(state.append(Items(count)), |current, write| write(current))

		encode_tuple : List(Token), U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_tuple = |state, count, items| items(state.append(Tuple(count)), |current, write| write(current))

		encode_record : List(Token), U64, (List(Token), (List(Token), Str, (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_record = |state, count, fields| fields(state.append(Record(count)), |current, name, write| write(current.append(Field(name))))

		encode_tag : List(Token), Str, U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_tag = |state, name, count, payloads| payloads(state.append(Tag(name, count)), |current, write| write(current))
	}

	## Constructors and field order can change, numeric transformations cannot.
	canonical : List(Token), U64 -> Bool
	canonical = |schema, count| {
		var $seen = Set.empty()
		for token in schema {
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
		for (slot, token) in List.map2(schema, actual, |s, t| (s, t)) {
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

	equal : List(Token), List(Token) -> Term
	equal = |left, right| {
		if left.len() != right.len() {
			return Truth(Bool.False)
		}
		var $checks = []
		for (a, b) in List.map2(left, right, |s, t| (s, t)) {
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
