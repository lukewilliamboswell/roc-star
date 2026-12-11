import Script

## What Blueprint.roc says about the tooling environment, read as text. The
## check script holds every script header to these values, so Blueprint.roc
## stays the one place where the tooling compiler and its bundles are chosen.
Tooling := [].{

	## The release tag in the roc-stable download recipe.
	stable_tag = |blueprint|
		match extract_stable_tag(blueprint, "Fetch(\"roc-stable\", Recipes.roc_release(\"") {
			Ok(tag) => Ok(tag)
			Err(_) => extract_stable_tag(blueprint, "Fetch(\"roc-stable\", Recipes.roc_nightly(\"")
		}

	## Every bundle URL listed under `RocPackages([...])`.
	roc_packages = |blueprint|
		match Str.split_on(blueprint, "RocPackages([") {
			[_, rest] => match Str.split_on(rest, "])") {
				[listed, ..] => {
					var $urls = []
					for line in Str.split_on(listed, "\n") {
						match Str.split_on(line, "\"") {
							[indent, url, ..] if !indent.contains("#") and !url.is_empty() => {
								$urls = $urls.append(url)
							}
							_ => {}
						}
					}
					Ok($urls)
				}
				_ => Err(MissingRocPackages)
			}
			_ => Err(MissingRocPackages)
		}

	## The package URLs a platform header's `packages { ... }` names, in order.
	platform_packages = |source|
		match Str.split_on(source, "\n\tpackages {") {
			[_, rest] => match Str.split_on(rest, "}") {
				[listed, ..] => Ok(Str.split_on(listed, "\"").keep_if(|part| Script.starts_with(part, "https://")))
				_ => Err(MissingPlatformPackages)
			}
			_ => Err(MissingPlatformPackages)
		}

	## The bundle URLs an application header names, in order.
	header_urls = |source|
		match Str.split_on(source, "}") {
			[header, ..] => Str.split_on(header, "\"").keep_if(|part| Str.split_on(part, "https://").len() == 2 and Str.split_on(part, "\n").len() == 1)
			_ => []
		}
}

extract_stable_tag = |blueprint, marker|
	match Str.split_on(blueprint, marker) {
		[_, rest] => match Str.split_on(rest, "\"") {
			[tag, ..] if !tag.is_empty() => Ok(tag)
			_ => Err(MissingToolingCompiler)
		}
		_ => Err(MissingToolingCompiler)
	}

sample = "app [config] { pf: platform \"https://example.org/blueprint.tar.zst\" }\nconfig = [\n\tEnvironment(\"dev\", [\n\t\tPrograms([Fetch(\"roc-stable\", Recipes.roc_nightly(\"nightly-2026-09-29-7f11a82\"))]),\n\t\t# A comment that mentions \"https://example.org/ignored.tar.zst\".\n\t\tRocPackages([\n\t\t\t\"https://example.org/one.tar.zst\",\n\t\t\t# \"https://example.org/commented.tar.zst\",\n\t\t\t\"https://example.org/two.tar.zst\",\n\t\t]),\n\t]),\n]\n"

release_sample = "app [config] { pf: platform \"https://example.org/blueprint.tar.zst\" }\nconfig = [\n\tEnvironment(\"dev\", [\n\t\tPrograms([Fetch(\"roc-stable\", Recipes.roc_release(\"0.1.0\"))]),\n\t]),\n]\n"

## stable_tag extracts the pinned roc-stable release version from Blueprint.roc.
expect Tooling.stable_tag(release_sample) == Ok("0.1.0")

## stable_tag extracts the pinned roc-stable nightly tag from Blueprint.roc.
expect Tooling.stable_tag(sample) == Ok("nightly-2026-09-29-7f11a82")

## stable_tag returns MissingToolingCompiler when no roc-stable fetch is present.
expect Tooling.stable_tag("config = []") == Err(MissingToolingCompiler)

## roc_packages extracts uncommented package URLs from RocPackages.
expect Tooling.roc_packages(sample) == Ok(["https://example.org/one.tar.zst", "https://example.org/two.tar.zst"])

## roc_packages returns MissingRocPackages when no RocPackages section exists.
expect Tooling.roc_packages("config = []") == Err(MissingRocPackages)

## header_urls extracts HTTPS URLs from the app header only.
expect Tooling.header_urls("app [main!] {\n\tcli: platform \"https://example.org/one.tar.zst\",\n\troc: \"nightly-2026-09-29-7f11a82\",\n}\nvalue = \"https://example.org/body\"\n") == ["https://example.org/one.tar.zst"]

## platform_packages extracts package URLs from a platform header.
expect Tooling.platform_packages("platform \"p\"\n\trequires {\n\t\ttarget : Target\n\t}\n\texposes [A]\n\tpackages { sat: \"https://example.org/sat.tar.zst\", other: \"https://example.org/other.tar.zst\" }\n\tprovides {}\n") == Ok(["https://example.org/sat.tar.zst", "https://example.org/other.tar.zst"])

## platform_packages returns an empty list for an empty packages block.
expect Tooling.platform_packages("platform \"p\"\n\texposes [A]\n\tpackages {}\n") == Ok([])

## platform_packages returns MissingPlatformPackages for non-platform headers.
expect Tooling.platform_packages("app [main!] { cli: platform \"https://example.org/cli.tar.zst\" }\n") == Err(MissingPlatformPackages)
