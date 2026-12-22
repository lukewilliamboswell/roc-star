import pf.Engine

## A signal whose value is held. A plain signal is a recipe that each reader
## works out again, and no count of a spec sees that. What is made from every
## stack of a profile is passed on as this type, which only `derive` makes, so a
## recipe in its place does not compile.
Once(ctx, a) := [Held(Engine.Signal(ctx, a))].{

	derive : Engine.Signal(ctx, a), (Once(Engine.In(ctx, a), a) -> Engine.Elem(Engine.In(ctx, a))) -> Engine.Elem(ctx)
		where [a.is_eq : a, a -> Bool]
	derive = |recipe, body| Engine.derive(recipe, |held| body(Once.Held(held)))

	read : Once(ctx, a) -> Engine.Signal(ctx, a)
	read = |Held(signal)| signal

	lift : Once(ctx, a) -> Once(Engine.In(ctx, s), a)
	lift = |Held(signal)| Once.Held(signal.lift())
}
