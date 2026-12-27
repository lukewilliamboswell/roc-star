## Proofs and counterexamples about fixed-width integers. Declare some free
## variables, numbers not yet chosen, state a claim about them, and ask either
## for values that make the claim true or for a proof that it holds for every
## value.
##
## ```roc
## import star.Solve
##
## ## The usual midpoint. Is it always between its bounds?
## expect Solve.prove(
##     { lo: Solve.u8, hi: Solve.u8 }.Solve,
##     |v| {
##         mid = (v.lo + v.hi) // 2
##         v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
##     },
## ) == Ok(Crashes({ lo: 1, hi: 255 }))
## ```
##
## The answer covers all 65,536 pairs of bytes, and it says the addition
## overflows on `lo = 1, hi = 255`. Written as `v.lo + (v.hi - v.lo) // 2` the
## same claim is `Proved`.
##
## ## Free variables, terms and claims
##
## `{ lo: Solve.u8, hi: Solve.u8 }.Solve` declares two free variables. Inside
## the claim each one is a `Uint`: a term standing for a number not yet
## chosen. A claim is a `Claim`: a statement about such numbers for the solver.
##
## `+ - * // %` and number literals work on a `Uint` as they do on a `U8`.
## Comparisons are methods (`eq`, `neq`, `lt`, `lte`, `gt`, `gte`) because
## Roc's `<` must return a `Bool`, and `Solve.all`, `Solve.any`, `implies` and
## `Solve.if_else` stand in for `and`, `or` and `if`. A function written
## without a type annotation, like `|lo, hi| lo + (hi - lo) // 2`, runs on
## `U32`s and builds a term on `Uint`s, so the code you test and the term you
## prove can be one definition.
##
## ## What a term means
##
## A term means what the same expression means in Roc.
##
## - Every `Uint` has a width in bits, from 1 to 64. Both sides of an
##   operator must have the same width. A literal takes the width of what it
##   meets and must fit in it.
## - `+`, `-` and `*` crash on overflow, and `//` and `%` crash on a zero
##   divisor, exactly as Roc's unsigned integers do. The `_wrap` forms wrap
##   around instead, and the `_overflows` forms ask whether the crash would
##   happen. This follows Roc: in hardware and embedded C an overflow wraps
##   or truncates silently, so model such code with the `_wrap` forms.
## - A `Uint` is a row of bits, and the forms above read it as an unsigned
##   number. The `_signed` forms (`lt_signed`, `plus_signed`,
##   `plus_overflows_signed`, `div_signed`, `rem_signed`, `to_width_signed`,
##   ...) read the same bits as a two's complement integer, which is what `I8`
##   to `I64` are, and crash where those crash (including `INT_MIN // -1`).
## - `Solve.all`, `Solve.any`, `implies` and `Solve.if_else` evaluate left to
##   right and stop early like `and`, `or` and `if`. A guard written first
##   protects what follows: `b.neq(0).implies((a // b).lte(a))` never divides
##   by zero.
##
## A claim holds on some values when it evaluates to true without crashing.
## `find` looks for values where it holds. `prove` shows it holds everywhere,
## or returns values where it is false (`Refuted`) or where it crashes
## (`Crashes`). `Proved` covers what the term evaluates. The branch that an
## `if_else` does not take may crash, and a value that a Roc function computes
## but never uses is not in the term at all. Compiled Roc may crash on both,
## so compare the two with `prove_and_check`.
##
## ## Sharing
##
## A Roc name is not a name inside a term. After `m = a + b`, every use of
## `m` puts the whole of `a + b` into the term again. That is usually
## harmless, but a value worked out step by step from the step before, like a
## running maximum, then doubles at every step: twenty steps make a term of a
## million parts. `x.shared()` is the fix. It means exactly what `x` means,
## guards and crashes included, and is worked out once wherever it appears.
##
## ```roc
## $highest = Solve.if_else(item.gt($highest), item, $highest).shared()
## ```
##
## Shared terms are told apart by a 128-bit fingerprint of their structure and
## scope. `let` bindings in the expression DSL lower non-literal shared terms
## into topological `Given` scopes automatically.
##
## ## How long a question takes
##
## Every question has a budget, counted in conflicts: the dead ends the solver
## meets and learns from. Conflicts are the solver's own unit of work. They
## do not depend on the machine or the build, so a question that fits a
## budget once fits it every time, and a budget is not a timeout.
##
## - `find_within`, `find_near_within`, `prove_within` and `enumerate_within`
##   take the budget and answer `GaveUp(effort)` when it runs out. That says
##   nothing about the claim, only what was spent.
## - `find`, `find_near`, `prove` and `enumerate` use `default_budget`, a
##   million conflicts, and report running out as `Err(GaveUp(effort))`.
## - A question the solver settles inside its budget is settled the same way
##   whatever the budget was, so a larger budget never changes an answer.
##
## Multiplication is where questions get hard: proving `a * b == b * a` takes
## about a thousand conflicts at 5 bits, about 900,000 at 10 bits, and more
## than the default budget at 16. Comparisons, addition, subtraction,
## division by a constant power of two and the bitwise forms stay cheap at 64
## bits.
##
## `roc test` runs on the default backend, which runs the solver thirty to a
## hundred and fifty times slower than `--opt=speed`. Claims that need a few
## thousand conflicts are comfortable there. For anything larger use
## `--opt=speed`, or give the test a small budget of its own: a million
## conflicts on the default backend is tens of minutes.
##
## ## What to trust
##
## Every set of values this module returns has been run through a plain
## evaluator of terms before it is returned, so `Found`, `Refuted` and
## `Crashes` never depend on the solver being right. `Proved` and `None` do,
## unless they are certified: they say the solver found nothing. `GaveUp` claims nothing. roc-star's own
## tests compare the solver with brute-force enumeration at small widths: the
## answers, the order `find_near` promises, the answers under a budget, and
## shared terms against the same terms written out.
import Arbitrary
import EmitSmt2
import Term
import SymbolicShape
import Engine
import Circuit
import Fuzz
import Star
import Target
import Telemetry
import SolveDsl

