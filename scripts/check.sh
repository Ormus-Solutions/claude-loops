#!/usr/bin/env bash
# The gate: shellcheck on every script, then the tests. Usage: bash scripts/check.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

fail=0
files=(lib/common.sh bin/loops install.sh scripts/check.sh tests/run.sh tests/fake-claude examples/*/run.sh)

if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck -x "${files[@]}"; then
        echo "shellcheck: ${#files[@]} files, 0 findings"
    else
        echo "shellcheck: findings above"
        fail=1
    fi
else
    echo "shellcheck: not installed (the gate needs it)"
    fail=1
fi

for f in "${files[@]}"; do
    bash -n "$f" || fail=1
done

bash tests/run.sh || fail=1

if [[ "$fail" -eq 0 ]]; then echo "check: OK"; else echo "check: FAILED"; fi
exit "$fail"
