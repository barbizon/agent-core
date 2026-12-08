---
name: security-check
description: Security check of a Go repo — runs gosec, govulncheck and Semgrep (whole repo or this branch's changes), reads the code behind every finding to tell real risks from noise (weak code, vulnerable libraries, XSS, open redirects, test hooks), proves the high ones with a test, and writes the security-check doc in plain words.
---
# Security check

Run the scanners, decide which findings are real **by reading the code**, and
write a doc a person reads in two minutes and knows the real risks. The
scanners only match patterns and are mostly noise; the value is the triage.

**The repo is read, never written:** no file in it is created or changed — not
code, not `go.mod`, not `go.sum` — and nothing is committed. Proof tests
(step 4) live in the command's temp folder and their text goes into the doc.
Additions (below the instructions, when there are any) add your team's
own rules.

## 1. Scan

The request says the scope: **this branch's changes** or **the whole repo**.
Neither: ask. The repo is the workspace; when the workspace holds many repos,
the one whose current branch carries the session's ticket key (none or
several: ask).

`security_scan(scope="branch" | "repo", repo=<its folder>)` runs three scanners
and returns their findings (id, tool, severity, rule, file, line, what):

- **gosec** — weak patterns in the repo's own code.
- **govulncheck** — known vulnerabilities in the Go version and the libraries,
  only where the code calls the vulnerable function.
- **semgrep** — request data written into a response (XSS) or a redirect, test
  hooks in request paths, HTML stripped with a regex.

`more` in the result: read on with `start`, until you have every finding.
`tools` says what ran: a scanner that did **not run** makes the scan
incomplete; say so in the doc, with the reason. `not_scanned`: those packages
have compile errors and were not scanned; say so, never report them as clean.
"gosec is not installed": tell the user the command from the error and stop.
No findings: write the doc with the result line only.

## 2. Triage every finding

For each finding `read_file` the function around the line (the whole function,
not three lines). Follow the flagged value **back** to where it comes from
(callers, request structs, config; `grep` for the callers) and **forward** to
where it is used. For a branch scan also look at what the change did
(`run_command`: `git diff -U5 <base> -- <file>`). Give one verdict:

- **real** — the code path exists and the weakness matters there: outside
  input reaches the flagged spot, or the weak primitive protects something
  that needs protecting.
- **not a risk** — the code shows it cannot be exploited: the value is a
  constant or built in code, it is validated before this line, or the primitive
  is used for a non-security purpose.
- **needs a check** — the deciding fact is outside this repo (does the gateway
  strip this header?). Name the fact and where to check it.

A verdict is a statement about this code, never about the rule ID alone.

**Trace every finding, also in a big group.** Thirty findings of one rule are
thirty values to trace. "Not a risk" is allowed only after the function that
fills the flagged value has been opened and the value clearly does not come
from a request. Knowing which files use a type is not a trace. Findings that
share the filling function share the trace.

**Report what the reading turns up.** Following a value often shows a weakness
no scanner has a rule for: a check a caller can switch off, an error path that
crashes. When the code path is confirmed it is an issue of its own, marked
"found by reading the code".

**A govulncheck finding** says the code reaches a vulnerable function, through
a call graph that over-approximates. Check: which version really ships
(`go.mod` for a library; for the Go standard library the build image, usually
not in the repo, so that **needs a check** there); whether the vulnerable side
is in use (a net/http *server* bug does not matter to a service that serves
with Fiber/fasthttp; a client bug matters when the service calls out); and
what an attacker needs to trigger it. Every standard-library entry fixed by
one Go upgrade is one issue. The fix is the version to upgrade to; never edit
`go.mod`.

**XSS and other browser issues need reading, not only the rules.** Also check:
- every handler that writes request data into a response: the content type
  decides (JSON and `text/plain` are not rendered as HTML; `text/html` is);
- every redirect whose target comes from the request: is the host checked
  against an allow-list?
- every free-text field a player or operator can set: where it is stored and
  returned. A JSON API is not vulnerable by itself; when a front end renders
  the text, report the field and the endpoint under **needs a check**;
- every home-made sanitizer (regex strips, replace chains): what gets past it
  and where the cleaned text is shown.

Many findings: split the reading over helpers (`run_subagent`, one rule or
package each, asking for verdict, the function that fills the value, and
`file:line` evidence), then check their answers against the code yourself for
every real one.

| gosec rule | Flags | Real when | Not a risk when |
|---|---|---|---|
| G101 | hardcoded credentials | the literal is an actual secret | the name contains "token"/"password" but the value is a key name, header name or path |
| G104 | error not checked | the dropped error hides a failed write, auth or money operation | deferred `Close` on a read, logger/metrics calls |
| G107 | HTTP request to a variable URL | the URL or host comes from the request | the URL is built from service config |
| G115 | integer conversion overflow | the value comes from outside and feeds an amount, size, index or id | the value is bounded before the conversion, or comes from stored rows |
| G201 / G202 | SQL built by format or concatenation | a request value lands in the SQL text | only constants, table names or generated `?` placeholders are joined |
| G204 | subprocess with variable | an argument comes from the request | arguments are fixed in code |
| G304 | file path from variable | the path comes from the request | the path comes from config or a constant |
| G401 / G501 / G505 | MD5 / SHA1 | used for passwords, signatures, tokens | used for a cache key, checksum or a provider-mandated signature |
| G402 | TLS `InsecureSkipVerify` / min version | on a client that talks outside the cluster | test-only client |
| G404 | `math/rand` | generates a token, code, password or id that must be unguessable | jitter, sampling, test data |
| G112 / G114 | HTTP server without timeouts | the server is reachable from outside | internal-only listener behind the gateway — check, do not assume |

