## Give the solver's proofs to a second checker. `LratCheck` accepts a proof
## before `Solve` calls a claim certified. cake_lpr is an independent checker
## whose correctness is proved down to its machine code. Both must accept the
## proof of each claim here, and both must reject the damaged copies.
##
##     blueprint run second-checker
##
## The two files of cake_lpr come from one commit, are held to the digests
## below, and are built with zig. That works on x86-64 Linux, which CI uses.
## Elsewhere, `--checker FILE` runs one that is built already.
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	sat: "https://github.com/lukewilliamboswell/rocsat/releases/download/0.1.1-rc1/CMECwp8eauZ556wQ2X8kWwtrec1PzrFfQXrvYhYuvzkX.tar.zst",
	solver: "../../../platform/solver.roc",
}

import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import sat.Rocsat
import solver.Engine
import solver.Term

# The tag cake_lpr/v1.0.0. A new version needs both digests.
commit = "033aad53d1733bd4b8ca41cf6f1b5fb5d84f8de2"

sources = [
	("basis_ffi.c", "bd498883fdc0577d734a771fe8197c5ff571f2abdd769b8dc95d46818db5cbbc"),
	("cake_lpr.S", "d20ceae0d8fe973a03a1ba8db623b2594161721ab9091305ae60cd581dcc78f7"),
]

accepted = "s VERIFIED UNSAT"

main! = |raw_args| {
	args = raw_args.map(OsStr.display)
	Env.with_temp_dir!(
		|work| {
			checker = match args {
				["--checker", path] => Path.utf8(path)
				[] => build!(work)?
				_ => return Err(Usage("second_checker.roc [--checker FILE]"))
			}
			for claim in claims {
				check_claim!(checker, work, claim)?
			}
			Stdout.line!("Both checkers accepted ${claims.len().to_str()} proofs and rejected the damaged copies.")
		},
	)
}

build! = |work| {
	for (name, digest) in sources {
		file = Path.join(work, name)
		url = "https://github.com/tanyongkiam/cake_lpr/raw/${commit}/${name}"
		_ = run!("curl", ["--fail", "--silent", "--show-error", "--location", "--retry", "3", "--max-time", "120", "--output", Path.to_os_str(file), OsStr.from_str(url)])?
		found = Crypto.SHA256.hash(Path.read_bytes!(file)?).to_hex()
		if found != digest {
			return Err(WrongDigest({ name, expected: digest, found }))
		}
	}
	program = Path.join(work, "cake_lpr")
	files = sources.map(|(name, _)| Path.to_os_str(Path.join(work, name)))
	_ = run!("zig", ["cc", "-O2", "-DCML_HEAP_SIZE=1024", "-DCML_STACK_SIZE=1024"].concat(files).concat(["-o", Path.to_os_str(program)]))?
	Ok(program)
}

run! = |program, args| {
	output = Cmd.new(program).args(args).run!()?
	if output.status == Exited(0) {
		Ok(output)
	} else {
		Err(CommandFailed({ program, said: Str.from_utf8_lossy(output.stderr_bytes) }))
	}
}

Claim : { name : Str, decls : List(Engine.Decl), term : Term }

number : U8, U64, U64 -> Engine.Decl
number = |width, lo, hi| { sort: Number(width), lo, hi }

# Between them these need wide additions, borrows, a multiplier, a divider,
# shifts and signed numbers. The proofs run from a few steps to thousands.
claims : List(Claim)
claims = {
	pair = |width| [number(width, 0, Term.mask(width)), number(width, 0, Term.mask(width))]
	x = |width| Var(0, width)
	y = |width| Var(1, width)
	middle = |width| Arith(Plus, x(width), Arith(Div, Arith(Minus, y(width), x(width)), Const(2, width)))
	between = |width| Implies(Compare(Lte, x(width), y(width)), All([Compare(Lte, x(width), middle(width)), Compare(Lte, middle(width), y(width))]))
	[
		{ name: "midpoint-32", decls: pair(32), term: between(32) },
		{ name: "midpoint-64", decls: pair(64), term: between(64) },
		{ name: "add-then-subtract-64", decls: pair(64), term: Compare(Eq, Arith(MinusWrap, Arith(PlusWrap, x(64), y(64)), y(64)), x(64)) },
		{ name: "product-commutes-6", decls: pair(6), term: Compare(Eq, Arith(TimesWrap, x(6), y(6)), Arith(TimesWrap, y(6), x(6))) },
		{
			name: "division-6",
			decls: [number(6, 0, 63), number(6, 1, 63)],
			term: Compare(Lt, Arith(Rem, x(6), y(6)), y(6)),
		},
		{
			name: "signed-shift-16",
			decls: pair(16),
			term: Implies(SignedCompare(Lt, x(16), Const(0, 16)), SignedCompare(Lt, Shift(RightSigned, x(16), 3), Const(0, 16))),
		},
	]
}

