## Two-list FIFO queue. `back` holds the newest item first, and `pop` turns
## it round into `front` when `front` runs out.
Queue := [].{
	T : { front : List(U8), back : List(U8) }

	empty : T
	empty = { front: [], back: [] }

	push : T, U8 -> T
	push = |queue, item| { ..queue, back: [item].concat(queue.back) }

	pop : T -> (Try(U8, [Empty]), T)
	pop = |queue| match queue.front {
		[first, .. as rest] => (Ok(first), { ..queue, front: rest })
		[] => if (queue.back.is_empty()) (Err(Empty), queue) else pop({ front: turned(queue.back), back: [] })
	}

	turned : List(U8) -> List(U8)
	turned = |items| items.fold([], |out, item| [item].concat(out))
}
