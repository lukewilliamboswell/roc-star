# Development environment and tasks for roc-star, realised by roc-blueprint:
# with Nix on Linux and macOS, and from the machine's own tools on Windows.
#
#     blueprint run check    # repository checks
#     blueprint shell        # the environment, to run scripts/*.roc directly
#     blueprint tasks        # list the declared tasks
#     blueprint update       # refresh Blueprint.lock, on Linux or macOS
#
# The script shebangs use roc-stable, and each task names it because Windows
# does not read a shebang. Platform builds and tests use roc. Both names
# resolve to the same locked release.
app [config] { pf: platform "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.16.0/AaHvGQD7YiPWwCoFP2yodtMvyXCX7paXPngb6gCFCtG3.tar.zst" }

import pf.Config
import pf.Recipes
import pf.System
import pf.Tool

config = [
	Name("roc-star"),
	Systems(["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-windows"]),
	Packages("nix", From(NixPackages("github:NixOS/nixpkgs/nixos-unstable"))),
	Environment(
		"dev",
		[
			Programs([
				Fetch("zig", zig_archive),
				Fetch("roc-stable", Recipes.roc_release("0.1.0")),
				Fetch("roc", Recipes.roc_release("0.1.0")),
				# The shared documentation renderer, as actions/build-docs runs it.
				Fetch("roc-docs", Recipes.file("https://github.com/lukewilliamboswell/roc-automation/releases/download/tools-0.14.0/roc-docs-{system}")),
				Fetch("roc-policy", Recipes.file("https://github.com/lukewilliamboswell/roc-automation/releases/download/tools-0.14.0/roc-policy-{system}")),
				Fetch("release-package", Recipes.file("https://github.com/lukewilliamboswell/roc-automation/releases/download/tools-0.14.0/release-package-{system}")),
			]),
			# Every bundle the scripts depend on, including dependencies of
			# dependencies: `roc-stable deps scripts/check_all.roc` lists them.
			RocPackages([
				"https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
				"https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst",
				"https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
				"https://github.com/roc-lang/path/releases/download/4.0.0/7YfABZPwJAXtLBY2vm8FqMyGAtNxncCJ65HdNKHFGNnE.tar.zst",
				"https://github.com/lukewilliamboswell/weaver/releases/download/0.10.2/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
				"https://github.com/lukewilliamboswell/roc-tar/releases/download/0.0.3-rc1/8egXmMy7h6TTkRzUmxWygp2GnPe4mBSNGy5Q2ZZYkppu.tar.zst",
				"https://github.com/lukewilliamboswell/roc-zip/releases/download/0.3.0-rc6/CxK9QaRb2VBQn2hKHAmSQ1zFYW2AGNC6XLuDXeHDamZY.tar.zst",
				"https://github.com/niclas-ahden/roc-crc32/releases/download/2.0.1/GVgp4MNmCBjdtJg8j2gBdsrdsKKyx4huzRz7ZtbRaYvJ.tar.zst",
				"https://github.com/lukewilliamboswell/roc-deflate/releases/download/0.6.0-rc2/CQoQh2ycoMgMbrkSnQJdsEhWjp67fYrT7hWwgQXynEBy.tar.zst",
			]),
			# Windows gets none of the Nix tools below. Git for Windows supplies
			# sh and what the scripts start, so blueprint runs from Git Bash there.
			Expect(["sh"]),
		].concat(
			# llvm-objcopy strips the host's debug information and keeps its
			# symbols (scripts/build_platform.roc).
			unix_tools(["nix#coreutils", "nix#curl", "nix#gh", "nix#git", "nix#jq", "nix#llvm"]),
		),
	),
	Shell("default", [Use("dev")]),
	# Only the proof checks need these independent oracles.
	Environment("formal", [Extend("dev")].concat(unix_tools(["nix#lean4", "nix#python3", "nix#z3"]))),
	# The browser test of the dashboard drives Chrome with Node.
	Environment("browser", [Extend("dev")].concat(unix_tools(["nix#nodejs"]))),
	Task("lean", [Use("formal"), Run(["lean", "-DwarningAsError=true", "proofs/Assurance.lean"])]),
	Task("z3", [Use("formal"), Run(["python3", "tests/solve/validate/run_z3_diff.py", "--strict"])]),
	# cake_lpr is fetched and built by this task, at the commit and the digests
	# that the program states.
	Task("second-checker", [Use("formal"), Run(["roc", "tests/solve/validate/second_checker.roc"])]),
	Task("graph", [Use("formal"), Run(["python3", "tests/model/run_graph_diff.py"])]),
	# Script, platform and target checks.
	Task("check", [Use("dev"), Run(["roc-stable", "scripts/check_all.roc"])]),
	Task("check-promises", [Use("dev"), Run(["roc-stable", "scripts/check_promises.roc"])]),
	Task("audit-coverage", [Use("dev"), Run(["roc-stable", "scripts/audit_coverage.roc"])]),
	Task("compiler-contracts", [Use("dev"), Run(["release-package", "check-compiler-contracts", "tests/compiler-contracts.json", "--output", ".tmp/compiler-contracts"])]),
	Task("check-supply-chain", [Use("dev"), Run(["roc-stable", "scripts/check_supply_chain.roc"])]),
	Task("test-quality", [Use("dev"), Run(["roc-stable", "scripts/test_quality.roc"])]),
	Task("native-sanitizers", [Use("dev"), Run(["roc-stable", "scripts/test_native_sanitizers.roc"])]),
	# The host and its linker inputs. Arguments follow `--`, for example
	# `blueprint run build-platform -- --target x64musl`.
	Task("build-platform", [Use("dev"), Run(["roc-stable", "scripts/build_platform.roc"])]),
	# Compare the committed host bindings with what `roc glue` generates;
	# `-- --update` rewrites them.
	Task("check-glue", [Use("dev"), Run(["roc-stable", "scripts/check_glue.roc"])]),
	Task("link-inputs", [Use("dev"), Run(["roc-stable", "scripts/link_input_artifacts.roc"])]),
	Task("check-link-inputs", [Use("dev"), Run(["roc-stable", "scripts/check_native_libraries.roc"])]),
	# The dashboard under report/app: its tests, and the built files the host
	# embeds. `-- --update` rewrites those.
	Task("check-report", [Use("dev"), Run(["roc-stable", "scripts/check_report.roc"])]),
	# Record a suite with known failures, and check the dashboard it gives.
	Task("test-dashboard", [Use("browser"), Run(["roc-stable", "scripts/test_dashboard.roc"])]),
	# Targets: check, build and run the cases in tests/targets.json.
	Task("test-targets", [Use("dev"), Run(["roc-stable", "scripts/test_targets.roc"])]),
	# Type the commands that the examples, the READMEs and the getting-started
	# guide give, and try the bug that each example names.
	Task("test-examples", [Use("dev"), Run(["roc-stable", "scripts/test_examples.roc"])]),
	# Run commands on small programs with a known answer, and check what each
	# promise in tests/behaviours.json says a user sees.
	Task("test-behaviours", [Use("dev"), Run(["roc-stable", "scripts/test_behaviours.roc"])]),
	# Run one command of each shape that a recording offers, in each shell.
	Task("test-commands", [Use("dev"), Run(["roc-stable", "scripts/test_commands.roc"])]),
	# Models and recordings that test nothing must say so.
	Task("test-models", [Use("dev"), Run(["roc-stable", "scripts/test_models.roc"])]),
	# Link the host with an application that leaks on purpose.
	Task("test-leaks", [Use("dev"), Run(["roc-stable", "scripts/test_leaks.roc"])]),
	Task("run-target", [Use("dev"), Run(["roc-stable", "scripts/run_target.roc"])]),
	# The steps of a release, which .github/workflows/release.yml runs in order.
	Task("bundle", [Use("dev"), Run(["roc-stable", "scripts/build_bundle.roc"])]),
	Task("test-bundle", [Use("dev"), Run(["roc-stable", "scripts/test_bundle.roc"])]),
	Task("release-examples", [Use("dev"), Run(["roc-stable", "scripts/release_examples.roc"])]),
	Task("release-notes", [Use("dev"), Run(["roc-stable", "scripts/render_release_notes.roc"])]),
	Task("stable-version", [Use("dev"), Run(["roc-stable", "version"])]),
	Task("roc-path", [Use("dev"), persistent_path("roc")]),
	# The manual and the API reference.
	Task("docs", [Use("dev"), Run(["roc-stable", "scripts/build_docs.roc"])]),
	Task("check-docs", [Use("dev"), Run(["roc-stable", "scripts/check_docs.roc"])]),
	# The renderer's persistent path, for actions/blueprint-tool to hand to
	# actions/build-docs.
	Task("docs-path", [Use("dev"), persistent_path("roc-docs")]),
	# The release-package utility's persistent path, for actions/blueprint-tool
	# to hand to the shared release archive test.
	Task("release-package-path", [Use("dev"), persistent_path("release-package")]),
	# The Pages site: the latest release's documentation, with the working
	# tree's under unreleased/. Run `docs` first.
	Task("site", [Use("dev"), Run(["roc-stable", "scripts/build_site.roc"])]),
]

