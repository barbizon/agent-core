"""Scan a Go repo with three scanners and hand the findings to the AI (the security-check skill).

* **gosec**: weak patterns in the repo's own code.
* **govulncheck**: known vulnerabilities in the Go version and the libraries, only where
  the code calls the vulnerable function. Needs the network (its database).
* **Semgrep**, with the skill's own rules (``skills_builtin/security-check/rules``): request
  data in a response or a redirect, test hooks in request paths, HTML stripped with a regex.

A tool and not a command: commands run in the sandbox without network and with a
five-minute limit. The scanners read and type-check the code; they run none of the
project's code or tests, and the scan fails when one of them changed a tracked file,
go.mod or go.sum. The user approves every scan.

* ``scope`` "branch": only findings on lines this branch changed (against ``base``, else
  origin/develop, origin/main, origin/master) plus uncommitted and untracked Go files;
  library vulnerabilities only when the branch changed go.mod or go.sum.
* ``scope`` "repo": every finding.
* A long list comes in pages: ``start`` reads on from the last scan, without scanning again.
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from agent_core.errors import PermanentToolError
from agent_core.skills import BUILTIN_SKILLS_DIR
from agent_core.tools import files

INSTALL = "go install github.com/securego/gosec/v2/cmd/gosec@latest"
SCOPES = ("branch", "repo")
BASES = ("origin/develop", "origin/main", "origin/master")
GOVULNCHECK = "golang.org/x/vuln/cmd/govulncheck@latest"
SEMGREP_INSTALL = "uv tool install semgrep (or: brew install semgrep)"
RULES_DIR = BUILTIN_SKILLS_DIR / "security-check" / "rules"
PAGE = 50                       # findings per call; keeps one result well under the tool result limit
WHAT_LIMIT = 220                # characters of a finding's description
SCAN_TIMEOUT_SECONDS = 300      # each scanner
SEMGREP_SEVERITY = {"ERROR": "HIGH", "WARNING": "MEDIUM", "INFO": "LOW"}
RAN = "ran"
SEVERITY_ORDER = {"HIGH": 0, "MEDIUM": 1, "LOW": 2}
HUNK = re.compile(r"^@@ -\S+ \+(\d+)(?:,(\d+))? @@")
# Where Go and its tools usually are when Orwick is started by the app, with a short PATH.
EXTRA_PATH = ("/opt/homebrew/bin", "/usr/local/go/bin", "/usr/local/bin", str(Path.home() / ".local" / "bin"))
PASSED_ENV = ("HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR")

_last: dict[str, dict[str, Any]] = {}   # repo path -> the last scan there, for the next pages


def security_scan(scope: str = "branch", repo: str = ".", base: str = "", start: int = 1) -> dict[str, Any]:
    """Run gosec on ``repo`` (a folder in the workspace) and return its findings."""
    folder = _check(scope, repo, start)
    key = str(folder)
    if start > 1:
        if key not in _last:
            raise PermanentToolError("No scan to read on from: call security_scan without start first")
        return _page(_last[key], start)
    env = _environment()
    gosec = _gosec(env)
    changed, base_name = None, None
    if scope == "branch":
        base_name, base_sha = _base(folder, base, env)
        changed = _changed_lines(folder, base_sha, env)
        if not changed:
            return {"repo": folder.name, "scope": f"changes against {base_name}", "total": 0, "findings": [],
                    "note": f"No Go changes against {base_name}; nothing to scan."}
    before = _repo_state(folder, env)
    data = _run_gosec(gosec, folder, env)
    found = [{"tool": "gosec", "severity": issue["severity"], "rule": issue["rule_id"],
              "file": str(Path(issue["file"]).resolve().relative_to(folder)), "line": str(issue["line"]),
              "what": issue["details"]} for issue in data.get("Issues") or []]
    tools = {"gosec": RAN}
    semgrep_found, tools["semgrep"] = _semgrep(folder, env)
    found += semgrep_found
    vulnerabilities, tools["govulncheck"] = _govulncheck(folder, env)
    if _repo_state(folder, env) != before:
        raise PermanentToolError("A scanner changed the repo (a tracked file, go.mod or go.sum). Stop and tell the user "
                                 "to look at git status and git diff there.")
    findings, untouched = found, 0
    if changed is not None:
        findings = [f for f in found if _on_changed_lines(f, folder, changed)]
        untouched = len(found) - len(findings)
        if not _git(folder, env, "diff", "--name-only", base_sha, "--", "go.mod", "go.sum"):
            # A library problem belongs to the branch only when the branch changed the libraries.
            untouched += len(vulnerabilities)
            vulnerabilities = []
    findings += vulnerabilities
    for finding in findings:
        finding["what"] = finding["what"][:WHAT_LIMIT]
    findings.sort(key=lambda f: (SEVERITY_ORDER.get(f["severity"], 3), f["file"], _line_range(f["line"])[0]))
    findings = [{"id": i + 1, **f} for i, f in enumerate(findings)]
    stats = data.get("Stats") or {}
    by_severity = {s: sum(1 for f in findings if f["severity"] == s) for s in SEVERITY_ORDER}
    scan = {
        "repo": folder.name,
        "branch": _git(folder, env, "rev-parse", "--abbrev-ref", "HEAD"),
        "commit": _git(folder, env, "rev-parse", "--short", "HEAD"),
        "scope": f"changes against {base_name}" if base_name else "whole repo",
        "files_scanned": stats.get("files", 0), "lines_scanned": stats.get("lines", 0),
        "total": len(findings), "by_severity": {s: n for s, n in by_severity.items() if n},
        "tools": {name: (f"{RAN}, {sum(1 for f in findings if f['tool'] == name)} findings" if status == RAN else status)
                  for name, status in tools.items()},
        "findings": findings,
    }
    notes = [f"{name} was NOT run ({status}): the scan is incomplete, say so in the doc."
             for name, status in tools.items() if status != RAN]
    if changed is not None:
        scan["in_untouched_code"] = untouched
    not_scanned = [f"{file}:{e.get('line', '')}: {e.get('error', '')}"
                   for file, errors in (data.get("Golang errors") or {}).items() for e in errors]
    if not_scanned:
        scan["not_scanned"] = not_scanned[:10]
        notes.append(f"{len(not_scanned)} compile errors: the packages they are in were NOT scanned. "
                     "Say so in the doc; never report them as clean.")
    if notes:
        scan["note"] = " ".join(notes)
    _last[key] = scan
    return _page(scan, 1)


def preview_security_scan(scope: str = "branch", repo: str = ".", base: str = "", start: int = 1) -> str:
    """What will run, shown in the approval prompt. Nothing is executed here."""
    folder = _check(scope, repo, start)
    if start > 1:
        return f"Read on from finding {start} of the last security scan of {files._relative(folder)}. Nothing runs."
    what = "every finding in the repo" if scope == "repo" else f"findings on lines this branch changed (against {base or 'develop, else main'})"
    return "\n".join([
        f"Security scan:  gosec, govulncheck and Semgrep on {files._relative(folder)}",
        f"Scope:          {what}",
        "Runs outside the command sandbox, with your Go setup. govulncheck uses the network:",
        "it downloads itself and the Go vulnerability database. Semgrep uses Orwick's own rules.",
        "The scanners read and type-check the code. They run no project code or tests, and",
        "change no file: not code, not go.mod, not go.sum.",
    ])


def _check(scope: str, repo: str, start: Any) -> Path:
    if scope not in SCOPES:
        raise PermanentToolError('scope must be "branch" or "repo"')
    if isinstance(start, bool) or not isinstance(start, int) or start < 1:
        raise PermanentToolError("start must be a whole number, 1 or more")
    folder = files.resolve_path(repo or ".")
    if not folder.is_relative_to(files.workspace_root()):
        raise PermanentToolError(f"{repo} is outside the workspace")
    if not (folder / "go.mod").is_file():
        raise PermanentToolError(f"{repo} has no go.mod: the security scan is for a Go repo (give its folder as repo)")
    return folder


def _environment() -> dict[str, str]:
    """Your Go setup and nothing else: no keys or tokens from Orwick's own environment."""
    env = {name: os.environ[name] for name in PASSED_ENV if name in os.environ}
    env.update({name: value for name, value in os.environ.items() if name.startswith("GO")})
    path = os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep)
    env["PATH"] = os.pathsep.join(path + [p for p in EXTRA_PATH if p not in path])
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GOFLAGS"] = "-mod=readonly"    # a scan never rewrites go.mod or go.sum, whatever your shell sets
    return env


