#!/usr/bin/env python3
"""Readiness probe for one denoise node.

usage: denoise-probe.py <base-url> <smoke.json>

smoke.json (data from the deployed commit, never executed) holds
  fingerprint: expected chemistry fingerprint
  request:     JSON body for POST /v1/classify
  expect:      list of possible/impossible booleans, in input order
Exit 0 only when /healthz is 200 with that fingerprint and the tables loaded,
and the smoke request returns exactly the expected verdicts.
"""
import json
import os
import sys
import urllib.request


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """The service is repo code: it must not steer this probe at other local ports."""

    def redirect_request(self, *args, **kwargs):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


def fetch(url, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    with _OPENER.open(req, timeout=10) as resp:
        return resp.status, json.loads(resp.read(1 << 20))


def load_smoke(path):
    """Read smoke.json without following a symlink and without reading more than 64 KiB."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as fh:
        return json.loads(fh.read(65536))


def main(base, smoke_path):
    smoke = load_smoke(smoke_path)
    status, health = fetch(base + "/healthz")
    if status != 200 or health.get("fingerprint") != smoke["fingerprint"]:
        print("healthz mismatch: status %s" % status)
        return 1
    tables = health.get("tables") or {}
    if not tables or not all(str(v).startswith("loaded") for v in tables.values()):
        print("tables not loaded")
        return 1
    status, out = fetch(base + "/v1/classify", smoke["request"])
    got = [ion["possible"] for ion in out.get("ions", [])]
    if status != 200 or out.get("fingerprint") != smoke["fingerprint"] or got != smoke["expect"]:
        print("smoke mismatch: status %s" % status)
        return 1
    print("ok %s fingerprint %s" % (base, smoke["fingerprint"]))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1], sys.argv[2]))
    except Exception as exc:  # any failure to reach or parse is a failed probe
        print("probe failed: %s" % type(exc).__name__)
        sys.exit(1)
