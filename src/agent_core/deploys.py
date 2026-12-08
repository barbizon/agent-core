"""Deploys: which PRs went into a release branch and how far Jenkins has taken its latest commit.

Everything here only reads: HTTP GET to Bitbucket and Jenkins, never anything that changes a
build or a repo. The Mac app calls it through ``--deploy-repos``, ``--deploy-releases`` and
``--deploy-status`` and shows the JSON.

Logins come from the environment or ``~/.orwick/.env``: ``BITBUCKET_EMAIL``/``BITBUCKET_TOKEN``
and ``JENKINS_URL``/``JENKINS_USER``/``JENKINS_TOKEN``. The Jenkins job of a repo is ``ci_<repo>``.
"""

import base64
import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from datetime import datetime, timezone
from typing import Any

from agent_core.errors import PermanentToolError, TemporaryToolError, ToolOperationError
from agent_core.tools import pull_request
from agent_core.tools.analytics import ORIGIN, _slug
from agent_core.tools.files import open_code_root

MAX_RELEASES = 15
MAX_PRS = 100
BUILDS = 40            # newest Jenkins runs looked through for one branch
TIMEOUT = 20
BUILD_TREE = ("builds[number,url,result,building,timestamp,actions[parameters[name,value],"
              "causes[shortDescription],lastBuiltRevision[SHA1],remoteUrls]]{0,%d}" % BUILDS)
QUEUE_TREE = "items[task[name],actions[parameters[name,value]]]"


# --- the only network calls --------------------------------------------------------------

def _jenkins_get(url: str) -> bytes:
    login = os.environ.get("JENKINS_USER"), os.environ.get("JENKINS_TOKEN")
    if not all(login):
        raise PermanentToolError("No Jenkins login: set JENKINS_URL, JENKINS_USER and JENKINS_TOKEN in the "
                                 "environment Orwick starts from, or in ~/.orwick/.env.")
    basic = base64.b64encode(f"{login[0]}:{login[1]}".encode()).decode()
    request = urllib.request.Request(url, headers={"Authorization": f"Basic {basic}"}, method="GET")
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
            return response.read()
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            raise PermanentToolError(f"Jenkins refused the login (HTTP {exc.code}).") from None
        if exc.code == 404:
            raise PermanentToolError("Jenkins has no such job or run.") from None
        raise TemporaryToolError(f"Jenkins answered HTTP {exc.code}.") from None
    except OSError as exc:
        raise TemporaryToolError(f"Can't reach Jenkins ({exc}).") from None


def _get(url: str) -> Any:
    """GET one URL (Bitbucket, or Jenkins when it starts with JENKINS_URL) and return its JSON."""
    base = _jenkins_base()
    raw = _jenkins_get(url) if base and url.startswith(base) else pull_request._get(url)
    return json.loads(raw)


def _jenkins_base() -> str:
    url = os.environ.get("JENKINS_URL", "").strip()
    return url.rstrip("/") + "/" if url else ""


def _jenkins(path: str, tree: str = "") -> Any:
    base = _jenkins_base()
    if not base:
        raise PermanentToolError("No Jenkins address: set JENKINS_URL in the environment Orwick starts from, "
                                 "or in ~/.orwick/.env.")
    query = "?tree=" + urllib.parse.quote(tree, safe=",") if tree else ""
    return _get(f"{base}{path}{query}")


def _job_url(job: str) -> str:
    return f"{_jenkins_base()}job/{job}/"


# --- --deploy-repos ----------------------------------------------------------------------

def list_repos() -> dict[str, Any]:
    """One entry per Bitbucket repo found as a folder in the code root, with its Jenkins job."""
    root = open_code_root()
    if root is None:
        raise PermanentToolError("No code root: set code_root in the settings.")
    found: dict[str, tuple[str, bool]] = {}   # repo -> (workspace/repo, folder is named like the repo)
    for folder in sorted(root.iterdir()):
        try:
            origin = ORIGIN.search((folder / ".git" / "config").read_text(encoding="utf-8", errors="replace"))
        except OSError:
            continue
        if not origin:
            continue
        exact = folder.name == origin[2]
        if origin[2] not in found or (exact and not found[origin[2]][1]):
            found[origin[2]] = (f"{origin[1]}/{origin[2]}", exact)
    jobs = {job["name"] for job in _jenkins("api/json", "jobs[name]").get("jobs", [])}
    return {"repos": [{"repo": repo, "slug": slug, "job": f"ci_{repo}" if f"ci_{repo}" in jobs else None}
                      for repo, (slug, _) in sorted(found.items())]}


# --- --deploy-releases -------------------------------------------------------------------

def _version(branch: str) -> tuple[int, ...]:
    return tuple(int(n) for n in re.findall(r"\d+", branch))


