## The code under test. It shares its name with a platform module on purpose:
## a report must list this file as the app's own code.
Engine := [].{

	## The words of a line: runs of bytes between spaces.
	words : List(U8) -> List(List(U8))
	words = |line| {
		var $words = []
		var $word = []
		for byte in line {
			if byte == ' ' {
				if !$word.is_empty() {
					$words = $words.append($word)
				}
				$word = []
			} else {
				$word = $word.append(byte)
			}
		}
		if ($word.is_empty()) $words else $words.append($word)
	}

	## The words of a line, joined with single spaces.
	tidy : List(U8) -> List(U8)
	tidy = |line| {
		var $out = []
		for word in Engine.words(line) {
			if !$out.is_empty() {
				$out = $out.append(' ')
			}
			$out = $out.concat(word)
		}
		$out
	}

	## How many `#` bytes precede each `!`, added up. It counts from the start
	## of the line every time, so its cost is quadratic in the line's length.
	rescans : List(U8) -> U64
	rescans = |line| {
		var $total = 0
		var $index = 0
		while $index < line.len() {
			if line.get($index) == Ok('!') {
				$total = $total + line.take_first($index).count_if(|byte| byte == '#')
			}
			$index = $index + 1
		}
		$total
	}

	## Read a line of the form `LET x`. It crashes when the name is missing.
	parse : List(U8) -> U64
	parse = |line| match line {
		['L', 'E', 'T', ' ', .. as name] => name.len()
		['L', 'E', 'T'] => {
			crash "LET needs a name"
		}
		_ => 0
	}

	## Read a four-byte magic number one byte at a time.
	magic : List(U8) -> U64
	magic = |bytes| {
		at = |index| bytes.get(index) ?? 0
		if at(0) == 'R' {
			if at(1) == 'O' {
				if at(2) == 'C' {
					if at(3) == '!' {
						crash "found the magic number"
					}
					return 3
				}
				return 2
			}
			return 1
		}
		0
	}
}

## words skips leading, trailing and repeated spaces.
expect Engine.words("  one  two ".to_utf8()) == ["one".to_utf8(), "two".to_utf8()]

## tidy keeps one space between words.
expect Engine.tidy("  one  two ".to_utf8()) == "one two".to_utf8()

## rescans counts one `#` before the first `!` and two before the second.
expect Engine.rescans("#!#!".to_utf8()) == 3
