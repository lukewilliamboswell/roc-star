app [target] { star: platform "../../platform/main.roc" }

# A goal that is declared twice. The program must end at its start.

import star.Fuzz

keeps = |name| Fuzz.from_bytes({ name, examples: [], test: |_| 0 })

target = keeps("goals").with_goals(["reached", "reached"])
