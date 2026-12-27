# Auditloop

Status: slice A — three-pass audit script, prompt files, dry-run mode, stub-based tests.

## Problem it solves

A single model pass over code tends to report plausible-sounding issues that
are not real. Auditloop separates finding from checking: every candidate is
re-examined by a fresh CLI invocation that never sees the first pass's
reasoning, and only confirmed findings reach the report.

## How it works

`audit.sh` drives the `claude -p` CLI in three passes:

1. **Find** — `prompts/find.md` plus the line-numbered files. The output is
   filtered to lines of the form `CANDIDATE|file|line|title`; anything else
   (including the model's reasoning) is discarded.
2. **Verify** — one fresh invocation per candidate with `prompts/verify.md`,
   the claim (file, line, title only) and that one file. The answer must start
   a line with `VERDICT: CONFIRMED` or `VERDICT: REJECTED`. Candidates naming a
   file that was not given, CLI errors and unparseable answers are dropped.
3. **Report** — `prompts/report.md` plus the confirmed list produces a
   markdown report. With nothing confirmed, the script writes a short
   "no confirmed findings" report itself and skips this call.

Progress goes to stderr; the report goes to stdout or `-o FILE`.

## Build and run

Bash only, no dependencies beyond the CLI itself.

```sh
./audit.sh src/app.py src/util.py            # report on stdout
./audit.sh -o report.md src/*.py             # report to a file
./audit.sh --dry-run src/app.py              # print the pass-1 prompt, no CLI calls
CLAUDE_BIN=/path/to/other-cli ./audit.sh f   # override the CLI binary
```

Other settings: `AUDITLOOP_PROMPTS` (prompt directory) and
`AUDITLOOP_MAX_BYTES` (pass-1 prompt size cap, default 200000).

## Tests

```sh
bash tests/run.sh
```

The tests use `tests/stub-claude`, which answers by the `PASS:` marker in each
prompt and logs every call, so they check call order, verifier isolation,
dry-run, error handling and size limits without any network. Current result:
19 passed, 0 failed (macOS, bash 3.2). The secret-looking fixture is built
from string pieces at runtime.

## Known limitations

- Whole files are sent; there is no chunking, so large inputs hit the size cap.
- Pass 2 runs candidates one at a time, sequentially.
- File paths containing `|` cannot be expressed in the candidate format.
- Output parsing depends on the model following the line formats; malformed
  answers are dropped, not retried.
- Only tested against the stub; prompt quality against a real model is unmeasured.

## Roadmap

- [x] Three-pass find / verify / report with `claude -p`
- [x] Prompt files, dry-run mode, `CLAUDE_BIN` override
- [x] Stub-based test suite
- [ ] Directory input and file globbing
- [ ] Parallel verification
- [ ] JSON report output

## License

MIT — see [LICENSE](LICENSE).
