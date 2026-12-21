## Pure counter model types shared by `examples/quintTrace/main.roc`.
Counter := [].{
	State : { balance : I128, cap : I128, tag : Str }

	Action : [Step(I128)]

	Output : { balance : I128, tag : Str }

	apply_step : State, Action -> State
	apply_step = |state, Step(next)| {
		..state,
		balance: next,
		tag: if (next >= state.cap) "cap" else "ok",
	}

	expected_output : State, Action -> Output
	expected_output = |state, Step(next)| {
		balance: next,
		tag: if (next >= state.cap) "cap" else "ok",
	}
}
