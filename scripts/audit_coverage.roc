#!/usr/bin/env roc-stable
app [main!] {
	ansi: "https://github.com/lukewilliamboswell/roc-ansi/releases/download/0.13.3/BioPdu7WjVhTB2j1HaomKMi8htxsuwqwr79GbXY5nAUf.tar.zst",
	arg_path: "https://github.com/roc-lang/path/releases/download/4.0.0/7YfABZPwJAXtLBY2vm8FqMyGAtNxncCJ65HdNKHFGNnE.tar.zst",
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "0.1.0",
	weaver: "https://github.com/lukewilliamboswell/weaver/releases/download/0.10.2/7CdYzjBAJmprmnK45oTpmH6BXt76ZASN2Ck5uZQEoWsK.tar.zst",
}

import cli.Env
import cli.OsStr
import cli.Path
import cli.Stderr
import cli.Stdout
import weaver.Cli
import weaver.Opt
import src/ApiCoverage
import src/CliValues
import src/Files
import src/Script
import src/WeaverCli

## Validate public-API coverage files against `roc docs` output and a target
## inventory (`inventory.txt`, `tests/targets.json`, or `TARGET --list-targets`).
main! = |raw_args| {
	options = match WeaverCli.parse!(cli_parser, raw_args)? {
		Run(parsed) => parsed
		Exit => return Ok({})
	}
	format = match options.format {
		"text" => Text
		"json" => Json
		other => return Script.fail!("invalid --format '${other}' (expected text or json)")
	}
	source_count = (if (options.builtins) 1 else 0)
		+ (
			match options.docs_dir {
				Ok(_) => 1
				Err(NoValue) => 0
			}
		)
		+ (
			match options.entrypoint {
				Ok(_) => 1
				Err(NoValue) => 0
			}
		)
	if source_count != 1 {
		return Script.fail!("specify exactly one of --docs-dir, --builtins, or --entrypoint")
	}

	inventory_text = Path.read_utf8!(options.inventory)?
	inventory = ApiCoverage.parse_inventory(Path.display(options.inventory), inventory_text)?
	coverage_paths = Files.direct_files!(options.coverage_dir)?.keep_if(|path| Path.ext(path).map_ok(Path.display) == Ok("txt"))
	var $coverage_files = []
	for path in coverage_paths {
		$coverage_files = $coverage_files.append({
			label: Path.display(path),
			content: Path.read_utf8!(path)?,
		})
	}

	summary = match options.docs_dir {
		Ok(docs_dir) => audit_docs_dir!(docs_dir, $coverage_files, inventory, options.strip_namespaces, Path.display(options.inventory))?
		Err(NoValue) => Env.with_temp_dir!(
			|temp| {
				roc = Script.roc!()?
				out_dir = Path.join(temp, "docs")
				args = if options.builtins {
					["docs", "--builtins", OsStr.from_str("--output=${Path.display(out_dir)}")]
				} else {
					entry = match options.entrypoint {
						Ok(p) => p
						Err(NoValue) => return Script.fail!("missing --entrypoint path")
					}
					["docs", Path.to_os_str(entry), OsStr.from_str("--output=${Path.display(out_dir)}")]
				}
				_ = roc.capture!(args, Env.cwd!()?, [])?
				audit_docs_dir!(out_dir, $coverage_files, inventory, options.strip_namespaces, Path.display(options.inventory))
			},
		)?
	}

	match format {
		Json => Stdout.line!(ApiCoverage.format_json(summary))?
		Text => {
			if summary.problems.is_empty() {
				Stdout.line!(ApiCoverage.format_text_pass(summary))?
			}
		}
	}
	if !summary.problems.is_empty() {
		Stderr.line!(ApiCoverage.format_problems(summary.problems))?
		return Err(CoverageAuditFailed)
	}
	Ok({})
}

audit_docs_dir! = |docs_dir, coverage_files, inventory, strip_namespaces, inventory_label| {
	entries = Path.list!(docs_dir)?
	var $symbols = []
	for entry in entries {
		if Path.type!(entry)? == IsDir {
			index_path = Path.join(entry, "index.html")
			if Path.is_file!(index_path)? {
				normalized = Str.replace_each(Path.display(entry), "\\", "/")
				module_name = Str.split_on(normalized, "/").last().map_err(|_| InvalidDocsDirectory(Path.display(entry)))?
				html = Path.read_utf8!(index_path)?
				$symbols = $symbols.concat(ApiCoverage.parse_doc_symbols(module_name, html, strip_namespaces))
			}
		}
	}
	match ApiCoverage.audit($symbols, coverage_files, inventory, Path.display(docs_dir), inventory_label) {
		Ok(summary) => Ok(summary)
		Err(NoPublicValueSymbols(dir)) => Script.fail!("no public value entries found under ${dir}")
	}
}

cli_parser = Cli.assert_valid(
	Cli.finish(
		{
			docs_dir: Opt.maybe({ short: "", long: "docs-dir", help: "Directory produced by `roc docs`.", type: "dir", parser: CliValues.path }),
			builtins: Opt.flag({ short: "", long: "builtins", help: "Run `roc docs --builtins` using `roc` on PATH." }),
			entrypoint: Opt.maybe({ short: "", long: "entrypoint", help: "Run `roc docs <file>` for a package entrypoint.", type: "path", parser: CliValues.path }),
			coverage_dir: Opt.single({ short: "", long: "coverage-dir", help: "Directory holding coverage/*.txt files.", type: "dir", parser: CliValues.path, default: NoDefault }),
			inventory: Opt.single({ short: "", long: "inventory", help: "Target inventory file (inventory.txt, tests/targets.json, or --list-targets output).", type: "path", parser: CliValues.path, default: NoDefault }),
			strip_namespaces: Opt.list({ short: "", long: "strip-namespace", help: "Omit `<Namespace>.` prefix for symbols in this doc directory (repeatable, e.g. Num).", type: "name", parser: CliValues.text }),
			format: Opt.single({ short: "", long: "format", help: "Output format: text or json. [default: text]", type: "format", parser: CliValues.text, default: Value("text") }),
		}.Cli,
		{
			name: "audit-coverage",
			version: "development",
			authors: [],
			description: "Validate public-API coverage traceability against roc docs output and a target inventory.",
			text_style: Plain,
		},
	),
)
