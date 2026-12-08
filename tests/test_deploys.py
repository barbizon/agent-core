"""Deploys: release branches, and where Jenkins is with each release's latest commit (all reads, HTTP faked)."""

import json
import urllib.parse

import pytest

from agent_core import cli, deploys
from agent_core.errors import PermanentToolError, TemporaryToolError

BB = "https://api.bitbucket.org/2.0"
JK = "https://jenkins.test/"
HEAD = "a" * 40
OLD = "b" * 40
BRANCH = "release/6.00.09"


def action_for(commit, branch=BRANCH, repo="payments"):
    return [{"parameters": [{"name": "gitBranch", "value": branch}]},
            {"causes": [{"shortDescription": "Started by user Ilia"}]},
            {"lastBuiltRevision": {"SHA1": "c" * 40}, "remoteUrls": ["git@x:org/jenkins-cicd.git"]},
            {"lastBuiltRevision": {"SHA1": commit}, "remoteUrls": [f"git@bitbucket.org:acme/{repo}.git"]}]


def build(number, commit, branch=BRANCH):
    return {"number": number, "url": f"{JK}job/ci_payments/{number}/", "timestamp": 1_765_000_000_000,
            "actions": action_for(commit, branch)}


def stages(**by_name):
    return {"stages": [{"name": n, "status": s, "startTimeMillis": 1_765_000_000_000, "durationMillis": 5000}
                       for n, s in by_name.items()]}


def pr(number, merge, account="other", name="Dev"):
    return {"id": number, "title": f"PR {number}", "author": {"display_name": name, "account_id": account},
            "merge_commit": {"hash": merge}, "updated_on": "2026-12-01T10:00:00+00:00",
            "links": {"html": {"href": f"https://bitbucket.org/acme/payments/pull-requests/{number}"}}}


@pytest.fixture
def server(monkeypatch):
    """Canned answers keyed by a part of the URL; the longest matching key wins. Records every URL."""
    monkeypatch.setenv("JENKINS_URL", JK)
    answers = {
        f"{BB}/user": {"account_id": "me"},
        f"{BB}/repositories/acme/payments/refs/branches/release%2F6.00.09": {
            "target": {"hash": HEAD, "date": "2026-12-07T10:00:00+00:00", "message": "first line\nmore"}},
        f"{JK}api/json": {"jobs": [{"name": "ci_payments"}]},
        f"{JK}queue/api/json": {"items": []},
        f"{JK}job/ci_payments/api/json": {"builds": []},
        f"{BB}/repositories/acme/payments/pullrequests?": {"values": []},
    }
    asked = []

    def get(url):
        asked.append(url)
        for key in sorted(answers, key=len, reverse=True):
            if url.startswith(key) or key in url:
                value = answers[key]
                if isinstance(value, Exception):
                    raise value
                return value
        raise AssertionError(f"unexpected GET {url}")

    monkeypatch.setattr(deploys, "_get", get)
    monkeypatch.setattr(deploys, "_slug", lambda repo: repo if "/" in repo else f"acme/{repo}")
    get.answers, get.asked = answers, asked
    return get


def status(*items):
    return deploys.deploy_status(list(items))["items"]


def with_run(server, commit, wfapi, number=371):
    server.answers[f"{JK}job/ci_payments/api/json"] = {"builds": [build(number, commit)]}
    server.answers[f"{JK}job/ci_payments/{number}/wfapi/describe"] = wfapi


@pytest.mark.parametrize("wfapi, state, text", [
    ({"status": "IN_PROGRESS", **stages(Build="SUCCESS", **{"Run component Tests": "IN_PROGRESS"})},
     "running", "Running: Run component Tests"),
    ({"status": "PAUSED_PENDING_INPUT", **stages(Build="SUCCESS")}, "waiting_approval", "Waiting for prod approval"),
    ({"status": "IN_PROGRESS", **stages(Build="SUCCESS", **{"Approve to production": "IN_PROGRESS"})},
     "waiting_approval", "Waiting for prod approval"),
    ({"status": "SUCCESS", **stages(Build="SUCCESS", **{"Deploy to AMS Production": "SUCCESS"})},
     "deployed", "Deployed to production"),
    ({"status": "SUCCESS", **stages(Build="SUCCESS", **{"Deploy to AMS Production": "NOT_EXECUTED"})},
     "done_no_prod", "Finished, production skipped"),
    ({"status": "FAILED", **stages(Build="SUCCESS", **{"Run integration Tests": "FAILED"})},
     "failed", "Failed at Run integration Tests"),
    ({"status": "ABORTED", **stages(Build="ABORTED")}, "aborted", "Stopped"),
])
def test_state_of_the_run_that_built_the_head(server, wfapi, state, text):
    with_run(server, HEAD, wfapi)
    item = status(f"payments@{BRANCH}")[0]
    assert (item["state"], item["state_text"]) == (state, text)
    assert item["run"]["is_head"] is True and item["run"]["commit"] == HEAD
    assert item["run"]["started_by"] == "Ilia"
    assert item["head"] == {"hash": HEAD, "date": "2026-12-07T10:00:00+00:00", "message": "first line"}
    assert item["job_url"] == f"{JK}job/ci_payments/" and item["error"] is None


