import star.Solve

OpenEquality := [].{}

expect Solve.prove(Solve.bool, |x| Solve.truth(x != Solve.truth(Bool.True))) == Ok(Proved)