check_claim! = |checker, work, { name, decls, term }| {
	compiled = Engine.compile(decls, term)?
	formula = Engine.clauses(compiled, Failing)
	proof = prove(formula)?
	other = [1, 2, 0, 1, -2, 0, -1, 2, 0, -1, -2, 0]
	both! = |label, clauses, steps| judge!(checker, work, "${name}, ${label}", clauses, steps)

	whole = both!("the proof itself", formula, proof)?
	if !whole.ours or !whole.theirs {
		return Err(ProofRejected({ claim: name, whole }))
	}

	# None of these is a proof: the end is missing, all of it is missing, it
	# belongs to another formula, or the formula has a solution. A missing last
	# byte is not among them, because cake_lpr accepts a proof that ends right
	# after its last hint. `LratCheck` does not.
	damaged = [
		("half of it", formula, proof.take_first(proof.len() // 2)),
		("the proof of another formula", formula, prove(other)?),
		("no steps", formula, []),
		("the claim instead of its negation", Engine.clauses(compiled, Holding), proof),
	]
	for (label, clauses, steps) in damaged {
		verdict = both!(label, clauses, steps)?
		if verdict.ours or verdict.theirs {
			return Err(DamagedProofAccepted({ claim: name, label, verdict }))
		}
	}

	# One changed byte may leave a valid proof, and `LratCheck` may be the
	# stricter of the two. It must never accept what the other rejects.
	var $both_reject = 0.U64
	var $ours_rejects = 0.U64
	var $both_accept = 0.U64
	for (at, change) in changes(proof.len()) {
		steps = proof.set(at, (proof.get(at) ?? 0).bitwise_xor(change)) ?? proof
		verdict = both!("byte ${at.to_str()} changed", formula, steps)?
		match (verdict.ours, verdict.theirs) {
			(Bool.True, Bool.False) => return Err(OnlyLratCheckAccepts({ claim: name, at, change }))
			(Bool.True, Bool.True) => {
				$both_accept = $both_accept + 1
			}
			(Bool.False, Bool.True) => {
				$ours_rejects = $ours_rejects + 1
			}
			(Bool.False, Bool.False) => {
				$both_reject = $both_reject + 1
			}
		}
	}
	if $both_reject == 0 {
		return Err(NoChangeRejected(name))
	}
	Stdout.line!("${name}: ${proof.len().to_str()} bytes of proof. Of ${changed_bytes.to_str()} copies with one byte changed, both rejected ${$both_reject.to_str()}, only LratCheck rejected ${$ours_rejects.to_str()} and both accepted ${$both_accept.to_str()}.")
}

prove : List(I32) -> Try(List(U8), _)
prove = |formula| {
	loaded = Rocsat.add_clauses_flat(Rocsat.new_with_lrat_proof({}), formula)?
	(solved, outcome, _) = Rocsat.solve_with(loaded, { assumptions: [], preferred: [], max_conflicts: 1_000_000 })?
	match outcome {
		Unsat => Rocsat.lrat_proof_bytes(solved)
		_ => Err(NotProved)
	}
}

changed_bytes : U64
changed_bytes = 24

# The same places and bits on every run.
changes : U64 -> List((U64, U8))
changes = |length| {
	var $state = 0x2545F4914F6CDD1D
	var $out = []
	while $out.len() < changed_bytes {
		$state = $state.bitwise_xor($state.shl_wrap(13))
		$state = $state.bitwise_xor($state.shr_wrap(7))
		$state = $state.bitwise_xor($state.shl_wrap(17))
		$out = $out.append(($state % length, (1.U8).shl_wrap(($state.shr_wrap(32) % 8).to_u8_wrap())))
	}
	$out
}

judge! = |checker, work, label, formula, proof| {
	ours = Engine.verify_lrat(formula, proof).is_ok()
	formula_file = Path.join(work, "formula.cnf")
	proof_file = Path.join(work, "proof.lrat")
	Path.write_utf8!(formula_file, dimacs(formula))?
	Path.write_bytes!(proof_file, proof)?
	output = Cmd.new(Path.to_os_str(checker)).args([Path.to_os_str(formula_file), Path.to_os_str(proof_file)]).run!()?
	printed = Str.trim(Str.from_utf8_lossy(output.stdout_bytes))
	said = Str.trim(Str.from_utf8_lossy(output.stderr_bytes))
	# A checker that did not run to its end has not rejected anything.
	if printed == accepted and said.is_empty() and output.status == Exited(0) {
		Ok({ ours, theirs: Bool.True })
	} else if printed.is_empty() and said.starts_with("c ") {
		Ok({ ours, theirs: Bool.False })
	} else {
		Err(CheckerFailed({ label, printed, said, status: Str.inspect(output.status) }))
	}
}

dimacs : List(I32) -> Str
dimacs = |formula| {
	variables = formula.fold(0.I32, |most, literal| I32.max(most, literal.abs()))
	count = formula.keep_if(|literal| literal == 0).len()
	var $text = List.with_capacity(formula.len() * 6).concat("p cnf ${variables.to_str()} ${count.to_str()}\n".to_utf8())
	for literal in formula {
		$text = $text.concat(literal.to_str().to_utf8()).append(
			if literal == 0 {
				'\n'
			} else {
				' '
			},
		)
	}
	Str.from_utf8_lossy($text)
}
