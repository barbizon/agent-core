import pytest

from agent_core.errors import PermanentToolError
from agent_core.tools import security_scan as scan


def issue(file, line, rule="G201", severity="HIGH"):
    return {"file": str(file), "line": str(line), "rule_id": rule, "severity": severity, "details": f"what {rule} flags"}


@pytest.fixture
def repo(tmp_path, monkeypatch):
    """A Go repo as the workspace, with gosec and git answered by the test."""
    (tmp_path / "go.mod").write_text("module demo\n")
    monkeypatch.setenv("AGENT_WORKSPACE", str(tmp_path))
    monkeypatch.setattr(scan, "_gosec", lambda env: "gosec")
    monkeypatch.setattr(scan, "_git", lambda folder, env, *args: "feature/x" if "--abbrev-ref" in args else "abc123")
    monkeypatch.setattr(scan, "_last", {})
    state = {"runs": 0, "issues": [], "errors": {}}

    def run(gosec, folder, env):
        state["runs"] += 1
        return {"Issues": state["issues"], "Golang errors": state["errors"], "Stats": {"files": 3, "lines": 90}}

    monkeypatch.setattr(scan, "_run_gosec", run)
    state["semgrep"], state["vulnerabilities"] = ([], scan.RAN), ([], scan.RAN)
    monkeypatch.setattr(scan, "_semgrep", lambda folder, env: state["semgrep"])
    monkeypatch.setattr(scan, "_govulncheck", lambda folder, env: state["vulnerabilities"])
    state["root"] = tmp_path.resolve()
    return state


def test_a_whole_repo_scan_lists_every_finding_worst_first(repo):
    repo["issues"] = [issue(repo["root"] / "b.go", 4, "G404", "LOW"), issue(repo["root"] / "dao" / "a.go", "8-9")]
    result = scan.security_scan(scope="repo")
    assert result["scope"] == "whole repo" and result["branch"] == "feature/x" and result["total"] == 2
    assert result["by_severity"] == {"HIGH": 1, "LOW": 1} and result["files_scanned"] == 3
    assert result["findings"] == [
        {"id": 1, "tool": "gosec", "severity": "HIGH", "rule": "G201", "file": "dao/a.go", "line": "8-9", "what": "what G201 flags"},
        {"id": 2, "tool": "gosec", "severity": "LOW", "rule": "G404", "file": "b.go", "line": "4", "what": "what G404 flags"}]
    assert result["tools"] == {"gosec": "ran, 2 findings", "semgrep": "ran, 0 findings", "govulncheck": "ran, 0 findings"}
    assert "more" not in result and "in_untouched_code" not in result


def test_a_branch_scan_keeps_only_findings_on_changed_lines(repo, monkeypatch):
    root = repo["root"]
    monkeypatch.setattr(scan, "_base", lambda folder, base, env: ("origin/develop", "sha"))
    monkeypatch.setattr(scan, "_changed_lines", lambda folder, sha, env: {str(root / "a.go"): {10, 11}, str(root / "new.go"): None})
    repo["issues"] = [issue(root / "a.go", 10), issue(root / "a.go", 50), issue(root / "new.go", 3), issue(root / "old.go", 1)]
    result = scan.security_scan()
    assert result["scope"] == "changes against origin/develop"
    assert [(f["file"], f["line"]) for f in result["findings"]] == [("a.go", "10"), ("new.go", "3")]
    assert result["in_untouched_code"] == 2


def test_a_branch_with_no_go_changes_scans_nothing(repo, monkeypatch):
    monkeypatch.setattr(scan, "_base", lambda folder, base, env: ("origin/develop", "sha"))
    monkeypatch.setattr(scan, "_changed_lines", lambda folder, sha, env: {})
    result = scan.security_scan(scope="branch")
    assert result["total"] == 0 and "nothing to scan" in result["note"] and repo["runs"] == 0


def test_a_long_list_comes_in_pages_without_scanning_again(repo):
    repo["issues"] = [issue(repo["root"] / "a.go", n) for n in range(1, scan.PAGE + 6)]
    first = scan.security_scan(scope="repo")
    assert len(first["findings"]) == scan.PAGE and f"start={scan.PAGE + 1}" in first["more"]
    rest = scan.security_scan(scope="repo", start=scan.PAGE + 1)
    assert [f["id"] for f in rest["findings"]] == list(range(scan.PAGE + 1, scan.PAGE + 6)) and "more" not in rest
    assert repo["runs"] == 1


def test_packages_with_compile_errors_are_reported_as_not_scanned(repo):
    repo["errors"] = {"pay/x.go": [{"line": 7, "error": "undefined: Y"}]}
    result = scan.security_scan(scope="repo")
    assert result["not_scanned"] == ["pay/x.go:7: undefined: Y"] and "NOT scanned" in result["note"]


def test_wrong_arguments_are_refused(repo, tmp_path):
    with pytest.raises(PermanentToolError, match="scope"):
        scan.security_scan(scope="all")
    with pytest.raises(PermanentToolError, match="No scan to read on from"):
        scan.security_scan(scope="repo", start=81)
    (tmp_path / "docs").mkdir()
    with pytest.raises(PermanentToolError, match="no go.mod"):
        scan.security_scan(repo="docs")
    with pytest.raises(PermanentToolError):
        scan.security_scan(repo="../elsewhere")