def test_run_commit_comes_from_the_repo_own_checkout_not_helper_repos(server):
    with_run(server, HEAD, {"status": "SUCCESS", "stages": []})
    assert status(f"payments@{BRANCH}")[0]["run"]["commit"] == HEAD   # not the jenkins-cicd "c" * 40


def test_runs_of_other_branches_are_ignored(server):
    server.answers[f"{JK}job/ci_payments/api/json"] = {"builds": [build(380, HEAD, "release/6.00.06"),
                                                                    build(371, OLD, "origin/" + BRANCH)]}
    server.answers[f"{JK}job/ci_payments/371/wfapi/describe"] = {"status": "SUCCESS", "stages": []}
    item = status(f"payments@{BRANCH}")[0]
    assert item["state"] == "not_started"
    assert item["state_text"] == "Not started: latest run #371 built an older commit"
    assert item["run"]["number"] == 371 and item["run"]["is_head"] is False


def test_queued_when_no_run_for_head_but_jenkins_has_it_waiting(server):
    server.answers[f"{JK}queue/api/json"] = {"items": [
        {"task": {"name": "ci_payments"}, "actions": [{"parameters": [{"name": "gitBranch", "value": BRANCH}]}]}]}
    item = status(f"payments@{BRANCH}")[0]
    assert (item["state"], item["state_text"], item["run"]) == ("queued", "Queued in Jenkins", None)


def test_not_started_without_any_run(server):
    item = status(f"payments@{BRANCH}")[0]
    assert (item["state"], item["state_text"]) == ("not_started", "No Jenkins run for this release yet")


def test_no_job(server):
    server.answers[f"{JK}api/json"] = {"jobs": [{"name": "ci_other"}]}
    item = status(f"payments@{BRANCH}")[0]
    assert (item["state"], item["state_text"], item["job"]) == ("no_job", "No Jenkins job ci_payments", None)


def test_pull_requests_in_run_by_equality_and_by_merge_base_and_mine(server):
    with_run(server, HEAD, {"status": "IN_PROGRESS", "stages": []})
    server.answers[f"{BB}/repositories/acme/payments/pullrequests?"] = {"values": [
        pr(3, HEAD[:12], account="me"),   # the run's own commit
        pr(2, "d" * 12),                  # an ancestor of it
        pr(1, "e" * 12)]}                 # merged after the run's commit
    server.answers[f"{BB}/repositories/acme/payments/merge-base/{'d' * 12}..{HEAD}"] = {"hash": "d" * 40}
    server.answers[f"{BB}/repositories/acme/payments/merge-base/{'e' * 12}..{HEAD}"] = {"hash": "f" * 40}
    prs = status(f"payments@{BRANCH}")[0]["prs"]
    assert [(p["id"], p["in_run"], p["mine"]) for p in prs] == [(3, True, True), (2, True, False), (1, False, False)]
    assert prs[0]["url"].endswith("/pull-requests/3") and prs[0]["author"] == "Dev"


def test_pull_requests_are_not_in_a_run_when_there_is_none(server):
    server.answers[f"{BB}/repositories/acme/payments/pullrequests?"] = {"values": [pr(1, "e" * 12)]}
    assert status(f"payments@{BRANCH}")[0]["prs"][0]["in_run"] is False


