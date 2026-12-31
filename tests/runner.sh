#!/usr/bin/env bash
# Checks that run.sh notices when a run fails. It uses a stand-in for the game, so it takes no time.
#   bash tests/runner.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
TMPDIR="$(mktemp -d)"
export TMPDIR
trap 'rm -rf "$TMPDIR"' EXIT
cat > "$TMPDIR/game" <<'GAME'
#!/usr/bin/env bash
data="$(sed -n 's/^write-data=//p' "$2")/script-output"
mkdir -p "$data"
[ -z "$LINES_OUT" ] || printf "$LINES_OUT" > "$data/otto-test.txt"
exit "$STATUS"
GAME
chmod +x "$TMPDIR/game"
ok=0
try() { # what, expected exit code, exit code of the game, results
  local got=0
  STATUS=$3 LINES_OUT=$4 bash "$here/run.sh" "$TMPDIR/game" > /dev/null 2>&1 || got=$?
  if [ "$got" = "$2" ]; then echo "PASS $1"; else echo "FAIL $1 (exit code $got, want $2)"; ok=1; fi
}
try "a good run" 0 0 'PASS a\nRESULT PASS\n'
try "a failed test" 1 0 'FAIL a\nRESULT FAIL\n'
try "an error in the game after the tests" 1 1 'PASS a\nRESULT PASS\n'
try "something fails after the result" 1 0 'RESULT PASS\nFAIL a\n'
try "no results" 1 0 ''
exit $ok
