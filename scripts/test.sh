#!/usr/bin/env bash
# Run tests/test_*.mojo with `mojo run`; src/ is exposed as the `just_bash` package.
set -uo pipefail
shopt -s nullglob
mkdir -p build
ln -sfn ../src build/just_bash
fail=0
for f in tests/test_*.mojo; do
    echo "== $f"
    mojo run -I build "$f" || fail=1
done
exit $fail
