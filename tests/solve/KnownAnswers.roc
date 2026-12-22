## Random claims whose answer is known before the solver is asked, after STORM
## (https://arxiv.org/abs/2004.05934). Pick two numbers, build a random formula
## over them, and work out its value here, in ordinary Roc. The claim that the
## formula gives that value then has a solution, and with the numbers fixed no
## other value is possible. The same claim written in other ways must get the
## same answer.
##
## The seed is fixed, so every run on every system asks the same questions.
## The budget of each question is a number of conflicts, which bounds the time.
import star.Solve

KnownAnswers := [].{
	Shape := [
		First,
		Second,
		Constant(U64),
		Two([Add, Subtract, And, Or, Xor], Shape, Shape),
		Scaled(Shape, U64),
		Divided(Shape, U64),
		Remainder(Shape, U64),
		Inverted(Shape),
		ShiftedLeft(Shape, U8),
		ShiftedRight(Shape, U8),
		ShiftedSigned(Shape, U8),
		Smaller(Shape, Shape),
	]

	mask : U8 -> U64
	mask = |width| if width == 64 {
		U64.highest
	} else {
		(1.U64).shl_wrap(width) - 1
	}

	Random : { state : U64, value : U64 }

	random : U64 -> Random
	random = |state0| {
		a = state0.bitwise_xor(state0.shl_wrap(13))
		b = a.bitwise_xor(a.shr_wrap(7))
		state = b.bitwise_xor(b.shl_wrap(17))
		{ state, value: state.shr_wrap(11) }
	}

	## Numbers near zero, near the top and in between.
	random_number : U8, U64 -> Random
	random_number = |width, state0| {
		kind = random(state0)
		low = random(kind.state)
		high = random(low.state)
		value = match kind.value % 4 {
			0 => low.value % 4
			1 => mask(width) - low.value % 4
			_ => low.value.bitwise_xor(high.value.shl_wrap(32)).bitwise_and(mask(width))
		}
		{ state: high.state, value }
	}

	random_shape : U8, U64, U64 -> { state : U64, shape : Shape }
	random_shape = |width, depth, state0| {
		kind = random(state0)
		if depth == 0 {
			number = random_number(width, kind.state)
			shape = match kind.value % 5 {
				0 => Shape.Constant(number.value)
				1 | 2 => Shape.First
				_ => Shape.Second
			}
			return { state: number.state, shape }
		}
		left = random_shape(width, depth - 1, kind.state)
		amount = random(left.state)
		count = (amount.value % width.to_u64()).to_u8_wrap()
		nonzero = 1 + amount.value % 200
		one = |shape| { state: amount.state, shape }
		two = |build| {
			right = random_shape(width, depth - 1, amount.state)
			{ state: right.state, shape: build(right.shape) }
		}
		match kind.value % 13 {
			0 => two(|right| Shape.Two(Add, left.shape, right))
			1 => two(|right| Shape.Two(Subtract, left.shape, right))
			2 => two(|right| Shape.Two(And, left.shape, right))
			3 => two(|right| Shape.Two(Or, left.shape, right))
			4 => two(|right| Shape.Two(Xor, left.shape, right))
			5 => one(Shape.Scaled(left.shape, nonzero))
			6 => one(Shape.Divided(left.shape, nonzero))
			7 => one(Shape.Remainder(left.shape, nonzero))
			8 => one(Shape.Inverted(left.shape))
			9 => one(Shape.ShiftedLeft(left.shape, count))
			10 => one(Shape.ShiftedRight(left.shape, count))
			11 => one(Shape.ShiftedSigned(left.shape, count))
			_ => two(|right| Shape.Smaller(left.shape, right))
		}
	}

	## What the formula gives, without `Solve`.
	value_of : Shape, U8, U64, U64 -> U64
	value_of = |shape, width, x, y| {
		of = |part| value_of(part, width, x, y)
		cut = |number| number.bitwise_and(mask(width))
		match shape {
			First => x
			Second => y
			Constant(number) => number
			Two(Add, a, b) => cut(of(a).plus_wrap(of(b)))
			Two(Subtract, a, b) => cut(of(a).minus_wrap(of(b)))
			Two(And, a, b) => of(a).bitwise_and(of(b))
			Two(Or, a, b) => of(a).bitwise_or(of(b))
			Two(Xor, a, b) => of(a).bitwise_xor(of(b))
			Scaled(a, by) => cut(of(a).times_wrap(by))
			Divided(a, by) => of(a) // by
			Remainder(a, by) => of(a) % by
			Inverted(a) => cut(of(a).bitwise_not())
			ShiftedLeft(a, count) => cut(of(a).shl_wrap(count))
			ShiftedRight(a, count) => of(a).shr_wrap(count)
			ShiftedSigned(a, count) => {
				number = of(a)
				filled = if number.shr_wrap(width - 1) == 1 {
					mask(width).bitwise_xor(mask(width).shr_wrap(count))
				} else {
					0
				}
				number.shr_wrap(count).bitwise_or(filled)
			}
			Smaller(a, b) => U64.min(of(a), of(b))
		}
	}

	## The same formula for the solver.
	term_of : Shape, U8, Solve.Uint, Solve.Uint -> Solve.Uint
	term_of = |shape, width, x, y| {
		of = |part| term_of(part, width, x, y)
		sized = |number| Solve.Uint.from_u64(number).to_width_wrap(width)
		match shape {
			First => x
			Second => y
			Constant(number) => sized(number)
			Two(Add, a, b) => of(a).plus_wrap(of(b))
			Two(Subtract, a, b) => of(a).minus_wrap(of(b))
			Two(And, a, b) => of(a).bitwise_and(of(b))
			Two(Or, a, b) => of(a).bitwise_or(of(b))
			Two(Xor, a, b) => of(a).bitwise_xor(of(b))
			Scaled(a, by) => of(a).times_wrap(sized(by))
			Divided(a, by) => of(a) // sized(by)
			Remainder(a, by) => of(a) % sized(by)
			Inverted(a) => of(a).bitwise_not()
			ShiftedLeft(a, count) => of(a).shl_wrap(count)
			ShiftedRight(a, count) => of(a).shr_wrap(count)
			ShiftedSigned(a, count) => of(a).shr_signed(count)
			Smaller(a, b) => {
				left = of(a).shared()
				right = of(b).shared()
				Solve.if_else(left.lt(right), left, right)
			}
		}
	}

	budget : U64
	budget = 1_000

	Tally : { state : U64, open : U64, wrong : List(Str) }

	ask : U8, U64, Tally -> Tally
	ask = |width, number, tally| {
		x = random_number(width, tally.state)
		y = random_number(width, x.state)
		{ state, shape } = random_shape(width, 3, y.state)
		value = value_of(shape, width, x.value, y.value)
		vars = { x: Solve.uint(width), y: Solve.uint(width) }.Solve
		sized = |n| Solve.Uint.from_u64(n).to_width_wrap(width)
		out = |v| term_of(shape, width, v.x, v.y)
		fixed = |v| v.x.eq(sized(x.value)).both(v.y.eq(sized(y.value)))

		# Other ways to say that the formula gives `value`. Each claim is asked
		# plainly and in one of these.
		plain = |v| out(v).eq(sized(value))
		others = [
			|v| sized(value).neq(out(v)).not(),
			|v| out(v).lte(sized(value)).both(out(v).gte(sized(value))),
			|v| out(v).minus_wrap(sized(value)).eq(0),
			|v| out(v).bitwise_xor(sized(value)).lt(1),
		]
		var $open = tally.open
		var $wrong = tally.wrong
		note = |form, answer| "${width.to_str()} bits, claim ${number.to_str()}, form ${form}: ${answer}"
		form = number % others.len()
		for (name, claim) in [("plain", plain), (form.to_str(), others.get(form) ?? plain)] {
			match Solve.find_within(vars, claim, budget) {
				Ok(Found(v)) => if value_of(shape, width, v.x.value(), v.y.value()) != value {
					$wrong = $wrong.append(note(name, "found numbers that give another value"))
				}
				Ok(GaveUp(_)) => {
					$open = $open + 1
				}
				Ok(None) => {
					$wrong = $wrong.append(note(name, "no solution, but there is one"))
				}
				Err(problem) => {
					$wrong = $wrong.append(note(name, Str.inspect(problem)))
				}
			}
			# With the numbers fixed, the formula can give no other value.
			if Solve.prove(vars, |v| fixed(v).implies(claim(v))) != Ok(Proved) {
				$wrong = $wrong.append(note(name, "not proved for the numbers it was made from"))
			}
		}
		{ state, open: $open, wrong: $wrong }
	}

	claims_per_width : U64
	claims_per_width = 8

	run : U8, U64 -> Tally
	run = |width, seed| {
		var $tally = { state: seed, open: 0, wrong: [] }
		var $number = 0
		while $number < claims_per_width {
			$tally = ask(width, $number, $tally)
			$number = $number + 1
		}
		$tally
	}

	## A claim that the budget did not settle shows nothing, so few may be.
	passes : Tally -> Bool
	passes = |tally| tally.wrong == [] and tally.open <= claims_per_width // 2
}

expect KnownAnswers.passes(KnownAnswers.run(16, 0x5EED_0016))
expect KnownAnswers.passes(KnownAnswers.run(32, 0x5EED_0032))
expect KnownAnswers.passes(KnownAnswers.run(64, 0x5EED_0064))

## The arithmetic of this file, on values worked out by hand.
expect {
	of = |shape| KnownAnswers.value_of(shape, 16, 0x8001, 3)
	of(ShiftedSigned(First, 4)) == 0xF800
		and of(ShiftedRight(First, 4)) == 0x0800
		and of(Two(Subtract, Second, First)) == 0x8002
		and of(Scaled(First, 2)) == 2
		and of(Inverted(Second)) == 0xFFFC
}
