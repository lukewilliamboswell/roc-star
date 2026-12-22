app [target] { star: platform "../../platform/main.roc" }

# A target without a name. The program must end at its start.

import star.Fuzz
import star.Star

keeps = |name| Fuzz.from_bytes({ name, examples: [], test: |_| 0 })

target = Star.suite([keeps("one"), keeps("")])
