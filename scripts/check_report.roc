#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	arg_path: "https://github.com/roc-lang/path/releases/download/4.0.0/7YfABZPwJAXtLBY2vm8FqMyGAtNxncCJ65HdNKHFGNnE.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	deflate: "https://github.com/lukewilliamboswell/roc-deflate/releases/download/0.6.0-rc2/CQoQh2ycoMgMbrkSnQJdsEhWjp67fYrT7hWwgQXynEBy.tar.zst",
	roc: "0.1.0",
	tar: "https://github.com/lukewilliamboswell/roc-tar/releases/download/0.0.3-rc1/8egXmMy7h6TTkRzUmxWygp2GnPe4mBSNGy5Q2ZZYkppu.tar.zst",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.10.2/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
	zip: "https://github.com/lukewilliamboswell/roc-zip/releases/download/0.3.0-rc6/CxK9QaRb2VBQn2hKHAmSQ1zFYW2AGNC6XLuDXeHDamZY.tar.zst",
}

import cli.OsStr
import cli.Path
import deflate.Deflate
import deflate.Gzip
import weaver.Cli
import weaver.Opt
import src/AutomationIO
import src/Files
import src/Integrity
import src/Project
import src/ReportAssets
import src/SbomPackages
import src/Script
import src/WeaverCli

## Test the dashboard under `report/app`, rebuild the files the host embeds,
## and compare `STAMP`, `index.html.gz`, and the runtime `.mjs.gz` files with
## `src/perf/assets`. `app.wasm.gz` is built during the host build and is not
## committed; `STAMP` covers its digest.
##
## The browser runtime comes from the roc-signals release the app names, each
## file checked by SHA-256. Files are compared uncompressed, so only a
## difference a browser could see counts. `--update` writes the rebuilt files;
## rebuild the host afterwards.
main! = |raw_args| {
	options = match WeaverCli.parse!(cli_parser, raw_args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	root = Project.root!()?
	source = Path.join(root, "report/app")
	work = Path.join(root, ".test-cache/report")
	Path.create_all!(work)?
	match ReportAssets.check_platform(Path.read_utf8!(Path.join(source, "main.roc"))?) {
		Ok({}) => {}
		Err(SignalsReleaseMismatch(found)) => return Script.fail!("report/app/main.roc names ${found}, but the runtime files are pinned to roc-signals ${ReportAssets.signals_version}: change both together, in scripts/src/ReportAssets.roc")
	}
	roc = Script.roc!()?
	# What the app is built from ships inside the host, dependencies included.
	tree = Str.from_utf8_lossy(roc.capture!(["deps", "main.roc"], source, [])?)
	SbomPackages.check(SbomPackages.load!(root)?, SbomPackages.listed(tree), "contains")?
	# `roc build` still writes a module when the app has errors, so check first.
	in_app!(roc, source, ["check", "main.roc"])?
	if !options.skip_tests {
		test!(roc, source, work)?
	}
	if options.tests_only {
		return Script.pass!("The dashboard's expects and specs pass.")
	}
	wasm = Path.join(work, "app.wasm")
	in_app!(roc, source, ["build", "--target=wasm32", "--opt=size", "main.roc", "--output=${Path.display(wasm)}"])?
	files = built_files!(source, work, wasm)?
	# The uncompressed set, for a development server.
	for file in files {
		AutomationIO.write!(Path.join(work, "dist/${file.name}"), file.bytes)?
	}
	assets = Path.join(root, "src/perf/assets")
	if options.update {
		update!(assets, files)
	} else {
		compare!(assets, files)
	}
}

in_app! = |roc, source, args| {
	Script.info!("RUN", "roc ${Str.join_with(args, " ")}")?
	roc.cmd(args.map(OsStr.from_str)).cwd(source).call!()
}

test! = |roc, source, work| {
	# One run on the root covers the expects of every module it imports.
	in_app!(roc, source, ["test", "main.roc"])?
	target = match Project.host_target!()?.name() {
		"x64mingw" => "x64win"
		name => name
	}
	runner = Path.join(work, if (target == "x64win") "spec-runner.exe" else "spec-runner")
	in_app!(roc, source, ["build", "--target=${target}", "--opt=dev", "main.roc", "--output=${Path.display(runner)}"])?
	specs = Files.direct_files!(Path.join(source, "specs"))?.keep_if(|path| Path.ext(path).map_ok(Path.display) == Ok("scm"))
	Script.require!(!specs.is_empty(), "report/app/specs holds no specs")?
	Script.info!("RUN", "${specs.len().to_str()} specs")?
	Script.command(Path.to_os_str(runner)).cmd(specs.map(Path.to_os_str)).cwd(source).call!()
}

built_files! = |source, work, wasm| {
	var $files = [
		{ name: "index.html", bytes: ReportAssets.normalized("index.html", Path.read_bytes!(Path.join(source, "index.html"))?) },
		{ name: "app.wasm", bytes: Path.read_bytes!(wasm)? },
	]
	for file in ReportAssets.runtime_files {
		saved = Path.join(work, "roc-signals-${ReportAssets.signals_version}/${file.name}")
		AutomationIO.verified_download!(ReportAssets.runtime_url(file.name), saved, file.sha256)?
		$files = $files.append({ name: file.name, bytes: Path.read_bytes!(saved)? })
	}
	Ok($files)
}

stamp_of = |files| ReportAssets.stamp(Integrity.digest_bytes(files.map(|file| file.bytes).join()))

update! = |assets, files| {
	for file in files {
		if file.name != "app.wasm" {
			packed = Gzip.compress(file.bytes, 12)
			Path.write_bytes!(Path.join(assets, "${file.name}.gz"), packed)?
			Script.info!("WROTE", "${file.name}: ${file.bytes.len().to_str()} bytes, ${packed.len().to_str()} compressed")?
		}
	}
	Path.write_utf8!(Path.join(assets, "STAMP"), stamp_of(files))?
	Script.pass!("Updated src/perf/assets. Rebuild the host to embed them.")
}

compare! = |assets, files| {
	var $compared = [{ name: "STAMP", built: stamp_of(files).to_utf8(), committed: Path.read_bytes!(Path.join(assets, "STAMP")).map_ok(|bytes| ReportAssets.normalized("index.html", bytes)).map_err(|_| Missing) }]
	for file in files {
		if file.name != "app.wasm" {
			committed = match Path.read_bytes!(Path.join(assets, "${file.name}.gz")) {
				Ok(packed) => Gzip.decompress(packed, Deflate.Bounds.{ max_output: embedded_limit }).map_err(|_| Missing)
				Err(_) => Err(Missing)
			}
			$compared = $compared.append({ name: file.name, built: file.bytes, committed })
		}
	}
	match ReportAssets.stale($compared) {
		[] => Script.pass!("The embedded dashboard matches report/app.")
		names => Script.fail!("src/perf/assets is out of date: ${Str.join_with(names, ", ")}. Run `blueprint run check-report -- --update` and commit the result.")
	}
}

## The most one embedded file may hold, decompressed.
embedded_limit : U64
embedded_limit = 256 * 1024 * 1024

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			update: Opt.flag({ short: "", long: "update", help: "Write the rebuilt files to src/perf/assets instead of comparing them." }),
			tests_only: Opt.flag({ short: "", long: "tests-only", help: "Run the expects and specs, and stop." }),
			skip_tests: Opt.flag({ short: "", long: "skip-tests", help: "Rebuild the files without running the expects and specs." }),
		}.Cli,
		{ name: "check-report", version: "development", authors: [], description: "Test the dashboard and compare the files the host embeds with their source.", text_style: Plain },
	),
)