def _gosec(env: dict[str, str]) -> str:
    go = shutil.which("go", path=env["PATH"])
    if not go:
        raise PermanentToolError("Go is not installed (no `go` on PATH); the security scan needs it")
    found = shutil.which("gosec", path=env["PATH"])
    if found:
        return found
    paths = subprocess.run([go, "env", "GOBIN", "GOPATH"], capture_output=True, text=True, env=env,
                           timeout=20, stdin=subprocess.DEVNULL).stdout.splitlines()
    gobin, gopath = (paths + ["", ""])[:2]
    gosec = Path(gobin or Path(gopath or Path.home() / "go") / "bin") / "gosec"
    if not gosec.is_file():
        raise PermanentToolError(f"gosec is not installed. Ask the user to run this once in a terminal: {INSTALL}")
    return str(gosec)


def _git(folder: Path, env: dict[str, str], *args: str) -> str:
    done = subprocess.run(["git", *args], cwd=folder, capture_output=True, text=True, env=env,
                          timeout=60, stdin=subprocess.DEVNULL)
    return done.stdout.strip() if done.returncode == 0 else ""


def _base(folder: Path, base: str, env: dict[str, str]) -> tuple[str, str]:
    candidates = (base,) if base else BASES
    for name in candidates:
        sha = _git(folder, env, "merge-base", name, "HEAD")
        if sha:
            return name, sha
    raise PermanentToolError(f"No base branch found (tried {', '.join(candidates)}); give base, e.g. origin/develop")