The table says where to look, not what to answer.

## 3. Group

- Real and needs-a-check findings with the same cause are **one issue**, also
  across scanners: three SHA1 password functions and their three imports are
  one issue, not six rows.
- Rate each issue yourself (HIGH / MEDIUM / LOW) from what the code shows; a
  scanner's severity is a guess, and govulncheck gives none.
- Not-a-risk findings: one row per reason.

## 4. Prove the real HIGH issues with a test

For every **real** issue of severity HIGH (none: skip this step).

1. Say it first, one line per issue: `2 high-severity real issues. Writing
   tests to prove them:` then `- <title> — path:line`.
2. One test per issue. It feeds the hostile input and asserts the **safe**
   behaviour, so it fails on today's code and will pass after the fix. Named
   `TestSecurity_<What>_<Function>`, in the package of the flagged code. Lowest
   level that reaches the weakness: a unit or handler test with the package's
   existing mocks; no real database or network (commands have none). Keep it
   short: the whole command below must fit 4,000 characters.
3. **The test file never enters the repo.** One `run_command` (cwd = the repo,
   timeout 300) writes it to the command's temp folder, maps it into the
   package with a Go overlay, and runs only that test:

   ```
   cat > "$TMPDIR/x_security_test.go" <<'GO'
   package <package name>
   ...the test...
   GO
   printf '{"Replace":{"%s/<package dir>/x_security_test.go":"%s"}}' "$PWD" "$TMPDIR/x_security_test.go" > "$TMPDIR/overlay.json"
   go test -overlay "$TMPDIR/overlay.json" ./<package dir>/ -run '^TestSecurity_<What>_<Function>$' -count=1 2>&1 | tail -25
   ```

   The first build in a repo can take a minute or more; later ones take seconds.
4. Record the result:
   - Fails on the security assertion → **proven**. A compile error or a failed
     setup proves nothing: fix the test and run again.
   - Passes → the weakness is not there. Re-read the code and move the issue to
     not a risk or needs a check.
   - No test can reach it (a TLS flag, a server timeout, a vulnerable library
     version), it needs a service that isn't here, or it doesn't fit one
     command → **no proof test**, with the reason.

The temp folder is deleted after the command, so the doc carries the test's
full text: whoever fixes the issue adds it to the package as the regression test.

## 5. Doc `security-check`

Written for a person who has not seen the code. Titles say the actual problem
("Player passwords are stored as unsalted SHA1"), never gosec's text ("Use of
weak cryptographic primitive"). No rule IDs in the sentences.

1. Header line: `**Repo:** … · **Branch:** … · **Commit:** short hash · **Scope:** whole repo | changes against <base> · **Scanned:** N files, M lines · **Checked:** date`.
2. `**Result:** N findings (gosec a, govulncheck b, semgrep c) → R real issues, C to check, F findings not a risk.`
   Then one or two sentences: the worst issue and what to do first.
3. `## Real issues` — per issue, worst first:
   `### <n>. <HIGH|MEDIUM|LOW> — <title>` (add `· found by reading the code` when
   no scanner flagged it; the severity is your own rating),
   then a two-column table `| | |` with these rows:
   **What is wrong** (what the code does today, naming the function; two or
   three sentences) · **Risk** (what an attacker gets or what breaks,
   concretely for this service; never "may lead to vulnerabilities") ·
   **Where** (`path:line` of each spot, with the scanner and rule in brackets) · **Fix**
   (the concrete change; never `#nosec`) · **Test**: for a HIGH issue the
   result of step 4 — `Proven by test` with the failed assertion line, then the test's
   full text in a `go` code block under the table, or `No proof test` with the
   reason; for the others
   the test to add (one that fails on today's code and passes after the fix:
   level, input, expected result; leave the row out when no test can catch it).
4. `## Needs a check` — same shape, with **What was found**, **Risk**,
   **Where**, **What to check** (the fact, and where to look for it).
5. `## Not a risk` — one table
   `Findings | Scanner and rule | Why it is not a risk | Where the value comes from`:
   the count, the scanners and rule ids, one sentence, and the function or constant block
   that fills the value (the proof it was traced).
6. `**Not run / not scanned:**` a scanner that did not run and why; the
   packages with compile errors. Only when there are any.

Leave out a section with nothing in it.

## Finish

Write the doc in one `write_session_docs` call. Reply in 2–4 lines: the counts,
each real issue in one sentence that says what is wrong and the risk, and
which ones a test proved.
