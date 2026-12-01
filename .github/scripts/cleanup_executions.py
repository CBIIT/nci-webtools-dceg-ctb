"""Cancel only proven orphans of this migration, then verify Cloud Run stopped them."""

import json
import os
import re
import subprocess
import time
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def stopped(execution):
    return bool(execution.get("completionTime")) and execution.get("runningCount", 0) == 0


def verify_owner(execution, env):
    containers = execution["template"]["containers"]
    require(len(containers) == 1 and execution.get("creator") == env["DISPATCHER"],
            "Unrecognized execution creator or container; refusing to cancel.")
    args = containers[0].get("args", [])
    require(len(args) >= 4 and args[1:3] == [env["INSTANCE"], env["DATABASE"]] and
            ((args[0] in ("enter", "leave") and len(args) == 4) or
             (args[0] == "drain" and len(args) == 5 and args[4].isdigit())),
            "Unrecognized maintenance operation or database target; stopping.")
    repo = env["GITHUB_REPOSITORY"]
    owner = re.fullmatch(re.escape(repo) + r"/([1-9]\d*)/([1-9]\d*)", args[3])
    require(owner, "Execution has no verifiable migration owner.")
    run, attempt = owner.groups()
    result = json.loads(subprocess.check_output([
        "gh", "api", f"repos/{repo}/actions/runs/{run}/attempts/{attempt}",
    ]))
    require(str(result["id"]) == run and str(result["run_attempt"]) == attempt and
            result["path"] == ".github/workflows/migrate.yml" and result["status"] == "completed" and
            (result["run_number"] < int(env["GITHUB_RUN_NUMBER"]) or
             (run == env["GITHUB_RUN_ID"] and int(attempt) < int(env["GITHUB_RUN_ATTEMPT"]))),
            "Owning attempt is not a completed prior run of this workflow; stopping.")


def cleanup(request, get_operation, env):
    def active():
        pending = []
        token = ""
        while True:
            page = request("?" + urlencode({"pageSize": 100, "pageToken": token,
                                            "fields": "executions(name,uid,completionTime,runningCount),nextPageToken"}))
            for item in page.get("executions", []):
                if not stopped(item):
                    name = item["name"].rsplit("/", 1)[-1]
                    require(re.fullmatch(r"[a-z0-9][a-z0-9-]*", name) and item.get("uid"),
                            "Invalid execution identity in Cloud Run inventory.")
                    pending.append((name, item["uid"]))
            token = page.get("nextPageToken")
            if not token:
                return pending

    def describe(name, uid):
        execution = request("/" + name)
        require(execution["uid"] == uid, "Execution identity changed; stopping.")
        return execution

    targets = []
    for name, uid in active():
        item = describe(name, uid)
        if not stopped(item):
            verify_owner(item, env)
            targets.append((name, uid))

    operations = []
    for name, uid in targets:
        item = describe(name, uid)
        if not stopped(item):
            require(item.get("etag"), "Missing execution fingerprint; refusing cancellation.")
            print(f"Cancelling prior execution {name}", flush=True)
            response = request("/" + name + ":cancel", {"etag": item["etag"]})
            require(not response.get("error") and response.get("name"), "Cloud Run refused cancellation.")
            operations.append(response)

    for operation in operations:
        while not operation.get("done"):
            time.sleep(2)
            operation = get_operation(operation["name"])
        require("error" not in operation, "Cloud Run cancellation failed; refusing to proceed.")

    for name, uid in targets:
        while not stopped(describe(name, uid)):
            time.sleep(2)
        print(f"Confirmed {name} has completed with no running tasks.", flush=True)
    require(not active(), "Active execution found on final inventory; refusing to proceed.")
    print("No active maintenance executions remain.")


def main():
    env = os.environ
    for key in ("APP_PROJECT", "MAINTENANCE_REGION", "MAINTENANCE_JOB"):
        require(re.fullmatch(r"[a-z0-9][a-z0-9-]*", env[key]),
                f"Expected a single concrete {key}, not a wildcard or resource path.")
    parent = (
        f"projects/{quote(env['APP_PROJECT'], safe='')}/locations/{quote(env['MAINTENANCE_REGION'], safe='')}"
        f"/jobs/{quote(env['MAINTENANCE_JOB'], safe='')}/executions"
    )
    token = subprocess.check_output(["gcloud", "auth", "print-access-token"], text=True).strip()

    def request(path, payload=None):
        req = Request("https://run.googleapis.com/v2/" + path,
                      data=None if payload is None else json.dumps(payload).encode(),
                      headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
        with urlopen(req, timeout=20) as response:
            return json.load(response)

    cleanup(lambda suffix, payload=None: request(parent + suffix, payload), request, env)


if __name__ == "__main__":
    main()
