app [main] { pf: platform "platform/main.roc" }

import Text

## `count_for_host` is on the line of the platform's function of that name,
## and so is `Text.step`.
#
#
#
#
#
#
#
#
#
#
#
#
#
#
count_for_host : U64 -> U64
count_for_host = |n| Text.step(n) * 7

main : U64 -> U64
main = |n| count_for_host(n + 1)