Solve := [].{

	## A number not yet chosen, or a term built from such numbers: a row of
	## bits of a fixed width, read as an unsigned number except by the
	## `_signed` forms. Free variables come from declarations like
	## `Solve.u32`, and known numbers from literals and the `from_` functions.
	##
	## ```roc
	## Solve.find(Solve.map(Solve.u8, |x| { x: x }), |v| (v.x * 3).eq(51)) == Ok(Found({ x: 17 }))
	## ```
	Uint :: Term.{

		## Preserve the integer expression and its width when deriving the shape
		## of a symbolic state or event.
		encoder_for : SymbolicShape.Format -> (Uint, List(SymbolicShape.Token) -> Try(List(SymbolicShape.Token), []))
		encoder_for = |_| |Uint.(t), out| Ok(out.append(SymbolicShape.word(t)))

		## Decode a symbolic integer leaf from a `SymbolicShape` token stream.
		parser_for : SymbolicFormat -> (SymbolicState -> Try({ value : Uint, rest : SymbolicState }, SymbolicParseError))
		parser_for = |_| |state| {
			read = SymbolicShape.take_word(state)?
			Ok({ value: Uint.(read.value), rest: read.rest })
		}

		## Compile-time checked DSL literal for a `Uint`.
		from_quote : Str -> Try(Uint, [BadQuotedBytes(Str)])
		from_quote = |src| match SolveDsl.compile_uint([src]) {
			Ok(ast) => Ok(Uint.(SolveDsl.eval_uint(ast, [])))
			Err(msg) => Err(BadQuotedBytes(msg))
		}

		## Compile-time checked interpolated DSL literal for a `Uint`.
		from_interpolation : List(Str) -> Try((Iter(Uint) -> Uint), [InvalidInterpolation(Str)])
		from_interpolation = |parts| match SolveDsl.compile_uint(parts) {
			Ok(ast) => Ok(|iter| Uint.(SolveDsl.eval_uint(ast, List.from_iter(iter).map(|Uint.(t)| t))))
			Err(msg) => Err(InvalidInterpolation(msg))
		}

		## Lets a number literal stand for a `Uint`, as in `v.x + 1`. The
		## literal takes the width of the term it meets.
		from_numeral : Numeral -> Try(Uint, [InvalidNumeral(Str)])
		from_numeral = |numeral| match U64.from_numeral(numeral) {
			Ok(number) => Ok(Uint.(Lit(number)))
			Err(problem) => Err(problem)
		}

		## A `U8` as a term 8 bits wide: `Solve.Uint.from_u8(250) + 6`
		## crashes, as `250.U8 + 6` does.
		from_u8 : U8 -> Uint
		from_u8 = |number| Uint.(Const(number.to_u64(), 8))

		## A `U16` as a term 16 bits wide.
		from_u16 : U16 -> Uint
		from_u16 = |number| Uint.(Const(number.to_u64(), 16))

		## A `U32` as a term 32 bits wide.
		from_u32 : U32 -> Uint
		from_u32 = |number| Uint.(Const(number.to_u64(), 32))

		## A `U64` as a term 64 bits wide.
		from_u64 : U64 -> Uint
		from_u64 = |number| Uint.(Const(number, 64))

		## A number as a term of the given width in bits, for widths Roc has
		## no type for: `Solve.Uint.of_width(5, 4)` is 5 in four bits.
		of_width : U64, U8 -> Uint
		of_width = |number, width| Uint.(Const(number, width))

		## An `I8` as its 8 bits: `Solve.Uint.from_i8(-56).value() == 200`.
		from_i8 : I8 -> Uint
		from_i8 = |number| Uint.(Const(number.to_u8_wrap().to_u64(), 8))

		## An `I16` as its 16 bits.
		from_i16 : I16 -> Uint
		from_i16 = |number| Uint.(Const(number.to_u16_wrap().to_u64(), 16))

		## An `I32` as its 32 bits.
		from_i32 : I32 -> Uint
		from_i32 = |number| Uint.(Const(number.to_u32_wrap().to_u64(), 32))

		## An `I64` as its 64 bits.
		from_i64 : I64 -> Uint
		from_i64 = |number| Uint.(Const(number.to_u64_wrap(), 64))

		## `a + b`. Crashes when the sum does not fit the width.
		plus : Uint, Uint -> Uint
		plus = |Uint.(a), Uint.(b)| Uint.(Arith(Plus, a, b))

		## `a - b`. Crashes when `b` is larger than `a`.
		minus : Uint, Uint -> Uint
		minus = |Uint.(a), Uint.(b)| Uint.(Arith(Minus, a, b))

		## `a * b`. Crashes when the product does not fit the width. A product
		## of two free variables is the costly part of most questions: see "How
		## long a question takes" at the top of this module.
		times : Uint, Uint -> Uint
		times = |Uint.(a), Uint.(b)| Uint.(Arith(Times, a, b))

		## `a // b`. Crashes when `b` is zero. A divisor that is a constant
		## power of two costs nothing; any other divisor costs a multiplier.
		div_trunc_by : Uint, Uint -> Uint
		div_trunc_by = |Uint.(a), Uint.(b)| Uint.(Arith(Div, a, b))

		## `a % b`. Crashes when `b` is zero.
		rem_by : Uint, Uint -> Uint
		rem_by = |Uint.(a), Uint.(b)| Uint.(Arith(Rem, a, b))

		## `a + b` wrapping around, as `U8.plus_wrap` does: never crashes.
		plus_wrap : Uint, Uint -> Uint
		plus_wrap = |Uint.(a), Uint.(b)| Uint.(Arith(PlusWrap, a, b))

		## `a - b` wrapping around below zero: never crashes.
		minus_wrap : Uint, Uint -> Uint
		minus_wrap = |Uint.(a), Uint.(b)| Uint.(Arith(MinusWrap, a, b))

		## `a * b` keeping the low bits of the product: never crashes.
		times_wrap : Uint, Uint -> Uint
		times_wrap = |Uint.(a), Uint.(b)| Uint.(Arith(TimesWrap, a, b))

		## Would `a + b` crash? `a.plus_overflows(b).not().implies(...)` is a
		## claim about the sum that only looks at sums that fit.
		plus_overflows : Uint, Uint -> Claim
		plus_overflows = |Uint.(a), Uint.(b)| Claim.(Overflows(Plus, a, b))

		## Would `a - b` crash? True exactly when `b` is larger than `a`.
		minus_overflows : Uint, Uint -> Claim
		minus_overflows = |Uint.(a), Uint.(b)| Claim.(Overflows(Minus, a, b))

		## Would `a * b` crash?
		times_overflows : Uint, Uint -> Claim
		times_overflows = |Uint.(a), Uint.(b)| Claim.(Overflows(Times, a, b))

		## The bits set in both, as `U32.bitwise_and` does.
		bitwise_and : Uint, Uint -> Uint
		bitwise_and = |Uint.(a), Uint.(b)| Uint.(Arith(BitAnd, a, b))

		## The bits set in either.
		bitwise_or : Uint, Uint -> Uint
		bitwise_or = |Uint.(a), Uint.(b)| Uint.(Arith(BitOr, a, b))

		## The bits set in exactly one.
		bitwise_xor : Uint, Uint -> Uint
		bitwise_xor = |Uint.(a), Uint.(b)| Uint.(Arith(BitXor, a, b))

		## Every bit flipped.
		bitwise_not : Uint -> Uint
		bitwise_not = |Uint.(a)| Uint.(BitNot(a))

		## Shift left by a fixed count, taken modulo the width as in Roc:
		## `x.shl_wrap(3)` is `x * 8` keeping the low bits.
		shl_wrap : Uint, U8 -> Uint
		shl_wrap = |Uint.(a), count| Uint.(Shift(Left, a, count))

		## Shift right by a fixed count, taken modulo the width, filling with
		## zeros: `x.shr_wrap(1)` is `x // 2`. This is `shr_wrap` on `U8` to
		## `U64`. On `I8` to `I64` Roc copies the sign bit instead: use
		## [`shr_signed`](#Solve.Uint.shr_signed) for those.
		shr_wrap : Uint, U8 -> Uint
		shr_wrap = |Uint.(a), count| Uint.(Shift(Right, a, count))

		## Shift right by a fixed count, taken modulo the width, copying the
		## sign bit, as `shr_wrap` does on `I8` to `I64`: 128 in 8 bits is
		## -128, and shifted right by 1 it is 192, which is -64.
		shr_signed : Uint, U8 -> Uint
		shr_signed = |Uint.(a), count| Uint.(Shift(RightSigned, a, count))

		## The same number at another width. Crashes when it does not fit.
		## Widening first is how to compute with a bit to spare:
		## `(a.to_width(33) + b.to_width(33)) // 2` never overflows.
		to_width : Uint, U8 -> Uint
		to_width = |Uint.(a), width| Uint.(Resize(Checked, a, width))

		## The low bits of the number at another width, as `U32.to_u8_wrap`
		## does.
		to_width_wrap : Uint, U8 -> Uint
		to_width_wrap = |Uint.(a), width| Uint.(Resize(Wrap, a, width))

		## The same number, to be worked out once however often it is used.
		## See "Sharing" at the top of this module.
		shared : Uint -> Uint
		shared = |Uint.(a)| Uint.(Term.shared(a))

		## `a + b` on signed integers. Crashes when the sum does not fit the
		## width as a signed number, as `I32`'s `+` does.
		plus_signed : Uint, Uint -> Uint
		plus_signed = |Uint.(a), Uint.(b)| Uint.(Signed(Plus, a, b))

		## `a - b` on signed integers. Crashes when the difference does not
		## fit: `Solve.num(0).minus_signed(x)` is `-x`, and crashes at the
		## lowest number of the width.
		minus_signed : Uint, Uint -> Uint
		minus_signed = |Uint.(a), Uint.(b)| Uint.(Signed(Minus, a, b))

		## `a * b` on signed integers. Crashes when the product does not fit.
		## Built from a multiplier of twice the width, so it costs several
		## times what `times` costs.
		times_signed : Uint, Uint -> Uint
		times_signed = |Uint.(a), Uint.(b)| Uint.(Signed(Times, a, b))

		## Would `a + b` on signed integers crash?
		plus_overflows_signed : Uint, Uint -> Claim
		plus_overflows_signed = |Uint.(a), Uint.(b)| Claim.(SignedOverflows(Plus, a, b))

		## Would `a - b` on signed integers crash?
		minus_overflows_signed : Uint, Uint -> Claim
		minus_overflows_signed = |Uint.(a), Uint.(b)| Claim.(SignedOverflows(Minus, a, b))

		## Would `a * b` on signed integers crash?
		times_overflows_signed : Uint, Uint -> Claim
		times_overflows_signed = |Uint.(a), Uint.(b)| Claim.(SignedOverflows(Times, a, b))

		## The same signed number at another width. Widening copies the sign
		## bit, as `I32.to_i64` does. Narrowing crashes when it does not fit;
		## `to_width_wrap` keeps the low bits instead, as `to_i8_wrap` does.
		to_width_signed : Uint, U8 -> Uint
		to_width_signed = |Uint.(a), width| Uint.(SignedResize(a, width))

		## `a < b` on signed integers: 200 in 8 bits is -56, so it is less
		## than 3 here and greater than 3 under `lt`.
		lt_signed : Uint, Uint -> Claim
		lt_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lt, a, b))

		## `a <= b` on signed integers.
		lte_signed : Uint, Uint -> Claim
		lte_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lte, a, b))

		## `a > b` on signed integers.
		gt_signed : Uint, Uint -> Claim
		gt_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lt, b, a))

		## `a >= b` on signed integers.
		gte_signed : Uint, Uint -> Claim
		gte_signed = |Uint.(a), Uint.(b)| Claim.(SignedCompare(Lte, b, a))

		## `a == b`, as a claim: `(v.x + v.y).eq(44)`.
		eq : Uint, Uint -> Claim
		eq = |Uint.(a), Uint.(b)| Claim.(Compare(Eq, a, b))

		## `a != b`, as a claim.
		neq : Uint, Uint -> Claim
		neq = |Uint.(a), Uint.(b)| Claim.(Not(Compare(Eq, a, b)))

		## `a < b`, as a claim.
		lt : Uint, Uint -> Claim
		lt = |Uint.(a), Uint.(b)| Claim.(Compare(Lt, a, b))

		## `a <= b`, as a claim.
		lte : Uint, Uint -> Claim
		lte = |Uint.(a), Uint.(b)| Claim.(Compare(Lte, a, b))

		## `a > b`, as a claim.
		gt : Uint, Uint -> Claim
		gt = |Uint.(a), Uint.(b)| Claim.(Compare(Lt, b, a))

		## `a >= b`, as a claim.
		gte : Uint, Uint -> Claim
		gte = |Uint.(a), Uint.(b)| Claim.(Compare(Lte, b, a))

		## Run a term that has no free variables left in it:
		## `(Solve.Uint.from_u8(250) + 6).eval() == Err(Overflow)`.
		eval : Uint -> Try(U64, Problem)
		eval = |Uint.(raw)| {
			t = Term.elaborate(raw)?
			match Term.eval(t, [])? {
				Word(number, _) => Ok(number)
				Bit(_) => Err(Malformed)
			}
		}

		## The number a solved free variable stands for. The records inside
		## `Found`, `Refuted` and `Crashes` hold nothing but such numbers, so
		## `v.x.value()` is how to take them out as `U64`s.
		##
		## Crashes on a term that still has free variables in it or that
		## overflows; use `eval` when that can happen.
		value : Uint -> U64
		value = |Uint.(t)| match t {
			Const(number, _) => number
			Lit(number) => number
			_ => match eval(Uint.(t)) {
				Ok(number) => number
				Err(_) => {
					crash "Solve.Uint.value: the term has no value; use Uint.eval"
				}
			}
		}

		## `eval`, with the number read as a signed integer of its width.
		eval_signed : Uint -> Try(I64, Problem)
		eval_signed = |Uint.(raw)| {
			t = Term.elaborate(raw)?
			match Term.eval(t, [])? {
				Word(number, width) => match Term.signed_resized(number, width, 64) {
					Ok(wide) => Ok(wide.to_i64_wrap())
					Err(Overflow) => Err(Overflow)
				}
				Bit(_) => Err(Malformed)
			}
		}

		## `value`, with the number read as a signed integer of its width: a
		## solved 8-bit free variable holding 255 is -1. Crashes like `value`.
		value_signed : Uint -> I64
		value_signed = |number| match eval_signed(number) {
			Ok(signed) => signed
			Err(_) => {
				crash "Solve.Uint.value_signed: the term has no value or no width; use Uint.eval_signed"
			}
		}

		## Use `==` only on solved values. Comparing syntax to a literal while
		## building a formula would silently choose a concrete branch.
		is_eq : Uint, Uint -> Bool
		is_eq = |Uint.(a), Uint.(b)| {
			reject_open_equality(a, b)
			match (a, b) {
				(Const(x, _), Lit(y)) => x == y
				(Lit(x), Const(y, _)) => x == y
				_ => a == b
			}
		}

		## How `Str.inspect` and a failing `expect` show a term: a solved
		## number as its digits.
		to_inspect : Uint -> Str
		to_inspect = |Uint.(t)| match t {
			Const(number, _) => number.to_str()
			Lit(number) => number.to_str()
			_ => Str.inspect(t)
		}

		## Logical left shift by a symbolic `count` (taken modulo the width of
		## `a`, matching Roc `shl_wrap`). `count` may have any width `1..=64`.
		shl_by : Uint, Uint -> Uint
		shl_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(Left, a, count))

		## Right shift by a symbolic `count` (taken modulo the width of `a`),
		## filling with zeros, as `shr_wrap` does on `U8` to `U64`. On `I8` to
		## `I64` Roc copies the sign bit, which this does not. `count` may have
		## any width `1..=64`.
		shr_by : Uint, Uint -> Uint
		shr_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(Right, a, count))

		## Bit rotation left by `count % width(a)`. `count` may have any width
		## `1..=64`.
		rotl_by : Uint, Uint -> Uint
		rotl_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(RotateLeft, a, count))

		## Bit rotation right by `count % width(a)`. `count` may have any width
		## `1..=64`.
		rotr_by : Uint, Uint -> Uint
		rotr_by = |Uint.(a), Uint.(count)| Uint.(ShiftBy(RotateRight, a, count))

		## Slice bits `[lo, hi)` (zero-indexed, inclusive-exclusive), yielding
		## width `hi - lo`. Fails elaboration with `Err(BadWidth)` when
		## `lo >= hi` or `hi > width(a)`. Zero SAT clauses.
		bits : Uint, U8, U8 -> Uint
		bits = |Uint.(a), lo, hi| Uint.(Bits(a, lo, hi))

		## Concatenate two sized `Uint` values (`hi` in high bits, `lo` in low
		## bits). Fails elaboration with `Err(BadWidth)` if combined width
		## exceeds 64, or `Err(Malformed)` on unsized literals. Zero SAT clauses.
		concat : Uint, Uint -> Uint
		concat = |Uint.(hi), Uint.(lo)| Uint.(Concat(hi, lo))

		## Count leading zero bits, returning the same width as `a`.
		clz : Uint -> Uint
		clz = |Uint.(a)| Uint.(BitCount(Clz, a))

		## Count trailing zero bits, returning the same width as `a`.
		ctz : Uint -> Uint
		ctz = |Uint.(a)| Uint.(BitCount(Ctz, a))

		## Population count (number of 1 bits), returning the same width as `a`.
		popcount : Uint -> Uint
		popcount = |Uint.(a)| Uint.(BitCount(Popcount, a))

		## Signed truncating division (matching Roc `I8`..`I64`). Crashes on
		## zero divisor (`DivByZero`) and `I_MIN // -1` (`Overflow`).
		div_signed : Uint, Uint -> Uint
		div_signed = |Uint.(a), Uint.(b)| Uint.(SignedDiv(Div, a, b))

		## Signed remainder (matching Roc `I8`..`I64`). Crashes on zero divisor
		## (`DivByZero`). The remainder `I_MIN % -1` is zero.
		rem_signed : Uint, Uint -> Uint
		rem_signed = |Uint.(a), Uint.(b)| Uint.(SignedDiv(Rem, a, b))
	}

	## A statement for the solver about free variables, built from comparisons
	## such as `v.lo.lte(v.hi)` and combined with `implies`, `Solve.all` and
	## the rest. A claim is what `find` and `prove` take, and a free variable
	## declared with `Solve.bool` is one too.
	Claim :: Term.{

		## Preserve a Boolean expression when deriving the shape of a symbolic
		## state or event.
		encoder_for : SymbolicShape.Format -> (Claim, List(SymbolicShape.Token) -> Try(List(SymbolicShape.Token), []))
		encoder_for = |_| |Claim.(t), out| Ok(out.append(SymbolicShape.bit(t)))

		## Decode a symbolic Boolean leaf from a `SymbolicShape` token stream.
		parser_for : SymbolicFormat -> (SymbolicState -> Try({ value : Claim, rest : SymbolicState }, SymbolicParseError))
		parser_for = |_| |state| {
			read = SymbolicShape.take_bit(state)?
			Ok({ value: Claim.(read.value), rest: read.rest })
		}

		## Compile-time checked DSL literal for a `Claim`.
		from_quote : Str -> Try(Claim, [BadQuotedBytes(Str)])
		from_quote = |src| match SolveDsl.compile_claim([src]) {
			Ok(ast) => Ok(Claim.(SolveDsl.eval_claim(ast, [])))
			Err(msg) => Err(BadQuotedBytes(msg))
		}

		## Compile-time checked interpolated DSL literal for a `Claim`.
		from_interpolation : List(Str) -> Try((Iter(Uint) -> Claim), [InvalidInterpolation(Str)])
		from_interpolation = |parts| match SolveDsl.compile_claim(parts) {
			Ok(ast) => Ok(|iter| Claim.(SolveDsl.eval_claim(ast, List.from_iter(iter).map(|Uint.(t)| t))))
			Err(msg) => Err(InvalidInterpolation(msg))
		}

		## Equality of closed claims. Use `iff` on free variables.
		is_eq : Claim, Claim -> Bool
		is_eq = |Claim.(a), Claim.(b)| {
			reject_open_equality(a, b)
			a == b
		}

		## `!a`.
		not : Claim -> Claim
		not = |Claim.(a)| Claim.(Not(a))

		## `!a or b`: whenever `a` is true, `b` is too. `b` is only evaluated
		## when `a` is true, so `v.y.neq(0).implies((v.x // v.y).lte(v.x))`
		## never divides by zero.
		implies : Claim, Claim -> Claim
		implies = |Claim.(a), Claim.(b)| Claim.(Implies(a, b))

		## Both are true or both are false: `trick(x).iff(definition(x))`
		## says two ways of stating a rule agree.
		iff : Claim, Claim -> Claim
		iff = |Claim.(a), Claim.(b)| Claim.(Same(a, b))

		## `a and b`. `Solve.all` takes any number of claims.
		both : Claim, Claim -> Claim
		both = |Claim.(a), Claim.(b)| Claim.(All([a, b]))

		## `a or b`. `Solve.any` takes any number of claims.
		either : Claim, Claim -> Claim
		either = |Claim.(a), Claim.(b)| Claim.(Any([a, b]))

		## The same claim, to be worked out once however often it is used.
		## See "Sharing" at the top of this module.
		shared : Claim -> Claim
		shared = |Claim.(a)| Claim.(Term.shared(a))

		## Run a claim that has no free variables left in it:
		## `Solve.Uint.from_u8(3).lt(4).eval() == Ok(Bool.True)`.
		eval : Claim -> Try(Bool, Problem)
		eval = |Claim.(raw)| {
			t = Term.elaborate(raw)?
			answer = Term.holds(t, [])?
			Ok(answer)
		}

		## The answer a solved truth value stands for: `v.urgent.value()` on
		## a `Found` record. Crashes like `Uint.value`.
		value : Claim -> Bool
		value = |Claim.(t)| match t {
			Truth(answer) => answer
			_ => match eval(Claim.(t)) {
				Ok(answer) => answer
				Err(_) => {
					crash "Solve.Claim.value: the term has no value; use Claim.eval"
				}
			}
		}

		## How `Str.inspect` and a failing `expect` show a claim: a solved
		## truth value as `True` or `False`.
		to_inspect : Claim -> Str
		to_inspect = |Claim.(t)| match t {
			Truth(answer) => if answer {
				"True"
			} else {
				"False"
			}
			_ => Str.inspect(t)
		}
	}

	## Compile-time checked boolean DSL literal whose `${...}` holes are
	## [`Claim`](#Solve.Claim) values. Convert back with [`logic`](#Solve.logic)
	## or [`to_claim`](#Solve.Prop.to_claim).
	Prop :: Term.{

		## Compile-time checked boolean DSL literal with no interpolations.
		from_quote : Str -> Try(Prop, [BadQuotedBytes(Str)])
		from_quote = |src| match SolveDsl.compile_prop([src]) {
			Ok(ast) => Ok(Prop.(SolveDsl.eval_prop(ast, [])))
			Err(msg) => Err(BadQuotedBytes(msg))
		}

		## Compile-time checked interpolated boolean DSL literal accepting `Claim` holes.
		from_interpolation : List(Str) -> Try((Iter(Claim) -> Prop), [InvalidInterpolation(Str)])
		from_interpolation = |parts| match SolveDsl.compile_prop(parts) {
			Ok(ast) => Ok(|iter| Prop.(SolveDsl.eval_prop(ast, List.from_iter(iter).map(|Claim.(t)| t))))
			Err(msg) => Err(InvalidInterpolation(msg))
		}

		## Unwrap a compiled `Prop` into a [`Claim`](#Solve.Claim).
		to_claim : Prop -> Claim
		to_claim = |Prop.(t)| Claim.(t)
	}

	## Why a question could not be answered.
	##
	## - `GaveUp` means a question without a budget of its own spent
	##   `default_budget` and stopped: the claim is neither proved nor
	##   refuted, and the record says what was spent.
	## - `Overflow` and `DivByZero` come only from running a term on values
	##   (`evaluate`, `eval`): Roc would crash there.
	## - `WidthMismatch`, `LiteralTooLarge`, `BadWidth`, `BadRange`,
	##   `Unbound` and `Malformed` say the terms themselves are ill-formed,
	##   whatever the values: `v.x.lt(v.y)` with an 8-bit `x` and a 16-bit `y`
	##   is `WidthMismatch({ left: 8, right: 16 })`.
	## - `NoSuchExtra` means an `ask` assumed an extra claim the prepared
	##   claim does not have.
	## - `UnreferencedSymbolic` means a `prove_and_check*` claim did not
	##   reference its bound symbolic expression argument.
	## - `OutOfBounds` means `Solve.select` indexed at or past the list length.
	## - `InvalidProof` means the checker read the solver's proof and found a
	##   wrong step. A proof that is only too large is not a `Problem`.
	## - `InvalidProof`, `Solver` and `Disagreement` are bugs in roc-star, not
	##   in the claim.
	Problem : [
		Overflow,
		DivByZero,
		OutOfBounds,
		WidthMismatch({ left : U8, right : U8 }),
		LiteralTooLarge({ literal : U64, width : U8 }),
		BadWidth(U8),
		BadRange({ lo : U64, hi : U64, width : U8 }),
		Unbound(U64),
		NoSuchExtra(U64),
		UnreferencedSymbolic,
		Malformed,
		GaveUp(Effort),
		Solver([ZeroLiteral, LiteralOutOfRange(I32), UnknownVariable(I32), VariableLimit]),
		InvalidProof(U64),
		Disagreement,
	]

	# -- Building terms ------------------------------------------------------

	## A number known only when the program runs, as a literal: it takes the
	## width of what it meets, like `1` in `x + 1`. `v.x.lt(Solve.num(limit))`
	## compares with a `U64` variable.
	num : U64 -> Uint
	num = |value| Uint.(Lit(value))

	## A `Bool` as a claim: `Solve.truth(strict).implies(...)` switches part
	## of a claim on with an ordinary value.
	truth : Bool -> Claim
	truth = |value| Claim.(Truth(value))

	## Every claim is true. Later claims are only evaluated while the earlier
	## ones are true, as with `and`: `Solve.all([v.y.neq(0), (v.x // v.y).eq(3)])`.
	all : List(Claim) -> Claim
	all = |claims| Claim.(All(claims.map(|Claim.(t)| t)))

	## At least one claim is true. Later claims are only evaluated while the
	## earlier ones are false, as with `or`: `Solve.any([v.x.eq(7), v.x.eq(12)])`.
	any : List(Claim) -> Claim
	any = |claims| Claim.(Any(claims.map(|Claim.(t)| t)))

	## `if condition { then } else { otherwise }` on numbers. Only the chosen
	## side is evaluated: `Solve.if_else(v.a.gt(v.b), v.a, v.b)` is the larger.
	if_else : Claim, Uint, Uint -> Uint
	if_else = |Claim.(condition), Uint.(then), Uint.(otherwise)| Uint.(Choose(condition, then, otherwise))

	## `if condition { then } else { otherwise }` on claims.
	if_else_claim : Claim, Claim, Claim -> Claim
	if_else_claim = |Claim.(condition), Claim.(then), Claim.(otherwise)| Claim.(Choose(condition, then, otherwise))

	## Symbolic table lookup. Crashes (`OutOfBounds`) when `idx >= items.len()`.
	## Fails elaboration with `Err(Malformed)` when `items == []`.
	select : List(Uint), Uint -> Uint
	select = |items, Uint.(idx)| Uint.(Select(items.map(|Uint.(t)| t), idx))

	## Symbolic table lookup returning `fallback` when `idx >= items.len()`
	## or when `items == []`. Untaken elements cannot fault.
	select_or : List(Uint), Uint, Uint -> Uint
	select_or = |items, Uint.(idx), Uint.(fallback)| Uint.(SelectOr(items.map(|Uint.(t)| t), idx, fallback))

	## Return a new fixed-length list with element `idx` replaced by `value`
	## (unchanged if `idx >= items.len()`). `items == []` fails elaboration with
	## `Err(Malformed)`.
	update : List(Uint), Uint, Uint -> List(Uint)
	update = |items, Uint.(idx), Uint.(val)| Term.update(items.map(|Uint.(t)| t), idx, val).map(|t| Uint.(t))

	## Share a compound `Uint` expression once and pass the shared handle to
	## `body`. Every use inside `body` reuses one elaboration definition without
	## duplicating the circuit.
	let_ : Uint, (Uint -> a) -> a
	let_ = |Uint.(raw), body| body(Uint.(share_non_atomic(raw)))

	## Share a compound `Claim` expression once and pass the shared handle to
	## `body`.
	let_claim : Claim, (Claim -> a) -> a
	let_claim = |Claim.(raw), body| body(Claim.(share_non_atomic(raw)))

	## Convert a compile-time checked boolean [`Prop`](#Solve.Prop) literal into a [`Claim`](#Solve.Claim).
	logic : Prop -> Claim
	logic = |Prop.(t)| Claim.(t)

	# -- Declaring free variables --------------------------------------------

	## A description of the free variables of a question, giving a value of
	## type `v` to state claims about. Combine several with the record builder:
	##
	## ```roc
	## { start: Solve.u16, count: Solve.u16_in(1, 512), urgent: Solve.bool }.Solve
	## ```
	##
	## The same description hands the claim a record of free variables, and
	## hands back the same record with numbers filled in inside `Found`,
	## `Refuted` and `Crashes`. Free variables are numbered in the order the
	## fields are written, which is the order `find_near` and `evaluate` take
	## values in.
	Vars(v) :: (Source -> { value : v, source : Source })

	## Type-only name for the platform's symbolic structural codec marker. Roc
	## resolves this through `encoder_for : _` derivation; applications need no
	## codec value.
	SymbolicFormat : SymbolicShape.Format

	## Type-only name for an encoded symbolic shape token. Normal types opt in
	## with `encoder_for : _` rather than constructing tokens directly.
	SymbolicToken : SymbolicShape.Token

	## Type-only name for the decoder cursor used by derived symbolic parsers.
	## Normal types opt in with `parser_for : _` rather than inspecting state directly.
	SymbolicState : SymbolicShape.State

	## Errors returned by derived symbolic shape decoding and structural helpers.
	SymbolicParseError : SymbolicShape.ParseError

	## Structural symbolic records, tuples, lists and tagged payloads.
	## Nominal wrappers must opt into structural derivation with `encoder_for : _`.
	a.Symbolic : where [a.encoder_for : SymbolicFormat -> (a, List(SymbolicToken) -> Try(List(SymbolicToken), []))]

	## Structural symbolic decoding for [`derive_choose`](#Solve.derive_choose),
	## [`derive_share`](#Solve.derive_share), and `Model.symbolic_step`. Kept
	## separate from [`Symbolic`](#Solve.Symbolic) so existing callers that only
	## implement `encoder_for` remain compatible.
	a.SymbolicDecode : where [a.parser_for : SymbolicFormat -> (SymbolicState -> Try({ value : a, rest : SymbolicState }, SymbolicParseError))]

	## Leaf sort recorded in a derived [`Schema`](#Solve.Schema).
	FieldSort : SymbolicShape.FieldSort

	## Position, width, and bounds of one named field in a derived [`Schema`](#Solve.Schema).
	FieldInfo : SymbolicShape.FieldInfo

	## Flat dotted-path schema extracted from a canonical `Vars(v)` declaration.
	Schema : SymbolicShape.Schema

	## Extract a flat dotted-path [`Schema`](#Solve.Schema) from a canonical `Vars(v)` declaration.
	schema_of : Vars(v) -> Try(Schema, [NonCanonicalSchema, MissingDecl(U64), BadLeafWidth(U8)]) where [v.Symbolic]
	schema_of = |Vars.(declare)| {
		built = declare(symbolic)
		tokens = encode_symbolic(built.value)
		SymbolicShape.extract_schema(tokens, built.source.decls)
	}

	## Compile a boolean DSL rule against the dotted-path schema of `vars`.
	## Validation runs eagerly when called; the returned closure verifies runtime
	## token shape before evaluating leaf terms by `leaf_slot`.
	compile_rule : Vars(v), Str -> Try((v -> Claim), [InvalidRule(Str)]) where [v.Symbolic]
	compile_rule = |vars, src| {
		schema = match schema_of(vars) {
			Ok(sc) => sc
			Err(err) => return Err(InvalidRule("invalid schema: ${Str.inspect(err)}"))
		}
		schema_env = build_schema_env(schema)
		ast = match SolveDsl.compile_rule_with_schema(src, schema_env, schema.paths) {
			Ok(compiled) => compiled
			Err(msg) => return Err(InvalidRule(msg))
		}
		Ok(
			|v| match SymbolicShape.check_runtime_shape(schema.tokens, encode_symbolic(v)) {
				Ok(leaves) => Claim.(SolveDsl.eval_with_leaves(ast, leaves))
				Err(msg) => crash "Solve.rule: input shape mismatch (${msg})"
			},
		)
	}

	## Compile a numeric DSL expression against the dotted-path schema of `vars`.
	## Validation runs eagerly when called; the returned closure verifies runtime
	## token shape before evaluating leaf terms by `leaf_slot`.
	compile_term : Vars(v), Str -> Try((v -> Uint), [InvalidRule(Str)]) where [v.Symbolic]
	compile_term = |vars, src| {
		schema = match schema_of(vars) {
			Ok(sc) => sc
			Err(err) => return Err(InvalidRule("invalid schema: ${Str.inspect(err)}"))
		}
		schema_env = build_schema_env(schema)
		ast = match SolveDsl.compile_term_with_schema(src, schema_env, schema.paths) {
			Ok(compiled) => compiled
			Err(msg) => return Err(InvalidRule(msg))
		}
		Ok(
			|v| match SymbolicShape.check_runtime_shape(schema.tokens, encode_symbolic(v)) {
				Ok(leaves) => Uint.(SolveDsl.eval_with_leaves(ast, leaves))
				Err(msg) => crash "Solve.term: input shape mismatch (${msg})"
			},
		)
	}

	## Convenience wrapper around [`compile_rule`](#Solve.compile_rule) that crashes on `Err(InvalidRule(msg))`.
	rule : Vars(v), Str -> (v -> Claim) where [v.Symbolic]
	rule = |vars, src| match compile_rule(vars, src) {
		Ok(fn) => fn
		Err(InvalidRule(msg)) => crash "Solve.rule: ${msg}"
	}

	## Convenience wrapper around [`compile_term`](#Solve.compile_term) that crashes on `Err(InvalidRule(msg))`.
	term : Vars(v), Str -> (v -> Uint) where [v.Symbolic]
	term = |vars, src| match compile_term(vars, src) {
		Ok(fn) => fn
		Err(InvalidRule(msg)) => crash "Solve.term: ${msg}"
	}

	## Derive a structural conditional selection (`Choose`) across matching
	## `Word` and `Bit` leaves. Returns `Err(ShapeMismatch(_))` if shapes or
	## tag constructors differ.
	derive_choose : Claim, a, a -> Try(a, SymbolicParseError)
		where [a.Symbolic, a.SymbolicDecode]
	derive_choose = |Claim.(cond), left, right| {
		chosen = SymbolicShape.choose_tokens(cond, encode_symbolic(left), encode_symbolic(right))?
		SymbolicShape.decode_tokens(chosen)
	}

	## Derive a structural `share` by wrapping every `Word` and `Bit` leaf in `Term.shared`.
	derive_share : a -> Try(a, SymbolicParseError)
		where [a.Symbolic, a.SymbolicDecode]
	derive_share = |value|
		SymbolicShape.decode_tokens(SymbolicShape.share_tokens(encode_symbolic(value)))

	## Derive a `Fuzz.Generator(List(U64))` directly from the bounds declared in `vars`.
	generator_of : Vars(v) -> Try(Fuzz.Generator(List(U64)), Problem)
	generator_of = |Vars.(declare)| {
		decls = declare(symbolic).source.decls
		for decl in decls {
			match decl.sort {
				Number(width) => {
					Term.good_width(width)?
					if decl.lo > decl.hi or decl.hi > Term.mask(width) {
						return Err(BadRange({ lo: decl.lo, hi: decl.hi, width }))
					}
				}
				Flag => {
					if decl.lo > decl.hi or decl.hi > 1 {
						return Err(BadRange({ lo: decl.lo, hi: decl.hi, width: 1 }))
					}
				}
			}
		}
		Ok(
			|state0| {
				var $state = state0
				var $vals = List.with_capacity(decls.len())
				for decl in decls {
					draw = $state.u64_in_inclusive_range(decl.lo, decl.hi)
					$vals = $vals.append(draw.value)
					$state = draw.state
				}
				{ value: $vals, state: $state }
			},
		)
	}

	## Extract one `U64` per declared free variable by walking the schema and
	## concrete value token streams in lockstep. Rejects container mismatches,
	## width mismatches, `Lit`, `Shared`, open variables, and compound terms
	## with `Err(Malformed)`.
	values_of : Vars(v), v -> Try(List(U64), Problem)
		where [v.Symbolic]
	values_of = |Vars.(declare), value| {
		declared = declare(symbolic)
		schema = encode_symbolic(declared.value)
		actual = encode_symbolic(value)
		SymbolicShape.extract_values(schema, declared.source.decls, actual)
	}

	## The domain of a symbolic model value. Each free variable must occupy
	## exactly one leaf, so the declared bounds describe the entire image.
	## An arbitrary transformation can omit values even for unbounded inputs.
	Domain(v) : {
		valid : Bool,
		member : v -> Claim,
		equal : v, v -> Claim,
		successor : Uint, List(v), v -> Claim,
		settle : v -> Try({ value : v, numbers : List(U64) }, [Malformed]),
	}

	## Derive membership, equality and successor checks from a declaration.
	## Check `valid` before using them. A declaration that transforms, duplicates
	## or drops a free variable cannot describe a structural model domain.
	## `settle` runs a value that has no free variables, and gives it back made
	## of plain numbers, which it also lists.
	domain : Vars(v) -> Domain(v) where [v.Symbolic]
	domain = |Vars.(declare)| {
		built = declare(symbolic)
		schema = encode_symbolic(built.value)
		decls = built.source.decls
		{
			valid: SymbolicShape.canonical(schema, decls.len()),
			member: |v| Claim.(SymbolicShape.member(schema, decls, encode_symbolic(v))),
			equal: |a, b| Claim.(SymbolicShape.equal(encode_symbolic(a), encode_symbolic(b))),
			successor: |Uint.(tag), branches, result| Claim.(SymbolicShape.successor(schema, decls, tag, branches.map(encode_symbolic), encode_symbolic(result))),
			settle: |v| {
				numbers = SymbolicShape.settle(schema, decls, encode_symbolic(v))?
				Ok({ value: fill(Vars.(declare), numbers), numbers })
			},
		}
	}

	## Declare zero free variables and yield a fixed value. Useful for unit
	## tags in symbolic state machines and constant builders.
	pure : v -> Vars(v)
	pure = |value| Vars.(|source| { value, source })

	## Extract the fixed value of a 0-free-variable `Vars(v)` description
	## without invoking the SAT solver. Returns `Err(Malformed)` if `vars`
	## declares any free variables.
	extract_pure : Vars(v) -> Try(v, Problem)
	extract_pure = |Vars.(declare)| {
		declared = declare(symbolic)
		if declared.source.decls.is_empty() {
			Ok(fill(Vars.(declare), []))
		} else {
			Err(Malformed)
		}
	}

	## Return `Bool.True` if any declared variable in `vars` has a tighter
	## range than its full bit-width (`lo > 0` or `hi < Term.mask(width)`).
	has_bounded_decls : Vars(v) -> Bool
	has_bounded_decls = |Vars.(vars)| {
		declared = vars(symbolic)
		declared.source.decls.any(
			|decl| match decl.sort {
				Number(width) => decl.lo > 0 or decl.hi < Term.mask(width)
				Flag => decl.lo > 0 or decl.hi < 1
			},
		)
	}

	## What the record builder `{ ... }.Solve` calls to combine two fields.
	## It is rarely called by name.
	map2 : Vars(a), Vars(b), (a, b -> c) -> Vars(c)
	map2 = |Vars.(first), Vars.(second), combine| Vars.(
		|source| {
			left = first(source)
			right = second(left.source)
			{ value: combine(left.value, right.value), source: right.source }
		},
	)

	## Change the value a description gives, for example to a tuple or to a
	## nominal type. A single free variable needs it to become a record:
	## `Solve.map(Solve.u8, |x| { x: x })`.
	map : Vars(a), (a -> b) -> Vars(b)
	map = |Vars.(vars), change| Vars.(
		|source| {
			made = vars(source)
			{ value: change(made.value), source: made.source }
		},
	)

	## A free variable of `width` bits, anywhere from `lo` to `hi` inclusive.
	##
	## A narrow range in a wide type is cheap: `Solve.uint_in(64, 0, 999)`
	## behaves like a `U64` in arithmetic but gives the solver only ten bits to
	## choose.
	uint_in : U8, U64, U64 -> Vars(Uint)
	uint_in = |width, lo, hi| Vars.(
		|source| {
			id = source.decls.len()
			value = if source.concrete {
				Uint.(Const(source.solved.get(id) ?? 0, width))
			} else {
				Uint.(Var(id, width))
			}
			{ value, source: { ..source, decls: source.decls.append({ sort: Number(width), lo, hi }) } }
		},
	)

	## A free variable of `width` bits, for widths Roc has no type for:
	## `Solve.uint(4)` is a number from 0 to 15.
	uint : U8 -> Vars(Uint)
	uint = |width| uint_in(width, 0, Term.mask(width))

	## A free variable that behaves like a `U8`:
	## `{ lo: Solve.u8, hi: Solve.u8 }.Solve`.
	u8 : Vars(Uint)
	u8 = uint(8)

	## A free variable that behaves like a `U16`.
	u16 : Vars(Uint)
	u16 = uint(16)

	## A free variable that behaves like a `U32`.
	u32 : Vars(Uint)
	u32 = uint(32)

	## A free variable that behaves like a `U64`.
	u64 : Vars(Uint)
	u64 = uint(64)

	## An 8-bit free variable from `lo` to `hi` inclusive: `Solve.u8_in(1, 100)`.
	u8_in : U64, U64 -> Vars(Uint)
	u8_in = |lo, hi| uint_in(8, lo, hi)

	## A 16-bit free variable from `lo` to `hi` inclusive.
	u16_in : U64, U64 -> Vars(Uint)
	u16_in = |lo, hi| uint_in(16, lo, hi)

	## A 32-bit free variable from `lo` to `hi` inclusive.
	u32_in : U64, U64 -> Vars(Uint)
	u32_in = |lo, hi| uint_in(32, lo, hi)

	## A 64-bit free variable from `lo` to `hi` inclusive:
	## `Solve.u64_in(0, 999_999)` is a counter that stays below a million and costs the solver 20 bits.
	u64_in : U64, U64 -> Vars(Uint)
	u64_in = |lo, hi| uint_in(64, lo, hi)

	## `count` free variables of the same kind, declared one after another, as
	## a list: `Solve.several(Solve.u8, 8)` is eight bytes.
	several : Vars(item), U64 -> Vars(List(item))
	several = |Vars.(one), count| Vars.(
		|source| {
			var $source = source
			var $items = List.with_capacity(count)
			var $made = 0
			while $made < count {
				next = one($source)
				$items = $items.append(next.value)
				$source = next.source
				$made = $made + 1
			}
			{ value: $items, source: $source }
		},
	)

	## A free variable that is a truth value, a `Claim`: `{ urgent: Solve.bool }.Solve`.
	bool : Vars(Claim)
	bool = Vars.(
		|source| {
			id = source.decls.len()
			value = if source.concrete {
				Claim.(Truth((source.solved.get(id) ?? 0) != 0))
			} else {
				Claim.(Flag(id))
			}
			{ value, source: { ..source, decls: source.decls.append({ sort: Flag, lo: 0, hi: 1 }) } }
		},
	)

	# -- Asking questions ----------------------------------------------------

	## What answering a question cost, in the solver's own counters. The counters depend
	## only on the question, never on the machine or the build, so a budget
	## that is enough once is enough every time. `conflicts` is what a budget
	## counts.
	Effort : { conflicts : U64, decisions : U64, propagations : U64, restarts : U64 }

	## The budget of the questions that do not take one: a million conflicts,
	## which an optimised build spends in about a minute. When the number was
	## chosen, the hardest proof in roc-star's own tests needed 22,562.
	default_budget : U64
	default_budget = 1_000_000

	## A budget that never runs out, for `prove_within` and the other
	## `_within` forms: the answer comes when the solver's does, which for a
	## hard question may be never.
	no_limit : U64
	no_limit = Engine.no_limit

	## Binary LRAT proof certification policy for suite claims and detailed queries.
	## - `Off`: skip Binary LRAT proof logging and verification.
	## - `Auto`: certify automatically when the CNF stays within
	##   `auto_certify_max_clauses` (and `auto_certify_max_conflicts` when
	##   certifying an unexpected UNSAT search).
	## - `Always`: always log and verify a Binary LRAT proof on UNSAT.
	Certify : [Off, Auto, Always]

	## Maximum CNF clause count for automatic Binary LRAT certification under `Auto`.
	auto_certify_max_clauses : U64
	auto_certify_max_clauses = 60_000

	## Maximum solver conflicts for post-hoc automatic Binary LRAT certification of
	## unexpected UNSAT `find` / `ask` results under `Auto`.
	auto_certify_max_conflicts : U64
	auto_certify_max_conflicts = 10_000

	## Options for [`prove_detailed_with`](#Solve.prove_detailed_with) and
	## [`find_detailed_with`](#Solve.find_detailed_with).
	##
	## `check_premises` is for proofs: `Bool.False` skips the search for values
	## that satisfy the premises, so an impossible premise gives `Proved`. Turn
	## it off only when something else checks them.
	DetailedOptions := {
		budget : U64 ?? default_budget,
		certify : Certify ?? Off,
		check_premises : Bool ?? Bool.True,
	}

	## Why the premises of a claim were not all checked: `checked_paths` were
	## shown to be possible, but the claim has more than 32 premise paths
	## (`capped`), has premises in the positions listed in `unsupported`, or
	## has a premise that is literally false beside other obligations
	## (`disabled`).
	UncheckedPremises : { effort : Effort, checked_paths : U64, capped : Bool, unsupported : List(Str), disabled : Bool }

	## Values that make the claim hold, or `None` when there are none. Which
	## values, when there are several, is the solver's choice: the same every
	## time, but nothing more is promised. `find_near` promises more.
	##
	## ```roc
	## Solve.find({ x: Solve.u8, y: Solve.u8 }.Solve, |v| Solve.all([v.x.lt(v.y), v.y.lt(v.x)])) == Ok(None)
	## ```
	##
	## Gives up after `default_budget` conflicts with `Err(GaveUp(effort))`.
	find : Vars(v), (v -> Claim) -> Try([Found(v), None], Problem)
	find = |vars, claim| find_near(vars, claim, [])

	## `find` within a budget of conflicts. `GaveUp` means the budget ran out
	## before the solver found values or showed there are none.
	find_within : Vars(v), (v -> Claim), U64 -> Try([Found(v), None, GaveUp(Effort)], Problem)
	find_within = |vars, claim, budget| find_near_within(vars, claim, [], budget)

	## Like `find`, steered towards the proposed values: one per free
	## variable, in the order the free variables were declared. A fuzzer's
	## bytes can propose and the solver repairs what does not fit.
	##
	## ```roc
	## Solve.find_near({ x: Solve.u16, y: Solve.u16 }.Solve, |v| v.x.lt(v.y), [1000, 2000]) == Ok(Found({ x: 1000, y: 2000 }))
	## ```
	##
	## The answer is fixed by the claim and the proposals, by this rule. Of
	## all the values that make the claim hold:
	##
	## - Earlier free variables win. The first free variable gets the value
	##   nearest its proposal that any solution has. The second gets the nearest value it
	##   can have beside that one, and so on through the proposals.
	## - Within a number, high bits win. The nearest value is the one whose
	##   highest bit that differs from the proposal is as low as possible;
	##   among those, the one whose next differing bit is as low as possible;
	##   and so on. In one line: `value xor proposal`, read as a number, is as
	##   small as it can be.
	##
	## What follows from the rule:
	##
	## - Proposals that already make the claim hold come back unchanged, and
	##   so does any leading part of them that some solution agrees with.
	## - For a free variable whose range starts at 0, proposing 0 gives the
	##   smallest value there is: all zeros give the smallest first free
	##   variable, then the smallest second free variable beside it, and so on.
	##   For a free variable that uses its whole width, proposing its largest number gives the largest.
	##   Neither holds for other ranges: there the bits of the end of the
	##   range decide.
	## - Each answer keeps the longest run of leading bits of its proposal
	##   that it can. In numbers: it lies in the smallest aligned power-of-two
	##   block around the proposal that holds a value the free variable can still
	##   take.
	## - It is not the solution at the smallest distance. With only 7 and 12
	##   possible, a proposal of 8 gives 12, which shares its top bit, though
	##   7 is one away.
	##
	## A proposal outside a free variable's range is first moved to the
	## nearest end of the range. A truth value is proposed as 0 or anything
	## else. Free variables past the end of the proposals are the solver's choice, as in `find`.
	##
	## The solver has to settle the proposed bits in this order, so a steered
	## question can take many times longer than `find`, or less. Gives up after
	## `default_budget` conflicts with `Err(GaveUp(effort))`.
	find_near : Vars(v), (v -> Claim), List(U64) -> Try([Found(v), None], Problem)
	find_near = |vars, claim, proposed| match find_near_within(vars, claim, proposed, default_budget)? {
		Found(values) => Ok(Found(values))
		None => Ok(None)
		GaveUp(spent) => Err(GaveUp(spent))
	}

	## `find_near` within a budget of conflicts.
	find_near_within : Vars(v), (v -> Claim), List(U64), U64 -> Try([Found(v), None, GaveUp(Effort)], Problem)
	find_near_within = |vars, claim, proposed, budget| {
		compiled = compile(vars, claim, |_| [])?
		match Engine.one_within(compiled, Holding, proposed, budget)? {
			Values(values) => Ok(Found(fill(vars, values)))
			Nothing => Ok(None)
			GaveUp(spent) => Ok(GaveUp(spent))
		}
	}

	## What [`prove`](#Solve.prove) answers about a claim. Only `Proved` says
	## that the claim holds and that its premises can be met.
	Verdict(v) : [Proved, Vacuous({ effort : Effort }), Incomplete(UncheckedPremises), Refuted(v), Crashes(v)]

	## Does the claim hold for every value of its free variables?
	##
	## `Proved` means it does, and that some values satisfy its premises.
	## `Refuted` carries values that make it false, and `Crashes` values on
	## which evaluating it overflows or divides by zero. The example at the
	## top of this module is a `Crashes`.
	##
	## `Vacuous` means that nothing breaks the claim, but one of its premises
	## can never hold, so the claim says nothing about your code. `Incomplete`
	## means that nothing breaks the claim, but its premises were not all
	## checked: see [`prove_checked`](#Solve.prove_checked).
	##
	## ```roc
	## Solve.prove(Solve.map(Solve.u8, |x| { x: x }), |v| v.x.lt(5).both(v.x.gt(10)).implies(v.x.eq(99)))
	## ```
	##
	## gives `Ok(Vacuous(_))`: no number is below 5 and above 10.
	##
	## The answer covers what the claim evaluates. A term runs only the parts
	## it needs: the other branch of an `if_else` and the other elements of a
	## `select` may crash. A Roc function computes a value where it is bound,
	## used or not. [`prove_and_check`](#Solve.prove_and_check) also runs the
	## compiled function.
	##
	## Gives up after `default_budget` conflicts with `Err(GaveUp(effort))`:
	## the claim is then neither proved nor refuted.
	prove : Vars(v), (v -> Claim) -> Try(Verdict(v), Problem)
	prove = |vars, claim| match prove_within(vars, claim, default_budget)? {
		Proved => Ok(Proved)
		Vacuous(cost) => Ok(Vacuous(cost))
		Incomplete(unchecked) => Ok(Incomplete(unchecked))
		Refuted(values) => Ok(Refuted(values))
		Crashes(values) => Ok(Crashes(values))
		GaveUp(spent) => Err(GaveUp(spent))
	}

	## `prove` within a budget of conflicts, shared by the proof and the check
	## of the premises. `GaveUp` means the budget ran out first: nothing is
	## known about the claim, and `effort` says what was spent. The budget is
	## exact: the solver stops at the conflict that uses it up, so
	## `effort.conflicts` is the budget.
	##
	## ```roc
	## Solve.prove_within({ a: Solve.uint(10), b: Solve.uint(10) }.Solve, |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)), 1_000)
	## ```
	##
	## gives `Ok(GaveUp({ conflicts: 1000, .. }))` quickly. The whole proof
	## takes 913,801 conflicts, about forty seconds of an optimised build.
	prove_within : Vars(v), (v -> Claim), U64 -> Try([Proved, Vacuous({ effort : Effort }), Incomplete(UncheckedPremises), Refuted(v), Crashes(v), GaveUp(Effort)], Problem)
	prove_within = |vars, claim, budget| match prove_checked({ vars, claim, budget })? {
		Proved(_) => Ok(Proved)
		Vacuous(cost) => Ok(Vacuous(cost))
		Incomplete(unchecked) => Ok(Incomplete(unchecked))
		Refuted(values) => Ok(Refuted(values))
		Crashes(values) => Ok(Crashes(values))
		GaveUp(spent) => Ok(GaveUp(spent))
	}

	## Like `prove_within`, also returning circuit bit, variable, clause, and
	## shared-definition counts alongside the effort spent.
	prove_detailed : Vars(v), (v -> Claim), U64 -> Try({ outcome : [Proved, Vacuous({ effort : Effort }), Incomplete(UncheckedPremises), Refuted(v), Crashes(v), GaveUp(Effort)], effort : Effort, bits : U64, vars : U64, clauses : U64, definitions : U64 }, Problem)
	prove_detailed = |vars, claim, budget| {
		res = prove_detailed_with(vars, claim, { budget, certify: Off })?
		Ok({
			outcome: res.outcome,
			effort: res.effort,
			bits: res.bits,
			vars: res.vars,
			clauses: res.clauses,
			definitions: res.definitions,
		})
	}

	## Like `prove_detailed`, with configurable `budget` and `certify` policy,
	## returning whether an UNSAT proof was Binary LRAT-certified and its step count.
	prove_detailed_with : Vars(v), (v -> Claim), DetailedOptions -> Try({ outcome : [Proved, Vacuous({ effort : Effort }), Incomplete(UncheckedPremises), Refuted(v), Crashes(v), GaveUp(Effort)], effort : Effort, bits : U64, vars : U64, clauses : U64, definitions : U64, certified : Bool, proof_steps : Try(U64, [NotCertified]) }, Problem)
	prove_detailed_with = |vars, claim, { budget, certify, check_premises }| {
		compiled = compile(vars, claim, |_| [])?
		stats = compiled_stats(compiled)
		solved = decide(compiled, Failing, [], [], budget, certify, should_certify_directly(certify, stats.clauses))?
		(outcome, spent) = match solved.answer {
			Nothing => if check_premises {
				match check_structural_vacuity(compiled, budget, solved.effort)? {
					VacuityVacuous(total) => (Vacuous({ effort: total }), total)
					VacuityGaveUp(total) => (GaveUp(total), total)
					VacuityOk(found) => match unchecked_premises(found) {
						Unchecked(gap) => (Incomplete(gap), found.effort)
						AllChecked => (Proved, found.effort)
					}
				}
			} else {
				(Proved, solved.effort)
			}
			GaveUp(gave_up_effort) => (GaveUp(gave_up_effort), solved.effort)
			Values(values) => match Term.holds(compiled.term, values) {
				Ok(_) => (Refuted(fill(vars, values)), solved.effort)
				Err(_) => (Crashes(fill(vars, values)), solved.effort)
			}
		}
		Ok({
			outcome,
			effort: spent,
			bits: stats.bits,
			vars: stats.vars,
			clauses: stats.clauses,
			definitions: stats.definitions,
			certified: solved.certified,
			proof_steps: solved.proof_steps,
		})
	}

	## Like `find_within`, also returning circuit bit, variable, clause, and
	## shared-definition counts alongside the effort spent.
	find_detailed : Vars(v), (v -> Claim), U64 -> Try({ outcome : [Found(v), None, GaveUp(Effort)], effort : Effort, bits : U64, vars : U64, clauses : U64, definitions : U64 }, Problem)
	find_detailed = |vars, claim, budget| {
		res = find_detailed_with(vars, claim, { budget, certify: Off })?
		Ok({
			outcome: res.outcome,
			effort: res.effort,
			bits: res.bits,
			vars: res.vars,
			clauses: res.clauses,
			definitions: res.definitions,
		})
	}

	## Like `find_detailed`, with configurable `budget` and `certify` policy,
	## returning whether an UNSAT (`None`) verdict was Binary LRAT-certified and its
	## step count.
	find_detailed_with : Vars(v), (v -> Claim), DetailedOptions -> Try({ outcome : [Found(v), None, GaveUp(Effort)], effort : Effort, bits : U64, vars : U64, clauses : U64, definitions : U64, certified : Bool, proof_steps : Try(U64, [NotCertified]) }, Problem)
	find_detailed_with = |vars, claim, { budget, certify, .. }| {
		compiled = compile(vars, claim, |_| [])?
		stats = compiled_stats(compiled)
		first = decide(compiled, Holding, [], [], budget, certify, certify == Always)?
		solved = if first.answer == Nothing and certify == Auto and stats.clauses <= auto_certify_max_clauses and first.effort.conflicts <= auto_certify_max_conflicts {
			replay = decide(compiled, Holding, [], [], budget, certify, Bool.True)?
			match replay.answer {
				Nothing => { ..first, certified: replay.certified, proof_steps: replay.proof_steps }
				Values(_) => return Err(Disagreement)
				GaveUp(_) => first
			}
		} else {
			first
		}
		outcome = match solved.answer {
			GaveUp(gave_up_effort) => GaveUp(gave_up_effort)
			Values(values) => Found(fill(vars, values))
			Nothing => None
		}
		Ok({
			outcome,
			effort: solved.effort,
			bits: stats.bits,
			vars: stats.vars,
			clauses: stats.clauses,
			definitions: stats.definitions,
			certified: solved.certified,
			proof_steps: solved.proof_steps,
		})
	}

	## Options for [`prove_checked`](#Solve.prove_checked).
	ProveCheckedSpec(v) := {
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		certify : Certify ?? Off,
	}

	## Prove `claim` and find values for up to 32 distinct premise paths.
	##
	## A premise is the left side of `implies`, the condition of an `if_else`
	## whose other branch is literally true, or a negated side of `either` or
	## `any` beside a side that is not negated: `p.not().either(q)` says what
	## `p.implies(q)` says. Paths run through conjunctions and nested premises.
	##
	## `Vacuous` means the premises of a path can never hold. `Incomplete`
	## reports the count checked and any cap, unsupported position or disabled
	## sibling that prevented a complete check. It also covers an `either` or
	## `any` with a side that is always true, such as `x.neq(y)`, where the
	## claim does not show whether that side was meant as a premise.
	##
	## `folded` says that the claim became true while its formula was built, as
	## `x.eq(x)` does. The solver had nothing to decide.
	##
	## Under `certify: Always`, a proof too large for the checker is `GaveUp`.
	prove_checked : ProveCheckedSpec(v) -> Try(
		[
			Proved({ witness : [Witness(v), NoPremises], checked_paths : U64, effort : Effort, certified : Bool, proof_steps : Try(U64, [NotCertified]), folded : Bool }),
			Vacuous({ effort : Effort }),
			Incomplete(UncheckedPremises),
			Refuted(v),
			Crashes(v),
			GaveUp(Effort),
		],
		Problem,
	)
	prove_checked = |{ vars, claim, budget, certify }| {
		compiled = compile(vars, claim, |_| [])?
		stats = compiled_stats(compiled)
		solved = decide(compiled, Failing, [], [], budget, certify, should_certify_directly(certify, stats.clauses))?
		match solved.answer {
			GaveUp(spent) => Ok(GaveUp(spent))
			Values(values) => match Term.holds(compiled.term, values) {
				Ok(_) => Ok(Refuted(fill(vars, values)))
				Err(_) => Ok(Crashes(fill(vars, values)))
			}
			Nothing => match check_structural_vacuity(compiled, budget, solved.effort)? {
				VacuityVacuous(tot_eff) => Ok(Vacuous({ effort: tot_eff }))
				VacuityGaveUp(tot_eff) => Ok(GaveUp(tot_eff))
				VacuityOk(found) => match unchecked_premises(found) {
					Unchecked(gap) => Ok(Incomplete(gap))
					AllChecked => {
						typed_witness = match found.witness {
							FoundWitness(vals) => Witness(fill(vars, vals))
							NoWitness => NoPremises
						}
						Ok(Proved({ witness: typed_witness, checked_paths: found.checked_paths, effort: found.effort, certified: solved.certified, proof_steps: solved.proof_steps, folded: folds_to_true(compiled) }))
					}
				}
			}
		}
	}

	## Options for [`prove_certified`](#Solve.prove_certified).
	ProveCertifiedSpec(v) := {
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
	}

	## `prove` with a Binary LRAT proof that a separate checker has accepted.
	## The other answers need no proof. `Err(InvalidProof(step))` means the
	## checker rejected the proof. `GaveUp` means the budget ran out, or, when
	## `effort.conflicts` is below the budget, that the proof is larger than
	## the checker accepts.
	prove_certified : ProveCertifiedSpec(v) -> Try([Proved({ proof_steps : U64 }), Vacuous({ effort : Effort }), Incomplete(UncheckedPremises), Refuted(v), Crashes(v), GaveUp(Effort)], Problem)
	prove_certified = |{ vars, claim, budget }| match prove_checked({ vars, claim, budget, certify: Always })? {
		Proved({ proof_steps: Ok(steps), .. }) => Ok(Proved({ proof_steps: steps }))
		Proved({ effort: spent, .. }) => Ok(GaveUp(spent))
		Vacuous(cost) => Ok(Vacuous(cost))
		Incomplete(unchecked) => Ok(Incomplete(unchecked))
		Refuted(values) => Ok(Refuted(values))
		Crashes(values) => Ok(Crashes(values))
		GaveUp(spent) => Ok(GaveUp(spent))
	}

	## Options for [`prove_when`](#Solve.prove_when).
	ProveWhenSpec(v) := {
		vars : Vars(v),
		given : v -> Claim,
		claim : v -> Claim,
		budget : U64 ?? default_budget,
	}

	## Prove that `claim` holds whenever `given` holds, and verify that `given`
	## itself is satisfiable so the proof cannot succeed vacuously.
	prove_when : ProveWhenSpec(v) -> Try([Proved({ witness : v, effort : Effort }), Vacuous({ effort : Effort }), Refuted(v), Crashes(v), GaveUp(Effort)], Problem)
	prove_when = |{ vars, given, claim, budget }| {
		compiled_impl = compile(vars, |v| given(v).implies(claim(v)), |_| [])?
		{ answer: proof_answer, effort: proof_effort, .. } = decide(compiled_impl, Failing, [], [], budget, Off, Bool.False)?
		match proof_answer {
			GaveUp(spent) => Ok(GaveUp(spent))
			Values(values) => match Term.holds(compiled_impl.term, values) {
				Ok(_) => Ok(Refuted(fill(vars, values)))
				Err(_) => Ok(Crashes(fill(vars, values)))
			}
			Nothing => {
				remaining = remaining_conflict_budget(budget, proof_effort)
				if budget != no_limit and remaining == 0 {
					Ok(GaveUp(proof_effort))
				} else {
					compiled_given = compile(vars, given, |_| [])?
					(witness_answer, witness_effort) = Engine.fresh_detail(compiled_given, Holding, [], [], remaining)?
					total = add_effort(proof_effort, witness_effort)
					match witness_answer {
						Nothing => Ok(Vacuous({ effort: total }))
						GaveUp(_) => Ok(GaveUp(total))
						Values(values) => match Term.holds(compiled_impl.term, values) {
							Ok(Bool.True) => Ok(Proved({ witness: fill(vars, values), effort: total }))
							_ => Err(Disagreement)
						}
					}
				}
			}
		}
	}

	## A named constraint or hypothesis used by [`find_or_core`](#Solve.find_or_core),
	## [`audit_hypotheses`](#Solve.audit_hypotheses), and [`prepare_named`](#Solve.prepare_named).
	NamedRule(v) : { name : Str, rule : v -> Claim }

	## Result of [`find_or_core`](#Solve.find_or_core).
	UnsatDiagnosis(v) : [
		Satisfiable(v),
		UnsatCore({ core : List(Str), core_indices : List(U64), calls : U64, effort : Effort }),
		GaveUp({ calls : U64, effort : Effort }),
	]

	## Options for [`find_or_core`](#Solve.find_or_core).
	FindOrCoreSpec(v) := {
		vars : Vars(v),
		base : v -> Claim,
		rules : List(NamedRule(v)),
		budget : U64 ?? default_budget,
	}

	## Find values satisfying `base` together with all `rules`, or extract a
	## minimal unsatisfiable subset (MUS) via QuickXplain threading `sat1`
	## across calls within a single total conflict `budget`.
	find_or_core : FindOrCoreSpec(v) -> Try(UnsatDiagnosis(v), Problem)
	find_or_core = |{ vars, base, rules, budget }| {
		names = rules.map(|r| r.name)
		compiled = compile(vars, base, |v| rules.map(|r| (r.rule)(v)))?
		sess0 = Engine.start_session(compiled, Holding, names)?
		all_indices = range_u64(0, rules.len())
		(sess1, first_ans, _) = Engine.run_session(sess0, { proposed: [], assumed: all_indices, flags: [], budget })?
		match first_ans {
			Values(values) => Ok(Satisfiable(fill(vars, values)))
			GaveUp(_) => Ok(GaveUp({ calls: 1, effort: sess1.spent }))
			Nothing => if rules.is_empty() {
				Ok(UnsatCore({ core: [], core_indices: [], calls: 1, effort: sess1.spent }))
			} else {
				rem2 = remaining_conflict_budget(budget, sess1.spent)
				if budget != no_limit and rem2 == 0 {
					Ok(GaveUp({ calls: 1, effort: sess1.spent }))
				} else {
					(sess2, base_ans, _) = Engine.run_session(sess1, { proposed: [], assumed: [], flags: [], budget: rem2 })?
					match base_ans {
						Nothing => Ok(UnsatCore({ core: [], core_indices: [], calls: 2, effort: sess2.spent }))
						GaveUp(_) => Ok(GaveUp({ calls: 2, effort: sess2.spent }))
						Values(_) => match qx_session(sess2, |sub| { assumed: sub, flags: [] }, [], [], all_indices, budget, 2)? {
							CoreAborted({ session, calls }) => Ok(GaveUp({ calls, effort: session.spent }))
							MinimalCore({ session, indices, calls }) => Ok(
								UnsatCore({
									core: names_at(names, indices),
									core_indices: indices,
									calls,
									effort: session.spent,
								}),
							)
						}
					}
				}
			}
		}
	}

	## Result of [`audit_hypotheses`](#Solve.audit_hypotheses).
	HypothesisAudit(v) : [
		Proved({ witness : v, used : List(Str), unused : List(Str), calls : U64, effort : Effort }),
		Vacuous({ conflicting : List(Str), conflicting_indices : List(U64), calls : U64, effort : Effort }),
		Refuted({ witness : v, effort : Effort }),
		Crashes({ witness : v, effort : Effort }),
		GaveUp({ calls : U64, effort : Effort }),
	]

	## Options for [`audit_hypotheses`](#Solve.audit_hypotheses).
	AuditHypothesesSpec(v) := {
		vars : Vars(v),
		hypotheses : List(NamedRule(v)),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
	}

	## Prove `All(hypotheses).implies(claim)` and audit the hypotheses with
	## crash-sound short-circuiting selector wires:
	## - `Refuted` / `Crashes`: returned immediately on counterexample.
	## - `Vacuous`: extracts a minimal conflicting hypothesis core.
	## - `Proved`: returns a concrete witness and minimal `used` subset preserving
	##   the crash-free proof, listing the remainder as `unused`.
	audit_hypotheses : AuditHypothesesSpec(v) -> Try(HypothesisAudit(v), Problem)
	audit_hypotheses = |{ vars, hypotheses, claim, budget }| {
		Vars.(declare_vars) = vars
		declared = declare_vars(symbolic)
		user_decls = declared.source.decls
		names = hypotheses.map(|h| h.name)
		hyp_terms = hypotheses.map(
			|h| {
				Claim.(t) = (h.rule)(declared.value)
				t
			},
		)
		Claim.(target_term) = claim(declared.value)
		all_indices = range_u64(0, hypotheses.len())

		q_proof = Engine.compile_selector_query(user_decls, hyp_terms, |premise| Implies(premise, target_term))?
		sess_p0 = Engine.start_session(q_proof.compiled, Failing, [])?
		all_on = selector_flags(q_proof.selector_ids, all_indices)
		(sess_p1, ans1, _) = Engine.run_session(sess_p0, { proposed: [], assumed: [], flags: all_on, budget })?
		match ans1 {
			GaveUp(_) => Ok(GaveUp({ calls: 1, effort: sess_p1.spent }))
			Values(vals) => {
				witness = fill(vars, vals.take_first(user_decls.len()))
				match Term.holds(q_proof.compiled.term, vals) {
					Ok(_) => Ok(Refuted({ witness, effort: sess_p1.spent }))
					Err(_) => Ok(Crashes({ witness, effort: sess_p1.spent }))
				}
			}
			Nothing => {
				rem2 = remaining_conflict_budget(budget, sess_p1.spent)
				if budget != no_limit and rem2 == 0 {
					return Ok(GaveUp({ calls: 1, effort: sess_p1.spent }))
				}
				q_vac = Engine.compile_selector_query(user_decls, hyp_terms, |premise| Not(premise))?
				sess_v0 = Engine.start_session(q_vac.compiled, Failing, [])?
				vac_all_on = selector_flags(q_vac.selector_ids, all_indices)
				(sess_v1, ans2, _) = Engine.run_session({ ..sess_v0, spent: sess_p1.spent }, { proposed: [], assumed: [], flags: vac_all_on, budget: rem2 })?
				match ans2 {
					GaveUp(_) => Ok(GaveUp({ calls: 2, effort: sess_v1.spent }))
					Nothing => {
						# Vacuous hypotheses: extract minimal conflicting core using Failing(Not(premise(sel))).
						vac_core = ordered_core(sess_v1, q_vac.selector_ids, budget, 2)?
						match vac_core {
							CoreAborted({ session, calls }) => Ok(GaveUp({ calls, effort: session.spent }))
							MinimalCore({ session: sess_vend, indices: core_idx, calls: c_vac }) => {
								rem_sanity = remaining_conflict_budget(budget, sess_vend.spent)
								if budget != no_limit and rem_sanity == 0 {
									return Ok(GaveUp({ calls: c_vac, effort: sess_vend.spent }))
								}
								picked = pick_indices(hypotheses, core_idx)
								sanity_comp = compile(vars, |v| all(picked.map(|h| (h.rule)(v))).not(), |_| [])?
								(sanity_ans, sanity_eff) = Engine.fresh_detail(sanity_comp, Failing, [], [], rem_sanity)?
								tot_eff = add_effort(sess_vend.spent, sanity_eff)
								match sanity_ans {
									Nothing => Ok(
										Vacuous({
											conflicting: names_at(names, core_idx),
											conflicting_indices: core_idx,
											calls: c_vac + 1,
											effort: tot_eff,
										}),
									)
									GaveUp(_) => Ok(GaveUp({ calls: c_vac + 1, effort: tot_eff }))
									Values(_) => Err(Disagreement)
								}
							}
						}
					}
					Values(vals2) => {
						witness = fill(vars, vals2.take_first(user_decls.len()))
						if hypotheses.is_empty() {
							return Ok(Proved({ witness, used: [], unused: [], calls: 2, effort: sess_v1.spent }))
						}
						rem3 = remaining_conflict_budget(budget, sess_v1.spent)
						if budget != no_limit and rem3 == 0 {
							return Ok(GaveUp({ calls: 2, effort: sess_v1.spent }))
						}
						all_off = selector_flags(q_proof.selector_ids, [])
						(sess_p2, ans3, _) = Engine.run_session({ ..sess_p1, spent: sess_v1.spent }, { proposed: [], assumed: [], flags: all_off, budget: rem3 })?
						match ans3 {
							GaveUp(_) => Ok(GaveUp({ calls: 3, effort: sess_p2.spent }))
							Nothing => Ok(Proved({ witness, used: [], unused: names, calls: 3, effort: sess_p2.spent }))
							Values(_) => match ordered_core(sess_p2, q_proof.selector_ids, budget, 3)? {
								CoreAborted({ session, calls }) => Ok(GaveUp({ calls, effort: session.spent }))
								MinimalCore({ session: sess_pend, indices: used_idx, calls: c_used }) => {
									rem_sanity = remaining_conflict_budget(budget, sess_pend.spent)
									if budget != no_limit and rem_sanity == 0 {
										return Ok(GaveUp({ calls: c_used, effort: sess_pend.spent }))
									}
									picked = pick_indices(hypotheses, used_idx)
									sanity_comp = compile(vars, |v| all(picked.map(|h| (h.rule)(v))).implies(claim(v)), |_| [])?
									(sanity_ans, sanity_eff) = Engine.fresh_detail(sanity_comp, Failing, [], [], rem_sanity)?
									tot_eff = add_effort(sess_pend.spent, sanity_eff)
									match sanity_ans {
										Nothing => Ok(
											Proved({
												witness,
												used: names_at(names, used_idx),
												unused: names_not_at(names, used_idx),
												calls: c_used + 1,
												effort: tot_eff,
											}),
										)
										GaveUp(_) => Ok(GaveUp({ calls: c_used + 1, effort: tot_eff }))
										Values(_) => Err(Disagreement)
									}
								}
							}
						}
					}
				}
			}
		}
	}

	## Differential outcome comparing a symbolic expression against compiled Roc code.
	CrossCheckOutcome(input, out) : [
		Agreed({ checked : U64, rejected : U64 }),
		InvalidAssignment(input),
		Disagreed({ input : input, symbolic : out, concrete : out }),
		SymbolicCrashed({ input : input, problem : Problem }),
		GivenCrashed({ input : input, problem : Problem }),
		AllRejected({ rejected : U64 }),
	]

	## Evaluate the symbolic term and premise built over `vars` on each
	## assignment, one raw value per variable in declaration order.
	cross_check : { vars : Vars(v), given : v -> Claim, symbolic : v -> Uint, assignment : input -> List(U64), concrete : input -> U64, inputs : List(input) } -> CrossCheckOutcome(input, U64)
	cross_check = |{ vars, given, symbolic: sym, assignment, concrete, inputs }| cross_check_with(
		freeze(vars, given, |v| uint_term(sym(v))),
		read_unsigned,
		assignment,
		concrete,
		inputs,
	)

	## Signed differential check. Supply the two's complement bits of each input.
	cross_check_signed : { vars : Vars(v), given : v -> Claim, symbolic : v -> Uint, assignment : input -> List(U64), concrete : input -> I64, inputs : List(input) } -> CrossCheckOutcome(input, I64)
	cross_check_signed = |{ vars, given, symbolic: sym, assignment, concrete, inputs }| cross_check_with(
		freeze(vars, given, |v| uint_term(sym(v))),
		read_signed,
		assignment,
		concrete,
		inputs,
	)

	## Differentially check a symbolic `Claim` against a concrete `Bool` predicate.
	cross_check_claim : { vars : Vars(v), given : v -> Claim, symbolic : v -> Claim, assignment : input -> List(U64), concrete : input -> Bool, inputs : List(input) } -> CrossCheckOutcome(input, Bool)
	cross_check_claim = |{ vars, given, symbolic: sym, assignment, concrete, inputs }| cross_check_with(
		freeze(vars, given, |v| claim_term(sym(v))),
		read_bit,
		assignment,
		concrete,
		inputs,
	)

	## Per-operator clause attribution from [`diagnose_gave_up`](#Solve.diagnose_gave_up).
	BlastHotspot : {
		op_name : Str,
		width_bits : U8,
		op_count : U64,
		clauses_added : U64,
		share_pct : U64,
	}

	## Structured diagnosis explaining why a question exhausted its SAT conflict budget.
	GaveUpDiagnosis : {
		kind : [NonlinearArithmetic, UnsharedDag, SearchBudget],
		summary : Str,
		free_variables : U64,
		bits : U64,
		solver_variables : U64,
		total_clauses : U64,
		nonlinear_clauses : U64,
		nonlinear_share_pct : U64,
		hotspots : List(BlastHotspot),
		suggestions : List(Str),
	}

	## Re-elaborate a claim with operator-level clause tracking on the cold path
	## to diagnose why a `Find` or `Prove` query hit `GaveUp`.
	diagnose_gave_up : Vars(v), (v -> Claim), [Find, Prove] -> Try(GaveUpDiagnosis, Problem)
	diagnose_gave_up = |Vars.(vars), claim, question| {
		declared = vars(symbolic)
		Claim.(raw) = claim(declared.value)
		compiled = Engine.compile_report(declared.source.decls, raw, [])?
		Ok(diagnose_compiled(compiled, question))
	}

	## Up to `limit` different assignments that make the claim hold. Fewer
	## than `limit` means these are all there are. A mapped builder can
	## return the same value for several different assignments.
	##
	## ```roc
	## Solve.enumerate({ x: Solve.uint(4), y: Solve.uint(4) }.Solve, |v| (v.x * v.y).eq(12), 100)
	## ```
	##
	## lists the six ways to make 12 from two 4-bit numbers. Gives up after
	## `default_budget` conflicts in all with `Err(GaveUp(effort))`.
	enumerate : Vars(v), (v -> Claim), U64 -> Try(List(v), Problem)
	enumerate = |vars, claim, limit| match enumerate_within(vars, claim, limit, default_budget)? {
		Listed(found) => Ok(found)
		GaveUp(_, spent) => Err(GaveUp(spent))
	}

	## Distinctness refers to assignments before applying `map` or `map2`.
	## Keep the raw assignments and distinguish reaching the limit from exhaustion.
	enumerate_detailed : Vars(v), (v -> Claim), U64, U64 -> Try({ assignments : List(List(U64)), values : List(v), stopped : [Exhausted, Limit, GaveUp(Effort)], effort : Effort }, Problem)
	enumerate_detailed = |vars, claim, limit, budget| {
		compiled = compile(vars, claim, |_| [])?
		result = Engine.many_within(compiled, Holding, limit, budget)?
		Ok({
			assignments: result.found,
			values: result.found.map(|values| fill(vars, values)),
			stopped: match result.stopped {
				Finished => Exhausted
				Limit => Limit
				GaveUp(spent) => GaveUp(spent)
			},
			effort: result.spent,
		})
	}

	## `enumerate` within a budget of conflicts for the whole list. `GaveUp`
	## carries the sets found before the budget ran out, which may not be all.
	enumerate_within : Vars(v), (v -> Claim), U64, U64 -> Try([Listed(List(v)), GaveUp(List(v), Effort)], Problem)
	enumerate_within = |vars, claim, limit, budget| {
		compiled = compile(vars, claim, |_| [])?
		listed = Engine.many_within(compiled, Holding, limit, budget)?
		found = listed.found.map(|values| fill(vars, values))
		match listed.stopped {
			Finished | Limit => Ok(Listed(found))
			GaveUp(spent) => Ok(GaveUp(found, spent))
		}
	}

	# -- Suite verification --------------------------------------------------

	## Expected satisfiability outcome for [`FindTarget`](#Solve.FindTarget)
	## and [`AskTarget`](#Solve.AskTarget).
	ExpectMode : [Satisfiable, Unsatisfiable, Either]

	## One named query. Combine queries over different variable sets with
	## `group`. Each query has its own conflict budget and result.
	ClaimSpec :: {
		name : Str,
		run! : { index : U64, certify_override : [Forced, Default] } => U8,
		evaluate : [Forced, Default] -> Try(ClaimOutcome, Problem),
	}

	## Frontier-typed chain of conditional proof stages for
	## [`lemmas_target`](#Solve.lemmas_target). Each stage proves its postcondition
	## from the previous stage's proved frontier, statically preventing mismatched
	## stage assumptions. Extend with [`then_lemma`](#Solve.then_lemma),
	## [`bridge`](#Solve.bridge), and [`transfer`](#Solve.transfer).
	LemmaChain(v) :: {
		vars : Vars(v),
		current : v -> Claim,
		variable_names : List(Str),
		specs : List(ClaimSpec),
	}

	## Named claim, variable declarations and conflict budget for a suite proof.
	ProofTarget(v) := {
		name : Str,
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
		vacuity : [Check, Ignore] ?? Check,
	}

	## Named conditional suite proof verifying `given => claim` and
	## checking that `given` is satisfiable (non-vacuous).
	ProofWhenTarget(v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
		check_necessity : Bool ?? Bool.False,
	}

	## Named search for one satisfying assignment, optionally near proposed values.
	FindTarget(v) := {
		name : Str,
		vars : Vars(v),
		claim : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		proposed : List(U64) ?? [],
		expect_mode : ExpectMode ?? Either,
		extra_names : List(Str) ?? [],
		certify : Certify ?? Auto,
	}

	## Named search for up to `limit` satisfying assignments.
	EnumerateTarget(v) := { name : Str, vars : Vars(v), claim : v -> Claim, limit : U64, budget : U64 ?? default_budget, variable_names : List(Str) ?? [] }

	## Named query with extra claims, selected assumptions and a proposed assignment.
	AskTarget(v) := {
		name : Str,
		vars : Vars(v),
		claim : v -> Claim,
		extras : v -> List(Claim),
		query : Query,
		variable_names : List(Str) ?? [],
		expect_mode : ExpectMode ?? Either,
		extra_names : List(Str) ?? [],
		certify : Certify ?? Auto,
	}

	## Configuration for [`start_lemma`](#Solve.start_lemma).
	StartLemmaSpec(v) := {
		name : Str,
		vars : Vars(v),
		assumes : v -> Claim,
		proves : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
	}

	## Configuration for [`then_lemma`](#Solve.then_lemma).
	ThenLemmaSpec(v) := {
		name : Str,
		proves : v -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
	}

	## Configuration for [`bridge`](#Solve.bridge).
	BridgeSpec(va, vb) := {
		name : Str,
		vars : Vars(vb),
		link : va, vb -> Claim,
		coverage : [Conditional, Total(va -> List(Uint))] ?? Conditional,
		proves : vb -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		bridge_variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
	}

	## Configuration for [`transfer`](#Solve.transfer).
	TransferSpec(va, vb) := {
		name : Str,
		vars : Vars(vb),
		map : va -> vb,
		proves : vb -> Claim,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
	}

	## Start a frontier-typed `LemmaChain` by proving `assumes(v) => proves(v)`
	## with non-vacuity checking.
	start_lemma : StartLemmaSpec(v) -> LemmaChain(v)
	start_lemma = |spec| {
		step = prove_when_spec({
			name: spec.name,
			vars: spec.vars,
			given: spec.assumes,
			claim: spec.proves,
			budget: spec.budget,
			variable_names: spec.variable_names,
			certify: spec.certify,
		})
		LemmaChain.(
			{
				vars: spec.vars,
				current: spec.proves,
				variable_names: spec.variable_names,
				specs: [step],
			},
		)
	}

	## Extend a `LemmaChain` over the same variable space, automatically
	## assuming the previous stage's proved frontier.
	then_lemma : LemmaChain(v), ThenLemmaSpec(v) -> LemmaChain(v)
	then_lemma = |LemmaChain.(chain), spec| {
		names = if spec.variable_names.is_empty() {
			chain.variable_names
		} else {
			spec.variable_names
		}
		step = prove_when_spec({
			name: spec.name,
			vars: chain.vars,
			given: chain.current,
			claim: spec.proves,
			budget: spec.budget,
			variable_names: names,
			certify: spec.certify,
		})
		LemmaChain.(
			{
				vars: chain.vars,
				current: spec.proves,
				variable_names: names,
				specs: chain.specs.append(step),
			},
		)
	}

	## Transition a `LemmaChain` to a new variable space `vb` via a relational
	## bridge `link(a, b)`, proving `prev(a) & link(a, b) => proves(b)` over
	## `(va, vb)` with non-vacuity checking. The default `Conditional` makes
	## no coverage claim. `Total(witness)` also proves the link for a legal
	## target assignment for every previous frontier value. Supply one
	## `Uint` term per target variable, in declaration order (one bit per flag).
	bridge : LemmaChain(va), BridgeSpec(va, vb) -> LemmaChain(vb)
	bridge = |LemmaChain.(chain), spec| {
		prev = chain.current
		rel = spec.link
		next_proves = spec.proves
		pair_vars = map2(chain.vars, spec.vars, |a, b| (a, b))
		bridge_names = if !spec.bridge_variable_names.is_empty() {
			spec.bridge_variable_names
		} else if !chain.variable_names.is_empty() and chain.variable_names.len() == var_decl_count(chain.vars) {
			chain.variable_names.concat(spec.variable_names)
		} else {
			[]
		}
		step = prove_when_spec({
			name: spec.name,
			vars: pair_vars,
			given: |(a, b)| prev(a).both(rel(a, b)),
			claim: |(_, b)| next_proves(b),
			budget: spec.budget,
			variable_names: bridge_names,
			certify: spec.certify,
		})
		steps = match spec.coverage {
			Conditional => chain.specs.append(conditional_bridge(step))
			Total(witness) => {
				Vars.(declare_target) = spec.vars
				decls = declare_target(symbolic).source.decls
				offset = var_decl_count(chain.vars)
				coverage = prove_when_spec({
					name: "${spec.name} (link coverage)",
					vars: pair_vars,
					given: |(a, _)| prev(a),
					claim: |(a, b)| check_link_witness(decls, offset, witness(a), rel(a, b)),
					budget: spec.budget,
					variable_names: bridge_names,
					certify: spec.certify,
				})
				chain.specs.append(coverage).append(step)
			}
		}
		LemmaChain.(
			{
				vars: spec.vars,
				current: next_proves,
				variable_names: spec.variable_names,
				specs: steps,
			},
		)
	}

	## Preserve the exact symbolic image `map(a)` for every subsequent stage,
	## including non-surjective mappings. The `vars` declaration remains a
	## bounds check for existing callers. Use a bridge to quantify fresh
	## variables or to restrict their domain.
	transfer : LemmaChain(va), TransferSpec(va, vb) -> LemmaChain(vb)
	transfer = |LemmaChain.(chain), spec| {
		prev = chain.current
		mapper = spec.map
		next_proves = spec.proves
		step = if has_bounded_decls(spec.vars) {
			failing_claim_spec(
				spec.name,
				spec.budget,
				Malformed,
				"Solve.transfer: target vars for '${spec.name}' must not declare bounded ranges (use Solve.bridge instead).",
			)
		} else {
			prove_when_spec({
				name: spec.name,
				vars: chain.vars,
				given: prev,
				claim: |a| next_proves(mapper(a)),
				budget: spec.budget,
				variable_names: chain.variable_names,
				certify: spec.certify,
			})
		}
		LemmaChain.(
			{
				vars: map(chain.vars, mapper),
				current: next_proves,
				variable_names: chain.variable_names,
				specs: chain.specs.append(step),
			},
		)
	}

	## Suite target proving all stages of a frontier-typed `LemmaChain` in
	## order, reporting any failing or vacuous stage or a composite `Proved`
	## verdict.
	lemmas_target : Str, LemmaChain(v) -> Target
	lemmas_target = |name, LemmaChain.(chain)| group(name, chain.specs)

	## Ask for an assignment under selected assumptions. The `query` uses
	## the same proposals, extra-claim indices and budget as `ask`.
	ask_target : AskTarget(v) -> Target
	ask_target = |spec| group(spec.name, [ask_spec(spec)])

	## Add a query with assumptions to a group.
	ask_spec : AskTarget(v) -> ClaimSpec
	ask_spec = |spec| make_claim_spec({
		name: spec.name,
		vars: spec.vars,
		claim: spec.claim,
		extras: spec.extras,
		budget: spec.query.within,
		variable_names: spec.variable_names,
		query: Ask(spec.query.near, spec.query.assuming),
		certify: spec.certify,
		expect_mode: Expect(spec.expect_mode),
		vacuity: Ignore,
		extra_names: spec.extra_names,
		check_necessity: Bool.False,
		given_pair: None,
		required_symbolic: None,
	})

	## Prove a claim when the suite runs. Refutations, crashes, and vacuous
	## implications are findings.
	prove_target : ProofTarget(v) -> Target
	prove_target = |spec| group(spec.name, [prove_spec(spec)])

	## Prove `given => claim` when the suite runs and check non-vacuity of `given`.
	prove_when_target : ProofWhenTarget(v) -> Target
	prove_when_target = |spec| group(spec.name, [prove_when_spec(spec)])

	## Add a conditional non-vacuity proof to a group.
	prove_when_spec : ProofWhenTarget(v) -> ClaimSpec
	prove_when_spec = |spec| make_claim_spec({
		name: spec.name,
		vars: spec.vars,
		claim: |v| (spec.given)(v).implies((spec.claim)(v)),
		extras: |_| [],
		budget: spec.budget,
		variable_names: spec.variable_names,
		query: ProveWhen,
		certify: spec.certify,
		expect_mode: None,
		vacuity: Check,
		extra_names: [],
		check_necessity: spec.check_necessity,
		given_pair: Pair(spec.given, spec.claim),
		required_symbolic: None,
	})

	## Look for a satisfying assignment when the suite runs.
	find_target : FindTarget(v) -> Target
	find_target = |spec| group(spec.name, [find_spec(spec)])

	## List up to `limit` satisfying assignments when the suite runs.
	enumerate_target : EnumerateTarget(v) -> Target
	enumerate_target = |spec| group(spec.name, [enumerate_spec(spec)])

	## Add a proof to a group. `variable_names` are in declaration order.
	prove_spec : ProofTarget(v) -> ClaimSpec
	prove_spec = |spec| make_claim_spec({
		name: spec.name,
		vars: spec.vars,
		claim: spec.claim,
		extras: |_| [],
		budget: spec.budget,
		variable_names: spec.variable_names,
		query: Prove,
		certify: spec.certify,
		expect_mode: None,
		vacuity: spec.vacuity,
		extra_names: [],
		check_necessity: Bool.False,
		given_pair: None,
		required_symbolic: None,
	})

	## Add a search to a group. Passing proposals chooses the closest
	## satisfying assignment using the same ordering as `find_near`.
	find_spec : FindTarget(v) -> ClaimSpec
	find_spec = |spec| make_claim_spec({
		name: spec.name,
		vars: spec.vars,
		claim: spec.claim,
		extras: |_| [],
		budget: spec.budget,
		variable_names: spec.variable_names,
		query: Find(spec.proposed),
		certify: spec.certify,
		expect_mode: Expect(spec.expect_mode),
		vacuity: Ignore,
		extra_names: spec.extra_names,
		check_necessity: Bool.False,
		given_pair: None,
		required_symbolic: None,
	})

	## Add an enumeration query to a group.
	enumerate_spec : EnumerateTarget(v) -> ClaimSpec
	enumerate_spec = |spec| make_claim_spec({
		name: spec.name,
		vars: spec.vars,
		claim: spec.claim,
		extras: |_| [],
		budget: spec.budget,
		variable_names: spec.variable_names,
		query: Enumerate(spec.limit),
		certify: Off,
		expect_mode: None,
		vacuity: Ignore,
		extra_names: [],
		check_necessity: Bool.False,
		given_pair: None,
		required_symbolic: None,
	})

	## Run related queries in order and report them under one suite target.
	## Passing verification flags `[1, ..]` (from `--certify`) forces `Always`
	## Binary LRAT certification across every claim in the group.
	group : Str, List(ClaimSpec) -> Target
	group = |name, claims| Target.new_verification_with({
		name,
		kind: Solve,
		run!: |flags| {
			certify_override = Target.verification_certify(flags)
			var $index = 0
			var $status = 0
			for ClaimSpec.(spec) in claims {
				$status = U8.max($status, (spec.run!)({ index: $index, certify_override }))
				$index = $index + 1
			}
			$status
		},
	})

	## Construct one suite target from a named collection of queries.
	suite_target : { name : Str, claims : List(ClaimSpec) } -> Target
	suite_target = |{ name, claims }| group(name, claims)

	## Configuration for [`cross_check_target`](#Solve.cross_check_target).
	CrossCheckTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Uint,
		generator : Fuzz.Generator(input),
		assignment : input -> List(U64),
		concrete : input -> U64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`cross_check_signed_target`](#Solve.cross_check_signed_target).
	CrossCheckSignedTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Uint,
		generator : Fuzz.Generator(input),
		assignment : input -> List(U64),
		concrete : input -> I64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		paired_target_name : Str ?? "",
	}

	## Configuration for [`cross_check_claim_target`](#Solve.cross_check_claim_target).
	CrossCheckClaimTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Claim,
		generator : Fuzz.Generator(input),
		assignment : input -> List(U64),
		concrete : input -> Bool,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		paired_target_name : Str ?? "",
	}

	## Build a differential `Fuzz` target checking a symbolic `Uint` against
	## compiled `U64` code under a shared `given` precondition.
	cross_check_target : CrossCheckTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	cross_check_target = |config| {
		sym = config.symbolic
		cross_check_target_with({
			name: config.name,
			frozen: freeze(config.vars, config.given, |v| uint_term(sym(v))),
			read: read_unsigned,
			show_out: U64.to_str,
			generator: config.generator,
			assignment: config.assignment,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			paired_target_name: config.paired_target_name,
			valid: |_| Bool.True,
		})
	}

	## Build a differential `Fuzz` target checking a symbolic `Uint` against
	## compiled `I64` code under a shared `given` precondition.
	cross_check_signed_target : CrossCheckSignedTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	cross_check_signed_target = |config| {
		sym = config.symbolic
		cross_check_target_with({
			name: config.name,
			frozen: freeze(config.vars, config.given, |v| uint_term(sym(v))),
			read: read_signed,
			show_out: I64.to_str,
			generator: config.generator,
			assignment: config.assignment,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			paired_target_name: config.paired_target_name,
			valid: |_| Bool.True,
		})
	}

	## Build a differential `Fuzz` target checking a symbolic `Claim` against a
	## compiled `Bool` predicate under a shared `given` precondition.
	cross_check_claim_target : CrossCheckClaimTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	cross_check_claim_target = |config| {
		sym = config.symbolic
		cross_check_target_with({
			name: config.name,
			frozen: freeze(config.vars, config.given, |v| claim_term(sym(v))),
			read: read_bit,
			show_out: |b| if b {
				"True"
			} else {
				"False"
			},
			generator: config.generator,
			assignment: config.assignment,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			paired_target_name: config.paired_target_name,
			valid: |_| Bool.True,
		})
	}

	## Configuration for [`prove_and_check`](#Solve.prove_and_check).
	ProveAndCheckTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Uint,
		claim : v, Uint -> Claim,
		generator : Fuzz.Generator(input),
		assignment : input -> List(U64),
		concrete : input -> U64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		seed : [Unseeded, Seeded(v -> input)] ?? Unseeded,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
		check_necessity : Bool ?? Bool.False,
	}

	## Configuration for [`prove_and_check_signed`](#Solve.prove_and_check_signed).
	ProveAndCheckSignedTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Uint,
		claim : v, Uint -> Claim,
		generator : Fuzz.Generator(input),
		assignment : input -> List(U64),
		concrete : input -> I64,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		seed : [Unseeded, Seeded(v -> input)] ?? Unseeded,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
		check_necessity : Bool ?? Bool.False,
	}

	## Configuration for [`prove_and_check_claim`](#Solve.prove_and_check_claim).
	ProveAndCheckClaimTarget(input, v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Claim,
		claim : v, Claim -> Claim,
		generator : Fuzz.Generator(input),
		assignment : input -> List(U64),
		concrete : input -> Bool,
		examples : List(Fuzz.Example(input)) ?? [],
		show : input -> Str,
		seed : [Unseeded, Seeded(v -> input)] ?? Unseeded,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
		check_necessity : Bool ?? Bool.False,
	}

	## Construct a paired conditional proof and differential fuzz cross-check
	## target linked via `solve_to_fuzz`, structurally binding `symbolic(v)`
	## into `claim(v, out)`. Fails with `Err(UnreferencedSymbolic)` if `claim`
	## ignores `out`. Occurrence alone cannot show logical relevance. The
	## `assignment` supplies one raw U64 per variable in declaration order.
	## When `seed` is `Seeded(lower)`, the check always tries a witness of
	## `given` and the bound claim, the ends of the declared ranges, and
	## inputs on which a part that `symbolic` skips would crash. Without a
	## seed it cannot build these inputs, and the proof carries a note.
	prove_and_check : ProveAndCheckTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	prove_and_check = |config| {
		sym = config.symbolic
		user_claim = config.claim
		prove_and_check_with({
			name: config.name,
			vars: config.vars,
			given: config.given,
			sym_term: |v| {
				Uint.(t) = sym(v)
				t
			},
			bind_claim: |v, t| user_claim(v, Uint.(t)),
			read: read_unsigned,
			show_out: U64.to_str,
			generator: config.generator,
			assignment: config.assignment,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			seed: config.seed,
			budget: config.budget,
			variable_names: config.variable_names,
			certify: config.certify,
			check_necessity: config.check_necessity,
			valid: |_| Bool.True,
		})
	}

	## Signed `I64` companion to [`prove_and_check`](#Solve.prove_and_check).
	prove_and_check_signed : ProveAndCheckSignedTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	prove_and_check_signed = |config| {
		sym = config.symbolic
		user_claim = config.claim
		prove_and_check_with({
			name: config.name,
			vars: config.vars,
			given: config.given,
			sym_term: |v| {
				Uint.(t) = sym(v)
				t
			},
			bind_claim: |v, t| user_claim(v, Uint.(t)),
			read: read_signed,
			show_out: I64.to_str,
			generator: config.generator,
			assignment: config.assignment,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			seed: config.seed,
			budget: config.budget,
			variable_names: config.variable_names,
			certify: config.certify,
			check_necessity: config.check_necessity,
			valid: |_| Bool.True,
		})
	}

	## Boolean `Claim` companion to [`prove_and_check`](#Solve.prove_and_check).
	prove_and_check_claim : ProveAndCheckClaimTarget(input, v) -> Target
		where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs)]
	prove_and_check_claim = |config| {
		sym = config.symbolic
		user_claim = config.claim
		prove_and_check_with({
			name: config.name,
			vars: config.vars,
			given: config.given,
			sym_term: |v| {
				Claim.(t) = sym(v)
				t
			},
			bind_claim: |v, t| user_claim(v, Claim.(t)),
			read: read_bit,
			show_out: |b| if b {
				"True"
			} else {
				"False"
			},
			generator: config.generator,
			assignment: config.assignment,
			concrete: config.concrete,
			examples: config.examples,
			show: config.show,
			seed: config.seed,
			budget: config.budget,
			variable_names: config.variable_names,
			certify: config.certify,
			check_necessity: config.check_necessity,
			valid: |_| Bool.True,
		})
	}

	## Configuration for [`prove_and_check_derived`](#Solve.prove_and_check_derived).
	ProveAndCheckDerivedTarget(v) := {
		name : Str,
		vars : Vars(v),
		given : v -> Claim,
		symbolic : v -> Uint,
		claim : v, Uint -> Claim,
		concrete : v -> U64,
		examples : List(Fuzz.Example(List(U64))) ?? [],
		show : List(U64) -> Str ?? Str.inspect,
		seed : [Unseeded, Seeded] ?? Seeded,
		budget : U64 ?? default_budget,
		variable_names : List(Str) ?? [],
		certify : Certify ?? Auto,
		check_necessity : Bool ?? Bool.False,
	}

	## Paired conditional proof and differential fuzz cross-check target whose
	## generator, assignment, witness seeding, and domain validity guard are
	## derived directly from `vars`. Mutated `Seeded` inputs outside `vars`'s
	## bounds are rejected as `MalformedInput` rather than crashing.
	prove_and_check_derived : ProveAndCheckDerivedTarget(v) -> Target
		where [v.Symbolic]
	prove_and_check_derived = |config| {
		vars = config.vars
		Vars.(declare) = vars
		decls = declare(symbolic).source.decls
		gen = match generator_of(vars) {
			Ok(g) => g
			Err(prob) => crash "Solve.prove_and_check_derived: invalid vars for \"${config.name}\" (${Str.inspect(prob)})"
		}
		sym = config.symbolic
		user_claim = config.claim
		user_concrete = config.concrete
		seed_mode = match config.seed {
			Unseeded => Unseeded
			Seeded => Seeded(
				|witness| match values_of(vars, witness) {
					Ok(vals) => vals
					Err(prob) => crash "Solve.prove_and_check_derived: failed to extract witness values for \"${config.name}\" (${Str.inspect(prob)})"
				},
			)
		}
		derived_names = if config.variable_names.is_empty() {
			match schema_of(vars) {
				Ok(schema) => if schema.paths.len() == decls.len() {
					schema.paths
				} else {
					[]
				}
				Err(_) => []
			}
		} else {
			config.variable_names
		}
		prove_and_check_with({
			name: config.name,
			vars,
			given: config.given,
			sym_term: |v| {
				Uint.(t) = sym(v)
				t
			},
			bind_claim: |v, t| user_claim(v, Uint.(t)),
			read: read_unsigned,
			show_out: U64.to_str,
			generator: gen,
			assignment: |vals| vals,
			concrete: |vals| user_concrete(fill(vars, vals)),
			examples: config.examples,
			show: config.show,
			seed: seed_mode,
			budget: config.budget,
			variable_names: derived_names,
			certify: config.certify,
			check_necessity: config.check_necessity,
			valid: |vals| Engine.inside(decls, vals),
		})
	}

	# -- Asking the same claim many times ------------------------------------

	## A claim built once, to be asked any number of times with `ask`.
	## Building the formula and loading it into a solver is most of the cost
	## of a `find_near`, so a generator that is called again and again should
	## hold one of these, in a top-level constant: the compiler works it out
	## once, when the program is built.
	Prepared(v) :: { vars : Vars(v), ready : Engine.Ready }

	## Build the claim's formula and load it into a solver. Every answer `ask`
	## gives from it makes the claim hold.
	##
	## ```roc
	## ordered = Solve.prepare({ x: Solve.u8, y: Solve.u8 }.Solve, |v| v.x.lt(v.y))
	## ```
	prepare : Vars(v), (v -> Claim) -> Try(Prepared(v), Problem)
	prepare = |vars, claim| prepare_with(vars, claim, |_| [])

	## `prepare`, with further claims over the same free variables that each
	## `ask` may switch on by their positions in the list. They are built into
	## the formula once and cost an `ask` nothing until it assumes them.
	##
	## ```roc
	## Solve.prepare_with({ x: Solve.u8, y: Solve.u8 }.Solve, |v| v.x.lt(v.y), |v| [(v.x + v.y).eq(100)])
	## ```
	prepare_with : Vars(v), (v -> Claim), (v -> List(Claim)) -> Try(Prepared(v), Problem)
	prepare_with = |vars, claim, extras| {
		compiled = compile(vars, claim, extras)?
		ready = Engine.prepare(compiled, Holding)?
		Ok(Prepared.({ vars, ready }))
	}

	## Like [`prepare_with`](#Solve.prepare_with), retaining constraint names
	## in `Engine.Asked.extra_names` so [`mint_examples`](#Solve.mint_examples)
	## can emit human-readable UNSAT cores on impossible goal combinations.
	prepare_named : Vars(v), (v -> Claim), List(NamedRule(v)) -> Try(Prepared(v), Problem)
	prepare_named = |vars, claim, rules| {
		names = rules.map(|r| r.name)
		compiled = compile(vars, claim, |v| rules.map(|r| (r.rule)(v)))?
		ready = Engine.prepare_named(compiled, Holding, names)?
		Ok(Prepared.({ vars, ready }))
	}

	## Specification of one solver-minted `Fuzz.Example` goal seed.
	GoalSeedSpec(v, a) := {
		name : Str,
		revision : Str,
		assuming : List(U64),
		near : List(U64) ?? [],
		within : U64 ?? default_budget,
		extract : v -> a,
	}

	## Turn a prepared formula and goal seed specifications into lazy
	## `Fuzz.Example(a)` values. Solving (and QuickXplain UNSAT core diagnosis on
	## `None`) runs strictly lazily inside each example's `make` thunk.
	mint_examples : Try(Prepared(v), Problem), List(GoalSeedSpec(v, a)) -> List(Fuzz.Example(a))
	mint_examples = |ready_try, specs| specs.map(
		|spec| Fuzz.example({
			name: spec.name,
			revision: spec.revision,
			make: || match ready_try {
				Err(problem) => crash "Solve.mint_examples: goal seed \"${spec.name}\" failed to prepare formula: ${Str.inspect(problem)}"
				Ok(Prepared.(prepared)) => match ask(Prepared.(prepared), { near: spec.near, assuming: spec.assuming, within: spec.within }) {
					Ok(Found(solved)) => (spec.extract)(solved)
					Ok(GaveUp(spent)) => crash "Solve.mint_examples: goal seed \"${spec.name}\" gave up after ${spent.conflicts.to_str()} conflicts"
					Err(problem) => crash "Solve.mint_examples: goal seed \"${spec.name}\" solver error: ${Str.inspect(problem)}"
					Ok(None) => {
						sess0 = { sat: prepared.ready.sat, asked: prepared.ready.asked, spent: zero_effort }
						match extract_session_core(sess0, spec.assuming, U64.min(spec.within, 50_000)) {
							Ok(SessionCore(indices)) => {
								core_labels = extra_labels(prepared.ready.asked.extra_names, indices)
								crash "Solve.mint_examples: goal seed \"${spec.name}\" is unreachable (UNSAT); conflicting constraints: ${Str.inspect(core_labels)}"
							}
							_ => crash "Solve.mint_examples: goal seed \"${spec.name}\" is unreachable (UNSAT) under assumptions ${Str.inspect(spec.assuming)}"
						}
					}
				}
			},
		}),
	)

	## One question to a prepared claim, as `ask` takes it: proposals to steer towards as in
	## `find_near`, the extra claims that must hold as well, by their
	## positions in the list given to `prepare_with`, and a budget of
	## conflicts.
	Query : { near : List(U64), assuming : List(U64), within : U64 }

	## Values that make a prepared claim hold, and every assumed extra claim
	## with it. The promises of `find_near` hold among the values that do.
	## `None` means no values satisfy the claim together with these extras.
	##
	## ```roc
	## Solve.ask(prepared, { near: [60, 60], assuming: [0], within: 1000 }) == Ok(Found({ x: 48, y: 52 }))
	## ```
	##
	## Every `ask` starts from the claim as it was prepared: no `ask` sees
	## what another one did, so the same `Query` always gives the same answer.
	ask : Prepared(v), Query -> Try([Found(v), None, GaveUp(Effort)], Problem)
	ask = |Prepared.(prepared), query| {
		match Engine.respond(prepared.ready, query.near, query.assuming, query.within)? {
			Values(values) => Ok(Found(fill(prepared.vars, values)))
			Nothing => Ok(None)
			GaveUp(spent) => Ok(GaveUp(spent))
		}
	}

	# -- Looking at a claim without solving it -------------------------------

	## Run the claim on ordinary values, one per free variable in declaration
	## order (0 or 1 for a truth value). This is the plain evaluator: no solver is
	## involved, so it is the way to test a term against real Roc code.
	##
	## ```roc
	## Solve.evaluate({ x: Solve.u8, y: Solve.u8 }.Solve, |v| (v.x + v.y).eq(44), [200, 100]) == Err(Overflow)
	## ```
	##
	## `Err(Overflow)` and `Err(DivByZero)` mean the claim crashes on these
	## values. Declared ranges are not enforced here.
	evaluate : Vars(v), (v -> Claim), List(U64) -> Try(Bool, Problem)
	evaluate = |Vars.(vars), claim, values| {
		declared = vars(symbolic)
		Claim.(raw) = claim(declared.value)
		t = Term.elaborate(raw)?
		answer = Term.holds(t, values)?
		Ok(answer)
	}

	## How large the question handed to the solver is: the free variables
	## declared, the bits the solver is free to choose, and the solver
	## variables and clauses of the formula. A formula of a few thousand
	## clauses loads in milliseconds; the number of clauses says little about
	## how long the solver takes.
	size : Vars(v), (v -> Claim) -> Try({ free_variables : U64, bits : U64, solver_variables : U64, clauses : U64 }, Problem)
	size = |vars, claim| {
		compiled = compile(vars, claim, |_| [])?
		Ok(Engine.size(compiled))
	}

	## What answering the question once costs, for choosing a budget: `Find`
	## asks what `find` asks and `Prove` what `prove` asks. Gives up after
	## `default_budget` conflicts like those do.
	##
	## ```roc
	## Solve.effort({ a: Solve.uint(5), b: Solve.uint(5) }.Solve, |v| v.a.times_wrap(v.b).eq(v.b.times_wrap(v.a)), Prove)
	## ```
	effort : Vars(v), (v -> Claim), [Find, Prove] -> Try(Effort, Problem)
	effort = |vars, claim, question| {
		compiled = compile(vars, claim, |_| [])?
		wanted = match question {
			Find => Holding
			Prove => Failing
		}
		spent = Engine.spend(compiled, wanted, default_budget)?
		Ok(spent)
	}

	## Emit a standalone `QF_BV` SMT-LIB2 script for `claim` over `vars`
	## ending with `(check-sat)`.
	to_smt2 : Vars(v), (v -> Claim), [Holding, Failing] -> Try(Str, Problem)
	to_smt2 = |Vars.(vars), claim, mode| {
		declared = vars(symbolic)
		Claim.(raw) = claim(declared.value)
		Ok(EmitSmt2.to_smt2(declared.source.decls, raw, mode)?)
	}

	## Like [`to_smt2`](#Solve.to_smt2), also appending `(get-value (...))`
	## for every declared variable plus the root `(def, val)` rails.
	to_smt2_with_values : Vars(v), (v -> Claim), [Holding, Failing] -> Try(Str, Problem)
	to_smt2_with_values = |Vars.(vars), claim, mode| {
		declared = vars(symbolic)
		Claim.(raw) = claim(declared.value)
		Ok(EmitSmt2.to_smt2_with_values(declared.source.decls, raw, mode)?)
	}
}

