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
JSON_OUT=""
SCOPE="files"
DIFF_BASE="HEAD"
IGNORE_FILE="${AUDITLOOP_IGNORE:-.auditloopignore}"
MAX_BYTES="${AUDITLOOP_MAX_BYTES:-200000}"

usage() {
  cat <<USAGE
usage: audit.sh [options] FILE...
       audit.sh [options] --diff[=REF] | --repo
  --dry-run     print the pass-1 prompt and exit without calling the CLI
  -o FILE       write the report to FILE instead of stdout
  --json FILE   also write confirmed findings as JSON (schema auditloop/1)
  --diff[=REF]  audit files changed vs REF (default HEAD), plus untracked files
  --repo        audit every tracked text file in the git repo
  --ignore FILE glob patterns to skip, one per line (default .auditloopignore)
env: CLAUDE_BIN (default: claude), AUDITLOOP_PROMPTS, AUDITLOOP_MAX_BYTES,
     AUDITLOOP_IGNORE
USAGE
}

die() { echo "audit.sh: $*" >&2; exit 2; }

files=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    -o) [ $# -ge 2 ] || die "-o needs a path"; OUT="$2"; shift ;;
    --json) [ $# -ge 2 ] || die "--json needs a path"; JSON_OUT="$2"; shift ;;
    --ignore) [ $# -ge 2 ] || die "--ignore needs a path"; IGNORE_FILE="$2"; shift ;;
    --diff) SCOPE="diff" ;;
    --diff=*) SCOPE="diff"; DIFF_BASE="${1#--diff=}"; [ -n "$DIFF_BASE" ] || die "empty --diff ref" ;;
    --repo) SCOPE="repo" ;;
    -h|--help) usage; exit 0 ;;
    --) shift; files+=("$@"); break ;;
    -*) die "unknown option: $1" ;;
    *) files+=("$1") ;;
  esac
  shift
done
n_args=${#files[@]}

# Scope selection: explicit files, git diff, or the whole repo.
if [ "$SCOPE" != "files" ]; then
  [ ${#files[@]} -eq 0 ] || die "--$SCOPE does not take FILE arguments"
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "--$SCOPE needs a git work tree"
  if [ "$SCOPE" = "diff" ]; then
    git rev-parse --verify --quiet "$DIFF_BASE^{commit}" >/dev/null || die "unknown ref: $DIFF_BASE"
    list=$( { git diff --name-only --relative --diff-filter=d "$DIFF_BASE" --;
              git ls-files --others --exclude-standard; } | sort -u)
  else
    list=$(git ls-files)
  fi
  while IFS= read -r f; do
    [ -n "$f" ] && [ -f "$f" ] || continue
    [ -s "$f" ] && ! grep -Iq . "$f" && continue   # skip binary files
    files+=("$f")
  done <<< "$list"
fi

# Ignore list: shell glob patterns, '#' comments, blank lines skipped.
# A pattern matches the whole path or any leading directory ("build/" or "build").
if [ -f "$IGNORE_FILE" ] && [ ${#files[@]} -gt 0 ]; then
  pats=()
  while IFS= read -r pat || [ -n "$pat" ]; do
    pat="${pat%$'\r'}"
    case "$pat" in ''|'#'*) continue ;; esac
    pats+=("${pat%/}")
  done < "$IGNORE_FILE"
  kept=()
  for f in "${files[@]}"; do
    skip=0
    for pat in ${pats[@]+"${pats[@]}"}; do
      # shellcheck disable=SC2254
      case "$f" in $pat|$pat/*) skip=1; break ;; esac
    done
    if [ "$skip" -eq 1 ]; then echo "ignored: $f" >&2; else kept+=("$f"); fi
  done
  files=(${kept[@]+"${kept[@]}"})
fi

if [ ${#files[@]} -eq 0 ]; then
  [ "$SCOPE" = "files" ] && [ "$n_args" -eq 0 ] && { usage >&2; exit 2; }
  echo "audit.sh: no files in scope" >&2
fi
for f in ${files[@]+"${files[@]}"}; do [ -f "$f" ] || die "not a file: $f"; done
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

# JSON string escaping in pure bash.
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\t'/\\t}"; s="${s//$'\r'/\\r}"; s="${s//$'\n'/\\n}"
  printf '"%s"' "$s"
}

write_json() {
  [ -n "$JSON_OUT" ] || return 0
  local first=1 f l sev t r
  {
    printf '{"schema":"auditloop/1","scope":%s,"files":%s,"candidates":%s,"findings":[' \
      "$(json_str "$SCOPE")" "${#files[@]}" "$1"
    if [ -s "$2" ]; then
      while IFS='|' read -r f l sev t r; do
        [ $first -eq 1 ] || printf ','
        first=0
        printf '\n  {"file":%s,"line":%s,"severity":%s,"title":%s,"reason":%s}' \
          "$(json_str "$f")" "$l" "$(json_str "$sev")" "$(json_str "$t")" "$(json_str "$r")"
      done < "$2"
    fi
    printf '\n]}\n'
  } > "$JSON_OUT"
  echo "json written to $JSON_OUT" >&2
}

emit_report() {
  if [ -n "$OUT" ]; then
    printf '%s\n' "$1" > "$OUT"
    echo "report written to $OUT" >&2
  else
    printf '%s\n' "$1"
  fi
}

if [ ${#files[@]} -eq 0 ]; then
  [ "$DRY_RUN" -eq 1 ] && { echo "# dry run: no files in scope"; exit 0; }
  write_json 0 /dev/null
  emit_report "$(printf '# Audit report\n\nNo files in scope.\n')"
  exit 0
fi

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
  reason=$(grep -E '^REASON: ' "$tmp/verify.$i" | head -n1 | cut -c9- | tr '|' '/' || true)
  severity=$(grep -Eio '^SEVERITY: *(critical|high|medium|low)' "$tmp/verify.$i" | head -n1 \
    | sed 's/^[^:]*: *//' | tr 'A-Z' 'a-z' || true)
  severity="${severity:-unknown}"
  echo "pass 2: [$i] $cfile:$cline ${verdict:-UNPARSEABLE}${verdict:+ ($severity)}" >&2
  if [ "$verdict" = "CONFIRMED" ]; then
    printf '%s|%s|%s|%s|%s\n' "$cfile" "$cline" "$severity" "$ctitle" "$reason" >> "$tmp/confirmed"
  fi
done < "$tmp/candidates"
n_conf=$(wc -l < "$tmp/confirmed" | tr -d ' ')
echo "pass 2: $n_conf confirmed" >&2

write_json "$n_cand" "$tmp/confirmed"

# Pass 3: report.
if [ "$n_conf" -eq 0 ]; then
  report=$(printf '# Audit report\n\nNo confirmed findings (%s candidate(s) checked).\n' "$n_cand")
else
  report=$({
    cat "$PROMPTS/report.md"
    printf '\nCandidates checked: %s\nConfirmed findings (file|line|severity|title|reason):\n' "$n_cand"
    cat "$tmp/confirmed"
  } | ask) || die "pass 3 failed"
fi

emit_report "$report"