def _changed_lines(folder: Path, base_sha: str, env: dict[str, str]) -> dict[str, set[int] | None]:
    """Absolute file path -> the line numbers this branch changed (None: the whole file is new)."""
    changed: dict[str, set[int] | None] = {}
    diff = _git(folder, env, "diff", "-U0", "--no-color", "--no-ext-diff", "--src-prefix=a/", "--dst-prefix=b/",
                "--relative", base_sha, "--", "*.go")
    current: set[int] | None = None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            current = None if line == "+++ /dev/null" else changed.setdefault(str(folder / line[6:]), set())
            continue
        match = HUNK.match(line)
        if match and current is not None:
            first = int(match[1])
            current.update(range(first, first + (int(match[2]) if match[2] is not None else 1)))
    for path in _git(folder, env, "ls-files", "--others", "--exclude-standard", "--", "*.go").splitlines():
        changed[str(folder / path)] = None
    return changed


def _run_gosec(gosec: str, folder: Path, env: dict[str, str]) -> dict[str, Any]:
    with tempfile.TemporaryDirectory(prefix="orwick-gosec-") as temp:
        out = Path(temp) / "gosec.json"
        # gosec needs whole packages to type-check, so it always scans ./...; a branch
        # scan keeps only the findings on changed lines afterwards.
        try:
            done = subprocess.run([gosec, "-fmt=json", f"-out={out}", "-no-fail", "-exclude-generated", "./..."],
                                  cwd=folder, capture_output=True, text=True, env=env,
                                  timeout=SCAN_TIMEOUT_SECONDS, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            raise PermanentToolError(f"gosec didn't finish in {SCAN_TIMEOUT_SECONDS} seconds") from None
        if done.returncode != 0 or not out.is_file():
            raise PermanentToolError(f"gosec failed: {done.stderr.strip()[-1500:]}")
        return json.loads(out.read_text(encoding="utf-8"))


def _repo_state(folder: Path, env: dict[str, str]) -> str:
    """What a scan must leave as it was: the status of the tracked files and the two module files."""
    state = _git(folder, env, "status", "--porcelain")
    for name in ("go.mod", "go.sum"):
        path = folder / name
        state += "|" + (hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else "")
    return state


def _on_changed_lines(finding: dict[str, Any], folder: Path, changed: dict[str, set[int] | None]) -> bool:
    path = str(folder / finding["file"])
    if path not in changed:
        return False
    lines = changed[path]
    return lines is None or any(n in lines for n in _line_range(finding["line"]))


def _semgrep(folder: Path, env: dict[str, str]) -> tuple[list[dict[str, Any]], str]:
    """Findings of the skill's own Semgrep rules, and "ran" or why it didn't."""
    semgrep = shutil.which("semgrep", path=env["PATH"])
    if not semgrep:
        return [], f"not installed: {SEMGREP_INSTALL}"
    with tempfile.TemporaryDirectory(prefix="orwick-semgrep-") as temp:
        out = Path(temp) / "semgrep.json"
        try:
            done = subprocess.run([semgrep, "scan", "--config", str(RULES_DIR), "--json", "--quiet", "--metrics=off",
                                   "--disable-version-check", "-o", str(out), "."],
                                  cwd=folder, capture_output=True, text=True, env=env,
                                  timeout=SCAN_TIMEOUT_SECONDS, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            return [], f"no result in {SCAN_TIMEOUT_SECONDS} seconds"
        if not out.is_file():
            return [], f"failed: {done.stderr.strip()[-300:]}"
        results = json.loads(out.read_text(encoding="utf-8")).get("results") or []
    findings = []
    for result in results:
        first, last = result["start"]["line"], result["end"]["line"]
        findings.append({"tool": "semgrep", "severity": SEMGREP_SEVERITY.get(result["extra"]["severity"], "MEDIUM"),
                         "rule": result["check_id"].split(".")[-1], "file": result["path"],
                         "line": str(first) if first == last else f"{first}-{last}",
                         "what": result["extra"]["message"]})
    return findings, RAN


def _govulncheck(folder: Path, env: dict[str, str]) -> tuple[list[dict[str, Any]], str]:
    """One finding per known vulnerability the code really calls, at the call site in this
    repo, and "ran" or why it didn't."""
    go = shutil.which("go", path=env["PATH"]) or "go"
    # Built with the Go version the repo asks for: an older build can't read newer standard library code.
    version = subprocess.run([go, "env", "GOVERSION"], cwd=folder, capture_output=True, text=True, env=env,
                             timeout=60, stdin=subprocess.DEVNULL).stdout.strip()
    try:
        done = subprocess.run([go, "run", GOVULNCHECK, "-json", "./..."], cwd=folder, capture_output=True, text=True,
                              env={**env, "GOTOOLCHAIN": version} if version else env,
                              timeout=SCAN_TIMEOUT_SECONDS, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return [], f"no result in {SCAN_TIMEOUT_SECONDS} seconds"
    return _vulnerabilities(done.stdout, done.stderr)


def _vulnerabilities(output: str, errors: str = "") -> tuple[list[dict[str, Any]], str]:
    """govulncheck's stream of JSON objects, as findings."""
    decoder, position, objects = json.JSONDecoder(), 0, []
    try:
        while True:
            while position < len(output) and output[position].isspace():
                position += 1
            if position >= len(output):
                break
            parsed, position = decoder.raw_decode(output, position)
            objects.append(parsed)
    except json.JSONDecodeError:
        objects = []
    if not any("SBOM" in o for o in objects):       # it stops before this when the packages don't load
        return [], f"failed: {errors.strip()[-300:] or 'no result'}"
    advisories = {o["osv"]["id"]: o["osv"] for o in objects if "osv" in o}
    called: dict[str, dict[str, Any]] = {}
    for o in objects:
        finding = o.get("finding")
        # Only vulnerabilities whose vulnerable function is called; one trace per id is enough.
        if finding and finding["trace"][0].get("function") and finding["osv"] not in called:
            called[finding["osv"]] = finding
    findings = []
    for vulnerability in sorted(called):
        finding = called[vulnerability]
        library, caller = finding["trace"][0], finding["trace"][-1]
        where = caller.get("position") or {}
        module = "Go standard library" if library.get("module") == "stdlib" else library.get("module", "")
        fixed = finding.get("fixed_version") or "no fixed version yet"
        findings.append({
            "tool": "govulncheck", "severity": "MEDIUM",      # the Go database gives none: the AI rates the issue
            "rule": vulnerability, "file": where.get("filename", "go.mod"), "line": str(where.get("line", 1)),
            "what": (f"{module} {library.get('version', '')}, fixed in {fixed}: "
                     f"{advisories.get(vulnerability, {}).get('summary', 'known vulnerability')}. "
                     f"Reached through {library.get('package', '')}.{library.get('function', '')}"),
        })
    return findings, RAN


def _line_range(value: Any) -> range:
    parts = str(value).split("-")
    return range(int(parts[0]), int(parts[-1]) + 1)


def _page(scan: dict[str, Any], start: int) -> dict[str, Any]:
    page = scan["findings"][start - 1:start - 1 + PAGE]
    result = {**scan, "findings": page}
    if start - 1 + PAGE < scan["total"]:
        result["more"] = f"Findings {start}-{start + len(page) - 1} of {scan['total']}. Read on with start={start + PAGE}."
    return result