def _release_branches(slug: str) -> list[str]:
    query = urllib.parse.urlencode({"q": 'name~"release/"', "pagelen": 100, "fields": "values.name,next"},
                                   quote_via=urllib.parse.quote)
    url, names = f"{pull_request.API}/{slug}/refs/branches?{query}", []
    while url:
        page = _get(url)
        names += [b["name"] for b in page.get("values", []) if b["name"].startswith("release/")]
        url = page.get("next")
    return sorted(names, key=_version, reverse=True)[:MAX_RELEASES]


def list_releases(repos: list[str]) -> dict[str, Any]:
    """The newest release branches of each repo; a repo that fails is named under ``errors``."""
    releases: dict[str, list[str]] = {}
    errors: dict[str, str] = {}
    for repo in repos:
        try:
            releases[repo] = _release_branches(_slug(repo))
        except (ToolOperationError, ValueError) as exc:
            errors[repo] = str(exc)
    out: dict[str, Any] = {"releases": releases}
    if errors:
        out["errors"] = errors
    return out


# --- --deploy-status ---------------------------------------------------------------------

def _iso(millis: int | None) -> str | None:
    if not millis:
        return None
    return datetime.fromtimestamp(millis / 1000, timezone.utc).isoformat().replace("+00:00", "Z")


def _params(actions: list[dict[str, Any]]) -> dict[str, str]:
    return {p["name"]: p.get("value") for a in actions for p in a.get("parameters", [])}


def _run_commit(actions: list[dict[str, Any]], repo: str) -> str | None:
    """The built commit of the repo itself: the Jenkins job also checks out helper repos."""
    for action in actions:
        if "lastBuiltRevision" in action and any(u.endswith(f"/{repo}.git") for u in action.get("remoteUrls", [])):
            return action["lastBuiltRevision"]["SHA1"]
    return None


def _on_branch(build: dict[str, Any], branch: str) -> bool:
    return _params(build.get("actions", [])).get("gitBranch") in (branch, f"origin/{branch}")


def _started_by(actions: list[dict[str, Any]]) -> str | None:
    prefix = "Started by user "
    for action in actions:
        for cause in action.get("causes", []):
            if cause.get("shortDescription", "").startswith(prefix):
                return cause["shortDescription"][len(prefix):]
    return None


def _run_info(job: str, build: dict[str, Any], repo: str, head: str) -> dict[str, Any]:
    """The run as shown, with the live status and stages from Jenkins' pipeline API."""
    detail = _jenkins(f"job/{job}/{build['number']}/wfapi/describe")
    commit = _run_commit(build.get("actions", []), repo)
    return {
        "number": build["number"], "url": build["url"], "commit": commit,
        "is_head": bool(commit) and commit.startswith(head[:12]),
        "status": detail.get("status"), "started_at": _iso(build.get("timestamp")),
        "started_by": _started_by(build.get("actions", [])),
        "stages": [{"name": s["name"], "status": s["status"], "started_at": _iso(s.get("startTimeMillis")),
                    "duration_s": round(s.get("durationMillis", 0) / 1000)} for s in detail.get("stages", [])],
    }


def _stage(run: dict[str, Any], *statuses: str) -> str | None:
    return next((s["name"] for s in run["stages"] if s["status"] in statuses), None)


def _state(run: dict[str, Any]) -> tuple[str, str]:
    """The state and its words for a run that built the head commit."""
    status = run["status"]
    # Jenkins reports IN_PROGRESS for a moment after a run reaches the approval step.
    if status == "PAUSED_PENDING_INPUT" or (_stage(run, "IN_PROGRESS") or "").startswith("Approve"):
        return "waiting_approval", "Waiting for prod approval"
    if status == "IN_PROGRESS":
        return "running", f"Running: {_stage(run, 'IN_PROGRESS') or 'starting'}"
    if status == "SUCCESS":
        if any("Production" in s["name"] and s["status"] == "SUCCESS" for s in run["stages"]):
            return "deployed", "Deployed to production"
        return "done_no_prod", "Finished, production skipped"
    if status in ("FAILED", "UNSTABLE", "FAILURE"):
        at = _stage(run, "FAILED", "UNSTABLE")
        return "failed", f"Failed at {at}" if at else "Failed"
    return "aborted", "Stopped"


def _queued(job: str, branch: str) -> bool:
    for item in _jenkins("queue/api/json", QUEUE_TREE).get("items", []):
        if item.get("task", {}).get("name") == job and _params(item.get("actions", [])).get("gitBranch") in (
                branch, f"origin/{branch}"):
            return True
    return False


