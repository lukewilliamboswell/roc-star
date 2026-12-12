## Structural encoding of symbolic records, tags, tuples and fixed-length lists.
## The compiler traverses every field, independent of the model's same callback.
import Term
import Engine

SymbolicShape := [].{
	Token :: [Word(Term), Bit(Term), Field(Str), Record(U64), Tuple(U64), Items(U64), Tag(Str, U64)]

	word : Term -> Token
	word = |term| Token.(Word(term))

	bit : Term -> Token
	bit = |term| Token.(Bit(term))

	Format := [Default].{

		## Preserve the source field name when encoding a symbolic record.
		rename_field : Format, Str -> Str
		rename_field = |_, name| name

		## Encode an empty record marker into the symbolic token stream.
		encode_null : List(Token) -> Try(List(Token), [])
		encode_null = |state| Ok(state.append(Token.(Record(0))))

		## Encode a fixed-length list and its elements into the symbolic token stream.
		encode_list : List(Token), U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_list = |state, count, items| items(state.append(Token.(Items(count))), |current, write| write(current))

		## Encode a tuple and its elements into the symbolic token stream.
		encode_tuple : List(Token), U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_tuple = |state, count, items| items(state.append(Token.(Tuple(count))), |current, write| write(current))

		## Encode a record and its named fields into the symbolic token stream.
		encode_record : List(Token), U64, (List(Token), (List(Token), Str, (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_record = |state, count, fields| fields(state.append(Token.(Record(count))), |current, name, write| write(current.append(Token.(Field(name)))))

		## Encode a tag union constructor and its payloads into the symbolic token stream.
		encode_tag : List(Token), Str, U64, (List(Token), (List(Token), (List(Token) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)) -> Try(List(Token), err)
		encode_tag = |state, name, count, payloads| payloads(state.append(Token.(Tag(name, count))), |current, write| write(current))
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
