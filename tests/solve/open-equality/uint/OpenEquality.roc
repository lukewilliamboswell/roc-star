import star.Solve

OpenEquality := [].{}

# The host must reject this comparison before it silently takes the else arm.
kernel = |x| if x == 0 {
	1
} else {
	x
}

expect Solve.prove(Solve.u8, |x| kernel(x).eq(x)) == Ok(Proved)
