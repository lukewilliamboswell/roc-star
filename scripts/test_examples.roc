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

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import weaver.Cli
import weaver.Opt
import src/BundleServer
import src/CliValues
import src/ExampleDocs
import src/Files
import src/Project
import src/ReleaseExamples
import src/RocSource
import src/Script
import src/SuiteServer
import src/WeaverCli

## Follow the instructions that come with the examples, as a reader would: type
## the commands into a shell of this system, in a folder whose name has a space.
##
## `commands` runs those in each example's opening comment, in both READMEs and
## in the getting-started guide. `bugs` applies the bug that each comment names,
## and requires the output that the comment shows. Without `--archive` both use
## the working tree's examples; without `--bundle`, its platform.
main! = |args| {
	options = match WeaverCli.parse!(cli_parser, args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	if !["commands", "bugs", "all"].contains(options.operation) {
		return Err(UnknownOperation(options.operation))
	}
	match options.bundle {
		Ok(given) => {
			bundle = Path.absolute!(given)?
			Script.require_file!(bundle)?
			name = Path.filename(bundle).map_ok(Path.display).map_err(|_| InvalidBundlePath(Path.display(bundle)))?
			BundleServer.with!(name, Path.read_bytes!(bundle)?, |server| follow!(options, Served(server)))
		}
		Err(NoValue) =>
			match options.archive {
				Ok(_) => Err(AnArchiveNeedsABundle)
				Err(NoValue) => follow!(options, WorkingTree)
			}
	}
}

## Where the examples' platform comes from.
UnderTest : [Served(BundleServer), WorkingTree]

## Wait for a command, and give the compiler the bundle when it asks.
wait! : UnderTest, Cmd.Child => Try(Cmd.Output, _)
wait! = |under_test, child|
	match under_test {
		Served(server) => server.serve_child!(child).map_err(|err| BundleServingFailed(Str.inspect(err)))
		WorkingTree => child.wait!().map_err(|err| CommandWaitFailed(Str.inspect(err)))
	}

follow! = |options, under_test| {
	root = Project.root!()?
	examples = ExampleDocs.load!(root)?.keep_if(|example| options.selected.is_empty() or options.selected.any(|name| example.path.contains(name)))
	if examples.is_empty() {
		return Err(NoSuchExample(options.selected))
	}
	Env.with_temp_dir!(
		|temporary| {
			# A suite on Windows has little room for its own paths, so keep these short.
			healthy = Path.join(temporary, "my files")
			broken = Path.join(temporary, "a bug")
			for example in examples {
				source = Path.read_utf8!(Path.join(root, example.path))?
				match ExampleDocs.problems(example, source) {
					[] => {}
					problems => return Err(ExampleCommentDisagrees(example.path, problems))
				}
			}
			if options.operation != "bugs" {
				for shell in shells!()? {
					# Another shell is another reader, with files of their own.
					prepare!(root, options.archive, under_test, healthy)?
					for example in examples {
						directory = Path.join(healthy, parent_of(example.path))
						for command in example.commands {
							_ = run!(under_test, shell, directory, command.run, { exit_code: 0, stdout: command.stdout, prints: command.prints ?? [], nested: command.nested ?? 0, attempts: command.attempts ?? 1 })?
						}
					}
					if options.selected.is_empty() {
						documents!(root, options.archive, under_test, shell, healthy)?
					}
				}
				match options.archive {
					Ok(_) if options.selected.is_empty() => archived_cases!(under_test, healthy)?
					_ => {}
				}
				match under_test {
					Served(server) if options.selected.is_empty() or options.selected.any(|name| "examples/midpoint.roc".contains(name)) => downloaded_platform!(root, options.archive, server, examples, Path.join(temporary, "downloads"), Path.join(temporary, "home"))?
					_ => {}
				}
			}
			if options.operation != "commands" {
				shell = shells!()?.first()?
				for example in examples {
					prepare!(root, options.archive, under_test, broken)?
					bug!(under_test, shell, broken, example)?
				}
			}
			Script.pass!("The examples do what they say.")
		},
	)
}

## Put the examples in `directory`: the archive's or the working tree's, with
## the platform that is under test.
prepare! = |root, archive, under_test, directory| {
	if Path.exists!(directory)? {
		Path.delete_all!(directory)?
	}
	match archive {
		Ok(zip) => {
			_ = ReleaseExamples.unpack!(zip, directory)?
			Ok({})
		}
		Err(NoValue) => {
			for name in Script.command("git").capture!(["ls-files", "-z", "--", "examples"], root, []).map_ok(|bytes| Str.split_on(Str.from_utf8_lossy(bytes), Str.from_utf8_lossy([0])).keep_if(|name| !name.is_empty()))? {
				Path.create_all!(Path.join(directory, parent_of(name)))?
				Path.write_bytes!(Path.join(directory, name), Path.read_bytes!(Path.join(root, name))?)?
			}
			Ok({})
		}
	}?
	match under_test {
		Served(server) => {
			for path in Files.roc_files!(Path.join(directory, "examples"))? {
				match RocSource.replace_platform_if_present(Path.read_utf8!(path)?, server.url())? {
					Updated(source) => Path.write_utf8!(path, source)?
					Unchanged => {}
				}
			}
			Ok({})
		}
		WorkingTree => Path.copy_dir!(Path.join(root, "platform"), Path.join(directory, "platform"))
	}
}

## The shells that a reader on this system types into.
shells! = || Ok(if (Project.host_target!()? == X64Mingw) [PowerShell, Posix] else [Posix])

shell_command = |shell, line|
	match shell {
		Posix => { program: "sh", args: ["-c", line] }
		PowerShell => { program: "powershell", args: ["-NoProfile", "-NonInteractive", "-Command", "${line}; exit $LASTEXITCODE"] }
	}

shell_name = |shell| match shell {
	Posix => "sh"
	PowerShell => "powershell"
}

## Type one line, and judge what it did. `attempts` is for a benchmark, which
## a busy machine can disturb; any other command gets one.
run! = |under_test, shell, directory, line, expected| {
	Script.info!("RUN", "${shell_name(shell)}: ${line}")?
	if ExampleDocs.serves(line) {
		return serve!(shell, directory, line)
	}
	typed = shell_command(shell, line)
	child = Script.command(OsStr.from_str(typed.program)).spawn!(typed.args.map(OsStr.from_str), directory)?
	output = wait!(under_test, child)?
	stdout = portable(output.stdout_bytes)
	both = "${stdout}${portable(output.stderr_bytes)}"
	exact = match expected.stdout {
		Ok(wanted) => stdout == wanted
		Err(Missing) => Bool.True
	}
	missing = expected.prints.keep_if(|text| !both.contains(text))
	nested = ExampleDocs.nesting(stdout)
	if output.status == Exited(expected.exit_code) and exact and missing.is_empty() and nested >= expected.nested {
		return Ok(both)
	}
	if expected.attempts > 1 {
		Script.warn!("`${line}` did not do as documented; trying again")?
		# `suite` does not write over the report of the attempt before.
		for word in Str.split_on(line, " ").keep_if(|item| Script.starts_with(item, "--db=")) {
			report = Path.join(directory, Str.from_utf8_lossy(word.to_utf8().drop_first(5)))
			if Path.exists!(report)? {
				Path.delete!(report)?
			}
		}
		return run!(under_test, shell, directory, line, { ..expected, attempts: expected.attempts - 1 })
	}
	Stdout.line!(both)?
	Err(NotAsDocumented({ line, directory: Path.display(directory), wanted: { exit_code: expected.exit_code, stdout: expected.stdout, prints: expected.prints, nested: expected.nested }, status: output.status, stdout }))
}

## Windows PowerShell passes a program's lines on with its own line ends.
portable = |bytes| Str.replace_each(Str.from_utf8_lossy(bytes), "\r\n", "\n")

## Open the report as the reader does, without a browser window.
serve! = |shell, directory, line| {
	server = open!(shell, directory, line)?
	reply = server.get!("/api/suite")
	server.stop!()?
	answer = reply?
	if (answer.status == 200 and ExampleDocs.report_matches(line, answer.body)) Ok("") else Err(ReportNotServed(line, answer.status))
}

open! = |shell, directory, line| {
	quiet = match shell {
		Posix => "exec ${line} --no-open"
		PowerShell => "${line} --no-open"
	}
	typed = shell_command(shell, quiet)
	SuiteServer.start!(OsStr.from_str(typed.program), typed.args.map(OsStr.from_str), directory)
}

healthy_run = { exit_code: 0, stdout: Err(Missing), prints: [], nested: 0, attempts: 1 }

## Apply the bug that the comment names, and require what the comment shows.
bug! = |under_test, shell, root, example| {
	bug = example.bug
	directory = Path.join(root, parent_of(example.path))
	path = Path.join(directory, bug.file)
	source = Path.read_utf8!(path)?
	if Str.split_on(source, bug.find).len() != 2 {
		return Err(BugDoesNotApply(example.path, bug.find))
	}
	Script.info!("BUG", "${example.path}: ${bug.replace}")?
	Path.write_utf8!(path, Str.replace_each(source, bug.find, bug.replace))?
	for line in bug.still_passes {
		_ = run!(under_test, shell, directory, line, healthy_run)?
	}
	_ = run!(under_test, shell, directory, bug.caught_by, { exit_code: bug.exit_code, stdout: Err(Missing), prints: bug.prints, nested: 0, attempts: bug.attempts ?? 1 })?
	Script.pass!("${example.path} catches its bug.")
}

## Run the command blocks of the READMEs and the getting-started guide.
documents! = |root, archive, under_test, shell, suite| {
	readme = Path.read_utf8!(Path.join(root, "README.md"))?
	for link in links(readme) {
		if !Path.is_file!(Path.join(suite, link))? {
			return Err(ReadmeNamesNoSuchExample(link))
		}
	}
	block!(under_test, shell, suite, readme, "README.md")?
	match archive {
		Ok(_) => {
			for path in Files.files!(suite)?.keep_if(|file| Path.filename(file).map_ok(Path.display) == Ok("README.md")) {
				block!(under_test, shell, suite, Path.read_utf8!(path)?, "the archive's README.md")?
			}
		}
		Err(NoValue) => {}
	}
	guide!(root, under_test, shell, suite)
}

## The files under examples/ that a README links to.
links : Str -> List(Str)
links = |text| Str.split_on(text, "](examples/").drop_first(1).map(|rest| "examples/${Str.split_on(rest, ")").first() ?? ""}")

