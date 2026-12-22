Text := [].{
	step : U64 -> U64
	step = |n| if (n % 3 == 0) n * 13 else n + 2
}
