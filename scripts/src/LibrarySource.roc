## Where generated platform libraries come from.
LibrarySource := [Release, Source].{
	default : LibrarySource
	default = Release

	## Parse the user-facing CLI value once, before build orchestration begins.
	parse = |value|
		match value {
			"release" => Ok(Release)
			"source" => Ok(Source)
			other => Err(UnknownLibrarySource(other))
		}

	to_str = |self|
		match self {
			Release => "release"
			Source => "source"
		}

	is_eq = |left, right| match (left, right) {
		(Release, Release) | (Source, Source) => Bool.True
		_ => Bool.False
	}
}

## LibrarySource equality holds for matching Release values.
expect LibrarySource.(Release) == LibrarySource.(Release)

## LibrarySource equality holds for matching Source values.
expect LibrarySource.(Source) == LibrarySource.(Source)

## LibrarySource distinguishes Release from Source.
expect LibrarySource.(Release) != LibrarySource.(Source)

## LibrarySource distinguishes Source from Release.
expect LibrarySource.(Source) != LibrarySource.(Release)

## LibrarySource.parse decodes "release" as Release.
expect LibrarySource.parse("release") == Ok(Release)

## LibrarySource.parse rejects unknown source names.
expect match LibrarySource.parse("local") {
	Err(_) => Bool.True
	Ok(_) => Bool.False
}
