platform ""
	requires {
		main : U64 -> U64
	}
	exposes []
	packages {}
	provides { "roc_star_count": count_for_host, "roc_star_name": name_for_host, "roc_star_run": run_for_host }
	targets: {
		inputs_dir: "targets/",
		arm64mac: { inputs: ["host.o", app] },
		x64mingw: { inputs: ["host.o", app] },
		x64musl: { inputs: ["host.o", app] },
	}

import Text

# The functions of the platform that the fixture's list of declarations has.
run_for_host : U64 -> U64
run_for_host = |n| Text.step(main(n)) * 11

count_for_host : U64 -> U64
count_for_host = |n| n * 3 + 1

name_for_host : U64 -> U64
name_for_host = |n| Text.step(n) + 5
