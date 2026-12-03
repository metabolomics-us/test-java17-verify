#!/usr/bin/env python3
"""Probe each MCP server's health endpoint and write status.json atomically.

Run by mcp-portal-status.timer every 60 s. Stdlib only. Output (read by the
portal's Status page, wcmc-mcp site/src/status.ts):

  {"generated_at": ISO8601, "servers": [
     {"id", "ok", "http_status" (null if unreachable), "version" (null if the
      body has none), "latency_ms" (null if unreachable), "checked_at"}]}

`ok` means HTTP 2xx. Only ids are published, never the probed URL, so no
internal host or port can leak into the public file.
"""
import argparse
import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def probe(entry: dict, timeout: float) -> dict:
    started = time.monotonic()
    http_status = None
    body = b""
    try:
        req = urllib.request.Request(entry["url"], headers={"User-Agent": "mcp-portal-status/1"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            http_status = resp.status
            body = resp.read(65536)
    except urllib.error.HTTPError as e:
        http_status = e.code
        try:
            body = e.read(65536)
        except OSError:
            body = b""
    except (urllib.error.URLError, OSError, ValueError):
        pass
    latency = None if http_status is None else round((time.monotonic() - started) * 1000)
    version = None
    try:
        parsed = json.loads(body)
        if isinstance(parsed, dict) and isinstance(parsed.get("version"), str):
            version = parsed["version"]
    except ValueError:
        pass
    return {
        "id": entry["id"],
        "ok": http_status is not None and 200 <= http_status < 300,
        "http_status": http_status,
        "version": version,
        "latency_ms": latency,
        "checked_at": now_iso(),
    }


def write_atomic(path: str, payload: dict) -> None:
    directory = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".status.", suffix=".tmp", dir=directory)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(payload, f, separators=(",", ":"))
            f.write("\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def main(argv: list) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--config", required=True, help="JSON list of {id, url}")
    ap.add_argument("--out", required=True, help="status.json path")
    ap.add_argument("--timeout", type=float, default=4.0)
    args = ap.parse_args(argv)
    with open(args.config) as f:
        entries = json.load(f)
    servers = [probe(e, args.timeout) for e in entries]
    write_atomic(args.out, {"generated_at": now_iso(), "servers": servers})
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
