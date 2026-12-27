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
check "confirmed key in report" 'grep -q "app.py|2|high|hard-coded AWS key" <<< "$out"'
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

# Severity and JSON output.
: > log; "$ROOT/audit.sh" --json f.json app.py >/dev/null 2>err; rc=$?
check "--json exits 0" '[ $rc -eq 0 ]'
check "json has schema and counts" 'grep -q "\"schema\":\"auditloop/1\",\"scope\":\"files\",\"files\":1,\"candidates\":3" f.json'
check "json finding has normalized severity" 'grep -q "\"file\":\"app.py\",\"line\":2,\"severity\":\"high\"" f.json'
check "json escapes quotes in reason" 'grep -qF "\"reason\":\"literal \\\"key\\\" in source\"" f.json'
check "json has one finding" '[ "$(grep -c "\"severity\"" f.json)" -eq 1 ]'
check "severity shown in progress" 'grep -q "CONFIRMED (high)" err'
if command -v python3 >/dev/null 2>&1; then
  check "json parses" 'python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d[\"findings\"][0][\"line\"]==2" f.json'
fi
"$ROOT/audit.sh" --json c.json clean.py >/dev/null 2>&1
check "json with no findings is empty list" 'grep -q "\"findings\":\[" c.json && ! grep -q severity c.json'

# Ignore list.
mkdir -p vendor/lib; cp app.py vendor/lib/x.py; cp app.py gen_a.py
printf '# comment\n\nvendor/\ngen_*.py\n' > .auditloopignore
: > log; out=$("$ROOT/audit.sh" --dry-run app.py vendor/lib/x.py gen_a.py 2>err)
check "ignored dir and glob reported" 'grep -q "ignored: vendor/lib/x.py" err && grep -q "ignored: gen_a.py" err'
check "ignored files not in prompt" '! grep -q "FILE: vendor" <<< "$out" && grep -q "FILE: app.py" <<< "$out"'
printf 'app.py\n' > alt.ignore
out=$("$ROOT/audit.sh" --ignore alt.ignore --dry-run app.py gen_a.py 2>/dev/null)
check "--ignore overrides default file" '! grep -q "FILE: app.py" <<< "$out" && grep -q "FILE: gen_a.py" <<< "$out"'
: > log; out=$("$ROOT/audit.sh" --ignore alt.ignore app.py 2>/dev/null); rc=$?
check "all files ignored: no CLI calls" '[ $rc -eq 0 ] && [ ! -s log ] && grep -q "No files in scope" <<< "$out"'
rm -rf vendor gen_a.py .auditloopignore alt.ignore

# Scope selection with a throwaway git repo.
"$ROOT/audit.sh" --repo >/dev/null 2>&1; rc=$?
check "--repo outside git exits 2" '[ $rc -eq 2 ]'
mkdir g && cd g
git init -q . && git config user.email t@example.com && git config user.name t
cp ../clean.py old.py; printf '\0\1\2' > blob.bin
git add . && git commit -qm init
cp ../app.py new.py; echo 'x = 1' >> old.py
out=$("$ROOT/audit.sh" --diff --dry-run 2>/dev/null)
check "--diff includes modified and untracked" 'grep -q "FILE: old.py" <<< "$out" && grep -q "FILE: new.py" <<< "$out"'
git add . && git commit -qm two
out=$("$ROOT/audit.sh" --diff --dry-run 2>/dev/null)
check "--diff with clean tree has no files" 'grep -q "no files in scope" <<< "$out"'
out=$("$ROOT/audit.sh" --diff=HEAD~1 --dry-run 2>/dev/null)
check "--diff=REF compares to that ref" 'grep -q "FILE: new.py" <<< "$out"'
out=$("$ROOT/audit.sh" --repo --dry-run 2>/dev/null)
check "--repo lists tracked text files, skips binary" 'grep -q "FILE: old.py" <<< "$out" && ! grep -q "FILE: blob.bin" <<< "$out"'
git rm -q old.py
out=$("$ROOT/audit.sh" --diff --dry-run 2>/dev/null)
check "--diff skips deleted files" '! grep -q "FILE: old.py" <<< "$out"'
"$ROOT/audit.sh" --diff=nosuchref >/dev/null 2>&1; rc=$?
check "--diff unknown ref exits 2" '[ $rc -eq 2 ]'
"$ROOT/audit.sh" --repo new.py >/dev/null 2>&1; rc=$?
check "--repo with FILE args exits 2" '[ $rc -eq 2 ]'
: > ../log; "$ROOT/audit.sh" --repo --json ../g.json >/dev/null 2>&1; rc=$?
check "--repo full run with json" '[ $rc -eq 0 ] && grep -q "\"scope\":\"repo\"" ../g.json && grep -q "new.py" ../g.json'
cd ..

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
