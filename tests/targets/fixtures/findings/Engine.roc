## Application code whose module shares its name with one of the platform's.
Engine := [].{

	## Turn a wheel `turns` times and keep the position after each turn.
	positions : U64 -> List(U64)
	positions = |turns| {
		var $kept = []
		var $at = 1.U64
		var $turn = 0.U64
		while $turn < turns {
			$at = ($at * 31 + $turn) % 1_000_003
			$kept = $kept.append($at)
			$turn = $turn + 1
		}
		$kept
	}
}