# -- Internals -------------------------------------------------------------

build_schema_env : SymbolicShape.Schema -> SolveDsl.SchemaEnv
build_schema_env = |schema| {
	var $env = Dict.empty()
	for path in schema.paths {
		match schema.fields.get(path) {
			Ok(info) => {
				$env = $env.insert(path, { leaf_slot: info.leaf_slot, sort: info.sort })
			}
			Err(_) => {}
		}
	}
	$env
}

encode_symbolic : a -> List(SymbolicShape.Token) where [a.Solve.Symbolic]
encode_symbolic = |value| {
	Shape : a
	encode_shape = Shape.encoder_for(SymbolicShape.Format.Default)
	match encode_shape(value, []) {
		Ok(encoded) => encoded
	}
}

## What a description of free variables reads and extends: the free
## variables declared so far, and, when `concrete` is true, a solution to fill in instead.
Source : { decls : List(Engine.Decl), solved : List(U64), concrete : Bool }

symbolic : Source
symbolic = { decls: [], solved: [], concrete: Bool.False }

## The record of free variables with a solution written into it.
fill : Solve.Vars(v), List(U64) -> v
fill = |Solve.Vars.(vars), values| vars({ decls: [], solved: values, concrete: Bool.True }).value

var_decl_count : Solve.Vars(v) -> U64
var_decl_count = |Solve.Vars.(vars)| vars(symbolic).source.decls.len()

