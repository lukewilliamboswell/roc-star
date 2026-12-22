import SbomPackages
import Script

## The notices that ship in the platform bundle, held to the components that
## `sbom/composition.json` says the bundle contains.
Notices := [].{

	## Covers the native libraries. The linker-input archives hold it too, so a
	## change to it needs a publication of those.
	native = "THIRD_PARTY_LICENSES.md"

	## Covers the packages in the dashboard. No linker input.
	dashboard = "DASHBOARD_LICENSES.md"

	## Covers SQLite. The bundle names it SQLITE_NOTICE.md.
	sqlite = "src/sqlite/README.md"

	## Each notice: where it is in the repository, and its name in the bundle.
	bundled = [
		{ source: "LICENSE", name: "LICENSE" },
		{ source: Notices.native, name: "THIRD_PARTY_LICENSES.md" },
		{ source: Notices.dashboard, name: "DASHBOARD_LICENSES.md" },
		{ source: Notices.sqlite, name: "SQLITE_NOTICE.md" },
	]

	Texts : { native : Str, dashboard : Str, sqlite : Str }

	## Which file must have the notice of a component. The bundle contains Roc
	## packages only as part of the dashboard; everything else is native code.
	file_for : SbomPackages.Component -> [Own, Sqlite, In(Str)]
	file_for = |component|
		if component.id == "roc-star" {
			Own
		} else if component.id == "sqlite" {
			Sqlite
		} else if Script.ends_with(component.download, ".tar.zst") {
			In(Notices.dashboard)
		} else {
			In(Notices.native)
		}

	## Require that each file lists, at its version, exactly the components the
	## bundle contains that belong there, and that the native file names exactly
	## the libraries the bundle has.
	check : SbomPackages.Composition, List(Str), Texts -> Try({}, [NoticeMissing(Str, Str), NoticeForComponentNotContained(Str, Str), LibraryNoticeMissing(Str), NoticeForUnknownLibrary(Str)])
	check = |composition, libraries, texts| {
		contained = composition.components.keep_if(|component| composition.relationships.any(|edge| edge.from == "Subject" and edge.to == component.id and edge.relation == "contains"))
		for component in contained {
			if Notices.file_for(component) == Sqlite and !texts.sqlite.contains("SQLite ${component.version}") {
				return Err(NoticeMissing("${component.id} ${component.version}", Notices.sqlite))
			}
		}
		for (file, text) in [(Notices.native, texts.native), (Notices.dashboard, texts.dashboard)] {
			wanted = contained.keep_if(|component| Notices.file_for(component) == In(file)).map(|component| "`${component.id}` ${component.version}")
			listed = rows(text).map(|cells| cells.get(1) ?? "")
			for component in wanted {
				if !listed.contains(component) {
					return Err(NoticeMissing(component, file))
				}
			}
			for component in listed {
				if !wanted.contains(component) {
					return Err(NoticeForComponentNotContained(component, file))
				}
			}
		}
		var $patterns = []
		for cells in rows(texts.native) {
			$patterns = $patterns.concat(Str.split_on(cells.get(2) ?? "", ", ").map(|name| Str.replace_each(name, "`", "")))
		}
		for library in libraries {
			if !$patterns.any(|pattern| matches(pattern, library)) {
				return Err(LibraryNoticeMissing(library))
			}
		}
		for pattern in $patterns {
			if !libraries.any(|library| matches(pattern, library)) {
				return Err(NoticeForUnknownLibrary(pattern))
			}
		}
		Ok({})
	}
}

## The cells of each row of the first table, without its two heading rows.
rows : Str -> List(List(Str))
rows = |text| {
	var $rows = []
	var $ended = Bool.False
	for line in Str.split_on(Str.replace_each(text, "\r", ""), "\n") {
		if !$ended {
			if Script.starts_with(line, "| ") {
				$rows = $rows.append(Str.split_on(line, "|").drop_first(1).map(Script.trim))
			} else if !$rows.is_empty() {
				$ended = Bool.True
			}
		}
	}
	$rows.drop_first(2)
}

## Whether a name is the pattern, in which one `*` stands for any text.
matches : Str, Str -> Bool
matches = |pattern, name|
	match Str.split_on(pattern, "*") {
		[start, end] => Script.starts_with(name, start) and Script.ends_with(name, end)
		_ => pattern == name
	}

component : Str, Str, Str -> SbomPackages.Component
component = |id, version, download| { id, version, download, license: "MIT", origin: "reviewed", sha256: "ab" }

sample : SbomPackages.Composition
sample = {
	components: [
		component("roc-star", "NOASSERTION", "https://example.org/roc-star"),
		component("sqlite", "3.1.0", "https://example.org/sqlite.zip"),
		component("musl", "1.0.0", "https://example.org/zig.tar.xz"),
		component("pkg", "2.0.0", "https://example.org/pkg.tar.zst"),
		component("tool", "3.0.0", "https://example.org/tool.tar.zst"),
	],
	relationships: ["roc-star", "sqlite", "musl", "pkg"].map(|to| { from: "Subject", to, relation: "contains" }).append({ from: "Subject", to: "tool", relation: "dependsOn" }),
}

texts : Notices.Texts
texts = {
	native: "# Native\n\n| Component | SBOM | Files | License |\n| --- | --- | --- | --- |\n| musl | `musl` 1.0.0 | `libc.a`, `api-*-1.lib` | MIT |\n\n| other | table |\n",
	dashboard: "| Component | SBOM | License |\n| --- | --- | --- |\n| pkg | `pkg` 2.0.0 | MIT |\n",
	sqlite: "from SQLite 3.1.0.",
}

libraries = ["libc.a", "api-heap-1.lib"]

## check accepts notices that list what the bundle contains.
expect Notices.check(sample, libraries, texts) == Ok({})

## check refuses a native file without a component the bundle contains.
expect Notices.check(sample, libraries, { ..texts, native: Str.replace_each(texts.native, "`musl`", "`mussel`") }) == Err(NoticeMissing("`musl` 1.0.0", "THIRD_PARTY_LICENSES.md"))

## check refuses a dashboard file without a package the bundle contains.
expect Notices.check(sample, libraries, { ..texts, dashboard: "" }) == Err(NoticeMissing("`pkg` 2.0.0", "DASHBOARD_LICENSES.md"))

## check refuses a notice for another version.
expect Notices.check(sample, libraries, { ..texts, dashboard: Str.replace_each(texts.dashboard, "2.0.0", "1.9.0") }) == Err(NoticeMissing("`pkg` 2.0.0", "DASHBOARD_LICENSES.md"))

## check refuses a dashboard package in the native file, which is a linker input.
expect Notices.check(sample, libraries, { ..texts, native: Str.replace_each(texts.native, "MIT |\n", "MIT |\n| pkg | `pkg` 2.0.0 | `libc.a` | MIT |\n") }) == Err(NoticeForComponentNotContained("`pkg` 2.0.0", "THIRD_PARTY_LICENSES.md"))

## check refuses an SQLite notice for another version.
expect Notices.check(sample, libraries, { ..texts, sqlite: "from SQLite 3.0.0." }) == Err(NoticeMissing("sqlite 3.1.0", "src/sqlite/README.md"))

## check refuses a library that no row names.
expect Notices.check(sample, libraries.append("libnew.a"), texts) == Err(LibraryNoticeMissing("libnew.a"))

## check refuses a row that names a file the bundle does not have.
expect Notices.check(sample, ["libc.a"], texts) == Err(NoticeForUnknownLibrary("api-*-1.lib"))