def test_one_failing_item_does_not_break_the_others(server):
    server.answers[f"{BB}/repositories/acme/payments/refs/branches/release%2F1.00.00"] = TemporaryToolError(
        "Bitbucket answered HTTP 500.")
    items = status("payments@release/1.00.00", f"payments@{BRANCH}")
    assert "HTTP 500" in items[0]["error"] and items[0]["state"] == ""
    assert items[1]["error"] is None and items[1]["state"] == "not_started"


def test_a_release_not_cut_yet_is_a_state(server):
    server.answers[f"{BB}/repositories/acme/payments/refs/branches/release%2F7.00.00"] = PermanentToolError(
        "Bitbucket has no such repo or pull request (or this login can't see it).")
    server.answers[f"{BB}/repositories/acme/payments/refs/branches?"] = {"values": []}
    item = status("payments@release/7.00.00")[0]
    assert (item["state"], item["state_text"], item["error"]) == ("no_release", "No release/7.00.00 branch yet", None)


def test_only_reads(server):
    status(f"payments@{BRANCH}")
    assert all(url.startswith((BB, JK)) for url in server.asked)


# --- releases and repos ------------------------------------------------------------------

def test_releases_newest_version_first_numerically_and_capped(server):
    names = [f"release/6.00.{n:02d}" for n in range(1, 21)] + ["release/5.10.00", "release/6.1.0", "releases-old"]
    server.answers[f"{BB}/repositories/acme/payments/refs/branches?"] = {"values": [{"name": n} for n in names]}
    found = deploys.list_releases(["payments"])["releases"]["payments"]
    assert found[:3] == ["release/6.1.0", "release/6.00.20", "release/6.00.19"] and len(found) == deploys.MAX_RELEASES
    assert "errors" not in deploys.list_releases(["payments"])


def test_releases_error_is_per_repo(server):
    server.answers[f"{BB}/repositories/acme/gone/refs/branches?"] = PermanentToolError("Bitbucket has no such repo")
    server.answers[f"{BB}/repositories/acme/payments/refs/branches?"] = {"values": [{"name": "release/1.0.0"}]}
    out = deploys.list_releases(["gone", "payments"])
    assert out["releases"] == {"payments": ["release/1.0.0"]} and "no such repo" in out["errors"]["gone"]


def test_repos_one_per_bitbucket_repo_preferring_the_same_named_folder(server, tmp_path, monkeypatch):
    def clone(folder, url):
        (tmp_path / folder / ".git").mkdir(parents=True)
        (tmp_path / folder / ".git" / "config").write_text(f'[remote "origin"]\n\turl = {url}\n')
    clone("payments-copy", "git@bitbucket.org:acme/payments.git")
    clone("payments", "git@bitbucket.org:acme/payments.git")
    clone("ledger", "git@bitbucket.org:acme/ledger.git")
    (tmp_path / "notes").mkdir()
    monkeypatch.setattr(deploys, "open_code_root", lambda: tmp_path)
    server.answers[f"{JK}api/json"] = {"jobs": [{"name": "ci_payments"}]}
    assert deploys.list_repos() == {"repos": [
        {"repo": "ledger", "slug": "acme/ledger", "job": None},
        {"repo": "payments", "slug": "acme/payments", "job": "ci_payments"}]}


# --- command line ------------------------------------------------------------------------

def run_cli(capsys, monkeypatch, tmp_path, *flags):
    monkeypatch.setenv("ORWICK_CODE_ROOT", str(tmp_path))
    code = cli.main([*flags, "--main-config", str(tmp_path / "config.json")])
    return code, json.loads(capsys.readouterr().out)


def test_cli_prints_json(server, capsys, monkeypatch, tmp_path):
    server.answers[f"{BB}/repositories/acme/payments/refs/branches?"] = {"values": [{"name": "release/1.0.0"}]}
    code, out = run_cli(capsys, monkeypatch, tmp_path, "--deploy-releases", "payments")
    assert (code, out) == (0, {"releases": {"payments": ["release/1.0.0"]}})
    code, out = run_cli(capsys, monkeypatch, tmp_path, "--deploy-status", f"payments@{BRANCH}")
    assert code == 0 and out["items"][0]["state"] == "not_started" and out["checked_at"].endswith("Z")


def test_cli_repos_error_is_json_with_exit_2(capsys, monkeypatch, tmp_path):
    monkeypatch.setattr(deploys, "open_code_root", lambda: None)
    code, out = run_cli(capsys, monkeypatch, tmp_path, "--deploy-repos")
    assert code == 2 and "code root" in out["error"]