compile : Solve.Vars(v), (v -> Solve.Claim), (v -> List(Solve.Claim)) -> Try(Engine.Compiled, Solve.Problem)
compile = |Solve.Vars.(vars), claim, extras| {
	declared = vars(symbolic)
	Solve.Claim.(raw) = claim(declared.value)
	raw_extras = extras(declared.value).map(|Solve.Claim.(term)| term)
	compiled = Engine.compile_with(declared.source.decls, raw, raw_extras)?
	Ok(compiled)
}

has_free_variable : Term -> Bool
has_free_variable = |term| match term {
	Var(_, _) | Flag(_) => Bool.True
	Const(_, _) | Lit(_) | Truth(_) => Bool.False
	Given(defs, body) => defs.any(has_free_variable) or has_free_variable(body)
	_ => Term.operation(term).args.any(has_free_variable)
}

reject_open_equality : Term, Term -> {}
reject_open_equality = |a, b| {
	if has_free_variable(a) or has_free_variable(b) {
		crash "Solve: == and != require closed terms. Use .eq, .neq or .iff with Solve.if_else for symbolic control flow."
	}
}

is_atomic_term : Term -> Bool
is_atomic_term = |term| match term {
	Lit(_) | Const(_, _) | Var(_, _) | Flag(_) | Truth(_) | Ref(_) => Bool.True
	_ => Bool.False
}

share_non_atomic : Term -> Term
share_non_atomic = |term| if is_atomic_term(term) {
	term
} else {
	Term.shared(term)
}

uses_output : Term, Term -> Bool
uses_output = |claim, marker| match marker {
	Shared(_, Shared(_, _)) => term_contains(claim, marker)
	_ => Bool.False
}

## Does `term` reference `target` anywhere reachable from its body?
## Follows `Given`/`Ref` chains with bounded fuel so unused `let` bindings
## inside `SolveDsl` do not satisfy the containment guard.
add_sat : U64, U64 -> U64
add_sat = |a, b| match a.plus_try(b) {
	Ok(sum) => sum
	Err(Overflow) => U64.highest
}

term_contains : Term, Term -> Bool
term_contains = |term, target| term_contains_in(term, target, [], 0)

term_contains_in : Term, Term, List(List(Term)), U64 -> Bool
term_contains_in = |term, target, frames, fuel| if term == target {
	Bool.True
} else {
	match term {
		Lit(_) | Const(_, _) | Var(_, _) | Flag(_) | Truth(_) => Bool.False
		Ref(index) => if fuel == 0 {
			Bool.False
		} else {
			match frames.last() {
				Ok(defs) => match defs.get(index) {
					Ok(def) => term_contains_in(def, target, frames, fuel - 1)
					Err(_) => Bool.False
				}
				Err(_) => Bool.False
			}
		}
		Given(local_defs, body) =>
			term_contains_in(body, target, frames.append(local_defs), add_sat(fuel, add_sat(local_defs.len(), 1)))
		Shared(_, inner) => term_contains_in(inner, target, frames, fuel)
		BitNot(a) | Shift(_, a, _) | Resize(_, a, _) | SignedResize(a, _) | Not(a) | Bits(a, _, _) | BitCount(_, a) =>
			term_contains_in(a, target, frames, fuel)
		Arith(_, a, b) | Overflows(_, a, b) | Compare(_, a, b) | Signed(_, a, b) | SignedOverflows(_, a, b) | SignedCompare(_, a, b) | Implies(a, b) | Same(a, b) | ShiftBy(_, a, b) | Concat(a, b) | SignedDiv(_, a, b) =>
			term_contains_in(a, target, frames, fuel) or term_contains_in(b, target, frames, fuel)
		Choose(c, a, b) =>
			term_contains_in(c, target, frames, fuel)
				or term_contains_in(a, target, frames, fuel)
				or term_contains_in(b, target, frames, fuel)
		All(items) | Any(items) => items.any(|item| term_contains_in(item, target, frames, fuel))
		Select(items, idx) =>
			term_contains_in(idx, target, frames, fuel) or items.any(|item| term_contains_in(item, target, frames, fuel))
		SelectOr(items, idx, fallback) =>
			term_contains_in(idx, target, frames, fuel)
				or term_contains_in(fallback, target, frames, fuel)
				or items.any(|item| term_contains_in(item, target, frames, fuel))
		Update(items, idx, val, _) =>
			term_contains_in(idx, target, frames, fuel)
				or term_contains_in(val, target, frames, fuel)
				or items.any(|item| term_contains_in(item, target, frames, fuel))
	}
}