def _merged_prs(slug: str, branch: str) -> list[dict[str, Any]]:
    query = urllib.parse.urlencode({
        "q": f'state="MERGED" AND destination.branch.name="{branch}"', "pagelen": 50,
        "fields": "values.id,values.title,values.author.display_name,values.author.account_id,"
                  "values.merge_commit.hash,values.updated_on,values.links.html.href,next",
    }, quote_via=urllib.parse.quote)
    url, found = f"{pull_request.API}/{slug}/pullrequests?{query}", []
    while url and len(found) < MAX_PRS:
        page = _get(url)
        found += page.get("values", [])
        url = page.get("next")
    return found[:MAX_PRS]


def _item(repo: str, branch: str, account: str, merge_bases: dict[tuple[str, str], bool]) -> dict[str, Any]:
    slug = _slug(repo)
    job = f"ci_{repo}"
    item: dict[str, Any] = {"repo": repo, "branch": branch, "job": job, "job_url": _job_url(job), "head": None,
                            "state": "", "state_text": "", "run": None, "prs": [], "error": None}
    try:
        target = _get(f"{pull_request.API}/{slug}/refs/branches/{urllib.parse.quote(branch, safe='')}")["target"]
    except PermanentToolError:
        # A target release that isn't cut in this repo yet is a state to show, not an error.
        query = urllib.parse.urlencode({"q": f'name="{branch}"', "fields": "values.name"})
        if _get(f"{pull_request.API}/{slug}/refs/branches?{query}").get("values"):
            raise
        item.update(state="no_release", state_text=f"No {branch} branch yet")
        return item
    head = target["hash"]
    item["head"] = {"hash": head, "date": target.get("date"), "message": (target.get("message") or "").split("\n")[0]}

    jobs = {j["name"] for j in _jenkins("api/json", "jobs[name]").get("jobs", [])}
    if job not in jobs:
        item.update(job=None, job_url=None, state="no_job", state_text=f"No Jenkins job {job}")
        run = None
    else:
        builds = [b for b in _jenkins(f"job/{job}/api/json", BUILD_TREE).get("builds", []) if _on_branch(b, branch)]
        by_head = next((b for b in builds if (_run_commit(b.get("actions", []), repo) or "").startswith(head[:12])), None)
        shown = by_head or (builds[0] if builds else None)
        run = _run_info(job, shown, repo, head) if shown else None
        item["run"] = run
        if by_head:
            item["state"], item["state_text"] = _state(run)
        elif _queued(job, branch):
            item["state"], item["state_text"] = "queued", "Queued in Jenkins"
        elif run:
            item["state"] = "not_started"
            item["state_text"] = f"Not started: latest run #{run['number']} built an older commit"
        else:
            item["state"], item["state_text"] = "not_started", "No Jenkins run for this release yet"

    for pr in _merged_prs(slug, branch):
        merge = (pr.get("merge_commit") or {}).get("hash", "")
        item["prs"].append({
            "id": pr["id"], "title": pr["title"], "author": pr["author"]["display_name"],
            "mine": pr["author"].get("account_id") == account, "merged_at": pr.get("updated_on"),
            "merge_commit": merge, "url": pr["links"]["html"]["href"],
            "in_run": bool(run and run["commit"] and merge and _in_run(slug, merge, run["commit"], merge_bases)),
        })
    return item


def _in_run(slug: str, merge: str, commit: str, cache: dict[tuple[str, str], bool]) -> bool:
    """True when the PR's merge commit is the run's commit or one of its ancestors."""
    if commit.startswith(merge) or merge.startswith(commit):
        return True
    key = (merge, commit)
    if key not in cache:
        base = _get(f"{pull_request.API}/{slug}/merge-base/{merge}..{commit}").get("hash", "")
        cache[key] = bool(base) and base.startswith(merge)
    return cache[key]


def deploy_status(items: list[str]) -> dict[str, Any]:
    """Each ``REPO@BRANCH``: its head commit, where Jenkins is with it, and the PRs merged into it.

    A failing item carries its own ``error``; the other items are still answered.
    """
    account = ""
    out = []
    merge_bases: dict[tuple[str, str], bool] = {}
    for text in items:
        repo, _, branch = text.partition("@")
        try:
            if not repo or not branch:
                raise PermanentToolError(f"{text!r} is not REPO@BRANCH.")
            if not account:
                account = _get(f"{pull_request.API.rsplit('/', 1)[0]}/user").get("account_id", "")
            out.append(_item(repo, branch, account, merge_bases))
        except (ToolOperationError, ValueError, KeyError) as exc:
            out.append({"repo": repo, "branch": branch, "job": None, "job_url": None, "head": None,
                        "state": "", "state_text": "", "run": None, "prs": [], "error": str(exc) or type(exc).__name__})
    return {"checked_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "items": out}


def run_flag(action: Callable[[], dict[str, Any]]) -> tuple[dict[str, Any], int]:
    """Run one CLI flag: its JSON and exit code (2 with a plain ``error`` when it can't)."""
    try:
        return action(), 0
    except (ToolOperationError, ValueError) as exc:
        return {"error": str(exc)}, 2
