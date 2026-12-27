#!/usr/bin/env bash
# audit.sh - three-pass code audit using `claude -p`.
#   pass 1 (find):   list candidate issues
#   pass 2 (verify): re-check each candidate in a fresh invocation
#   pass 3 (report): write a markdown report from confirmed findings
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROMPTS="${AUDITLOOP_PROMPTS:-$HERE/prompts}"
CLAUDE_BIN="${CLAUDE_BIN:-claude}"
DRY_RUN=0
OUT=""
MAX_BYTES="${AUDITLOOP_MAX_BYTES:-200000}"

usage() {
  cat <<USAGE
usage: audit.sh [--dry-run] [-o report.md] FILE...
  --dry-run   print the pass-1 prompt and exit without calling the CLI
  -o FILE     write the report to FILE instead of stdout
env: CLAUDE_BIN (default: claude), AUDITLOOP_PROMPTS, AUDITLOOP_MAX_BYTES
USAGE
}

die() { echo "audit.sh: $*" >&2; exit 2; }

files=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -o) [ $# -ge 2 ] || die "-o needs a path"; OUT="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; files+=("$@"); break ;;
    -*) die "unknown option: $1" ;;
    *) files+=("$1") ;;
  esac
  shift
done
[ ${#files[@]} -gt 0 ] || { usage >&2; exit 2; }
for f in "${files[@]}"; do [ -f "$f" ] || die "not a file: $f"; done
for p in find verify report; do
  [ -f "$PROMPTS/$p.md" ] || die "missing prompt: $PROMPTS/$p.md"
done

# Emit each file wrapped in markers, with line numbers.
bundle() {
  local f
  for f in "$@"; do
    printf '=== FILE: %s ===\n' "$f"
    awk '{ printf "%5d  %s\n", NR, $0 }' "$f"
    printf '=== END FILE ===\n\n'
  done
}

# Send a prompt on stdin to a fresh CLI invocation.
ask() { "$CLAUDE_BIN" -p; }

find_prompt() {
  cat "$PROMPTS/find.md"
  printf '\n'
  bundle "${files[@]}"
}

size=$(find_prompt | wc -c | tr -d ' ')
[ "$size" -le "$MAX_BYTES" ] || die "input is $size bytes, over AUDITLOOP_MAX_BYTES=$MAX_BYTES"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "# dry run: pass 1 prompt ($size bytes), CLI: $CLAUDE_BIN"
  find_prompt
  echo "# dry run: pass 2 would run once per candidate, pass 3 once"
  exit 0
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Pass 1: find. Keep only well-formed candidate lines.
find_prompt | ask > "$tmp/find.out" || die "pass 1 failed"
grep -E '^CANDIDATE\|[^|]+\|[0-9]+\|.+' "$tmp/find.out" > "$tmp/candidates" || true
n_cand=$(wc -l < "$tmp/candidates" | tr -d ' ')
echo "pass 1: $n_cand candidate(s)" >&2

# Pass 2: verify each candidate alone. Only file, line and title are passed on;
# pass 1's reasoning is never shown to the verifier.
: > "$tmp/confirmed"
i=0
while IFS='|' read -r _ cfile cline ctitle; do
  i=$((i + 1))
  known=0
  for f in "${files[@]}"; do [ "$f" = "$cfile" ] && known=1; done
  if [ "$known" -eq 0 ]; then
    echo "pass 2: [$i] skipped, unknown file: $cfile" >&2
    continue
  fi
  {
    cat "$PROMPTS/verify.md"
    printf '\nClaim: %s:%s: %s\n\n' "$cfile" "$cline" "$ctitle"
    bundle "$cfile"
  } | ask > "$tmp/verify.$i" || { echo "pass 2: [$i] CLI error, dropped" >&2; continue; }
  verdict=$(grep -Eo '^VERDICT: (CONFIRMED|REJECTED)' "$tmp/verify.$i" | head -n1 | cut -d' ' -f2 || true)
  reason=$(grep -E '^REASON: ' "$tmp/verify.$i" | head -n1 | cut -c9- || true)
  echo "pass 2: [$i] $cfile:$cline ${verdict:-UNPARSEABLE}" >&2
  if [ "$verdict" = "CONFIRMED" ]; then
    printf '%s|%s|%s|%s\n' "$cfile" "$cline" "$ctitle" "$reason" >> "$tmp/confirmed"
  fi
done < "$tmp/candidates"
n_conf=$(wc -l < "$tmp/confirmed" | tr -d ' ')
echo "pass 2: $n_conf confirmed" >&2

# Pass 3: report.
if [ "$n_conf" -eq 0 ]; then
  report=$(printf '# Audit report\n\nNo confirmed findings (%s candidate(s) checked).\n' "$n_cand")
else
  report=$({
    cat "$PROMPTS/report.md"
    printf '\nCandidates checked: %s\nConfirmed findings (file|line|title|reason):\n' "$n_cand"
    cat "$tmp/confirmed"
  } | ask) || die "pass 3 failed"
fi

if [ -n "$OUT" ]; then
  printf '%s\n' "$report" > "$OUT"
  echo "report written to $OUT" >&2
else
  printf '%s\n' "$report"
fi
