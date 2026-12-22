## The undo history of a text editor: what the text was before each edit, what
## it is now, and what `redo` would bring back.
History := [].{
	T : { past : List(Str), text : Str, future : List(Str) }

	new : Str -> T
	new = |text| { past: [], text, future: [] }

	## The user typed: the text is now `text`. There is nothing to redo any
	## more, because the user has gone another way.
	edit : T, Str -> T
	edit = |history, text| { past: history.past.append(history.text), text, future: [] }

	## Step back one edit. With nothing to undo, nothing changes.
	undo : T -> T
	undo = |history| match history.past {
		[.. as earlier, last] => { past: earlier, text: last, future: history.future.append(history.text) }
		[] => history
	}

	## Step forward again, after an undo.
	redo : T -> T
	redo = |history| match history.future {
		[.. as later, next] => { past: history.past.append(history.text), text: next, future: later }
		[] => history
	}

	## Whether the Undo and Redo buttons are lit.
	can_undo : T -> Bool
	can_undo = |history| !history.past.is_empty()

	can_redo : T -> Bool
	can_redo = |history| !history.future.is_empty()
}
