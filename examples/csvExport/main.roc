app [target] { star: platform "../../platform/main.roc" }

# Fuzz a CSV writer: whatever a customer types into a form must come back
# unchanged when somebody opens the exported file.
#
# Export code usually has a few tests, with the rows its author thought of.
# Here you state one fact that holds for every row, and the fuzzer looks for a
# row that breaks it.
#
# Run these from this directory:
#
#     roc build --fuzz main.roc
#     ./main check             the two rows at the end of this file
#     ./main run --time=10     thousands of rows that nobody wrote down
#
# To see it catch a bug, open Csv.roc and make `needs_quotes` look for a comma
# and nothing else: `field.contains(",")`. The tests in that file still pass,
# and so does `check`. Build again, and `run` finds a row they all missed:
#
#     csv-round-trip: failed
#       the row changed on the way through this line: "AdaAda,
#       input: ["\"AdaAda", ""]
#
# The search is random, so you may see another row with a quote in it. `run`
# also prints the commands that replay the input and look for a smaller one.
#
# To check your own code, import your module in place of Csv.roc and write a
# property that is true for every input. "Reading back what was written gives
# the same value" suits any pair of functions that write and read.

import star.Fuzz
import Csv

## The property. A crash is how a property says that it does not hold, and its
## message is what you read in the report, so say what went wrong.
round_trip : List(Str) -> Fuzz.Outcome
round_trip = |row| {
	line = Csv.encode(row)
	if Csv.parse(line) != Ok(row) {
		crash "the row changed on the way through this line: ${line}"
	}
	Fuzz.keep
}

## How to make up a row: up to four fields.
row_of_fields : Fuzz.Generator(List(Str))
row_of_fields = Fuzz.list(field, 4)

## A field is up to six pieces joined together. The pieces are the ones that
## make CSV hard, and a few that do not. Random text would seldom put a quote
## next to a comma; this often does. Choose pieces that matter to your format.
field : Fuzz.Generator(Str)
field = Fuzz.map(Fuzz.list(Fuzz.u64_in(0, 5), 6), |picks| Str.join_with(picks.map(piece), ""))

piece : U64 -> Str
piece = |pick| ["Ada", " ", ",", "\"", "\n", "é"].get(pick) ?? ""

target = Fuzz.target_with({
	name: "csv-round-trip",
	generator: row_of_fields,
	# A row with no fields and a row with one empty field are both an empty
	# line, so CSV cannot tell them apart. Leave out inputs like this, that the
	# code never promised to handle, and as few of them as you can.
	valid: |row| !row.is_empty(),
	test: round_trip,
	show: Str.inspect,
	# Rows to try first on every run. When the fuzzer finds a bug, keep its
	# row here: `./main retain` prints the line to paste.
	examples: [
		Fuzz.example({ name: "plain", revision: "1", make: || ["Ada", "London"] }),
		Fuzz.example({ name: "a name with a comma", revision: "1", make: || ["Lovelace, Ada", ""] }),
	],
})
