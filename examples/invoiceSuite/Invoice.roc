## Splitting a bill between people, in whole cents.
Invoice := [].{

	## What one person pays, counting people from 0. Ten dollars between three
	## people is 333, 333 and 334 cents.
	##
	## Rounding each share down on its own would lose the odd cents. This rounds
	## the running total instead: a person pays the difference between what the
	## bill has reached with them and what it had reached without them.
	##
	## It has no type annotation on purpose. `+`, `*` and `//` are method calls,
	## so the same code runs on a `U64` and on the symbolic numbers of a proof.
	share = |total, people, person| total * (person + 1) // people - total * person // people

	## Everyone's share of a bill, which add up to `total`.
	split : U64, U64 -> List(U64)
	split = |total, people| {
		var $shares = List.with_capacity(people)
		var $person = 0
		while $person < people {
			$shares = $shares.append(Invoice.share(total, people, $person))
			$person = $person + 1
		}
		$shares
	}
}

expect Invoice.split(900, 3) == [300, 300, 300]