## Each block starts at the root of the archive. `cd` holds for the lines after
## it.
block! = |under_test, shell, suite, source, name| {
	found = ExampleDocs.blocks(source, "```sh", "```")
	if found.is_empty() {
		return Err(NoCommandsIn(name))
	}
	Script.info!("READ", name)?
	for commands in found {
		shows_source(commands, name)?
		var $directory = suite
		for line in Str.split_on(commands, "\n").keep_if(|item| !item.is_empty()) {
			if Script.starts_with(line, "cd ") {
				$directory = Path.join($directory, Str.from_utf8_lossy(line.to_utf8().drop_first(3)))
			} else {
				_ = run!(under_test, shell, $directory, line, healthy_run)?
			}
		}
	}
	Ok({})
}

shows_source = |commands, name| match ExampleDocs.without_source(Str.split_on(commands, "\n")) {
	[] => Ok({})
	lines => Err(ProfiledWithoutDebug(name, lines))
}

## Work through docs/getting-started.adoc: write the files it gives, type its
## commands, and make its edits.
guide! = |root, under_test, shell, suite| {
	Script.info!("READ", "docs/getting-started.adoc")?
	text = Path.read_utf8!(Path.join(root, "docs/getting-started.adoc"))?
	url = match under_test {
		Served(server) => server.url()
		WorkingTree => "../../platform/main.roc"
	}
	directory = Path.join(suite, "quality/stack")
	if Path.exists!(directory)? {
		Path.delete_all!(directory)?
	}
	Path.create_all!(directory)?
	write! = |name, source| Path.write_utf8!(Path.join(directory, name), Str.replace_each(source, "PLATFORM_URL", url))
	type_all! = |lines, codes| {
		commands = Str.split_on(lines, "\n").keep_if(|line| !line.is_empty())
		if commands.len() != codes.len() {
			return Err(GuideChanged(commands))
		}
		var $printed = ""
		for (line, exit_code) in List.map2(commands, codes, |line, code| (line, code)) {
			$printed = run!(under_test, shell, directory, line, { ..healthy_run, exit_code })?
		}
		Ok($printed)
	}
	for commands in ExampleDocs.blocks(text, "[source,sh]\n----", "----") {
		shows_source(commands, "docs/getting-started.adoc")?
	}
	match (ExampleDocs.blocks(text, "[source,roc]\n----", "----"), ExampleDocs.blocks(text, "[source,sh]\n----", "----")) {
		([stack, target, fixed_push, regression, suite_target], [build, campaign, show, replay, minimize, rebuild, retain, check, test, report]) => {
			write!("Stack.roc", stack)?
			write!("main.roc", target)?
			_ = type_all!(build, [0])?
			_ = type_all!(campaign, [1])?
			_ = type_all!(show, [0])?
			_ = type_all!(replay, [1])?
			_ = type_all!(minimize, [0, 0, 1])?
			# The guide shows the whole definition again, with the fix in it.
			fix = Str.split_on(fixed_push, "\n").keep_if(|line| Script.starts_with(line, "push = ")).first()?
			broken = Str.split_on(stack, "\n").keep_if(|line| Script.starts_with(line, "    push = ")).first()?
			fixed = Str.replace_each(stack, broken, "    ${fix}")
			write!("Stack.roc", fixed)?
			_ = type_all!(rebuild, [0, 0, 0])?
			printed = type_all!(retain, [0])?
			saved = "Fuzz.saved(${Str.split_on(Str.split_on(printed, "Fuzz.saved(").get(1)?, "\n})").first()?}\n}),"
			write!("main.roc", Str.replace_each(target, "    examples: [\n", "    examples: [\n${saved}\n"))?
			_ = type_all!(check, [0, 0])?
			write!("Stack.roc", "${fixed}\n${regression}")?
			_ = type_all!(test, [0])?
			write!("main.roc", suite_target)?
			_ = type_all!(report, [0, 0, 0])?
			Ok({})
		}
		(roc_blocks, sh_blocks) => Err(GuideChanged(roc_blocks.concat(sh_blocks)))
	}
}

