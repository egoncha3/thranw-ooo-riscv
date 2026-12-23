#!/usr/bin/env bash
# Run some tests and print only what matters: failures, the first differing
# commit, the state of a hung out-of-order core, the totals.
#
#   scripts/t.sh "directed or random_order"          in-order core, tests/core
#   CORE=ooo scripts/t.sh "wrong_path"               out-of-order core
#   T=tests CORE=ooo scripts/t.sh ""                 everything
#   CORE=ooo BP_CHECK=1 N_RANDOM=200 scripts/t.sh "test_random["
# Full output: build/last.log. JOBS=N: parallel tests (default: all CPUs).
cd "$(dirname "$0")/.." || exit 1
mkdir -p build
k="${1:-}"; shift
python3 -m pytest -q -n "${JOBS:-$(nproc)}" "${T:-tests/core}" -k "$k" "$@" > build/last.log 2>&1
code=$?
grep -E "^ *(head|core|lsu|d\\$|if): |^ *iq[0-9]+: |^E  |^FAILED|passed|failed in|no tests ran" build/last.log |
  grep -vE "INFO|IssResult|cocotb tests failed" | cut -c1-300 | awk '!x[$0]++' | head -70
exit $code
