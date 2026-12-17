#!/usr/bin/env python3
"""On a pull request: a change to connection code moves the contract pin, or says it changes no behaviour.

Every SDK must act the same when a player connects, drops, comes back or
leaves. What that is lives in couch-netcode-fixtures connection/ (the contract
manifest and the shared scenarios), which each SDK pins to a commit. The
scenarios catch a change they cover. This catches the rest: a pull request
that changes a file in the conformance table's guard.sources must either

- take a changed contract (the copies guard.contract names), because the
  contract changed first; or
- carry this line in its description, with the reason:
      Connection behaviour: no change - <why>

A pin that moves without the contract changing, for other fixtures, is not
enough. A file counts when the table lists it before or after the change.

Reads the description from PR_BODY. The same file is in couch-games-sdk-godot
(scripts/) and animo-editor (packages/couch-sdk/scripts/): change both.

Usage: check_connection_change.py --table connection-conformance.json --base <commit>

The base is the commit the change is measured from: in a pull request's
workflow, the merge commit's first parent, HEAD^1.
"""

from __future__ import annotations

import argparse
import fnmatch
import io
import json
import os
import re
import subprocess
import sys
import zipfile
from pathlib import Path

# One line, with a reason after a dash: the template's "<why>" is not one.
STATEMENT = re.compile(r"^[ \t>*_-]*connection behaviou?r[*_]*:[*_ \t]*no change[*_]*[ \t]*[-\u2013\u2014][ \t]*(?=.*\w)([^\s<].*)$", re.IGNORECASE | re.MULTILINE)
COMMENT = re.compile(r"<!--.*?(-->|\Z)", re.DOTALL)


def git(folder: Path, *args: str) -> bytes:
    return subprocess.run(["git", "-C", str(folder), *args], check=True, capture_output=True).stdout


def at(folder: Path, commit: str, path: str) -> bytes | None:
    """The file as of `commit`, None when it wasn't there."""
    try:
        return git(folder, "show", f"{commit}:./{path}")
    except subprocess.CalledProcessError:
        return None


def contract_at(folder: Path, commit: str, contract: dict) -> dict:
    """Each contract file's bytes in this SDK's copy as of `commit`; a copy may be a zip that holds it."""
    found = {}
    for name, path in contract.items():
        data = at(folder, commit, path)
        if data is not None and path.endswith(".zip"):
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                data = archive.read(name) if name in archive.namelist() else None
        found[name] = data
    return found


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--table", type=Path, required=True)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", default="HEAD")
    args = parser.parse_args()
    folder = args.table.resolve().parent
    name = args.table.name
    base = git(folder, "merge-base", args.base, args.head).decode().strip()
    guard = json.loads(at(folder, args.head, name) or b"{}")["guard"]
    before = json.loads(at(folder, base, name) or b"{}").get("guard", {})
    sources = {*guard["sources"], *before.get("sources", [])}
    # Paths relative to the table's folder; a rename counts under both names.
    changed = git(folder, "-c", "core.quotePath=false", "diff", "--name-only", "--no-renames", "--relative", base, args.head).decode().splitlines()
    touched = [path for path in changed if any(fnmatch.fnmatchcase(path, glob) for glob in sources)]
    if not touched:
        print("No connection code changed.")
        return 0
    if contract_at(folder, base, before.get("contract", guard["contract"])) != contract_at(folder, args.head, guard["contract"]):
        print("Connection code changed, and the contract it is checked against changed with it.")
        return 0
    said = STATEMENT.search(COMMENT.sub("", os.environ.get("PR_BODY", "").replace("\r", "")))
    if said:
        print(f"Connection code changed; the description says it changes no behaviour: {said.group(1).strip()}")
        return 0
    print("This pull request changes connection code:", *(f"  {path}" for path in touched), sep="\n", file=sys.stderr)
    print(
        "\nIf players see a difference, change the contract and the shared scenarios in couch-netcode-fixtures\n"
        "connection/ first, then take it here. If they don't, add this line to the description:\n\n"
        "  Connection behaviour: no change - <why>\n",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    sys.exit(main())
