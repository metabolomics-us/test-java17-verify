#!/usr/bin/python3
"""Publish a validated, uncompressed portal build from a CI SSH request."""

import fcntl
import io
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

REQUIRED = frozenset(
    {
        "index.html", "admin/index.html",
        "404.html", "changelog.html",
        "connect.html", "setup.html", "status.html", "style.css", "favicon.svg",
        "access-admin.js", "actions.js", "navigation.js", "status.js",
        "access-catalog.json", "federation-catalog.json", "connect.json",
    }
)
# Members a portal build may carry but need not. The access self-service pages ship in
# a later wcmc-mcp release than the host change that allows them, so until then a
# build without them must still publish; once they ship, nothing requires them
# either, so a rollback of the portal cannot be blocked by this list.
OPTIONAL = frozenset(
    {
        "access/index.html", "admin/requests/index.html", "access.js", "access-requests.js",
        # The admin Groups page (email-pattern group access, wcmc-mcp#56).
        "admin/email-groups/index.html", "email-groups.js",
        # The admin permission-sets page.
        "admin/sets/index.html", "access-sets.js",
    }
)
DOC_PAGE = re.compile(r"docs/[a-z0-9-]+/index\.html")
DIRECTORY = re.compile(r"(?:admin(?:/requests|/email-groups|/sets)?|access|docs(?:/[a-z0-9-]+)?)")
HEADER = re.compile(rb"([0-9a-f]{40}) ([1-9][0-9]{0,11})\n")
ARTIFACT_LIMIT = 16 * 1024 * 1024


def stage(source, target):
    data = source.read(ARTIFACT_LIMIT + 1)
    if len(data) > ARTIFACT_LIMIT:
        raise ValueError("portal artifact exceeds the size limit")
    seen = set()
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
        for item in archive:
            name = item.name.removeprefix("./")
            if item.isdir() and (name in {"", "."} or DIRECTORY.fullmatch(name)):
                continue
            if (
                not item.isfile()
                or item.issparse()
                or (name not in REQUIRED and name not in OPTIONAL and not DOC_PAGE.fullmatch(name))
                or name in seen
                or item.size == 0
            ):
                raise ValueError(f"unexpected member in portal artifact: {name!r}")
            path = target / name
            path.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(item) as content, path.open("xb") as output:
                shutil.copyfileobj(content, output)
            seen.add(name)
    if not REQUIRED.issubset(seen):
        raise ValueError("portal artifact is missing required files")


def publish(source, web, state):
    header = HEADER.fullmatch(source.readline(64))
    if header is None:
        raise ValueError("expected a commit SHA and Woodpecker pipeline number")
    commit = header[1].decode("ascii")
    number = int(header[2])
    release = state / "release.json"
    with tempfile.TemporaryDirectory(dir=state) as workspace:
        staging = Path(workspace)
        stage(source, staging)
        with (state / "publish.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if release.exists():
                current = json.loads(release.read_text())
                if number < current["pipeline"]:
                    raise ValueError("refusing to publish an older pipeline")
                if number == current["pipeline"]:
                    if commit != current["commit"]:
                        raise ValueError("pipeline already published a different commit")
                    print(f"Already published {commit}")
                    return
            subprocess.run(
                [
                    "rsync", "--recursive", "--checksum", "--delay-updates",
                    "--delete-delay", "--exclude=/status.json", "--chmod=D0755,F0644",
                    f"{staging}/", f"{web}/",
                ],
                check=True,
            )
            next_release = state / "release.json.next"
            next_release.write_text(json.dumps({"commit": commit, "pipeline": number}) + "\n")
            next_release.replace(release)
    print(f"Published MCP portal commit {commit} from pipeline {number}")


if __name__ == "__main__":
    try:
        publish(sys.stdin.buffer, Path(sys.argv[1]), Path(sys.argv[2]))
    except (ValueError, OSError, tarfile.TarError, subprocess.CalledProcessError) as error:
        sys.exit(f"Portal publication failed: {error}")