## The documented commands of midpoint record the source of the platform that Roc
## downloaded, without being told where it is. They get no variable that names a
## cache except the one that every user of this system has, and that names an
## empty directory: the only copy of the platform is the one that Roc puts there.
downloaded_platform! = |root, archive, server, examples, suite, home| {
	example = examples.keep_if(|item| item.path == "examples/midpoint.roc").first()?
	prepare!(root, archive, Served(server), suite)?
	shell = shells!()?.first()?
	directory = Path.join(suite, parent_of(example.path))
	(variable, folder) = if (Project.host_target!()? == X64Mingw) ("LOCALAPPDATA", "roc/packages/") else ("HOME", ".cache/roc/packages/")
	Path.create_all!(home)?
	# `roc test` measures nothing.
	for command in example.commands.keep_if(|item| !Script.starts_with(item.run, "roc test")) {
		typed = shell_command(shell, command.run)
		sealed = Script.sealed_command!(OsStr.from_str(typed.program), ["PATH", "PATHEXT", "SystemRoot", "SystemDrive", "ComSpec", "APPDATA", "TEMP", "TMP", "TMPDIR"])?
		child = sealed.base.env(OsStr.from_str(variable), Path.to_os_str(home)).args(typed.args.map(OsStr.from_str)).cwd(directory).stdout(Capture).stderr(Capture).spawn!().map_err(|err| CommandSpawnFailed(err))?
		output = wait!(Served(server), child)?
		if output.status != Exited(0) {
			return Err(FailedWithAnEmptyCache(command.run, portable(output.stdout_bytes.concat(output.stderr_bytes))))
		}
	}
	report = open!(shell, directory, "./midpoint serve midpoint.sqlite")?
	reply = profile_of!(report)
	report.stop!()?
	profile = reply?
	sources = profile.sources.map(|source| { ..source, path: Str.replace_each(source.path, "\\", "/") }).keep_if(|source| Script.ends_with(source.path, "/main.roc"))
	# Every version of roc-star has a main.roc. This one's is in a folder that
	# is named as the bundle is.
	bundle = Str.split_on(server.url(), "/").last()?
	wanted = "home/${folder}${Str.split_on(bundle, ".").first()?}/main.roc"
	match sources {
		[source] if source.mtime_mismatch == 0 and Script.ends_with(source.path, wanted) => Script.pass!("The profile shows the platform's main.roc from Roc's own cache.")
		_ => Err(PlatformSourceNotShown({ wanted, sources }))
	}
}

