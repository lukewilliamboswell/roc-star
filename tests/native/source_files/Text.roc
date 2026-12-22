Text := [].{
	step : U64 -> U64
	step = |n| if (n % 5 == 0) n * 17 else n + 4
}