effective_certify : Solve.Certify, [Forced, Default] -> Solve.Certify
effective_certify = |requested, override| match override {
	Forced => Always
	Default => requested
}

should_certify_directly : Solve.Certify, U64 -> Bool
should_certify_directly = |mode, clauses| match mode {
	Always => Bool.True
	Off => Bool.False
	Auto => clauses <= Solve.auto_certify_max_clauses
}

Decided : { answer : Engine.Answer, effort : Solve.Effort, certified : Bool, proof_steps : Try(U64, [NotCertified]), too_large : Bool, tried : Tried }

# How many values a proved claim was evaluated on, and on how many of those its
# premise held.
Tried : { values : U64, met : U64 }

max_tried_values : U64
max_tried_values = 256

# Parts of terms evaluated for one claim, so that a huge claim costs no more
# than a small one.
max_tried_parts : U64
max_tried_parts = 200_000

count_parts : Term -> U64
count_parts = |term| match term {
	Given(defs, body) => defs.fold(count_parts(body), |total, def| total + count_parts(def))
	_ => Term.operation(term).args.fold(1, |total, arg| total + count_parts(arg))
}

next_random : U64 -> { state : U64, value : U64 }
next_random = |state0| {
	state = state0.plus_wrap(0x9E3779B97F4A7C15)
	a = state.bitwise_xor(state.shr_wrap(30)).times_wrap(0xBF58476D1CE4E5B9)
	b = a.bitwise_xor(a.shr_wrap(27)).times_wrap(0x94D049BB133111EB)
	{ state, value: b.bitwise_xor(b.shr_wrap(31)) }
}

# Half the numbers are spread over the range, a quarter each lie near an end.
random_within : Engine.Decl, U64 -> { state : U64, value : U64 }
random_within = |decl, state0| {
	pick = next_random(state0)
	draw = next_random(pick.state)
	span = decl.hi - decl.lo
	offset = if span == U64.highest {
		draw.value
	} else {
		draw.value % (span + 1)
	}
	near = U64.min(draw.value % 8, span)
	value = match pick.value % 4 {
		0 => decl.lo + near
		1 => decl.hi - near
		_ => decl.lo + offset
	}
	{ state: draw.state, value }
}

# A certificate covers the clauses that the solver was given, not the step
# that turned the claim into clauses. So a proved claim is also evaluated, at
# the ends of its ranges and on a fixed sequence of values. One that breaks it
# means that roc-star built the wrong formula. This is a test, not a proof.
try_values : Engine.Compiled -> Try(Tried, [Disagreement])
try_values = |compiled| {
	limit = U64.min(max_tried_values, max_tried_parts // count_parts(compiled.term))
	(defs, body) = split_definitions(compiled.term)
	premise = match body {
		Implies(given, _) => under_definitions(defs, given)
		_ => Truth(Bool.True)
	}
	ends = corners(compiled.decls)
	var $state = 1
	var $met = 0
	var $done = 0
	while $done < limit {
		values = match ends.get($done) {
			Ok(corner) => corner
			Err(_) => {
				var $drawn = []
				for decl in compiled.decls {
					next = random_within(decl, $state)
					$drawn = $drawn.append(next.value)
					$state = next.state
				}
				$drawn
			}
		}
		if Term.holds(compiled.term, values) != Ok(Bool.True) {
			return Err(Disagreement)
		}
		if Term.holds(premise, values) == Ok(Bool.True) {
			$met = $met + 1
		}
		$done = $done + 1
	}
	Ok({ values: limit, met: $met })
}

tried_note : Tried, Str -> WorkerNotePayload
tried_note = |{ values, met }, name| {
	severity: "info",
	code: "solve_values_tried",
	trust_level: "full",
	message: if values == 0 {
		"'${name}' is too large to evaluate on sample values after its proof, so the step from the claim to the solver's clauses was not tested."
	} else {
		"'${name}' was also evaluated on ${values.to_str()} values, ${met.to_str()} of which meet its premise, and held on each. This tests how the claim was given to the solver. It is no part of the proof."
	},
}

# One question to the solver, with a checked proof when `directly` is set. A
# proof too large to check leaves the answer uncertified. Under `Always` it
# leaves the question open, because the caller asked for a certificate.
decide : Engine.Compiled, [Holding, Failing], List(U64), List(U64), U64, Solve.Certify, Bool -> Try(Decided, Solve.Problem)
decide = |compiled, wanted, proposed, assumed, budget, certify, directly| {
	solved = if directly {
		(answer, effort, certificate) = Engine.check_certified_assuming(compiled, wanted, proposed, assumed, budget)?
		settle_certificate(answer, effort, certificate, certify)
	} else {
		(answer, effort) = Engine.fresh_detail(compiled, wanted, proposed, assumed, budget)?
		{ answer, effort, certified: Bool.False, proof_steps: Err(NotCertified), too_large: Bool.False, tried: nothing_tried }
	}
	match (solved.answer, wanted) {
		(Nothing, Failing) if assumed.is_empty() => Ok({ ..solved, tried: try_values(compiled)? })
		_ => Ok(solved)
	}
}

nothing_tried : Tried
nothing_tried = { values: 0, met: 0 }

settle_certificate : Engine.Answer, Solve.Effort, Engine.Certificate, Solve.Certify -> Decided
settle_certificate = |answer, effort, certificate, certify| match (answer, certificate) {
	(Nothing, Checked(steps)) => { answer, effort, certified: Bool.True, proof_steps: Ok(steps), too_large: Bool.False, tried: nothing_tried }
	(Nothing, _) => {
		kept = if certify == Always {
			GaveUp(effort)
		} else {
			answer
		}
		{ answer: kept, effort, certified: Bool.False, proof_steps: Err(NotCertified), too_large: Bool.True, tried: nothing_tried }
	}
	_ => { answer, effort, certified: Bool.False, proof_steps: Err(NotCertified), too_large: Bool.False, tried: nothing_tried }
}

# Building the formula simplifies as it goes. A claim that became true there
# left the solver nothing to decide.
folds_to_true : Engine.Compiled -> Bool
folds_to_true = |compiled| Engine.goal(compiled, Failing) == Circuit.no

compiled_stats : Engine.Compiled -> { bits : U64, vars : U64, clauses : U64, definitions : U64 }
compiled_stats = |compiled| {
	size = Engine.size(compiled)
	bits = compiled.decls.fold(
		0,
		|acc, decl| acc + match decl.sort {
			Number(width) => width.to_u64()
			Flag => 1
		},
	)
	definitions = match compiled.term {
		Given(defs, _) => defs.len()
		_ => 0
	}
	{ bits, vars: size.solver_variables, clauses: size.clauses, definitions }
}

zero_effort : Solve.Effort
zero_effort = { conflicts: 0, decisions: 0, propagations: 0, restarts: 0 }

add_effort : Solve.Effort, Solve.Effort -> Solve.Effort
add_effort = |first, second| {
	conflicts: first.conflicts + second.conflicts,
	decisions: first.decisions + second.decisions,
	propagations: first.propagations + second.propagations,
	restarts: first.restarts + second.restarts,
}

remaining_conflict_budget : U64, Solve.Effort -> U64
remaining_conflict_budget = |budget, spent| if budget == Engine.no_limit {
	Engine.no_limit
} else if budget > spent.conflicts {
	budget - spent.conflicts
} else {
	0
}

range_u64 : U64, U64 -> List(U64)
range_u64 = |start, end| {
	count = if end > start {
		end - start
	} else {
		0
	}
	var $out = List.with_capacity(count)
	var $i = start
	while $i < end {
		$out = $out.append($i)
		$i = $i + 1
	}
	$out
}

selector_flags : List(U64), List(U64) -> List(Engine.FlagAssumption)
selector_flags = |selector_ids, active| {
	var $flags = List.with_capacity(selector_ids.len())
	var $idx = 0
	for sid in selector_ids {
		$flags = $flags.append({ id: sid, polarity: active.contains($idx) })
		$idx = $idx + 1
	}
	$flags
}

names_at : List(Str), List(U64) -> List(Str)
names_at = |names, indices| indices.map(|i| names.get(i) ?? "constraint #${i.to_str()}")

names_not_at : List(Str), List(U64) -> List(Str)
names_not_at = |names, chosen| {
	var $unused = []
	var $i = 0
	for name in names {
		if !chosen.contains($i) {
			$unused = $unused.append(name)
		}
		$i = $i + 1
	}
	$unused
}

pick_indices : List(a), List(U64) -> List(a)
pick_indices = |items, indices| {
	var $picked = List.with_capacity(indices.len())
	for idx in indices {
		match items.get(idx) {
			Ok(item) => {
				$picked = $picked.append(item)
			}
			Err(_) => {}
		}
	}
	$picked
}

extra_labels : List(Str), List(U64) -> List(Str)
extra_labels = |extra_names, indices| indices.map(|i| extra_names.get(i) ?? "constraint #${i.to_str()}")

dedup_u64 : List(U64) -> List(U64)
dedup_u64 = |items| {
	var $out = List.with_capacity(items.len())
	for item in items {
		if !$out.contains(item) {
			$out = $out.append(item)
		}
	}
	$out
}

CoreResult : [
	MinimalCore({ session : Engine.Session, indices : List(U64), calls : U64 }),
	CoreAborted({ session : Engine.Session, calls : U64 }),
]

# Ordered conjunction is not monotone in the presence of crashes. Remove
# selectors from right to left. Each retained selector has a counterexample
# to its removal. All earlier tests passed on that input (otherwise removal
# could not change the result), so deleting any earlier ones preserves that
# counterexample. For any strict subset, take its last missing selector.
# This proves inclusion minimality, including crash-only dependencies.
ordered_core : Engine.Session, List(U64), U64, U64 -> Try(CoreResult, Solve.Problem)
ordered_core = |initial, selectors, budget, initial_calls| {
	var $session = initial
	var $calls = initial_calls
	var $active = range_u64(0, selectors.len())
	var $i = selectors.len()
	while $i > 0 {
		$i = $i - 1
		rem = remaining_conflict_budget(budget, $session.spent)
		if budget != Engine.no_limit and rem == 0 {
			return Ok(CoreAborted({ session: $session, calls: $calls }))
		}
		index = $i
		trial = $active.keep_if(|id| id != index)
		(updated, result, _) = Engine.run_session($session, { proposed: [], assumed: [], flags: selector_flags(selectors, trial), budget: rem })?
		$session = updated
		$calls = $calls + 1
		match result {
			Nothing => {
				$active = trial
			}
			GaveUp(_) => return Ok(CoreAborted({ session: $session, calls: $calls }))
			Values(_) => {}
		}
	}
	Ok(MinimalCore({ session: $session, calls: $calls, indices: $active }))
}

qx_session : Engine.Session, (List(U64) -> { assumed : List(U64), flags : List(Engine.FlagAssumption) }), List(U64), List(U64), List(U64), U64, U64 -> Try(CoreResult, Solve.Problem)
qx_session = |sess, to_query, background, delta, candidates, total_budget, calls0| {
	var $sess = sess
	var $calls = calls0
	if !delta.is_empty() {
		rem = remaining_conflict_budget(total_budget, $sess.spent)
		if total_budget != Engine.no_limit and rem == 0 {
			return Ok(CoreAborted({ session: $sess, calls: $calls }))
		}
		q = to_query(background)
		(next_sess, ans, _) = Engine.run_session($sess, { proposed: [], assumed: q.assumed, flags: q.flags, budget: rem })?
		$sess = next_sess
		$calls = $calls + 1
		match ans {
			Nothing => return Ok(MinimalCore({ session: $sess, indices: [], calls: $calls }))
			GaveUp(_) => return Ok(CoreAborted({ session: $sess, calls: $calls }))
			Values(_) => {}
		}
	}
	if candidates.len() <= 1 {
		return Ok(MinimalCore({ session: $sess, indices: candidates, calls: $calls }))
	}
	mid = candidates.len() // 2
	left = candidates.take_first(mid)
	right = candidates.drop_first(mid)
	match qx_session($sess, to_query, background.concat(left), left, right, total_budget, $calls)? {
		CoreAborted(ab) => Ok(CoreAborted(ab))
		MinimalCore({ session: s1, indices: d2, calls: c1 }) => match qx_session(s1, to_query, background.concat(d2), d2, left, total_budget, c1)? {
			CoreAborted(ab) => Ok(CoreAborted(ab))
			MinimalCore({ session: s2, indices: d1, calls: c2 }) => Ok(MinimalCore({ session: s2, indices: d1.concat(d2), calls: c2 }))
		}
	}
}

SessionCoreOutcome : [SessionCore(List(U64)), SessionCoreGaveUp]

extract_session_core : Engine.Session, List(U64), U64 -> Try(SessionCoreOutcome, Solve.Problem)
extract_session_core = |sess0, assuming, budget| {
	unique = dedup_u64(assuming)
	if unique.is_empty() {
		return Ok(SessionCore([]))
	}
	(sess1, base_ans, _) = Engine.run_session(sess0, { proposed: [], assumed: [], flags: [], budget })?
	match base_ans {
		Nothing => Ok(SessionCore([]))
		GaveUp(_) => Ok(SessionCoreGaveUp)
		Values(_) => match qx_session(sess1, |sub| { assumed: sub, flags: [] }, [], [], unique, budget, 1)? {
			CoreAborted(_) => Ok(SessionCoreGaveUp)
			MinimalCore({ indices, .. }) => Ok(SessionCore(indices))
		}
	}
}

uint_term : Solve.Uint -> Term
uint_term = |Solve.Uint.(t)| t

claim_term : Solve.Claim -> Term
claim_term = |Solve.Claim.(t)| t

Frozen : {
	decls : List(Engine.Decl),
	given : Try(Term, Term.Fault),
	output : Try(Term, Term.Fault),
}

freeze : Solve.Vars(v), (v -> Solve.Claim), (v -> Term) -> Frozen
freeze = |Solve.Vars.(declare), given, output| {
	d = declare(symbolic)
	{ decls: d.source.decls, given: Term.elaborate(claim_term(given(d.value))), output: Term.elaborate(output(d.value)) }
}

read_unsigned : Term.Value -> Try(U64, Solve.Problem)
read_unsigned = |value| match value {
	Word(x, _) => Ok(x)
	Bit(_) => Err(Malformed)
}

read_signed : Term.Value -> Try(I64, Solve.Problem)
read_signed = |value| match value {
	Word(x, w) => Ok(signed_number(x, w))
	Bit(_) => Err(Malformed)
}

read_bit : Term.Value -> Try(Bool, Solve.Problem)
read_bit = |value| match value {
	Bit(x) => Ok(x)
	Word(_, _) => Err(Malformed)
}

eval_given : Frozen, List(U64) -> Try(Bool, Solve.Problem)
eval_given = |frozen, values| {
	t = frozen.given?
	Ok(Term.holds(t, values)?)
}

eval_output : Frozen, List(U64), (Term.Value -> Try(out, Solve.Problem)) -> Try(out, Solve.Problem)
eval_output = |frozen, values, read| {
	t = frozen.output?
	read(Term.eval(t, values)?)
}

cross_check_with : Frozen, (Term.Value -> Try(out, Solve.Problem)), (input -> List(U64)), (input -> out), List(input) -> Solve.CrossCheckOutcome(input, out)
	where [out.is_eq : out, out -> Bool]
cross_check_with = |frozen, read, assignment, concrete, inputs| {
	var $checked = 0.U64
	var $rejected = 0.U64
	for input in inputs {
		values = assignment(input)
		if !Engine.inside(frozen.decls, values) {
			return InvalidAssignment(input)
		}
		match eval_given(frozen, values) {
			Ok(Bool.False) => {
				$rejected = $rejected + 1
			}
			Err(problem) => return GivenCrashed({ input, problem })
			Ok(Bool.True) => {
				actual = concrete(input)
				match eval_output(frozen, values, read) {
					Ok(expected) => if expected != actual {
						return Disagreed({ input, symbolic: expected, concrete: actual })
					} else {
						$checked = $checked + 1
					}
					Err(problem) => return SymbolicCrashed({ input, problem })
				}
			}
		}
	}
	if $checked == 0 {
		AllRejected({ rejected: $rejected })
	} else {
		Agreed({ checked: $checked, rejected: $rejected })
	}
}

CrossCheckTargetInternal(input, out) : {
	name : Str,
	frozen : Frozen,
	read : Term.Value -> Try(out, Solve.Problem),
	show_out : out -> Str,
	generator : Fuzz.Generator(input),
	assignment : input -> List(U64),
	concrete : input -> out,
	examples : List(Fuzz.Example(input)),
	show : input -> Str,
	paired_target_name : Str,
	valid : input -> Bool,
}

cross_check_target_with : CrossCheckTargetInternal(input, out) -> Target
	where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs), out.is_eq : out, out -> Bool]
cross_check_target_with = |config| {
	frozen = config.frozen
	read = config.read
	show_out = config.show_out
	assignment = config.assignment
	concrete = config.concrete
	show = config.show
	Fuzz.target_with!({
		name: config.name,
		examples: config.examples,
		generator: config.generator,
		valid: config.valid,
		test!: |input| {
			values = assignment(input)
			if !Engine.inside(frozen.decls, values) {
				Telemetry.failed_check!("Solve.cross_check_target: domain")
				crash "Solve.cross_check_target: assignment outside the declared domain on ${show(input)}"
			}
			match eval_given(frozen, values) {
				Ok(Bool.False) => Fuzz.reject
				Err(problem) => {
					Telemetry.failed_check!("Solve.cross_check_target: precondition")
					crash "Solve.cross_check_target: precondition crashed (${Str.inspect(problem)}) on ${show(input)}"
				}
				Ok(Bool.True) => {
					Star.mark!("precondition satisfied")
					actual = concrete(input)
					match eval_output(frozen, values, read) {
						Ok(expected) => {
							if expected != actual {
								Telemetry.failed_check!("Solve.cross_check_target: result")
								crash "Solve.cross_check_target: symbolic (${show_out(expected)}) disagreed with compiled code (${show_out(actual)}) on ${show(input)}"
							}
							Star.mark!("symbolic and concrete agreed")
							Fuzz.keep
						}
						Err(problem) => {
							Telemetry.failed_check!("Solve.cross_check_target: symbolic crash")
							crash "Solve.cross_check_target: symbolic term crashed (${Str.inspect(problem)}) while compiled code returned ${show_out(actual)} on ${show(input)}"
						}
					}
				}
			}
		},
		show,
		paired_target_name: config.paired_target_name,
	}).with_goals(["precondition satisfied", "symbolic and concrete agreed"])
}

ProveAndCheckInternal(input, v, out) : {
	name : Str,
	vars : Solve.Vars(v),
	given : v -> Solve.Claim,
	sym_term : v -> Term,
	bind_claim : v, Term -> Solve.Claim,
	read : Term.Value -> Try(out, Solve.Problem),
	show_out : out -> Str,
	generator : Fuzz.Generator(input),
	assignment : input -> List(U64),
	concrete : input -> out,
	examples : List(Fuzz.Example(input)),
	show : input -> Str,
	seed : [Unseeded, Seeded(v -> input)],
	budget : U64,
	variable_names : List(Str),
	certify : Solve.Certify,
	check_necessity : Bool,
	valid : input -> Bool,
}

# -- What a term skips -------------------------------------------------------
#
# A term runs only what it needs. The branch of an `if` that is not taken, and
# the elements of a table that are not read, may crash without anybody
# noticing. Compiled Roc computes a value where it is bound and builds a whole
# list before it reads one element, so the same function can crash there.

is_truth_term : Term, List(Term) -> Bool
is_truth_term = |term, defs| match term {
	Truth(_) | Flag(_) | Overflows(_, _, _) | Compare(_, _, _) | SignedOverflows(_, _, _) | SignedCompare(_, _, _) | Not(_) | All(_) | Any(_) | Implies(_, _) | Same(_, _) => Bool.True
	Choose(_, a, _) => is_truth_term(a, defs)
	Shared(_, inner) => is_truth_term(inner, defs)
	Given(inner_defs, body) => is_truth_term(body, inner_defs)
	Ref(id) => match defs.get(id) {
		Ok(def) => is_truth_term(def, defs.take_first(id))
		Err(_) => Bool.False
	}
	_ => Bool.False
}

# True for every value of the term, and a crash where the term crashes.
touching : Term, List(Term) -> Term
touching = |term, defs| if is_truth_term(term, defs) {
	Same(term, term)
} else {
	Compare(Eq, term, term)
}

# The operands that always run, and those that run only when chosen.
operands : Term -> { always : List(Term), chosen : List(Term) }
operands = |term| match term {
	Choose(c, a, b) => { always: [c], chosen: [a, b] }
	Select(items, idx) => { always: [idx], chosen: items }
	SelectOr(items, idx, fallback) => { always: [idx], chosen: items.append(fallback) }
	Update(items, idx, val, _) => { always: [idx], chosen: items.append(val) }
	Implies(a, b) => { always: [a], chosen: [b] }
	All(items) | Any(items) => { always: items.take_first(1), chosen: items.drop_first(1) }
	_ => { always: Term.operation(term).args, chosen: [] }
}

# Can running the term crash, as far as its operators tell? `marks` answers for
# the definitions.
may_crash : Term, List(Bool) -> Bool
may_crash = |term, marks| match term {
	Arith(Plus, _, _) | Arith(Minus, _, _) | Arith(Times, _, _) | Arith(Div, _, _) | Arith(Rem, _, _) => Bool.True
	Resize(Checked, _, _) | Signed(_, _, _) | SignedResize(_, _) | SignedDiv(_, _, _) | Select(_, _) => Bool.True
	Ref(id) => marks.get(id) ?? Bool.False
	_ => operands(term).always.any(|part| may_crash(part, marks))
}

max_skipped_parts : U64
max_skipped_parts = 8

SkippedParts : { parts : List(Term), visited : List(U64) }

# Up to `max_skipped_parts` operands that may be skipped and may crash.
# `Everywhere` also looks behind `and`, `or` and `implies`, which are how a
# claim guards its own arithmetic.
collect_skipped : Term, List(Term), List(Bool), [Everywhere, InValues], SkippedParts -> SkippedParts
collect_skipped = |term, defs, marks, where_, state| if state.parts.len() >= max_skipped_parts {
	state
} else {
	match term {
		Ref(id) => if state.visited.contains(id) {
			state
		} else {
			match defs.get(id) {
				Ok(def) => collect_skipped(def, defs, marks, where_, { ..state, visited: state.visited.append(id) })
				Err(_) => state
			}
		}
		_ => {
			{ always, chosen } = operands(term)
			guard = match term {
				Implies(_, _) | All(_) | Any(_) => Bool.True
				_ => Bool.False
			}
			var $state = state
			for part in chosen {
				if (where_ == Everywhere or !guard) and $state.parts.len() < max_skipped_parts and may_crash(part, marks) and !$state.parts.contains(part) {
					$state = { ..$state, parts: $state.parts.append(part) }
				}
			}
			for part in always.concat(chosen) {
				$state = collect_skipped(part, defs, marks, where_, $state)
			}
			$state
		}
	}
}

split_definitions : Term -> (List(Term), Term)
split_definitions = |term| match term {
	Given(defs, body) => (defs, body)
	_ => ([], term)
}

skipped_parts : List(Term), Term, [Everywhere, InValues] -> List(Term)
skipped_parts = |defs, body, where_| {
	var $marks = []
	for def in defs {
		$marks = $marks.append(may_crash(def, $marks))
	}
	collect_skipped(body, defs, $marks, where_, { parts: [], visited: [] }).parts
}

# Values that meet the premise and on which the part crashes.
crashing_part : List(Engine.Decl), List(Term), Term, Term, U64 -> Try(List(U64), [NoSuchValues])
crashing_part = |decls, defs, premise, part, budget| {
	compiled = Engine.compile(decls, under_definitions(defs, Implies(premise, touching(part, defs)))) ? |_| NoSuchValues
	answer = Engine.one_within(compiled, Failing, [], budget) ? |_| NoSuchValues
	match answer {
		Values(values) => if Term.holds(under_definitions(defs, premise), values) == Ok(Bool.True) {
			Ok(values)
		} else {
			Err(NoSuchValues)
		}
		_ => Err(NoSuchValues)
	}
}

# The search for inputs worth trying is an extra, so it gets a small budget.
probe_budget : U64
probe_budget = 2_000

# A proved claim that skips a crash says so, with values where it happens.
skipped_note : Engine.Compiled, Str -> List(WorkerNotePayload)
skipped_note = |compiled, name| {
	(defs, body) = split_definitions(compiled.term)
	parts = skipped_parts(defs, body, InValues)
	if parts.is_empty() {
		return []
	}
	paths = collect_premise_paths(compiled.term).paths
	premise = match paths {
		[] => Truth(Bool.True)
		_ => Any(paths.map(|path| All(path.map(|p| p.term))))
	}
	for part in parts {
		match crashing_part(compiled.decls, defs, premise, part, probe_budget) {
			Ok(values) => return [
				{
					severity: "info",
					code: "solve_skipped_crash",
					trust_level: "full",
					message: "'${name}' skips a part that would crash on the inputs ${Str.join_with(values.map(U64.to_str), ", ")}. The proof does not cover that part. A compiled function that computes it before choosing crashes there.",
				},
			]
			Err(NoSuchValues) => {}
		}
	}
	[]
}

# Corners of the declared ranges: every variable at its lowest, every one at
# its highest, and each of the first four at one end with the rest at the
# other.
corners : List(Engine.Decl) -> List(List(U64))
corners = |decls| {
	lowest = decls.map(|d| d.lo)
	highest = decls.map(|d| d.hi)
	var $out = [lowest, highest]
	for i in range_u64(0, U64.min(decls.len(), 4)) {
		for values in [
			lowest.map_with_index(|value, at| if (at == i) (highest.get(at) ?? value) else value),
			highest.map_with_index(|value, at| if (at == i) (lowest.get(at) ?? value) else value),
		] {
			if !$out.contains(values) {
				$out = $out.append(values)
			}
		}
	}
	$out
}

# Term.shared is idempotent. A nested pair of Shared nodes can only be
# constructed here, never by calling .shared() on an unrelated equal term.
mark_output : Term -> Term
mark_output = |term| Shared(Term.fingerprint128(term), Term.shared(term))

prove_and_check_with : ProveAndCheckInternal(input, v, out) -> Target
	where [input.Fuzz.Encodable, input.Fuzz.Parseable(errs), out.is_eq : out, out -> Bool]
prove_and_check_with = |config| {
	proof_name = "${config.name}-proof"
	check_name = "${config.name}-check"
	# Build both callbacks once over the declared symbolic environment. Reuse
	# the same terms for the proof, seed and differential evaluator.
	Solve.Vars.(declare) = config.vars
	d = declare(symbolic)
	g = (config.given)(d.value)
	raw = (config.sym_term)(d.value)
	frozen = { decls: d.source.decls, given: Term.elaborate(claim_term(g)), output: Term.elaborate(raw) }
	out = mark_output(frozen.output ?? raw)
	bound = (config.bind_claim)(d.value, out)
	shared_sym = |_| out
	bound_claim = |_| bound
	premise = |_| g
	proof_config = {
		name: proof_name,
		vars: config.vars,
		claim: |_| g.implies(bound),
		extras: |_| [],
		budget: config.budget,
		variable_names: config.variable_names,
		query: ProveWhen,
		certify: config.certify,
		expect_mode: None,
		vacuity: Check,
		extra_names: [],
		check_necessity: config.check_necessity,
		given_pair: Pair(premise, bound_claim),
		required_symbolic: Required(shared_sym),
	}
	proof_target = Solve.group(
		proof_name,
		[
			match config.seed {
				Seeded(lower) => with_replay(proof_config, |values| replay_compiled!(config, frozen, lower, proof_name, values))
				Unseeded => with_note(
					make_claim_spec(proof_config),
					{
						severity: "info",
						code: "solve_pair_without_seed",
						trust_level: "full",
						message: "'${check_name}' has no `seed`, so it cannot try the ends of the ranges, the inputs on which '${proof_name}' skips a crash, or a counterexample. Its inputs come from its own examples and generator. Set `seed: Seeded(...)`.",
					},
				)
			},
		],
	)
	examples = match config.seed {
		Unseeded => config.examples
		Seeded(lower) => {
			vars = config.vars
			given = premise
			budget = config.budget
			label = config.name
			decls = d.source.decls
			frozen_given = frozen.given
			witness_input = || {
				match validate_bound_claim(vars, shared_sym, bound_claim) {
					Err(prob) => crash "Solve.prove_and_check: bound claim validation failed (${Str.inspect(prob)}) for \"${label}\""
					Ok({}) => {}
				}
				# When the claim fails for every input, the proof says so. The
				# check still runs the function, on an input that meets `given`.
				witness = match Solve.find_within(vars, |v| given(v).both(bound_claim(v)), budget) {
					Ok(None) => Solve.find_within(vars, given, budget)
					other => other
				}
				match witness {
					Ok(Found(values)) => lower(values)
					Ok(None) => crash "Solve.prove_and_check: no input satisfies given for \"${label}\""
					Ok(GaveUp(eff)) => crash "Solve.prove_and_check: witness search gave up after ${eff.conflicts.to_str()} conflicts for \"${label}\""
					Err(prob) => crash "Solve.prove_and_check: witness search failed (${Str.inspect(prob)}) for \"${label}\""
				}
			}
			seeded = Fuzz.example({ name: "${label}-witness", revision: "1", make: witness_input })
			# The ends of the ranges, each moved to the nearest values that
			# meet `given`.
			at_ends = corners(decls).map_with_index(
				|corner, i| Fuzz.example({
					name: "${label}-boundary-${(i + 1).to_str()}",
					revision: "1",
					make: || {
						fits = match frozen_given {
							Ok(term) => Term.holds(term, corner) == Ok(Bool.True)
							Err(_) => Bool.False
						}
						if fits {
							lower(fill(vars, corner))
						} else {
							match Solve.find_near_within(vars, given, corner, probe_budget) {
								Ok(Found(near)) => lower(near)
								_ => witness_input()
							}
						}
					},
				}),
			)
			# Inputs on which something that the term skips would crash.
			paired = Term.elaborate(Implies(claim_term(g), touching(Term.shared(raw), [])))
			skipping = match paired {
				Ok(whole) => {
					(defs, body) = split_definitions(whole)
					match body {
						Implies(met, touched) => skipped_parts(defs, touched, Everywhere).map(|part| (defs, met, part))
						_ => []
					}
				}
				Err(_) => []
			}
			at_skips = skipping.map_with_index(
				|(defs, met, part), i| Fuzz.example({
					name: "${label}-skipped-${(i + 1).to_str()}",
					revision: "1",
					make: || match crashing_part(decls, defs, met, part, probe_budget) {
						Ok(values) => lower(fill(vars, values))
						Err(NoSuchValues) => witness_input()
					},
				}),
			)
			config.examples.append(seeded).concat(at_ends).concat(at_skips)
		}
	}
	check_target = cross_check_target_with({
		name: check_name,
		frozen,
		read: config.read,
		show_out: config.show_out,
		generator: config.generator,
		assignment: config.assignment,
		concrete: config.concrete,
		examples,
		show: config.show,
		paired_target_name: proof_name,
		valid: config.valid,
	})
	Target.new_suite([proof_target, check_target])
}

