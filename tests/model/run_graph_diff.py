"""Compare Model's temporal verdicts with direct path search on 4096 graphs.

Each graph has three states, two event labels and initial state zero.
The low three bits encode failed eventually, leads_to and always_reachable
obligations. Bits 3 and 4 distinguish an unreachable leads_to trigger from
an initial halt. For the first two rules, avoiding state two leaves at most two states.
A simple stem followed by a closed walk that visits both states and takes
all cycle edges needed for fairness fits within six steps.
"""
from pathlib import Path
import os
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def run(path):
    subprocess.run([os.environ.get("ROC", "roc"), "test", str(path / "main.roc")],
                   cwd=ROOT, check=True)


def solve(graph):
    """Each of six edges leads to 0, 1, 2 or is absent (3)."""
    def dest(s, e):
        return graph // 4**(2*s + e) % 4

    def enabled(s):
        return [e for e in range(2) if dest(s, e) != 3]

    def reach(s):
        seen = {s}
        for _ in range(2):
            seen |= {dest(t, e) for t in seen for e in enabled(t)}
        return seen

    def bad(s, history=(), events=()):
        # Seek a halt or a fair lasso avoiding 2. Only states 0 and 1 can occur.
        if s == 2:
            return False
        if not enabled(s):
            return True
        for i, earlier in enumerate(history):
            if s == earlier:
                wf = all(0 in enabled(t) for t in history[i:])
                sf = any(1 in enabled(t) for t in history[i:])
                if (not wf or 0 in events[i:]) and (not sf or 1 in events[i:]):
                    return True
        return len(history) < 6 and any(
            bad(dest(s, e), history + (s,), events + (e,)) for e in enabled(s)
        )

    reachable = reach(0)
    idle = 16 if not enabled(0) else 8 if 1 not in reachable else 0
    return (int(bad(0)) + 2*int(1 in reachable and bad(1))
            + 4*int(any(2 not in reach(s) for s in reachable)) + idle)


def differential(path):
    expected = [solve(i) for i in range(4096)]
    (path / "main.roc").write_text('package [Differential] { star: platform "../../platform/main.roc" }\n')
    p = path / "Differential.roc"
    p.write_text('''import star.Model
Differential := [].{}

dest : U64, U64, U64 -> U64
dest = |g,s,e| g.shr_wrap((4*s + 2*e).to_u8_wrap()) % 4

Outcome : [Passed, Failed, NoStep, NeverTriggered]

one : U64, Model.Rule(U64,U64,Bool), Bool -> Outcome
one = |g,rule,recovery| {
    machine : Model.Machine(U64,U64)
    machine = {
        init: 0,
        enabled: |s| [0,1].keep_if(|e| dest(g,s,e) != 3),
        step: |s,e| dest(g,s,e),
        rules: [rule,Model.weakly_fair("w",|e|e==0),Model.strongly_fair("s",|e|e==1)],
    }
    match Model.check(machine,{depth: 5}).verdict {
        Holds(Exhausted) => Passed
        Unfulfilled(_) if !recovery => Failed
        Stranded(_) if recovery => Failed
        Vacuous({reason: NoStep}) => NoStep
        Vacuous({reason: NeverTriggered(["l"])}) => NeverTriggered
        other => crash "unexpected verdict ${Str.inspect(other)} on graph ${g.to_str()}"
    }
}

compare : U64,List(U64) -> Bool
compare = |offset, want| {
    var $g = offset
    for x in want {
        eventually = if x%2==1 Failed else Passed
        leads = if x>=16 NoStep else if x>=8 NeverTriggered else if x%4>=2 Failed else Passed
        reachable = if x%8>=4 Failed else Passed
        if one($g, Model.eventually("e",|s|s==2), Bool.False) != eventually { crash "eventually mismatch on graph ${$g.to_str()}" }
        if one($g, Model.leads_to("l",|s|s==1,|s|s==2), Bool.False) != leads { crash "leads_to mismatch on graph ${$g.to_str()}" }
        if one($g, Model.always_reachable("a",|s|s==2), Bool.True) != reachable { crash "always_reachable mismatch on graph ${$g.to_str()}" }
        $g = $g+1
    }
    Bool.True
}
''' + '\n'.join(f'expect compare({i}, {expected[i:i+64]})' for i in range(0,4096,64)))
    run(path)
    print(f"Matched three temporal verdicts on each of {len(expected)} graphs.")


if __name__ == "__main__":
    scratch = ROOT / ".tmp"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch) as directory:
        path = Path(directory)
        differential(path)
