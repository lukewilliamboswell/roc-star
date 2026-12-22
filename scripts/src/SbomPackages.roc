import cli.Path
import Script

## The Roc packages a release depends on, held to `sbom/composition.json`.
SbomPackages := [].{
	Component : { id : Str, version : Str, download : Str, license : Str, origin : Str, sha256 : Str }

	Relationship : { from : Str, to : Str, relation : Str }

	Composition : { components : List(Component), relationships : List(Relationship) }

	load! : Path => Try(Composition, _)
	load! = |root| {
		composition : Composition
		composition = Json.parse(Path.read_utf8!(Path.join(root, "sbom/composition.json"))?).map_err(|err| InvalidSbomComposition(err))?
		Ok(composition)
	}

	## Require one reviewed component for each package, at exactly its release
	## URL, with a digest and a license, and with `relation` from the subject.
	check : Composition, List(Str), Str -> Try({}, [PackageMustBeAReleaseBundle(Str), PackageNotReviewed(Str), PackageNotRelatedToSubject(Str, Str)])
	check = |composition, urls, relation| {
		for url in urls {
			if !Script.starts_with(url, "https://github.com/") or !url.contains("/releases/download/") or !Script.ends_with(url, ".tar.zst") {
				return Err(PackageMustBeAReleaseBundle(url))
			}
			match composition.components.keep_if(|component| component.download == url and component.origin == "reviewed" and !component.license.is_empty() and !component.sha256.is_empty()) {
				[component] => {
					id = component.id
					if !composition.relationships.any(|edge| edge.from == "Subject" and edge.to == id and edge.relation == relation) {
						return Err(PackageNotRelatedToSubject(url, relation))
					}
				}
				_ => return Err(PackageNotReviewed(url))
			}
		}
		Ok({})
	}

	## The bundle URLs in what `roc deps` prints, each once.
	listed : Str -> List(Str)
	listed = |tree| {
		var $urls = []
		for word in Str.split_on(Str.replace_each(Str.replace_each(tree, "\r", ""), "\n", " "), " ") {
			if Script.starts_with(word, "https://") and !$urls.contains(word) {
				$urls = $urls.append(word)
			}
		}
		$urls
	}
}

sample : SbomPackages.Composition
sample = {
	components: [{ id: "one", version: "1.0.0", download: one, license: "UPL-1.0", origin: "reviewed", sha256: "ab" }, { id: "two", version: "1.0.0", download: two, license: "", origin: "reviewed", sha256: "ab" }],
	relationships: [{ from: "Subject", to: "one", relation: "contains" }],
}

one = "https://github.com/o/one/releases/download/1.0.0/a.tar.zst"

two = "https://github.com/o/two/releases/download/1.0.0/b.tar.zst"

## check accepts a reviewed package with the stated relationship.
expect SbomPackages.check(sample, [one], "contains") == Ok({})

## check refuses a relationship the composition does not state.
expect SbomPackages.check(sample, [one], "dependsOn") == Err(PackageNotRelatedToSubject(one, "dependsOn"))

## check refuses a package without a license.
expect SbomPackages.check(sample, [two], "contains") == Err(PackageNotReviewed(two))

## check refuses a package that is not a release bundle.
expect SbomPackages.check(sample, ["../one/main.roc"], "contains") == Err(PackageMustBeAReleaseBundle("../one/main.roc"))

## listed reads each URL of a dependency tree once.
expect SbomPackages.listed("app\n└── ${one} [platform]\n    ├── ${two}\n    └── ${one} [shared]\n") == [one, two]