# A failed proof is about the symbolic copy. Run the compiled function on the
# same values, and say whether it fails there too or whether the copy is wrong.
replay_compiled! : ProveAndCheckInternal(input, v, out), Frozen, (v -> input), Str, List(U64) => {}
	where [out.is_eq : out, out -> Bool]
replay_compiled! = |config, frozen, lower, name, values| {
	read = config.read
	show_out = config.show_out
	assignment = config.assignment
	valid = config.valid
	show = config.show
	concrete = config.concrete
	untried! = |why| report_note!({
		severity: "caveat",
		code: compiled_untried_code,
		trust_level: "caveat",
		message: "The compiled function was not run on this input, because ${why}. The mistake may be in the function or in its symbolic copy.",
	})
	match eval_given(frozen, values) {
		Ok(Bool.True) => {
			Telemetry.replay!({ code: compiled_untried_code, before: "The compiled function was not run on this input, because the input could not be built: " })
			input = lower(fill(config.vars, values))
			same = assignment(input) == values and valid(input)
			shown = show(input)
			Telemetry.replay_done!()
			if !same {
				return untried!("`seed` and `assignment` do not undo each other")
			}
			Telemetry.replay!({ code: "solve_compiled_fails", before: "The compiled function crashes on this input too: " })
			actual = concrete(input)
			Telemetry.replay_done!()
			copy = eval_output(frozen, values, read)
			if copy == Ok(actual) {
				report_note!({
					severity: "info",
					code: "solve_compiled_fails",
					trust_level: "full",
					message: "The compiled function returns the same value on this input, ${show_out(actual)}, so it breaks the claim too",
				})
			} else {
				gave = match copy {
					Ok(value) => "gives ${show_out(value)}"
					Err(problem) => "crashes (${Str.inspect(problem)})"
				}
				report_note!({
					severity: "caveat",
					code: "solve_copy_differs",
					trust_level: "caveat",
					message: "The symbolic copy in `${name}` disagrees with the compiled function, so this says nothing against the function: on ${shown} the copy ${gave} and the function returns ${show_out(actual)}. Correct the copy",
				})
			}
		}
		_ => untried!("the premise itself crashes on it")
	}
}

compiled_untried_code : Str
compiled_untried_code = "solve_compiled_untried"

validate_bound_claim : Solve.Vars(v), (v -> Term), (v -> Solve.Claim) -> Try({}, Solve.Problem)
validate_bound_claim = |Solve.Vars.(declare), mk_sym, mk_claim| {
	declared = declare(symbolic)
	sym_t = mk_sym(declared.value)
	Solve.Claim.(claim_t) = mk_claim(declared.value)
	if uses_output(claim_t, sym_t) {
		Ok({})
	} else {
		Err(UnreferencedSymbolic)
	}
}

is_nonlinear_op : Str -> Bool
is_nonlinear_op = |name| match name {
	"multiply" | "multiply_wrap" | "multiply_overflows" | "divide" | "remainder" | "signed_multiply_checked" | "signed_multiply_overflows" | "signed_divide" | "signed_remainder" => Bool.True
	_ => Bool.False
}

compare_strs : Str, Str -> [Before, Same, After]
compare_strs = |left, right| {
	left_bytes = Str.to_utf8(left)
	right_bytes = Str.to_utf8(right)
	pairs = List.map2(left_bytes, right_bytes, |l, r| (l, r))
	byte_order = List.fold_until(
		pairs,
		Same,
		|_, (l, r)| {
			if l < r {
				Break(Before)
			} else if l > r {
				Break(After)
			} else {
				Continue(Same)
			}
		},
	)
	match byte_order {
		Same => if left_bytes.len() < right_bytes.len() {
			Before
		} else if left_bytes.len() > right_bytes.len() {
			After
		} else {
			Same
		}
		other => other
	}
}

compare_hotspots : Solve.BlastHotspot, Solve.BlastHotspot -> [Before, Same, After]
compare_hotspots = |a, b| if a.clauses_added > b.clauses_added {
	Before
} else if a.clauses_added < b.clauses_added {
	After
} else {
	match compare_strs(a.op_name, b.op_name) {
		Before => Before
		After => After
		Same => if a.width_bits < b.width_bits {
			Before
		} else if a.width_bits > b.width_bits {
			After
		} else {
			Same
		}
	}
}

diagnose_compiled : Engine.Compiled, [Find, Prove] -> Solve.GaveUpDiagnosis
diagnose_compiled = |compiled, question| {
	size = Engine.size(compiled)
	total_clauses = size.clauses
	var $nonlinear_clauses = 0
	var $linear_ops = 0
	var $hotspots = []
	match compiled.net.profile {
		Tracked(profile) => {
			for (op_name, width_bits) in profile.ops.keys() {
				cost = profile.ops.get((op_name, width_bits)) ?? { count: 0, clauses: 0 }
				if is_nonlinear_op(op_name) {
					$nonlinear_clauses = $nonlinear_clauses + cost.clauses
				} else {
					$linear_ops = $linear_ops + cost.count
				}
				share_pct = if total_clauses > 0 {
					(cost.clauses * 100) // total_clauses
				} else {
					0
				}
				$hotspots = $hotspots.append({
					op_name,
					width_bits,
					op_count: cost.count,
					clauses_added: cost.clauses,
					share_pct,
				})
			}
		}
		Untracked => {}
	}
	hotspots = List.sort_with($hotspots, compare_hotspots)
	nonlinear_share_pct = if total_clauses > 0 {
		($nonlinear_clauses * 100) // total_clauses
	} else {
		0
	}
	q_label = match question {
		Find => "Find"
		Prove => "Prove"
	}
	(kind, summary, suggestions) = if nonlinear_share_pct >= 40 {
		(
			NonlinearArithmetic,
			"${q_label} exhausted budget due to nonlinear arithmetic (${nonlinear_share_pct.to_str()}% of ${total_clauses.to_str()} clauses).",
			[
				"Narrow integer bit widths (e.g. u64_in or uint) where possible.",
				"Replace variable multiply/divide/remainder with bit shifts or constants.",
				"Split multi-stage arithmetic proofs with Solve.lemmas_target.",
			],
		)
	} else if total_clauses > 50_000 and $linear_ops > 50 {
		(
			UnsharedDag,
			"${q_label} exhausted budget on a large unshared DAG (${total_clauses.to_str()} clauses across ${$linear_ops.to_str()} ops).",
			[
				"Wrap repeated subterms in .shared() or SolveDsl let-bindings so circuits grow linearly.",
				"Compile and run heavy proofs with roc test --opt=speed.",
			],
		)
	} else {
		(
			SearchBudget,
			"${q_label} exhausted its conflict budget (${total_clauses.to_str()} clauses, ${size.bits.to_str()} free bits).",
			[
				"Increase the conflict budget or run under roc test --opt=speed.",
				"Tighten declared variable ranges using u8_in..u64_in.",
			],
		)
	}
	{
		kind,
		summary,
		free_variables: size.free_variables,
		bits: size.bits,
		solver_variables: size.solver_variables,
		total_clauses,
		nonlinear_clauses: $nonlinear_clauses,
		nonlinear_share_pct,
		hotspots,
		suggestions,
	}
}

diagnostic_kind_str : [NonlinearArithmetic, UnsharedDag, SearchBudget] -> Str
diagnostic_kind_str = |kind| match kind {
	NonlinearArithmetic => "nonlinear_arithmetic"
	UnsharedDag => "unshared_dag"
	SearchBudget => "search_budget"
}

gave_up_diagnostic_json : Solve.GaveUpDiagnosis -> Str
gave_up_diagnostic_json = |diag| {
	top_hotspots = diag.hotspots.take_first(5).map(
		|h| Telemetry.object([
			("op_name", Telemetry.string(h.op_name)),
			("width_bits", h.width_bits.to_str()),
			("op_count", h.op_count.to_str()),
			("clauses_added", h.clauses_added.to_str()),
			("share_pct", h.share_pct.to_str()),
		]),
	)
	Telemetry.object([
		("kind", Telemetry.string(diagnostic_kind_str(diag.kind))),
		("summary", Telemetry.string(diag.summary)),
		("total_clauses", diag.total_clauses.to_str()),
		("nonlinear_clauses", diag.nonlinear_clauses.to_str()),
		("nonlinear_share_pct", diag.nonlinear_share_pct.to_str()),
		("hotspots", Telemetry.array(top_hotspots)),
		("suggestions", Telemetry.array(diag.suggestions.map(Telemetry.string))),
	])
}

SuiteQuery : [Prove, ProveWhen, Find(List(U64)), Enumerate(U64), Ask(List(U64), List(U64))]

VacuityStatus : [CheckedWitnessed, CheckedSat, Incomplete, Vacuous, SkippedLiteralFalse, Ignored, NotApplicable]

vacuity_status_str : VacuityStatus -> Str
vacuity_status_str = |status| match status {
	CheckedWitnessed => "checked_witnessed"
	Incomplete => "incomplete"
	CheckedSat => "checked_sat"
	Vacuous => "vacuous"
	SkippedLiteralFalse => "skipped_literal_false"
	Ignored => "ignored"
	NotApplicable => "not_applicable"
}

NecessityStatus : [Necessary, Redundant, BudgetSkipped, NotChecked]

necessity_status_str : NecessityStatus -> Str
necessity_status_str = |status| match status {
	Necessary => "necessary"
	Redundant => "redundant"
	BudgetSkipped => "budget_skipped"
	NotChecked => "not_checked"
}

WorkerNotePayload : {
	severity : Str,
	code : Str,
	trust_level : Str,
	message : Str,
}

ClaimOutcome : {
	verdict : Str,
	status : U8,
	effort : Engine.Effort,
	solutions : List(List(U64)),
	certified : Bool,
	certify_requested : Bool,
	vacuous : Bool,
	vacuity_status : VacuityStatus,
	necessity_status : NecessityStatus,
	proof_steps : Try(U64, [NotCertified]),
	unsat_core : Try(List(Str), [NoCore]),
	dropped_hypotheses : Try(List(Str), [NoDropped]),
	diagnostic_json : Str,
	notes : List(WorkerNotePayload),
}

ClaimConfig(v) : {
	name : Str,
	vars : Solve.Vars(v),
	claim : v -> Solve.Claim,
	extras : v -> List(Solve.Claim),
	budget : U64,
	variable_names : List(Str),
	query : SuiteQuery,
	certify : Solve.Certify,
	expect_mode : [None, Expect(Solve.ExpectMode)],
	vacuity : [Check, Ignore],
	extra_names : List(Str),
	check_necessity : Bool,
	given_pair : [None, Pair(v -> Solve.Claim, v -> Solve.Claim)],
	required_symbolic : [None, Required(v -> Term)],
}

make_claim_spec : ClaimConfig(v) -> Solve.ClaimSpec
make_claim_spec = |config| Solve.ClaimSpec.(
	{
		name: config.name,
		run!: |{ index, certify_override }| run_claim!(config, index, certify_override).status,
		evaluate: |certify_override| evaluate_claim_config(config, certify_override),
	},
)

# After a failed proof, `replay!` receives the values that break the claim. The
# claim is recorded by then, so nothing is lost if the function crashes.
with_replay : ClaimConfig(v), (List(U64) => {}) -> Solve.ClaimSpec
with_replay = |config, replay!| {
	Solve.ClaimSpec.(plain) = make_claim_spec(config)
	Solve.ClaimSpec.(
		{
			..plain,
			run!: |{ index, certify_override }| {
				ended = run_claim!(config, index, certify_override)
				match ended.broken_by {
					Broken(values) => replay!(values)
					Unbroken => {}
				}
				ended.status
			},
		},
	)
}

report_note! : WorkerNotePayload => {}
report_note! = |note| Telemetry.row!(
	29,
	[
		("severity", Telemetry.string(note.severity)),
		("code", Telemetry.string(note.code)),
		("trust_level", Telemetry.string(note.trust_level)),
		("message", Telemetry.string(note.message)),
	],
)

# Every legal target assignment is universally quantified in this query.
# Range checking the raw witness establishes that a matching assignment
# exists even when the target builder maps many assignments to one value.
check_link_witness : List(Engine.Decl), U64, List(Solve.Uint), Solve.Claim -> Solve.Claim
check_link_witness = |decls, offset, witness, relation| {
	if witness.len() != decls.len() {
		return Solve.truth(Bool.False)
	}
	var $bounds = []
	var $matches = []
	var $i = 0.U64
	for decl in decls {
		value = witness.get($i) ?? Solve.num(0)
		id = offset + $i
		(target, width) = match decl.sort {
			Number(w) => (Solve.Uint.(Var(id, w)), w)
			Flag => (Solve.Uint.(Choose(Flag(id), Const(1, 1), Const(0, 1))), 1)
		}
		# Force the same width here and in target.eq(value), even when the
		# witness contains only literals and width-dependent arithmetic.
		lo = Solve.Uint.(Const(decl.lo, width))
		hi = Solve.Uint.(Const(decl.hi, width))
		$bounds = $bounds.append(value.gte(lo)).append(value.lte(hi))
		$matches = $matches.append(target.eq(value))
		$i = $i + 1
	}
	Solve.all($bounds).both(Solve.all($matches).implies(relation))
}

conditional_bridge : Solve.ClaimSpec -> Solve.ClaimSpec
conditional_bridge = |Solve.ClaimSpec.(spec)| {
	note = {
		severity: "caveat",
		code: "solve_conditional_bridge",
		trust_level: "caveat",
		message: "Bridge '${spec.name}' applies only to linked pairs. Enable Total(witness) to check coverage of the previous frontier.",
	}
	with_note(Solve.ClaimSpec.(spec), note)
}

with_note : Solve.ClaimSpec, WorkerNotePayload -> Solve.ClaimSpec
with_note = |Solve.ClaimSpec.(spec), note| {
	Solve.ClaimSpec.(
		{
			name: spec.name,
			run!: |options| {
				report_note!(note)
				(spec.run!)(options)
			},
			evaluate: |mode| {
				r = (spec.evaluate)(mode)?
				Ok({ ..r, notes: r.notes.append(note) })
			},
		},
	)
}

failing_claim_spec : Str, U64, Solve.Problem, Str -> Solve.ClaimSpec
failing_claim_spec = |name, budget, problem, message| Solve.ClaimSpec.(
	{
		name,
		run!: |{ index, certify_override: _override }| {
			Telemetry.row!(11, [("claim_index", index.to_str())])
			base = [
				("claim_index", index.to_str()),
				("name", Telemetry.string(name)),
				("query_kind", Telemetry.string("prove_when")),
				("assumptions_json", "null"),
				("conflict_budget", Telemetry.unsigned(budget)),
				("expect_mode", "null"),
			]
			claim_problem_with_message!(base, problem, message)
		},
		evaluate: |_override| Err(problem),
	},
)

expect_mode_str : Solve.ExpectMode -> Str
expect_mode_str = |mode| match mode {
	Satisfiable => "Satisfiable"
	Unsatisfiable => "Unsatisfiable"
	Either => "Either"
}

expect_mode_json : [None, Expect(Solve.ExpectMode)] -> Str
expect_mode_json = |opt| match opt {
	None => "null"
	Expect(mode) => Telemetry.string(expect_mode_str(mode))
}

max_vacuity_paths : U64
max_vacuity_paths = 32

is_literal_false : Term, List(Term), U64 -> Bool
is_literal_false = |term, defs, fuel| match term {
	Truth(Bool.False) => Bool.True
	Any(items) => items.is_empty()
	Not(inner) => is_literal_true(inner, defs, fuel)
	Shared(_, inner) => is_literal_false(inner, defs, fuel)
	Ref(id) => if fuel == 0 {
		Bool.False
	} else {
		match defs.get(id) {
			Ok(def) => is_literal_false(def, defs, fuel - 1)
			Err(_) => Bool.False
		}
	}
	_ => Bool.False
}

is_literal_true : Term, List(Term), U64 -> Bool
is_literal_true = |term, defs, fuel| match term {
	Truth(Bool.True) => Bool.True
	All(items) => items.is_empty()
	Not(inner) => is_literal_false(inner, defs, fuel)
	Shared(_, inner) => is_literal_true(inner, defs, fuel)
	Ref(id) => if fuel == 0 {
		Bool.False
	} else {
		match defs.get(id) {
			Ok(def) => is_literal_true(def, defs, fuel - 1)
			Err(_) => Bool.False
		}
	}
	_ => Bool.False
}

# `stated` is false for a premise that was read out of an `or` whose sides do
# not say which is the premise, so it may be no premise at all.
Premise : { term : Term, stated : Bool }

CollectedPaths : {
	defs : List(Term),
	paths : List(List(Premise)),
	has_unconditional : Bool,
	has_top_level_literal_false : Bool,
	disabled_in_conjunction : Bool,
	capped : Bool,
	unsupported : List(Str),
	def_premises : List(Bool),
}

# Record the presence of premise-bearing subtrees even in positions
# where we do not know how to compute a meaningful witness path. Compute
# once for each definition so a shared DAG does not expand into a tree.
has_premise : Term, List(Term), List(Bool) -> Bool
has_premise = |node, defs, marks| match node {
	Implies(_, _) => Bool.True
	Ref(id) => marks.get(id) ?? Bool.True
	Choose(cond, left, right) =>
		is_literal_true(left, defs, defs.len() + 1) or is_literal_true(right, defs, defs.len() + 1)
			or [cond, left, right].any(|arg| has_premise(arg, defs, marks))
	_ => Term.operation(node).args.any(|arg| has_premise(arg, defs, marks))
}

mark_unsupported : Term, Str, CollectedPaths -> CollectedPaths
mark_unsupported = |node, position, state| if state.unsupported.contains(position) or !has_premise(node, state.defs, state.def_premises) {
	state
} else {
	{ ..state, unsupported: state.unsupported.append(position) }
}

## Collect maximal positive-position premise paths across `Given`, `Ref`,
## `All`, `Implies`, the same implication written with `Not` and `Any`, and
## degenerate `Choose(c, t, Truth(True))` / `Choose(c, Truth(True), e)`. Caps distinct paths at `max_vacuity_paths`.
collect_premise_paths : Term -> CollectedPaths
collect_premise_paths = |term| {
	(defs, body) = match term {
		Given(d, b) => (d, b)
		other => ([], other)
	}
	var $marks = []
	for def in defs {
		$marks = $marks.append(has_premise(def, defs, $marks))
	}
	init : CollectedPaths
	init = {
		defs,
		paths: [],
		has_unconditional: Bool.False,
		has_top_level_literal_false: Bool.False,
		disabled_in_conjunction: Bool.False,
		capped: Bool.False,
		unsupported: [],
		def_premises: $marks,
	}
	walk_premise_paths(body, defs, defs.len() + 1, [], Bool.False, init)
}

# The sides of a disjunction, looking through `Shared`, definitions, nested
# `Any` and negated conjunctions. `not p` comes back as `Without(p)`.
disjuncts : Term, List(Term), U64 -> List([Side(Term), Without(Term)])
disjuncts = |node, defs, fuel| match node {
	Shared(_, inner) => disjuncts(inner, defs, fuel)
	Any(items) => items.join_map(|item| disjuncts(item, defs, fuel))
	Not(inner) => conjuncts(inner, defs, fuel).map(
		|part| match part {
			Side(term) => Without(term)
			Without(term) => Side(term)
		},
	)
	Ref(id) => if fuel == 0 {
		[Side(node)]
	} else {
		match defs.get(id) {
			Ok(def) => match disjuncts(def, defs, fuel - 1) {
				[Side(_)] => [Side(node)]
				parts => parts
			}
			Err(_) => [Side(node)]
		}
	}
	_ => [Side(node)]
}

# The parts of a conjunction in the same form, for the inside of a `Not`.
conjuncts : Term, List(Term), U64 -> List([Side(Term), Without(Term)])
conjuncts = |node, defs, fuel| match node {
	Shared(_, inner) => conjuncts(inner, defs, fuel)
	All(items) => items.join_map(|item| conjuncts(item, defs, fuel))
	Not(inner) => match disjuncts(inner, defs, fuel) {
		[Side(term)] => [Without(term)]
		[Without(term)] => [Side(term)]
		parts => parts.map(
			|part| match part {
				Side(term) => Without(term)
				Without(term) => Side(term)
			},
		)
	}
	Ref(id) => if fuel == 0 {
		[Side(node)]
	} else {
		match defs.get(id) {
			Ok(def) => match conjuncts(def, defs, fuel - 1) {
				[Side(_)] => [Side(node)]
				parts => parts
			}
			Err(_) => [Side(node)]
		}
	}
	_ => [Side(node)]
}

# `x.neq(y)` is `Not(Compare(Eq, x, y))`, exactly like `x.eq(y).not()`.
may_be_neq : Term -> Bool
may_be_neq = |term| match term {
	Compare(Eq, _, _) => Bool.True
	_ => Bool.False
}

# `not p or q` is `p implies q`: its negated sides are premises and the others
# the conclusion. With every side negated, the first is taken as the premise,
# but nothing in the claim says so.
walk_disjunction : Term, List(Term), U64, List(Premise), Bool, CollectedPaths -> CollectedPaths
walk_disjunction = |node, defs, fuel, prefix, in_conjunction, state| {
	parts = disjuncts(node, defs, fuel)
	negated = parts.join_map(
		|part| match part {
			Without(term) => [term]
			Side(_) => []
		},
	)
	others = parts.join_map(
		|part| match part {
			Side(term) => [term]
			Without(_) => []
		},
	)
	(premises, stated) = if others.is_empty() {
		(negated.take_first(1), Bool.False)
	} else {
		(negated, !negated.all(may_be_neq))
	}
	if premises.is_empty() or parts.len() < 2 {
		return record_leaf_path(defs, prefix, in_conjunction, mark_unsupported(node, Term.operation(node).name, state))
	}
	marked = negated.fold(state, |acc, term| mark_unsupported(term, "implication antecedent", acc))
	longer = prefix.concat(premises.map(|term| { term, stated }))
	match others {
		[only] => walk_premise_paths(only, defs, fuel, longer, in_conjunction, marked)
		_ => record_leaf_path(defs, longer, in_conjunction, others.fold(marked, |acc, term| mark_unsupported(term, "any", acc)))
	}
}

walk_premise_paths : Term, List(Term), U64, List(Premise), Bool, CollectedPaths -> CollectedPaths
walk_premise_paths = |node, defs, fuel, prefix, in_conjunction, state| match node {
	Shared(_, inner) => walk_premise_paths(inner, defs, fuel, prefix, in_conjunction, state)
	Ref(id) => if fuel == 0 {
		record_leaf_path(defs, prefix, in_conjunction, state)
	} else {
		match defs.get(id) {
			Ok(def) => walk_premise_paths(def, defs, fuel - 1, prefix, in_conjunction, state)
			Err(_) => record_leaf_path(defs, prefix, in_conjunction, state)
		}
	}
	Implies(premise, rest) => walk_premise_paths(rest, defs, fuel, prefix.append({ term: premise, stated: Bool.True }), in_conjunction, mark_unsupported(premise, "implication antecedent", state))
	Choose(cond, then_branch, else_branch) => {
		lit_fuel = defs.len() + 1
		if is_literal_true(else_branch, defs, lit_fuel) {
			walk_premise_paths(then_branch, defs, fuel, prefix.append({ term: cond, stated: Bool.True }), in_conjunction, mark_unsupported(cond, "conditional guard", state))
		} else if is_literal_true(then_branch, defs, lit_fuel) {
			walk_premise_paths(else_branch, defs, fuel, prefix.append({ term: Not(cond), stated: Bool.True }), in_conjunction, mark_unsupported(cond, "conditional guard", state))
		} else {
			record_leaf_path(defs, prefix, in_conjunction, mark_unsupported(node, Term.operation(node).name, state))
		}
	}
	All(items) => match items {
		[] => record_leaf_path(defs, prefix, in_conjunction, state)
		[only] => walk_premise_paths(only, defs, fuel, prefix, in_conjunction, state)
		_ => {
			var $cur = state
			for item in items {
				$cur = walk_premise_paths(item, defs, fuel, prefix, Bool.True, $cur)
			}
			$cur
		}
	}
	Any(_) | Not(_) => walk_disjunction(node, defs, fuel, prefix, in_conjunction, state)
	_ => record_leaf_path(defs, prefix, in_conjunction, mark_unsupported(node, Term.operation(node).name, state))
}

record_leaf_path : List(Term), List(Premise), Bool, CollectedPaths -> CollectedPaths
record_leaf_path = |defs, prefix, in_conjunction, state| if prefix.is_empty() {
	{ ..state, has_unconditional: Bool.True }
} else if prefix.any(|p| p.stated and is_literal_false(p.term, defs, defs.len() + 1)) {
	if in_conjunction {
		{ ..state, disabled_in_conjunction: Bool.True }
	} else {
		{ ..state, has_top_level_literal_false: Bool.True }
	}
} else if state.paths.contains(prefix) {
	state
} else if state.paths.len() < max_vacuity_paths {
	{ ..state, paths: state.paths.append(prefix) }
} else {
	{ ..state, capped: Bool.True }
}

PremiseCheck : {
	effort : Engine.Effort,
	witness : [FoundWitness(List(U64)), NoWitness],
	vacuity_status : VacuityStatus,
	disabled_in_conjunction : Bool,
	capped : Bool,
	unsupported : List(Str),
	checked_paths : U64,
}

StructuralVacuityResult : [
	VacuityVacuous(Engine.Effort),
	VacuityGaveUp(Engine.Effort),
	VacuityOk(PremiseCheck),
]

unchecked_premises : PremiseCheck -> [Unchecked(Solve.UncheckedPremises), AllChecked]
unchecked_premises = |found| if found.capped or !found.unsupported.is_empty() or found.disabled_in_conjunction {
	Unchecked({ effort: found.effort, checked_paths: found.checked_paths, capped: found.capped, unsupported: found.unsupported, disabled: found.disabled_in_conjunction })
} else {
	AllChecked
}

always_true_side : Str
always_true_side = "an `or` with a side that is always true"

under_definitions : List(Term), Term -> Term
under_definitions = |defs, term| if defs.is_empty() {
	term
} else {
	Given(defs, term)
}

check_structural_vacuity : Engine.Compiled, U64, Engine.Effort -> Try(StructuralVacuityResult, Solve.Problem)
check_structural_vacuity = |compiled, budget, initial_effort| {
	collected = collect_premise_paths(compiled.term)
	has_real_obligation = collected.has_unconditional or !collected.paths.is_empty()
	if !has_real_obligation and (collected.has_top_level_literal_false or collected.disabled_in_conjunction) {
		return Ok(VacuityVacuous(initial_effort))
	}
	var $tot_eff = initial_effort
	var $first_witness = NoWitness
	var $unsupported = collected.unsupported
	var $witnessed = 0.U64
	for path in collected.paths {
		# A path that is impossible only because of a premise that may be none
		# is looked at again without it.
		stated = path.keep_if(|p| p.stated)
		var $tries = if stated.len() == path.len() {
			[path]
		} else if stated.is_empty() {
			[path, []]
		} else {
			[path, stated]
		}
		while !$tries.is_empty() {
			attempt = $tries.first() ?? []
			$tries = $tries.drop_first(1)
			if attempt.is_empty() {
				if !$unsupported.contains(always_true_side) {
					$unsupported = $unsupported.append(always_true_side)
				}
			} else {
				rem = remaining_conflict_budget(budget, $tot_eff)
				if budget != Engine.no_limit and rem == 0 {
					return Ok(VacuityGaveUp($tot_eff))
				}
				premise_term = under_definitions(collected.defs, All(attempt.map(|p| p.term)))
				compiled_pre = Engine.compile(compiled.decls, premise_term)?
				(pre_ans, pre_eff) = Engine.fresh_detail(compiled_pre, Holding, [], [], rem)?
				$tot_eff = add_effort($tot_eff, pre_eff)
				match pre_ans {
					Nothing => if $tries.is_empty() {
						return Ok(VacuityVacuous($tot_eff))
					}
					GaveUp(_) => return Ok(VacuityGaveUp($tot_eff))
					Values(vals) => {
						if Term.holds(compiled.term, vals) != Ok(Bool.True) {
							return Err(Disagreement)
						}
						if attempt.len() < path.len() {
							if !$unsupported.contains(always_true_side) {
								$unsupported = $unsupported.append(always_true_side)
							}
						} else {
							$witnessed = $witnessed + 1
						}
						match $first_witness {
							NoWitness => {
								$first_witness = FoundWitness(vals)
							}
							FoundWitness(_) => {}
						}
						$tries = []
					}
				}
			}
		}
	}
	status = if collected.capped or !$unsupported.is_empty() {
		Incomplete
	} else if collected.disabled_in_conjunction {
		SkippedLiteralFalse
	} else if collected.paths.is_empty() {
		NotApplicable
	} else {
		CheckedWitnessed
	}
	Ok(
		VacuityOk({
			effort: $tot_eff,
			witness: $first_witness,
			vacuity_status: status,
			disabled_in_conjunction: collected.disabled_in_conjunction,
			capped: collected.capped,
			unsupported: $unsupported,
			checked_paths: $witnessed,
		}),
	)
}