def test_the_approval_prompt_says_what_runs_and_where(repo):
    text = scan.preview_security_scan(scope="repo")
    assert "gosec, govulncheck and Semgrep" in text and "every finding in the repo" in text
    assert "outside the command sandbox" in text and "not go.mod" in text
    assert "Nothing runs" in scan.preview_security_scan(scope="repo", start=81)


def test_only_the_go_setup_is_passed_on(monkeypatch):
    monkeypatch.setenv("BITBUCKET_TOKEN", "secret")
    monkeypatch.setenv("GOFLAGS", "-mod=mod")
    env = scan._environment()
    assert "BITBUCKET_TOKEN" not in env and "/opt/homebrew/bin" in env["PATH"]
    assert env["GOFLAGS"] == "-mod=readonly"        # a scan never rewrites go.mod, whatever the shell sets


def semgrep_finding(file, line, rule="request-data-in-redirect"):
    return {"tool": "semgrep", "severity": "HIGH", "rule": rule, "file": file, "line": str(line), "what": "x" * 500}


def vulnerability(rule="GO-2026-1"):
    return {"tool": "govulncheck", "severity": "MEDIUM", "rule": rule, "file": "main.go", "line": "9", "what": "lib v1, fixed in v2"}


def test_the_three_scanners_come_back_as_one_list(repo):
    repo["issues"] = [issue(repo["root"] / "a.go", 3, "G404", "LOW")]
    repo["semgrep"] = ([semgrep_finding("web/h.go", 7)], scan.RAN)
    repo["vulnerabilities"] = ([vulnerability()], scan.RAN)
    result = scan.security_scan(scope="repo")
    assert [(f["tool"], f["rule"]) for f in result["findings"]] == [
        ("semgrep", "request-data-in-redirect"), ("govulncheck", "GO-2026-1"), ("gosec", "G404")]
    assert len(result["findings"][0]["what"]) == scan.WHAT_LIMIT
    assert result["tools"]["semgrep"] == "ran, 1 findings" and "note" not in result


def test_a_scanner_that_did_not_run_is_said_so(repo):
    repo["semgrep"] = ([], "not installed: uv tool install semgrep")
    result = scan.security_scan(scope="repo")
    assert result["tools"]["semgrep"].startswith("not installed") and "semgrep was NOT run" in result["note"]


def test_a_branch_scan_keeps_library_problems_only_when_the_branch_changed_the_libraries(repo, monkeypatch):
    root = repo["root"]
    monkeypatch.setattr(scan, "_base", lambda folder, base, env: ("origin/develop", "sha"))
    monkeypatch.setattr(scan, "_changed_lines", lambda folder, sha, env: {str(root / "web" / "h.go"): {7}})
    repo["semgrep"] = ([semgrep_finding("web/h.go", 7), semgrep_finding("web/h.go", 90)], scan.RAN)
    repo["vulnerabilities"] = ([vulnerability()], scan.RAN)
    modules = {"changed": ""}
    monkeypatch.setattr(scan, "_git", lambda folder, env, *args: modules["changed"] if "--name-only" in args else "x")
    result = scan.security_scan()
    assert [f["tool"] for f in result["findings"]] == ["semgrep"] and result["in_untouched_code"] == 2
    modules["changed"] = "go.mod"
    assert [f["tool"] for f in scan.security_scan()["findings"]] == ["semgrep", "govulncheck"]


def test_a_scan_that_changed_the_repo_is_refused(repo, monkeypatch):
    states = iter(["clean", "go.mod changed"])
    monkeypatch.setattr(scan, "_repo_state", lambda folder, env: next(states))
    with pytest.raises(PermanentToolError, match="changed the repo"):
        scan.security_scan(scope="repo")


def test_govulncheck_output_becomes_one_finding_per_called_vulnerability():
    stream = "".join(__import__("json").dumps(o) for o in [
        {"config": {}}, {"SBOM": {}},
        {"osv": {"id": "GO-1", "summary": "Memory exhaustion in lib"}},
        {"finding": {"osv": "GO-1", "fixed_version": "v1.2.7", "trace": [
            {"module": "example.com/lib", "version": "v1.2.6", "package": "example.com/lib", "function": "Read"},
            {"module": "demo", "package": "demo/web", "function": "Handle", "position": {"filename": "web/h.go", "line": 12}}]}},
        {"finding": {"osv": "GO-1", "trace": [{"module": "example.com/lib", "package": "example.com/lib", "function": "Other"}]}},
        {"finding": {"osv": "GO-2", "trace": [{"module": "example.com/unused", "version": "v1.0.0"}]}},   # imported, never called
    ])
    findings, status = scan._vulnerabilities(stream)
    assert status == scan.RAN and len(findings) == 1
    assert findings[0]["rule"] == "GO-1" and (findings[0]["file"], findings[0]["line"]) == ("web/h.go", "12")
    assert "example.com/lib v1.2.6, fixed in v1.2.7: Memory exhaustion in lib" in findings[0]["what"]
    assert scan._vulnerabilities('{"config": {}}', "packages don't load")[1] == "failed: packages don't load"


def test_the_skills_semgrep_rules_are_there():
    assert (scan.RULES_DIR / "go-web.yml").is_file()