## What the report's page of the recording's profile is given.
profile_of! = |report| {
	overview : { profile_summary : List({ target_id : U64 }) }
	overview = Json.parse(report.get!("/api/suite")?.body)?
	target = overview.profile_summary.first()?
	profile : { sources : List({ mtime_mismatch : U64, path : Str }) }
	profile = Json.parse(report.get!("/api/profile/${target.target_id.to_str()}")?.body)?
	Ok(profile)
}

## Run every case of the archive's own specification, with exact output.
archived_cases! = |under_test, suite| {
	name = Path.list!(suite)?.keep_if(|path| (Path.filename(path).map_ok(Path.display) ?? "").contains("-examples-")).first()?
	spec : ReleaseExamples.SharedSuite
	spec = Json.parse(Path.read_utf8!(Path.join(name, "spec.json"))?)?
	Env.with_temp_dir!(
		|built| {
			for app_entry in spec.apps {
				program = Path.join(built, "example.exe")
				directory = Path.join(suite, parent_of(app_entry.path))
				roc = Script.roc!()?
				child = roc.spawn!(["build", Path.to_os_str(Path.join(suite, app_entry.path)), OsStr.from_str("--output=${Path.display(program)}")].concat(app_entry.build_args.map(OsStr.from_str)), directory)?
				compiled = wait!(under_test, child)?
				if compiled.status != Exited(0) {
					return Err(ArchivedExampleDoesNotBuild(app_entry.path, portable(compiled.stderr_bytes)))
				}
				for item in app_entry.cases {
					match item.skip {
						Ok(note) => Script.info!("SKIP", "${app_entry.path} ${item.name}: ${note.reason}")?
						Err(Missing) => {
							output = Script.command(Path.to_os_str(program)).output!(item.args.map(OsStr.from_str), directory)?
							stdout = Str.from_utf8_lossy(output.stdout_bytes)
							if output.status != Exited(item.exit_code) or stdout != item.stdout {
								return Err(ArchivedCaseFailed({ path: app_entry.path, name: item.name, status: output.status, stdout, wanted: item.stdout }))
							}
							Script.info!("CASE", "${app_entry.path} ${item.name}")?
						}
					}
				}
			}
			Ok({})
		},
	)
}

parent_of = |name| {
	parts = Str.split_on(name, "/")
	Str.join_with(parts.take_first(parts.len() - 1), "/")
}

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			operation: Opt.str({ short: "", long: "operation", help: "commands, bugs, or all. [default: all]", default: Value("all") }),
			archive: Opt.maybe({ short: "", long: "archive", help: "Follow the examples in this release archive instead of the working tree's. Needs --bundle.", type: "path", parser: CliValues.path }),
			bundle: Opt.maybe({ short: "", long: "bundle", help: "Build against this platform bundle instead of the working tree.", type: "path", parser: CliValues.path }),
			selected: Opt.str_list({ short: "", long: "example", help: "Only the examples whose path contains this; repeat for several. Leaves out the READMEs and the guide." }),
		}.Cli,
		{ name: "test-examples", version: "development", authors: [], description: "Run the commands that the examples document, and the bugs they name.", text_style: Plain },
	),
)