compile_claim_config : ClaimConfig(v) -> Try({ compiled : Engine.Compiled, given_terms : [None, Terms(Term, Term)] }, Solve.Problem)
compile_claim_config = |config| {
	Solve.Vars.(declare) = config.vars
	declared = declare(symbolic)
	Solve.Claim.(raw) = (config.claim)(declared.value)
	raw_extras = (config.extras)(declared.value).map(|Solve.Claim.(term)| term)
	given_terms = match config.given_pair {
		None => None
		Pair(mk_given, mk_concl) => {
			Solve.Claim.(g) = mk_given(declared.value)
			Solve.Claim.(c) = mk_concl(declared.value)
			Terms(g, c)
		}
	}
	match config.required_symbolic {
		None => {}
		Required(mk_sym) => {
			sym_term = mk_sym(declared.value)
			target_term = match given_terms {
				Terms(_, concl_term) => concl_term
				None => raw
			}
			if !uses_output(target_term, sym_term) {
				return Err(UnreferencedSymbolic)
			}
		}
	}
	compiled = Engine.compile_report(declared.source.decls, raw, raw_extras)?
	Ok({ compiled, given_terms })
}

evaluate_claim_config : ClaimConfig(v), [Forced, Default] -> Try(ClaimOutcome, Solve.Problem)
evaluate_claim_config = |config, certify_override| {
	{ compiled, given_terms } = compile_claim_config(config)?
	evaluate_claim_plan(compiled, given_terms, config, certify_override)
}

# The values each variable can take. A reader compares them as decimal text,
# which holds every U64.
ranges_json : List(Engine.Decl) -> Str
ranges_json = |decls| Telemetry.array(
	decls.map(
		|decl| {
			(low, high) = match decl.sort {
				Flag => (0, 1)
				Number(_) => (decl.lo, decl.hi)
			}
			Telemetry.array([Telemetry.string(low.to_str()), Telemetry.string(high.to_str())])
		},
	),
)

expect ranges_json([{ sort: Number(8), lo: 3, hi: 99 }, { sort: Flag, lo: 0, hi: 0 }]) == "[[\"3\",\"99\"],[\"0\",\"1\"]]"

# The status of the claim, and the values that break it.
ClaimEnd : { status : U8, broken_by : [Broken(List(U64)), Unbroken] }

run_claim! : ClaimConfig(v), U64, [Forced, Default] => ClaimEnd
run_claim! = |config, index, certify_override| {
	Telemetry.row!(11, [("claim_index", index.to_str())])
	kind = match config.query {
		Prove => "prove"
		ProveWhen => "prove_when"
		Find(values) => if values.is_empty() {
			"find"
		} else {
			"find_near"
		}
		Enumerate(_) => "enumerate"
		Ask(_, _) => "ask"
	}
	assumptions = match config.query {
		Ask(_, selected) => Telemetry.string(Telemetry.array(selected.map(Telemetry.unsigned)))
		_ => "null"
	}
	exp_json = expect_mode_json(config.expect_mode)
	base = [
		("claim_index", index.to_str()),
		("name", Telemetry.string(config.name)),
		("query_kind", Telemetry.string(kind)),
		("assumptions_json", assumptions),
		("conflict_budget", Telemetry.unsigned(config.budget)),
		("expect_mode", exp_json),
	]
	match compile_claim_config(config) {
		Err(problem) => { status: claim_problem!(base, problem), broken_by: Unbroken }
		Ok({ compiled, given_terms }) => {
			size = Engine.size(compiled)
			fields = base.concat([
				("free_variables", size.free_variables.to_str()),
				("input_bits", size.bits.to_str()),
				("solver_variables", size.solver_variables.to_str()),
				("clauses", size.clauses.to_str()),
				("ranges_json", ranges_json(compiled.decls)),
			])
			proposed = match config.query {
				Find(values) => values
				Ask(values, _) => values
				_ => []
			}
			match evaluate_claim_plan(compiled, given_terms, config, certify_override) {
				Err(problem) => {
					status = claim_problem!(fields, problem)
					report_blast!(index, compiled)
					{ status, broken_by: Unbroken }
				}
				Ok(result) => {
					for note in result.notes {
						report_note!(note)
					}
					proof_steps_json = match result.proof_steps {
						Ok(steps) => Telemetry.unsigned(steps)
						Err(NotCertified) => "null"
					}
					core_json = match result.unsat_core {
						Ok(items) => Telemetry.array(items.map(Telemetry.string))
						Err(NoCore) => "null"
					}
					dropped_json = match result.dropped_hypotheses {
						Ok(items) => Telemetry.array(items.map(Telemetry.string))
						Err(NoDropped) => "null"
					}
					# A budget did not run out here, so the reason must not say so.
					unsettled = if result.verdict == "GaveUp" and result.notes.any(|note| note.code == proof_too_large_code) {
						[("error_message", Telemetry.string("its proof is larger than the checker accepts, and a certificate was asked for"))]
					} else {
						[]
					}
					Telemetry.row!(
						7,
						fields.concat(unsettled).concat([
							("verdict", Telemetry.string(result.verdict)),
							("certified", Telemetry.boolean(result.certified)),
							("certify_requested", Telemetry.boolean(result.certify_requested)),
							("vacuous", Telemetry.boolean(result.vacuous)),
							("vacuity_status", Telemetry.string(vacuity_status_str(result.vacuity_status))),
							("necessity_status", Telemetry.string(necessity_status_str(result.necessity_status))),
							("conflicts", result.effort.conflicts.to_str()),
							("decisions", result.effort.decisions.to_str()),
							("propagations", result.effort.propagations.to_str()),
							("restarts", result.effort.restarts.to_str()),
							("proof_steps", proof_steps_json),
							("unsat_core_json", core_json),
							("dropped_hypotheses_json", dropped_json),
							("diagnostic_json", result.diagnostic_json),
						]),
					)
					report_blast!(index, compiled)
					var $solution_index = 0
					for values in result.solutions {
						report_solution!(index, $solution_index, compiled, values, config.variable_names, proposed)
						$solution_index = $solution_index + 1
					}
					broken_by = match (result.verdict, result.solutions.first()) {
						("Refuted", Ok(values)) | ("Crashes", Ok(values)) => Broken(values)
						_ => Unbroken
					}
					{ status: result.status, broken_by }
				}
			}
		}
	}
}

claim_problem! : List((Str, Str)), Solve.Problem => U8
claim_problem! = |fields, problem| claim_problem_with_message!(fields, problem, Str.inspect(problem))

claim_problem_with_message! : List((Str, Str)), Solve.Problem, Str => U8
claim_problem_with_message! = |fields, problem, message| {
	verdict = match problem {
		Disagreement => "Disagreement"
		InvalidProof(_) => "InvalidProof"
		_ => "Problem"
	}
	Telemetry.row!(
		7,
		fields.concat([
			("verdict", Telemetry.string(verdict)),
			("certified", "false"),
			("certify_requested", "false"),
			("vacuous", "false"),
			("vacuity_status", Telemetry.string("not_applicable")),
			("necessity_status", Telemetry.string("not_checked")),
			("proof_steps", "null"),
			("unsat_core_json", "null"),
			("dropped_hypotheses_json", "null"),
			("diagnostic_json", "null"),
			("error_message", Telemetry.string(message)),
		]),
	)
	3
}

auto_certify_skipped_clauses_note : Str, U64 -> WorkerNotePayload
auto_certify_skipped_clauses_note = |name, clauses| {
	severity: "info",
	code: "solve_auto_certify_skipped",
	trust_level: "full",
	message: "Skipped automatic Binary LRAT certification for '${name}' (${clauses.to_str()} clauses exceeds Auto limit ${Solve.auto_certify_max_clauses.to_str()}); set certify: Always or pass --certify to force certification.",
}

auto_certify_skipped_conflicts_note : Str, U64 -> WorkerNotePayload
auto_certify_skipped_conflicts_note = |name, conflicts| {
	severity: "info",
	code: "solve_auto_certify_skipped",
	trust_level: "full",
	message: "Skipped automatic Binary LRAT certification for '${name}' (${conflicts.to_str()} conflicts exceeds Auto limit ${Solve.auto_certify_max_conflicts.to_str()}); set certify: Always or pass --certify to force certification.",
}

proof_too_large_code : Str
proof_too_large_code = "solve_certify_proof_too_large"

proof_too_large_note : Str -> WorkerNotePayload
proof_too_large_note = |name| {
	severity: "info",
	code: proof_too_large_code,
	trust_level: "full",
	message: "The Binary LRAT proof for '${name}' is larger than the checker accepts, so the answer is not certified.",
}

# The claim became true while its formula was built, so nothing about the
# values was in question. That is right for `x + 0 == x`, and it is also what
# a claim that compares a thing with itself looks like.
folded_note : Str -> WorkerNotePayload
folded_note = |name| {
	severity: "info",
	code: "solve_claim_folds_to_true",
	trust_level: "full",
	message: "'${name}' became true while its formula was built, without a search. Check that it does not compare a value with itself.",
}

proof_notes : Decided, Engine.Compiled, Bool, Str, U64 -> List(WorkerNotePayload)
proof_notes = |solved, compiled, auto_skipped, name, clauses| {
	var $notes = []
	if auto_skipped {
		$notes = $notes.append(auto_certify_skipped_clauses_note(name, clauses))
	}
	if solved.too_large {
		$notes = $notes.append(proof_too_large_note(name))
	}
	if folds_to_true(compiled) {
		$notes = $notes.append(folded_note(name))
	}
	$notes.concat(skipped_note(compiled, name)).append(tried_note(solved.tried, name))
}

# An open question: the budget ran out, or a certificate was asked for and the
# proof is too large to check.
open_notes : Decided, Str -> List(WorkerNotePayload)
open_notes = |solved, name| if solved.too_large {
	[{ ..proof_too_large_note(name), severity: "caveat", trust_level: "caveat" }]
} else {
	[]
}

open_diagnostic_json : Decided, Engine.Compiled, Str, [Find, Prove] -> Str
open_diagnostic_json = |solved, compiled, name, question| if solved.too_large {
	Telemetry.object([
		("kind", Telemetry.string("certificate_too_large")),
		("summary", Telemetry.string("The solver finished '${name}', but its proof is larger than the checker accepts. A certificate was asked for, so the claim is not settled.")),
		("suggestions", Telemetry.array([Telemetry.string("Split the claim, narrow its integers, or run without --certify to accept the solver's answer.")])),
	])
} else {
	gave_up_diagnostic_json(diagnose_compiled(compiled, question))
}

evaluate_claim_plan : Engine.Compiled, [None, Terms(Term, Term)], ClaimConfig(v), [Forced, Default] -> Try(ClaimOutcome, Solve.Problem)
evaluate_claim_plan = |compiled, given_terms, config, certify_override| {
	cert_mode = effective_certify(config.certify, certify_override)
	match config.query {
		Prove => eval_prove(compiled, config.name, config.budget, cert_mode, config.vacuity)
		ProveWhen => match given_terms {
			Terms(given_raw, concl_raw) => eval_prove_when(compiled, given_raw, concl_raw, config.name, config.budget, cert_mode, config.check_necessity)
			None => Err(Malformed)
		}
		Find(proposed) => {
			exp = match config.expect_mode {
				Expect(m) => m
				None => Either
			}
			eval_find(compiled, config.name, proposed, [], config.budget, cert_mode, exp, [])
		}
		Ask(proposed, assumed) => {
			exp = match config.expect_mode {
				Expect(m) => m
				None => Either
			}
			eval_find(compiled, config.name, proposed, assumed, config.budget, cert_mode, exp, config.extra_names)
		}
		Enumerate(limit) => eval_enumerate(compiled, config.name, limit, config.budget, cert_mode)
	}
}

eval_enumerate : Engine.Compiled, Str, U64, U64, Solve.Certify -> Try(ClaimOutcome, Solve.Problem)
eval_enumerate = |compiled, name, limit, budget, certify_mode| {
	result = Engine.many_within(compiled, Holding, limit, budget)?
	base = {
		verdict: "Listed",
		status: 0,
		effort: result.spent,
		solutions: result.found,
		certified: Bool.False,
		certify_requested: certify_mode == Always,
		vacuous: Bool.False,
		vacuity_status: NotApplicable,
		necessity_status: NotChecked,
		proof_steps: Err(NotCertified),
		unsat_core: Err(NoCore),
		dropped_hypotheses: Err(NoDropped),
		diagnostic_json: Telemetry.object([
			("kind", Telemetry.string("enumeration")),
			("limit", limit.to_str()),
			("assignment_count", result.found.len().to_str()),
			("exhausted", Telemetry.boolean(result.stopped == Finished)),
		]),
		notes: [],
	}
	match result.stopped {
		GaveUp(_) => Ok({
			..base,
			verdict: "GaveUp",
			status: 1,
			diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Find)),
		})
		Limit => Ok({
			..base,
			notes: [
				{
					severity: "info",
					code: "solve_enumeration_limit",
					trust_level: "full",
					message: "Enumeration '${name}' reached its limit of ${limit.to_str()} raw assignments. More may exist.",
				},
			],
		})
		# Every assignment was run through the evaluator. That there are no
		# others rests on the solver, so that is what a certificate covers.
		Finished => if certify_mode == Always {
			(answer, effort, certificate) = Engine.certify_finished(compiled, Holding, result.blocked, remaining_conflict_budget(budget, result.spent))?
			solved = settle_certificate(answer, add_effort(result.spent, effort), certificate, certify_mode)
			match solved.answer {
				Nothing => Ok({ ..base, effort: solved.effort, certified: solved.certified, proof_steps: solved.proof_steps })
				_ => Ok({
					..base,
					verdict: "GaveUp",
					status: 1,
					effort: solved.effort,
					diagnostic_json: open_diagnostic_json(solved, compiled, name, Find),
					notes: open_notes(solved, name),
				})
			}
		} else {
			Ok(base)
		}
	}
}

eval_prove : Engine.Compiled, Str, U64, Solve.Certify, [Check, Ignore] -> Try(ClaimOutcome, Solve.Problem)
eval_prove = |compiled, name, budget, certify_mode, vacuity| {
	clauses = Engine.size(compiled).clauses
	run_certified = should_certify_directly(certify_mode, clauses)
	auto_skipped = certify_mode == Auto and !run_certified
	solved = decide(compiled, Failing, [], [], budget, certify_mode, run_certified)?
	effort = solved.effort
	match solved.answer {
		Values(values) => {
			verdict = match Term.holds(compiled.term, values) {
				Ok(_) => "Refuted"
				Err(_) => "Crashes"
			}
			Ok({
				verdict,
				status: 2,
				effort,
				solutions: [values],
				certified: Bool.False,
				certify_requested: run_certified,
				vacuous: Bool.False,
				vacuity_status: NotApplicable,
				necessity_status: NotChecked,
				proof_steps: Err(NotCertified),
				unsat_core: Err(NoCore),
				dropped_hypotheses: Err(NoDropped),
				diagnostic_json: "null",
				notes: [],
			})
		}
		GaveUp(_) => Ok({
			verdict: "GaveUp",
			status: 1,
			effort,
			solutions: [],
			certified: Bool.False,
			certify_requested: run_certified,
			vacuous: Bool.False,
			vacuity_status: NotApplicable,
			necessity_status: NotChecked,
			proof_steps: Err(NotCertified),
			unsat_core: Err(NoCore),
			dropped_hypotheses: Err(NoDropped),
			diagnostic_json: open_diagnostic_json(solved, compiled, name, Prove),
			notes: open_notes(solved, name),
		})
		Nothing => {
			base_notes = proof_notes(solved, compiled, auto_skipped, name, clauses)
			proved_outcome = |tot_eff, solutions, vac_status, extra_notes| {
				verdict: "Proved",
				status: 0,
				effort: tot_eff,
				solutions,
				certified: solved.certified,
				certify_requested: run_certified,
				vacuous: Bool.False,
				vacuity_status: vac_status,
				necessity_status: NotChecked,
				proof_steps: solved.proof_steps,
				unsat_core: Err(NoCore),
				dropped_hypotheses: Err(NoDropped),
				diagnostic_json: "null",
				notes: base_notes.concat(extra_notes),
			}
			match vacuity {
				Ignore => Ok(proved_outcome(effort, [], Ignored, []))
				Check => match check_structural_vacuity(compiled, budget, effort)? {
					VacuityVacuous(tot_eff) => Ok({
						verdict: "Vacuous",
						status: 2,
						effort: tot_eff,
						solutions: [],
						certified: Bool.False,
						certify_requested: run_certified,
						vacuous: Bool.True,
						vacuity_status: Vacuous,
						necessity_status: NotChecked,
						proof_steps: Err(NotCertified),
						unsat_core: Err(NoCore),
						dropped_hypotheses: Err(NoDropped),
						diagnostic_json: Telemetry.object([
							("kind", Telemetry.string("vacuous")),
							("summary", Telemetry.string("Implication premise in '${name}' is unsatisfiable.")),
						]),
						notes: [],
					})
					VacuityGaveUp(tot_eff) => Ok({
						verdict: "GaveUp",
						status: 1,
						effort: tot_eff,
						solutions: [],
						certified: Bool.False,
						certify_requested: run_certified,
						vacuous: Bool.False,
						vacuity_status: NotApplicable,
						necessity_status: NotChecked,
						proof_steps: Err(NotCertified),
						unsat_core: Err(NoCore),
						dropped_hypotheses: Err(NoDropped),
						diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled, Prove)),
						notes: [],
					})
					VacuityOk({ effort: tot_eff, witness, vacuity_status, disabled_in_conjunction, capped, unsupported, checked_paths }) => {
						var $extra_notes = []
						if disabled_in_conjunction {
							$extra_notes = $extra_notes.append({
								severity: "caveat",
								code: "solve_disabled_by_truth_false",
								trust_level: "caveat",
								message: "Skipped a literal-false implication premise in '${name}'. Checked ${checked_paths.to_str()} distinct paths.",
							})
						}
						if !unsupported.is_empty() {
							$extra_notes = $extra_notes.append({
								severity: "caveat",
								code: "solve_vacuity_unsupported",
								trust_level: "caveat",
								message: "The premises of '${name}' could not all be checked, because of ${Str.join_with(unsupported, ", ")}. Checked ${checked_paths.to_str()} distinct paths.",
							})
						}
						if capped {
							$extra_notes = $extra_notes.append({
								severity: "caveat",
								code: "solve_vacuity_check_capped",
								trust_level: "caveat",
								message: "Structural vacuity check for '${name}' exceeded ${max_vacuity_paths.to_str()} distinct premise paths. Remaining paths were skipped.",
							})
						}
						solutions = match witness {
							FoundWitness(vals) => [vals]
							NoWitness => []
						}
						outcome = proved_outcome(tot_eff, solutions, vacuity_status, $extra_notes)
						if capped or !unsupported.is_empty() or disabled_in_conjunction {
							Ok({
								..outcome,
								verdict: "Incomplete",
								status: 1,
								certified: Bool.False,
								proof_steps: Err(NotCertified),
								diagnostic_json: Telemetry.object([
									("kind", Telemetry.string("incomplete_vacuity")),
									("checked_paths", checked_paths.to_str()),
									("capped", Telemetry.boolean(capped)),
									("unsupported", Telemetry.boolean(!unsupported.is_empty())),
									("unsupported_positions", Telemetry.array(unsupported.map(Telemetry.string))),
									("disabled", Telemetry.boolean(disabled_in_conjunction)),
								]),
							})
						} else {
							Ok(outcome)
						}
					}
				}
			}
		}
	}
}

eval_prove_when : Engine.Compiled, Term, Term, Str, U64, Solve.Certify, Bool -> Try(ClaimOutcome, Solve.Problem)
eval_prove_when = |compiled_impl, given_raw, concl_raw, name, budget, certify_mode, check_necessity| {
	clauses = Engine.size(compiled_impl).clauses
	run_certified = should_certify_directly(certify_mode, clauses)
	auto_skipped = certify_mode == Auto and !run_certified
	solved = decide(compiled_impl, Failing, [], [], budget, certify_mode, run_certified)?
	effort = solved.effort
	match solved.answer {
		Values(values) => {
			verdict = match Term.holds(compiled_impl.term, values) {
				Ok(_) => "Refuted"
				Err(_) => "Crashes"
			}
			Ok({
				verdict,
				status: 2,
				effort,
				solutions: [values],
				certified: Bool.False,
				certify_requested: run_certified,
				vacuous: Bool.False,
				vacuity_status: NotApplicable,
				necessity_status: NotChecked,
				proof_steps: Err(NotCertified),
				unsat_core: Err(NoCore),
				dropped_hypotheses: Err(NoDropped),
				diagnostic_json: "null",
				notes: [],
			})
		}
		GaveUp(_) => Ok({
			verdict: "GaveUp",
			status: 1,
			effort,
			solutions: [],
			certified: Bool.False,
			certify_requested: run_certified,
			vacuous: Bool.False,
			vacuity_status: NotApplicable,
			necessity_status: NotChecked,
			proof_steps: Err(NotCertified),
			unsat_core: Err(NoCore),
			dropped_hypotheses: Err(NoDropped),
			diagnostic_json: open_diagnostic_json(solved, compiled_impl, name, Prove),
			notes: open_notes(solved, name),
		})
		Nothing => {
			rem = remaining_conflict_budget(budget, effort)
			if budget != Engine.no_limit and rem == 0 {
				return Ok({
					verdict: "GaveUp",
					status: 1,
					effort,
					solutions: [],
					certified: Bool.False,
					certify_requested: run_certified,
					vacuous: Bool.False,
					vacuity_status: NotApplicable,
					necessity_status: NotChecked,
					proof_steps: Err(NotCertified),
					unsat_core: Err(NoCore),
					dropped_hypotheses: Err(NoDropped),
					diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled_impl, Prove)),
					notes: [],
				})
			}
			compiled_given = Engine.compile(compiled_impl.decls, given_raw)?
			(wit_ans, wit_eff) = Engine.fresh_detail(compiled_given, Holding, [], [], rem)?
			var $tot_eff = add_effort(effort, wit_eff)
			match wit_ans {
				Nothing => Ok({
					verdict: "Vacuous",
					status: 2,
					effort: $tot_eff,
					solutions: [],
					certified: Bool.False,
					certify_requested: run_certified,
					vacuous: Bool.True,
					vacuity_status: Vacuous,
					necessity_status: NotChecked,
					proof_steps: Err(NotCertified),
					unsat_core: Err(NoCore),
					dropped_hypotheses: Err(NoDropped),
					diagnostic_json: Telemetry.object([
						("kind", Telemetry.string("vacuous")),
						("summary", Telemetry.string("Precondition `given` in '${name}' is unsatisfiable.")),
					]),
					notes: [],
				})
				GaveUp(_) => Ok({
					verdict: "GaveUp",
					status: 1,
					effort: $tot_eff,
					solutions: [],
					certified: Bool.False,
					certify_requested: run_certified,
					vacuous: Bool.False,
					vacuity_status: NotApplicable,
					necessity_status: NotChecked,
					proof_steps: Err(NotCertified),
					unsat_core: Err(NoCore),
					dropped_hypotheses: Err(NoDropped),
					diagnostic_json: gave_up_diagnostic_json(diagnose_compiled(compiled_impl, Prove)),
					notes: [],
				})
				Values(values) => {
					if Term.holds(compiled_impl.term, values) != Ok(Bool.True) {
						return Err(Disagreement)
					}
					var $notes = proof_notes(solved, compiled_impl, auto_skipped, name, clauses)
					var $dropped = Err(NoDropped)
					var $necessity_status = NotChecked
					if check_necessity {
						rem_nec = remaining_conflict_budget(budget, $tot_eff)
						if budget != Engine.no_limit and rem_nec == 0 {
							$necessity_status = BudgetSkipped
							$notes = $notes.append({
								severity: "caveat",
								code: "solve_necessity_check_gave_up",
								trust_level: "caveat",
								message: "Necessity check for '${name}' was skipped because no conflict budget remained after proving and witnessing.",
							})
						} else {
							compiled_concl = Engine.compile(compiled_impl.decls, concl_raw)?
							(nec_ans, nec_eff) = Engine.fresh_detail(compiled_concl, Failing, [], [], rem_nec)?
							$tot_eff = add_effort($tot_eff, nec_eff)
							match nec_ans {
								Nothing => {
									$necessity_status = Redundant
									$notes = $notes.append({
										severity: "warning",
										code: "solve_redundant_given",
										trust_level: "caveat",
										message: "Premise in '${name}' may be redundant: claim holds even without given.",
									})
									$dropped = Ok(["given"])
								}
								Values(_) => {
									$necessity_status = Necessary
								}
								GaveUp(_) => {
									$necessity_status = BudgetSkipped
									$notes = $notes.append({
										severity: "caveat",
										code: "solve_necessity_check_gave_up",
										trust_level: "caveat",
										message: "Necessity check for '${name}' exhausted the remaining conflict budget (${rem_nec.to_str()}); premise necessity was not confirmed.",
									})
								}
							}
						}
					}
					Ok({
						verdict: "Proved",
						status: 0,
						effort: $tot_eff,
						solutions: [values],
						certified: solved.certified,
						certify_requested: run_certified,
						vacuous: Bool.False,
						vacuity_status: CheckedWitnessed,
						necessity_status: $necessity_status,
						proof_steps: solved.proof_steps,
						unsat_core: Err(NoCore),
						dropped_hypotheses: $dropped,
						diagnostic_json: "null",
						notes: $notes,
					})
				}
			}
		}
	}
}

eval_find : Engine.Compiled, Str, List(U64), List(U64), U64, Solve.Certify, Solve.ExpectMode, List(Str) -> Try(ClaimOutcome, Solve.Problem)
eval_find = |compiled, name, proposed, assumed, budget, certify_mode, expect_mode, extra_names| {
	clauses = Engine.size(compiled).clauses
	direct_certify = match certify_mode {
		Always => Bool.True
		Off => Bool.False
		Auto => expect_mode == Unsatisfiable and clauses <= Solve.auto_certify_max_clauses
	}
	solved = decide(compiled, Holding, proposed, assumed, budget, certify_mode, direct_certify)?
	effort = solved.effort
	match solved.answer {
		GaveUp(_) => Ok({
			verdict: "GaveUp",
			status: 1,
			effort,
			solutions: [],
			certified: Bool.False,
			certify_requested: direct_certify,
			vacuous: Bool.False,
			vacuity_status: NotApplicable,
			necessity_status: NotChecked,
			proof_steps: Err(NotCertified),
			unsat_core: Err(NoCore),
			dropped_hypotheses: Err(NoDropped),
			diagnostic_json: open_diagnostic_json(solved, compiled, name, Find),
			notes: open_notes(solved, name),
		})
		Values(values) => {
			(status, diag) = match expect_mode {
				Unsatisfiable => (
					2,
					Telemetry.object([
						("kind", Telemetry.string("satisfiable_expected_unsat")),
						("summary", Telemetry.string("Expected '${name}' to be unsatisfiable, but found a satisfying assignment.")),
					]),
				)
				Satisfiable | Either => (0, "null")
			}
			Ok({
				verdict: "Found",
				status,
				effort,
				solutions: [values],
				certified: Bool.False,
				certify_requested: direct_certify,
				vacuous: Bool.False,
				vacuity_status: NotApplicable,
				necessity_status: NotChecked,
				proof_steps: Err(NotCertified),
				unsat_core: Err(NoCore),
				dropped_hypotheses: Err(NoDropped),
				diagnostic_json: diag,
				notes: [],
			})
		}
		Nothing => {
			var $notes = []
			(status, diag) = match expect_mode {
				Satisfiable => (
					2,
					Telemetry.object([
						("kind", Telemetry.string("unsatisfiable_expected_sat")),
						("summary", Telemetry.string("Expected '${name}' to be satisfiable, but no assignment satisfies all constraints.")),
					]),
				)
				Unsatisfiable => (0, "null")
				Either => {
					$notes = $notes.append({
						severity: "info",
						code: "solve_unsat",
						trust_level: "full",
						message: "No assignment satisfies '${name}' within the declared variable bounds.",
					})
					(0, "null")
				}
			}
			var $certified = solved.certified
			var $certify_requested = direct_certify
			var $proof_steps = solved.proof_steps
			if solved.too_large {
				$notes = $notes.append(proof_too_large_note(name))
			}
			if !direct_certify and certify_mode == Auto {
				if clauses > Solve.auto_certify_max_clauses {
					$notes = $notes.append(auto_certify_skipped_clauses_note(name, clauses))
				} else if effort.conflicts > Solve.auto_certify_max_conflicts {
					$notes = $notes.append(auto_certify_skipped_conflicts_note(name, effort.conflicts))
				} else {
					$certify_requested = Bool.True
					replay = decide(compiled, Holding, proposed, assumed, budget, certify_mode, Bool.True)?
					match replay.answer {
						Nothing => {
							$certified = replay.certified
							$proof_steps = replay.proof_steps
							if replay.too_large {
								$notes = $notes.append(proof_too_large_note(name))
							}
						}
						Values(_) => return Err(Disagreement)
						GaveUp(_) => {
							$notes = $notes.append({
								severity: "caveat",
								code: "solve_certify_budget_exceeded",
								trust_level: "caveat",
								message: "Binary LRAT certification replay for '${name}' exceeded conflict budget (${budget.to_str()}); UNSAT verdict is uncertified.",
							})
						}
					}
				}
			}
			unsat_core = if assumed.is_empty() {
				Err(NoCore)
			} else {
				sess0 = Engine.start_session(compiled, Holding, extra_names)?
				match extract_session_core(sess0, assumed, U64.min(budget, 50_000)) {
					Ok(SessionCore(indices)) => Ok(extra_labels(extra_names, indices))
					_ => Err(NoCore)
				}
			}
			Ok({
				verdict: "None",
				status,
				effort,
				solutions: [],
				certified: $certified,
				certify_requested: $certify_requested,
				vacuous: Bool.False,
				vacuity_status: NotApplicable,
				necessity_status: NotChecked,
				proof_steps: $proof_steps,
				unsat_core,
				dropped_hypotheses: Err(NoDropped),
				diagnostic_json: diag,
				notes: $notes,
			})
		}
	}
}

