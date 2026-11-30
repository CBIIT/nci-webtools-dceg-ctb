"""Entrypoint for the trusted CTB maintenance Cloud Run Job."""

import argparse
import json
import os
import subprocess
import time


def busy_writers(report, connection, database, owner):
    if not isinstance(report, dict) or (
        report.get("connection"), report.get("database"), report.get("owner")
    ) != (connection, database, owner):
        raise SystemExit("Maintenance probe did not confirm this target and run owner.")
    if report.get("fenced") is not True:
        raise SystemExit("Maintenance probe could not confirm new writes are blocked.")
    writers = report.get("writers")
    if not isinstance(writers, dict) or set(writers) != {"web", "scheduled", "direct", "transactions"}:
        raise SystemExit("Maintenance probe has incomplete or unrecognized writer coverage.")
    if any(state not in ("idle", "busy") for state in writers.values()):
        raise SystemExit("Unknown writer state; refusing to proceed.")
    return [name for name, state in writers.items() if state == "busy"]


def drain(control, target, deadline):
    end = time.monotonic() + min(120, deadline - time.time())
    while (remaining := end - time.monotonic()) > 0:
        try:
            result = subprocess.run([control, "probe", *target], check=True, stdout=subprocess.PIPE,
                                    timeout=remaining)
            busy = busy_writers(json.loads(result.stdout), *target)
        except subprocess.TimeoutExpired:
            break
        except (json.JSONDecodeError, UnicodeDecodeError) as exc:
            raise SystemExit("Invalid maintenance probe response; refusing to proceed.") from exc
        remaining = end - time.monotonic()
        if remaining <= 0:
            break
        if not busy:
            print("Write block confirmed; web, scheduled and direct writers and transactions are drained.")
            return
        print("Waiting for: " + ", ".join(busy), flush=True)
        time.sleep(min(2, remaining))
    raise SystemExit("Drain deadline expired without confirmation; keep maintenance in place.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("enter", "drain", "leave"))
    parser.add_argument("connection")
    parser.add_argument("database")
    parser.add_argument("owner")
    parser.add_argument("deadline", nargs="?", type=int, help="Unix timestamp; drain only")
    args = parser.parse_args()
    if (args.action == "drain") != (args.deadline is not None):
        parser.error("only drain takes a deadline, and it is required")
    control = os.environ.get("CTB_WRITER_CONTROL", "")
    if not os.path.isabs(control) or not os.path.isfile(control) or not os.access(control, os.X_OK):
        raise SystemExit("No executable CTB_WRITER_CONTROL configured on the maintenance job.")
    target = (args.connection, args.database, args.owner)
    try:
        if args.action == "drain":
            drain(control, target, args.deadline)
        else:
            subprocess.run([control, args.action, *target], check=True)
    except subprocess.CalledProcessError as exc:
        raise SystemExit(f"Writer control failed during {args.action} (exit {exc.returncode}).") from None


if __name__ == "__main__":
    main()