## Tools Nix installs, on the systems Nix builds for. Windows has no package
## source, so nothing is installed for it there.
unix_tools : List(Tool) -> List(Config.EnvironmentSetting)
unix_tools = |tools| unix_systems.map(|system| ToolsFor(system, tools))

unix_systems : List(System)
unix_systems = ["x86_64-linux", "aarch64-linux", "aarch64-darwin"]

## Print where a fetched program stays after the task ends, for a workflow to
## put on PATH. Blueprint links the program into the task's PATH on Linux and
## macOS, and this follows the link. On Windows it copies the program into a
## directory it removes with the task, so the task fails there instead of
## printing a path that is about to disappear.
persistent_path : Str -> Config.TaskSetting
persistent_path = |program|
	Run(["sh", "-c", "found=$(command -v ${program}) && test -L \"$found\" && realpath \"$found\" || { echo \"${program} has no path that outlives this task: blueprint copied it here instead of linking it\" >&2; exit 1; }"])

## Blueprint 0.16.0 puts a copy of zig.exe alone on a Windows task's PATH,
## where it cannot find the standard library beside it in the archive: there
## `zig version` and `zig fmt` work and compiling does not.
zig_archive : System -> Config.Download
zig_archive = |system| {
	version = "0.17.1"
	base = "https://ziglang.org/download/${version}"
	match system {
		"x86_64-linux" => Archive("${base}/zig-x86_64-linux-${version}.tar.xz", TarXz, "zig-x86_64-linux-${version}/zig")
		"aarch64-linux" => Archive("${base}/zig-aarch64-linux-${version}.tar.xz", TarXz, "zig-aarch64-linux-${version}/zig")
		"aarch64-darwin" => Archive("${base}/zig-aarch64-macos-${version}.tar.xz", TarXz, "zig-aarch64-macos-${version}/zig")
		"x86_64-windows" => Archive("${base}/zig-x86_64-windows-${version}.zip", Zip, "zig-x86_64-windows-${version}/zig.exe")
		_ => Unavailable
	}
}