report_blast! : U64, Engine.Compiled => {}
report_blast! = |claim_index, compiled| {
	match compiled.net.profile {
		Tracked(profile) => {
			for (name, width) in profile.ops.keys() {
				cost = profile.ops.get((name, width)) ?? { count: 0, clauses: 0 }
				Telemetry.row!(
					9,
					[
						("claim_index", claim_index.to_str()),
						("op_name", Telemetry.string(name)),
						("width_bits", width.to_str()),
						("op_count", cost.count.to_str()),
						("clauses_added", cost.clauses.to_str()),
					],
				)
			}
			# The remaining clauses are domain constraints, the constant wire,
			# and the clauses that ask the chosen question.
			total = Engine.size(compiled).clauses
			Telemetry.row!(
				9,
				[
					("claim_index", claim_index.to_str()),
					("op_name", Telemetry.string("query_and_domain")),
					("width_bits", "0"),
					("op_count", "1"),
					("clauses_added", (total - profile.attributed).to_str()),
				],
			)
		}
		Untracked => {}
	}
}

report_solution! : U64, U64, Engine.Compiled, List(U64), List(Str), List(U64) => {}
report_solution! = |claim_index, solution_index, compiled, values, names, proposed| {
	var $var_order = 0
	for decl in compiled.decls {
		(sort, width) = match decl.sort {
			Number(bits) => ("number", bits)
			Flag => ("flag", 1)
		}
		name = names.get($var_order) ?? "variable ${($var_order + 1).to_str()}"
		value = values.get($var_order) ?? 0
		proposal = match proposed.get($var_order) {
			Ok(number) => Telemetry.unsigned(number)
			Err(_) => "null"
		}
		boundary = if sort == "flag" {
			"null"
		} else if value == 0 {
			Telemetry.string("zero")
		} else if value == Term.mask(width) {
			Telemetry.string("unsigned maximum")
		} else if value == (1.U64).shl_wrap(width - 1) {
			Telemetry.string("signed minimum")
		} else if value == decl.lo or value == decl.hi {
			Telemetry.string("range boundary")
		} else {
			"null"
		}
		Telemetry.row!(
			8,
			[
				("claim_index", claim_index.to_str()),
				("solution_index", solution_index.to_str()),
				("var_order", $var_order.to_str()),
				("name", Telemetry.string(name)),
				("sort", Telemetry.string(sort)),
				("width_bits", width.to_str()),
				("range_lo", Telemetry.unsigned(decl.lo)),
				("range_hi", Telemetry.unsigned(decl.hi)),
				("value_u64", Telemetry.unsigned(value)),
				(
					"signed_i64",
					if sort == "flag" {
						"null"
					} else {
						signed_number(value, width).to_str()
					},
				),
				("near_proposal_u64", proposal),
				("boundary_tag", boundary),
			],
		)
		$var_order = $var_order + 1
	}
	for node in Term.evaluation(compiled.term, values, names) {
		parent = match node.parent {
			Ok(id) => id.to_str()
			Err(Root) => "null"
		}
		(value, signed, holds, defined) = match node.result {
			Ok(Word(word, width)) => (Telemetry.unsigned(word), signed_number(word, width).to_str(), "null", "true")
			Ok(Bit(bit)) => ("null", "null", Telemetry.boolean(bit), "true")
			Err(_) => ("null", "null", "null", "false")
		}
		Telemetry.row!(
			10,
			[
				("claim_index", claim_index.to_str()),
				("solution_index", solution_index.to_str()),
				("node_id", node.id.to_str()),
				("parent_node_id", parent),
				("label", Telemetry.string(node.label)),
				("op_name", Telemetry.string(node.op_name)),
				("width_bits", node.width.to_str()),
				("value_u64", value),
				("signed_i64", signed),
				("defined", defined),
				("claim_holds", holds),
				("is_fault_origin", Telemetry.boolean(node.fault_origin)),
			],
		)
	}
}

signed_number : U64, U8 -> I64
signed_number = |value, width| {
	sign = (1.U64).shl_wrap(width - 1)
	value.bitwise_xor(sign).minus_wrap(sign).to_i64_wrap()
}

## The midpoint example at the top of this module crashes on overflow.
expect Solve.prove(
	{ lo: Solve.u8, hi: Solve.u8 }.Solve,
	|v| {
		mid = (v.lo + v.hi) // 2
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
) == Ok(Crashes({ lo: 1, hi: 255 }))

## The overflow-safe midpoint repair is proved for all byte pairs.
expect Solve.prove(
	{ lo: Solve.u8, hi: Solve.u8 }.Solve,
	|v| {
		mid = v.lo + (v.hi - v.lo) // 2
		v.lo.lte(v.hi).implies(Solve.all([v.lo.lte(mid), mid.lte(v.hi)]))
	},
) == Ok(Proved)

## Structural vacuity catches top-level literal-False forms (`Truth(False)`,
## `Not(Truth(True))`, `Any([])`, `Ref` chains), respects `Ignore`, and
## reports `Incomplete` for `All([real, False => extra])`.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	s = Term.shared(Arith(PlusWrap, x, Const(1, 8)))
	vac_shared = Given([s], Implies(Compare(Lt, s, Const(5, 8)), Implies(Compare(Lt, Const(10, 8), s), Truth(Bool.False))))
	vac_plain = Implies(All([Compare(Lt, x, Const(5, 8)), Compare(Lt, Const(10, 8), x)]), Truth(Bool.False))
	top_false = Given([s], Implies(Compare(Lt, Const(0, 8), s), Implies(Truth(Bool.False), Compare(Eq, x, Const(99, 8)))))
	top_not_true = Implies(Not(Truth(Bool.True)), Compare(Eq, x, Const(99, 8)))
	top_any_empty = Implies(Any([]), Compare(Eq, x, Const(99, 8)))
	top_ref_false = Given([Truth(Bool.False)], Implies(Ref(0), Compare(Eq, x, Const(99, 8))))
	sibling_disabled = All([Compare(Lte, x, x), Implies(Truth(Bool.False), Compare(Eq, x, Const(99, 8)))])
	witnessed_impl = Implies(Compare(Lt, x, Const(10, 8)), Compare(Lt, x, Const(20, 8)))
	degen_choose_vac = Choose(Compare(Lte, x, Const(255, 8)), Truth(Bool.True), Compare(Eq, x, Const(0, 8)))
	degen_choose_sat = Choose(Compare(Lt, x, Const(10, 8)), Compare(Lt, x, Const(20, 8)), Truth(Bool.True))

	run = |term, name, cert, vac| match Engine.compile_report(decls, term, []) {
		Ok(c) => eval_prove(c, name, 10_000, cert, vac)
		Err(e) => Err(e)
	}

	r_shared = run(vac_shared, "vac-shared", Off, Check)
	r_ignored = run(vac_plain, "vac-ignored", Off, Ignore)
	r_top_false = run(top_false, "top-false", Always, Check)
	r_not_true = run(top_not_true, "top-not-true", Auto, Check)
	r_any_empty = run(top_any_empty, "top-any-empty", Auto, Check)
	r_ref_false = run(top_ref_false, "top-ref-false", Auto, Check)
	r_sibling = run(sibling_disabled, "sibling", Auto, Check)
	r_wit = run(witnessed_impl, "witnessed", Auto, Check)
	r_d_vac = run(degen_choose_vac, "degen-vac", Off, Check)
	r_d_sat = run(degen_choose_sat, "degen-sat", Auto, Check)

	match (r_shared, r_ignored, r_top_false, r_not_true, r_any_empty, r_ref_false, r_sibling, r_wit, r_d_vac, r_d_sat) {
		(Ok(a), Ok(b), Ok(c), Ok(d), Ok(e), Ok(f), Ok(g), Ok(h), Ok(i), Ok(j)) =>
			a.verdict == "Vacuous" and a.vacuous and a.status == 2 and a.vacuity_status == Vacuous
				and b.verdict == "Proved" and !b.vacuous and b.status == 0 and b.vacuity_status == Ignored
				and c.verdict == "Vacuous" and c.vacuous and c.status == 2 and !c.certified and c.vacuity_status == Vacuous
				and d.verdict == "Vacuous" and d.vacuous and d.status == 2 and !d.certified
				and e.verdict == "Vacuous" and e.vacuous and e.status == 2 and !e.certified
				and f.verdict == "Vacuous" and f.vacuous and f.status == 2 and !f.certified
				and g.verdict == "Incomplete" and !g.vacuous and g.status == 1 and !g.certified
				and g.vacuity_status == SkippedLiteralFalse
				and g.notes.map(|n| (n.code, n.severity, n.trust_level)) == [("solve_claim_folds_to_true", "info", "full"), ("solve_values_tried", "info", "full"), ("solve_disabled_by_truth_false", "caveat", "caveat")]
				and h.verdict == "Proved" and h.certified and h.certify_requested and h.vacuity_status == CheckedWitnessed and h.solutions.len() == 1
				and i.verdict == "Vacuous" and i.vacuous and i.status == 2
				and j.verdict == "Proved" and j.vacuity_status == CheckedWitnessed and j.solutions.len() == 1
		_ => Bool.False
	}
}

## Structural vacuity path collector caps distinct paths at 32 and emits a
## `solve_vacuity_check_capped` caveat note when exceeded.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	var $branches = []
	var $i = 0.U64
	while $i < 35 {
		$branches = $branches.append(Implies(Compare(Eq, x, Const($i, 8)), Compare(Lt, x, Const(100, 8))))
		$i = $i + 1
	}
	match Engine.compile_report(decls, All($branches), []) {
		Ok(c) => match eval_prove(c, "many-paths", 10_000, Off, Check) {
			Ok(r) =>
				r.verdict == "Incomplete"
					and r.status == 1
					and r.vacuity_status == Incomplete
					and r.solutions.len() == 1
					and r.notes.map(|n| (n.code, n.severity, n.trust_level)) == [("solve_values_tried", "info", "full"), ("solve_vacuity_check_capped", "caveat", "caveat")]
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
}

## `eval_prove_when` handles `Auto`/`Always` Binary LRAT certification, escalates
## `solve_redundant_given` to `trust_level: "caveat"`, folds `nec_eff`,
## distinguishes `Necessary` vs `Redundant`, and emits caveat on `BudgetSkipped`.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	given_t = Compare(Lt, x, Const(10, 8))
	red_concl = Compare(Eq, Arith(PlusWrap, x, Const(1, 8)), Arith(PlusWrap, Const(1, 8), x))
	nec_concl = Compare(Lt, x, Const(20, 8))
	res_red = match Engine.compile_report(decls, Implies(given_t, red_concl), []) {
		Ok(c) => eval_prove_when(c, given_t, red_concl, "pw-red", 10_000, Auto, Bool.True)
		Err(e) => Err(e)
	}
	res_nec = match Engine.compile_report(decls, Implies(given_t, nec_concl), []) {
		Ok(c) => eval_prove_when(c, given_t, nec_concl, "pw-nec", 10_000, Always, Bool.True)
		Err(e) => Err(e)
	}
	# Force necessity check to hit GaveUp on a hard conclusion while given makes proof trivial.
	hard_decls = [{ sort: Number(10), lo: 0, hi: 1023 }, { sort: Number(10), lo: 0, hi: 1023 }]
	a = Var(0, 10)
	b = Var(1, 10)
	easy_given = All([Compare(Eq, a, Const(0, 10)), Compare(Eq, b, Const(0, 10))])
	hard_concl = Compare(Eq, Arith(TimesWrap, a, b), Arith(TimesWrap, b, a))
	res_budget = match Engine.compile_report(hard_decls, Implies(easy_given, hard_concl), []) {
		Ok(c) => eval_prove_when(c, easy_given, hard_concl, "pw-budget", 15, Off, Bool.True)
		Err(e) => Err(e)
	}
	match (res_red, res_nec, res_budget) {
		(Ok(r1), Ok(r2), Ok(r3)) =>
			r1.verdict == "Proved"
				and r1.status == 0
				and r1.certified
				and r1.certify_requested
				and !r1.vacuous
				and r1.vacuity_status == CheckedWitnessed
				and r1.necessity_status == Redundant
				and r1.solutions.len() == 1
				and (r1.proof_steps.map_ok(|s| s > 0) ?? Bool.False)
				and r1.notes.map(|n| (n.code, n.trust_level)) == [("solve_claim_folds_to_true", "full"), ("solve_values_tried", "full"), ("solve_redundant_given", "caveat")]
				and r2.verdict == "Proved"
				and r2.certified
				and r2.necessity_status == Necessary
				and r2.notes.map(|n| n.code) == ["solve_values_tried"]
				and r3.verdict == "Proved"
				and r3.necessity_status == BudgetSkipped
				and r3.effort.conflicts >= 15
				and r3.notes.map(|n| (n.code, n.severity, n.trust_level)) == [("solve_values_tried", "info", "full"), ("solve_necessity_check_gave_up", "caveat", "caveat")]
		_ => Bool.False
	}
}

## `eval_find` runs `Engine.check_certified_assuming` directly for `Always`
## without double-solving, handles `expect_mode` and QuickXplain `unsat_core`,
## and supports `Auto` certification on small UNSAT queries.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	base = Compare(Lt, x, Const(100, 8))
	e0 = Compare(Eq, x, Const(5, 8))
	e1 = Compare(Lt, Const(10, 8), x)
	e2 = Compare(Lt, x, Const(50, 8))
	match Engine.compile_report(decls, base, [e0, e1, e2]) {
		Ok(c) => {
			sat_fail = eval_find(c, "exp-unsat", [], [0], 10_000, Off, Unsatisfiable, ["x==5", "x>10", "x<50"])
			unsat_fail = eval_find(c, "exp-sat", [], [0, 1, 2], 10_000, Always, Satisfiable, ["x==5", "x>10", "x<50"])
			either_auto = eval_find(c, "exp-either", [], [0, 1, 2], 10_000, Auto, Either, ["x==5", "x>10", "x<50"])
			match (sat_fail, unsat_fail, either_auto) {
				(Ok(r1), Ok(r2), Ok(r3)) =>
					r1.verdict == "Found" and r1.status == 2 and !r1.certify_requested
						and r2.verdict == "None" and r2.status == 2 and r2.certified and r2.certify_requested and r2.unsat_core == Ok(["x==5", "x>10"])
						and r3.verdict == "None" and r3.status == 0 and r3.certified and r3.certify_requested and r3.notes.map(|n| n.code) == ["solve_unsat"]
				_ => Bool.False
			}
		}
		Err(_) => Bool.False
	}
}

## `GaveUp` in `eval_find` populates `diagnostic_json` with structured diagnosis.
expect {
	decls = [{ sort: Number(6), lo: 0, hi: 63 }, { sort: Number(6), lo: 0, hi: 63 }]
	a = Var(0, 6)
	b = Var(1, 6)
	hard = Not(Compare(Eq, Arith(TimesWrap, a, b), Arith(TimesWrap, b, a)))
	match Engine.compile_report(decls, hard, []) {
		Ok(c) => match eval_find(c, "gave-up-diag", [], [], 10, Off, Either, []) {
			Ok(r) => r.verdict == "GaveUp" and r.status == 1 and Str.contains(r.diagnostic_json, "nonlinear_arithmetic")
			Err(_) => Bool.False
		}
		Err(_) => Bool.False
	}
}

## `Target.verification_certify` `Forced` override upgrades `certify: Off`
## claims to `Always` certified.
expect {
	Solve.ClaimSpec.(spec) = Solve.prove_spec({
		name: "forced-cert",
		vars: Solve.u8,
		claim: |x| x.lte(x),
		certify: Off,
	})
	match ((spec.evaluate)(Default), (spec.evaluate)(Forced)) {
		(Ok(off_res), Ok(forced_res)) =>
			!off_res.certified and !off_res.certify_requested
				and forced_res.certified and forced_res.certify_requested
				and (forced_res.proof_steps.map_ok(|s| s > 0) ?? Bool.False)
		_ => Bool.False
	}
}

## Bound `prove_and_check*` claims auto-share non-atomic `symbolic(v)`, preserve
## `given` short-circuiting for partial operations, and reject unreferenced
## symbolic arguments with `Err(UnreferencedSymbolic)`.
expect {
	div_vars = { a: Solve.u8, b: Solve.u8 }.Solve
	sym_div = |v| v.a // v.b
	shared_div = |v| {
		Solve.Uint.(t) = sym_div(v)
		mark_output(t)
	}
	good_bound = |v| {
		q = Solve.Uint.(shared_div(v))
		Solve.all([q.lte(v.a), q.eq(q)])
	}
	bad_bound = |v| v.a.lte(v.a)
	good_cfg = {
		name: "div-bound",
		vars: div_vars,
		claim: |v| v.b.neq(0).implies(good_bound(v)),
		extras: |_| [],
		budget: 10_000,
		variable_names: ["a", "b"],
		query: ProveWhen,
		certify: Auto,
		expect_mode: None,
		vacuity: Check,
		extra_names: [],
		check_necessity: Bool.False,
		given_pair: Pair(|v| v.b.neq(0), good_bound),
		required_symbolic: Required(shared_div),
	}
	bad_cfg = { ..good_cfg, name: "div-unreferenced", claim: |v| v.b.neq(0).implies(bad_bound(v)), given_pair: Pair(|v| v.b.neq(0), bad_bound) }
	good_compiled = compile_claim_config(good_cfg)
	good_eval = evaluate_claim_config(good_cfg, Default)
	bad_eval = evaluate_claim_config(bad_cfg, Default)
	# An occurrence of the same unmarked zero in the conclusion used to
	# suffice when the ignored symbolic output was a literal zero.
	ignored = |v, _out| v.a.gt(0)
	premise = |v| v.a.gt(0)
	required = |_| mark_output(Const(0, 64))
	conclusion = |v| ignored(v, Solve.Uint.(required(v)))
	incidental_eval = evaluate_claim_config(
		{
			..good_cfg,
			claim: |v| premise(v).implies(conclusion(v)),
			given_pair: Pair(premise, conclusion),
			required_symbolic: Required(required),
		},
		Default,
	)
	match (good_compiled, good_eval, bad_eval, incidental_eval) {
		(Ok({ compiled, .. }), Ok(r), Err(UnreferencedSymbolic), Err(UnreferencedSymbolic)) =>
			compiled_stats(compiled).definitions >= 1
				and r.verdict == "Proved"
				and r.certified
				and r.vacuity_status == CheckedWitnessed
		_ => Bool.False
	}
}

## Frontier-typed `LemmaChain` executes homogeneous stages, `bridge`, `transfer`,
## broken chains (`Refuted`), vacuous bridges (`Vacuous`), and bounded-transfer
## rejection (`Err(Malformed)`).
expect {
	eval_chain = |Solve.LemmaChain.(chain)| chain.specs.map(|Solve.ClaimSpec.(s)| (s.evaluate)(Default))

	c0 = Solve.start_lemma({
		name: "stage-1-header",
		vars: { start: Solve.u16, len: Solve.u16 }.Solve,
		assumes: |v| v.start.plus_overflows(6).not().both((v.start + 6).lte(v.len)),
		proves: |v| v.start.plus_overflows(6).not().both((v.start + 6).lte(v.len)),
		variable_names: ["start", "len"],
	})
	c1 = Solve.then_lemma(
		c0,
		{
			name: "stage-1b-nonempty",
			proves: |v| v.len.gte(6),
		},
	)
	c2 = Solve.bridge(
		c1,
		{
			name: "bridge-to-entries",
			vars: { base: Solve.u16_in(0, 1000), count: Solve.u16_in(0, 10) }.Solve,
			link: |a, b| a.len.gte(b.base),
			proves: |b| b.base.lte(1000).both(b.count.lte(10)),
			variable_names: ["base", "count"],
		},
	)
	c3 = Solve.then_lemma(
		c2,
		{
			name: "stage-2-entries",
			proves: |b| (b.base + b.count * 12).lte(1120),
		},
	)
	good_chain = Solve.transfer(
		c3,
		{
			name: "transfer-unbounded",
			vars: Solve.u16,
			map: |b| b.base + b.count * 12,
			proves: |end_pos| end_pos.lte(1120),
			variable_names: ["end_pos"],
		},
	)

	broken_start = Solve.start_lemma({
		name: "broken-1",
		vars: Solve.u8,
		assumes: |x| x.lt(20),
		proves: |x| x.lt(30),
	})
	broken_chain = Solve.then_lemma(
		broken_start,
		{
			name: "broken-2",
			proves: |x| x.lt(10),
		},
	)

	vb_start = Solve.start_lemma({
		name: "vb-1",
		vars: Solve.u8,
		assumes: |x| x.lt(10),
		proves: |x| x.lt(10),
	})
	vacuous_bridge = Solve.bridge(
		vb_start,
		{
			name: "vb-2",
			vars: Solve.u8,
			link: |a, b| a.gt(20).both(b.eq(a)),
			proves: |b| b.eq(0),
		},
	)

	bt_start = Solve.start_lemma({
		name: "bt-1",
		vars: Solve.u8,
		assumes: |x| x.lt(10),
		proves: |x| x.lt(10),
	})
	bounded_transfer = Solve.transfer(
		bt_start,
		{
			name: "bt-2",
			vars: Solve.u8_in(0, 50),
			map: |x| x,
			proves: |y| y.lt(50),
		},
	)

	good_ok = eval_chain(good_chain).all(
		|res| match res {
			Ok(r) => r.verdict == "Proved" and r.status == 0 and r.certified and r.vacuity_status == CheckedWitnessed
			Err(_) => Bool.False
		},
	)
	broken_ok = match eval_chain(broken_chain) {
		[Ok(s1), Ok(s2)] => s1.verdict == "Proved" and s2.verdict == "Refuted" and s2.status == 2
		_ => Bool.False
	}
	vac_ok = match eval_chain(vacuous_bridge) {
		[Ok(s1), Ok(s2)] => s1.verdict == "Proved" and s2.verdict == "Vacuous" and s2.vacuous and s2.status == 2
		_ => Bool.False
	}
	bt_ok = match eval_chain(bounded_transfer) {
		[Ok(s1), Err(Malformed)] => s1.verdict == "Proved"
		_ => Bool.False
	}
	good_ok and broken_ok and vac_ok and bt_ok
}

## `Solve.prove_checked`, `prove_detailed_with`, `find_detailed_with`,
## `extract_pure`, `let_`, and `let_claim` behave as specified.
expect {
	checked_wit = Solve.prove_checked({
		vars: Solve.u8,
		claim: |x| x.lt(10).implies(x.lt(20)),
		certify: Auto,
	})
	checked_uncond = Solve.prove_checked({
		vars: Solve.u8,
		claim: |x| x.lte(x),
	})
	checked_vac = Solve.prove_checked({
		vars: Solve.u8,
		claim: |x| Solve.truth(Bool.False).implies(x.eq(0)),
	})
	pd_auto = Solve.prove_detailed_with(
		{ x: Solve.u8, y: Solve.u8 }.Solve,
		|v| Solve.let_(v.x.plus_wrap(v.y), |s| Solve.let_claim(s.eq(v.y.plus_wrap(v.x)), |c| c.both(c))),
		{ budget: 10_000, certify: Auto },
	)
	fd_unsat = Solve.find_detailed_with(
		Solve.u8,
		|x| x.lt(5).both(x.gt(10)),
		{ budget: 10_000, certify: Always },
	)
	pure_ok = Solve.extract_pure(Solve.pure(42.U64)) == Ok(42)
	pure_err = Solve.extract_pure(Solve.u8) == Err(Malformed)

	ok_wit = match checked_wit {
		Ok(Proved({ witness: Witness(x), certified: Bool.True, proof_steps: Ok(steps), .. })) => x.value() < 10 and steps > 0
		_ => Bool.False
	}
	ok_uncond = match checked_uncond {
		Ok(Proved({ witness: NoPremises, certified: Bool.False, proof_steps: Err(NotCertified), .. })) => Bool.True
		_ => Bool.False
	}
	ok_vac = match checked_vac {
		Ok(Vacuous(_)) => Bool.True
		_ => Bool.False
	}
	ok_pd = match pd_auto {
		Ok(r) => r.outcome == Proved and r.certified and (r.proof_steps.map_ok(|s| s > 0) ?? Bool.False) and r.definitions == 2
		Err(_) => Bool.False
	}
	ok_fd = match fd_unsat {
		Ok(r) => r.outcome == None and r.certified and (r.proof_steps.map_ok(|s| s > 0) ?? Bool.False)
		Err(_) => Bool.False
	}
	ok_wit and ok_uncond and ok_vac and ok_pd and ok_fd and pure_ok and pure_err
}

## A receiving builder with the right widths but the wrong image cannot
## shrink the transferred frontier. A later proof must see the identity at 1.
expect {
	first = Solve.start_lemma({ name: "one", vars: Solve.u8, assumes: |x| x.eq(1), proves: |x| x.eq(1) })
	second = Solve.transfer(
		first,
		{
			name: "copy",
			vars: Solve.map(Solve.u8, |x| x.minus_wrap(x)),
			map: |x| x,
			proves: |x| x.lte(1),
		},
	)
	third = Solve.then_lemma(second, { name: "zero", proves: |x| x.eq(0) })
	Solve.LemmaChain.(chain) = third
	match chain.specs.map(|Solve.ClaimSpec.(s)| (s.evaluate)(Forced)) {
		[Ok(a), Ok(b), Ok(c)] => a.certified and b.certified and c.verdict == "Refuted" and c.solutions == [[1]]
		_ => Bool.False
	}
}

## Coverage requires both a legal raw assignment and a link for every source.
expect {
	first = Solve.start_lemma({ name: "start", vars: Solve.u8, assumes: |x| x.lt(3), proves: |x| x.lt(3) })
	check = |selector, mode| {
		next = Solve.bridge(
			first,
			{
				name: "step",
				vars: Solve.map(Solve.u8_in(0, 2), |x| x.plus_wrap(1)),
				link: |a, b| a.plus_wrap(1).eq(b),
				coverage: mode,
				proves: |b| b.lte(3),
			},
		)
		Solve.LemmaChain.(chain) = next
		match (selector, chain.specs.map(|Solve.ClaimSpec.(s)| (s.evaluate)(Forced))) {
			(Pass, [Ok(_), Ok(coverage), Ok(post)]) => coverage.certified and post.certified
			(Fail, [Ok(_), Ok(coverage), Ok(post)]) => coverage.verdict == "Refuted" and post.certified
			(Partial, [Ok(_), Ok(post)]) => post.certified and post.notes.any(|note| note.code == "solve_conditional_bridge")
			_ => Bool.False
		}
	}
	check(Pass, Total(|x| [x]))
		and check(Fail, Total(|_| [Solve.Uint.from_u8(3)]))
		and check(Fail, Total(|_| [Solve.Uint.from_u8(0)]))
		and check(Fail, Total(|_| []))
		and check(Partial, Conditional)
}

## Only the bound argument carries the internal marker. An incidental
## literal, variable or reconstructed shared expression does not suffice.
expect {
	check = |term| {
		marked = mark_output(term)
		uses_output(Compare(Eq, marked, marked), marked)
			and !uses_output(Compare(Eq, term, term), marked)
			and !uses_output(Compare(Eq, Term.shared(term), term), marked)
			and !uses_output(Given([marked], Truth(Bool.True)), marked)
	}
	check(Lit(0)) and check(Var(0, 8)) and check(Arith(Plus, Var(0, 8), Lit(1)))
		and has_free_variable(Term.shared(Var(0, 8))) and has_free_variable(Not(Flag(0)))
		and !has_free_variable(Truth(Bool.True))
}

## `term_contains_in` preserves outer `Given` frames while keeping inner `Ref` indexing scoped.
expect {
	marked = mark_output(Var(0, 8))
	uses_output(Given([Given([marked], Ref(0))], Ref(0)), marked)
		and uses_output(Given([marked], All([Given([Lit(1)], Ref(0)), Ref(0)])), marked)
		and !uses_output(Given([marked], Given([Lit(1)], Ref(0))), marked)
		and !uses_output(Given([marked], Given([], Ref(0))), marked)
}

## `generator_of`, `values_of`, and `prove_and_check_derived` bounds guard.
expect {
	vars = { a: Solve.u8_in(2, 10), b: Solve.bool }.Solve
	Solve.Vars.(declare) = vars
	decls = declare(symbolic).source.decls
	gen_ok = match Solve.generator_of(vars) {
		Ok(gen) => {
			drawn = gen(Arbitrary.new([3, 1]))
			Engine.inside(decls, drawn.value)
		}
		Err(_) => Bool.False
	}
	vals_ok = Solve.values_of(vars, { a: Solve.Uint.from_u8(5), b: Solve.truth(Bool.True) }) == Ok([5, 1])
	bad_vals = Solve.values_of(vars, { a: Solve.Uint.from_u8(1), b: Solve.truth(Bool.True) }) == Err(Malformed)
	inside_rejects = !Engine.inside(decls, [0]) and !Engine.inside(decls, [5, 1, 2]) and !Engine.inside(decls, [1, 0])
	gen_ok and vals_ok and bad_vals and inside_rejects
}

# A gate built wrongly lets the solver prove a false claim. Here the formula
# belongs to `x ^ y == x ^ y` and the claim says `x + y == x ^ y`.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }, { sort: Number(8), lo: 0, hi: 255 }]
	x = Var(0, 8)
	y = Var(1, 8)
	either = Arith(BitXor, x, y)
	built = Engine.compile(decls, Compare(Eq, either, either))
	match built {
		Ok(right) => {
			wrong = { ..right, term: Compare(Eq, Arith(PlusWrap, x, y), either) }
			refused = |directly| match decide(wrong, Failing, [], [], 1_000, Off, directly) {
				Err(Disagreement) => Bool.True
				_ => Bool.False
			}
			kept = match decide(right, Failing, [], [], 1_000, Off, Bool.True) {
				Ok(solved) => solved.answer == Nothing and solved.certified and solved.tried == { values: 256, met: 256 }
				Err(_) => Bool.False
			}
			refused(Bool.False) and refused(Bool.True) and kept
		}
		Err(_) => Bool.False
	}
}

# A claim of any size costs about the same to try, down to no values at all.
expect {
	decls = [{ sort: Number(8), lo: 0, hi: 255 }]
	long = |count| All(List.repeat(Compare(Eq, Var(0, 8), Var(0, 8)), count))
	tried = |count| match Engine.compile(decls, long(count)) {
		Ok(compiled) => try_values(compiled)
		Err(_) => Err(Disagreement)
	}
	tried(1_000) == Ok({ values: 66, met: 66 }) and tried(70_000) == Ok({ values: 0, met: 0 })
}

# Tried numbers stay inside every range, the widest and the narrowest included.
expect {
	inside = |lo, hi| {
		decl = { sort: Number(64), lo, hi }
		var $state = 1
		var $good = Bool.True
		for _ in List.repeat({}, 200) {
			next = random_within(decl, $state)
			$good = $good and next.value >= lo and next.value <= hi
			$state = next.state
		}
		$good
	}
	inside(0, U64.highest) and inside(7, 7) and inside(3, 5) and inside(1, U64.highest)
}
