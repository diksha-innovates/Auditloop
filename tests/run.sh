#!/usr/bin/env bash
# Tests for audit.sh using a stub CLI. No network, no real model.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CLAUDE_BIN="$ROOT/tests/stub-claude"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
export STUB_LOG="$W/log"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# Fixture: fake AWS key assembled at runtime so the repo holds no full token.
key="AK""IA""$(printf 'EXAMPLE%s' 'KEY0TEST1')"
cat > "$W/app.py" <<PY
import os
AWS_KEY = "$key"
def run(x):
    return eval("1 + 1")
PY
printf 'print("hello")\n' > "$W/clean.py"
cd "$W"

: > log; out=$("$ROOT/audit.sh" app.py 2>err); rc=$?
check "full run exits 0" '[ $rc -eq 0 ]'
check "pass order find, verify x2, report" '[ "$(tr "\n" " " < log)" = "find verify verify report " ]'
check "pass 1 keeps 3 well-formed candidate lines" 'grep -q "pass 1: 3 candidate" err'
check "unknown file candidate skipped" 'grep -q "skipped, unknown file" err'
check "confirmed key in report" 'grep -q "app.py|2|hard-coded AWS key" <<< "$out"'
check "rejected eval not in report" '! grep -q "eval" <<< "$out"'
check "pass 1 reasoning not shown to verifier" '! grep -q LEAKED <<< "$out"'
check "1 confirmed reported" 'grep -q "pass 2: 1 confirmed" err'

: > log; out=$("$ROOT/audit.sh" clean.py 2>err); rc=$?
check "clean file: no findings report" 'grep -q "No confirmed findings" <<< "$out"'
check "clean file: report pass skipped" '[ "$(tr "\n" " " < log)" = "find " ]'

: > log; out=$("$ROOT/audit.sh" --dry-run app.py 2>&1); rc=$?
check "dry run exits 0" '[ $rc -eq 0 ]'
check "dry run makes no CLI calls" '[ ! -s log ]'
check "dry run shows prompt and file" 'grep -q "PASS: find" <<< "$out" && grep -q "=== FILE: app.py" <<< "$out"'

"$ROOT/audit.sh" -o r.md app.py 2>/dev/null
check "-o writes report file" 'grep -q "# Audit report" r.md'

STUB_FAIL=verify "$ROOT/audit.sh" app.py >/dev/null 2>err; rc=$?
check "verify CLI error drops candidates" '[ $rc -eq 0 ] && grep -q "CLI error, dropped" err'

STUB_FAIL=find "$ROOT/audit.sh" app.py >/dev/null 2>&1; rc=$?
check "pass 1 failure exits 2" '[ $rc -eq 2 ]'

"$ROOT/audit.sh" missing.py >/dev/null 2>&1; rc=$?
check "missing file exits 2" '[ $rc -eq 2 ]'
"$ROOT/audit.sh" >/dev/null 2>&1; rc=$?
check "no args exits 2" '[ $rc -eq 2 ]'
AUDITLOOP_MAX_BYTES=10 "$ROOT/audit.sh" app.py >/dev/null 2>&1; rc=$?
check "oversize input refused" '[ $rc -eq 2 ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
