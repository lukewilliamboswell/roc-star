## The filter box above a table: `open and (ada or grace)` keeps the rows that
## hold the word `open` and either name.
Filter := [Word(Str), All(List(Filter)), Any(List(Filter))].{

	Problem : [EndedEarly, TooDeep, Unexpected(Str)]

	## Read what the user typed. `and` binds tighter than `or`, and brackets
	## group. An `Err` says why the text is not a filter.
	parse : Str -> Try(Filter, Problem)
	parse = |text| {
		{ filter, rest } = any_of(words(text), 0)?
		match rest {
			[] => Ok(filter)
			[word, ..] => Err(Unexpected(word))
		}
	}

	## Whether a row of the table passes the filter.
	matches : Filter, List(Str) -> Bool
	matches = |filter, row| match filter {
		Word(word) => row.contains(word)
		All(parts) => parts.all(|part| matches(part, row))
		Any(parts) => parts.any(|part| matches(part, row))
	}
}

Parsed : { filter : Filter, rest : List(Str) }

## Brackets inside brackets, at most. A person needs two or three.
max_depth : U64
max_depth = 16

words : Str -> List(Str)
words = |text| text.replace_each("(", " ( ").replace_each(")", " ) ").split_on(" ").drop_if(|word| word.is_empty())

any_of : List(Str), U64 -> Try(Parsed, Filter.Problem)
any_of = |tokens, depth| {
	first = all_of(tokens, depth)?
	var $parts = [first.filter]
	var $rest = first.rest
	while $rest.first() == Ok("or") {
		next = all_of($rest.drop_first(1), depth)?
		$parts = $parts.append(next.filter)
		$rest = next.rest
	}
	Ok({ filter: if ($parts.len() == 1) first.filter else Any($parts), rest: $rest })
}

all_of : List(Str), U64 -> Try(Parsed, Filter.Problem)
all_of = |tokens, depth| {
	first = term(tokens, depth)?
	var $parts = [first.filter]
	var $rest = first.rest
	while $rest.first() == Ok("and") {
		next = term($rest.drop_first(1), depth)?
		$parts = $parts.append(next.filter)
		$rest = next.rest
	}
	Ok({ filter: if ($parts.len() == 1) first.filter else All($parts), rest: $rest })
}

term : List(Str), U64 -> Try(Parsed, Filter.Problem)
term = |tokens, depth| match tokens {
	[] => Err(EndedEarly)
	["(", .. as inside] => {
		if depth == max_depth {
			return Err(TooDeep)
		}
		group = any_of(inside, depth + 1)?
		match group.rest {
			[")", .. as rest] => Ok({ filter: group.filter, rest })
			[word, ..] => Err(Unexpected(word))
			[] => Err(EndedEarly)
		}
	}
	[")", ..] => Err(Unexpected(")"))
	["and", ..] => Err(Unexpected("and"))
	["or", ..] => Err(Unexpected("or"))
	[word, .. as rest] => Ok({ filter: Word(word), rest })
}

expect Filter.parse("open and (ada or grace)").map_ok(|filter| filter.matches(["open", "grace"])) == Ok(Bool.True)
expect Filter.parse("open and (ada or grace)").map_ok(|filter| filter.matches(["closed", "grace"])) == Ok(Bool.False)
expect Filter.parse("(open").map_ok(|_| "a filter") == Err(EndedEarly)
