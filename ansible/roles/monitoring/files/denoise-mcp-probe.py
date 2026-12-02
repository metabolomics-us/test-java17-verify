#!/usr/bin/env python3
"""denoise-mcp-probe.py — is the Denoise MCP endpoint serving, and is it the build we think?

    --parse-file FILE                       an MCP response body -> the JSON-RPC message
    --evaluate [--expect-tool NAME]... [--expect-fingerprint FP]
                                            the two replies -> verdict lines (exit 1 if unhealthy)
    --render [--verdicts FILE] --tools-count N --duration S [--prom PATH]
                                            verdict lines -> node_exporter textfile metrics
    --probe --url URL [--host-header H] ... the two POSTs, then all of the above

There is no /health route on this endpoint: a GET returns 404, and a GET with the
right Accept header opens the MCP stream and never closes, which is the worst
possible thing to do to a liveness probe. Only POST answers. The two calls that
mean something are `tools/list` (is the server serving the tools it advertises)
and `tools/call service_info` (what build is this), which is what
roles/nginx/files/conf.d/denoise-mcp.conf and impossible-mass-denoise's
ops/deploy/README.md tell monitors to use. `--probe` performs them, --parse splits
the reply apart (the transport is Streamable HTTP: a reply may arrive as a bare
JSON body or as an SSE `data:` frame, and the first frame is often the `endpoint`
event that carries the session id, not the answer), and --evaluate/--render turn
the pair into metrics.

Verdicts (one per line, exit 1 if any of them says unhealthy):

    ok                       both replies as expected
    fingerprint:<fp>             service_info's fingerprint, always reported when present
    fingerprint_mismatch:<fp>    it does not equal --expect-fingerprint (only when pinned)
    missing_tool:<name>      an expected tool is not in tools/list
    bad_tools_list           tools/list returned no result.tools list
    bad_service_info         service_info returned no structuredContent
    jsonrpc_error:<code>     the endpoint answered with a JSON-RPC error
    unreachable              --probe could not complete the request

`denoise_mcp_up` is about the endpoint answering correctly. A fingerprint mismatch
leaves it up and drives `denoise_mcp_fingerprint_matches` to 0 instead: a wrong or
unexpected build is a rollout question, not an outage, and paging on it would be
noise. Leave --expect-fingerprint unset (the default) and the probe just publishes
whatever fingerprint the service reports, so a release cannot make it red.

Everything with decision logic is a pure mode, tested offline by
scripts/test-denoise-mcp-probe.sh; --probe is those modes plus two HTTP POSTs.
"""
import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

HELP = {
    "denoise_mcp_up": "1 when tools/list answered with every expected tool",
    "denoise_mcp_service_info_up": "1 when tools/call service_info returned structuredContent",
    "denoise_mcp_tools": "how many tools the endpoint advertises",
    "denoise_mcp_fingerprint": "build fingerprint reported by service_info (labelled)",
    "denoise_mcp_fingerprint_matches": "1 when the reported fingerprint equals the configured pin",
    "denoise_mcp_probe_duration_seconds": "wall time of the probe",
}
UNRECOGNISED = "unrecognised verdict: %s (expected ok, fingerprint[:...], " \
               "fingerprint_mismatch:..., missing_tool:..., bad_tools_list, " \
               "bad_service_info, jsonrpc_error:..., unreachable)"


def extract(body):
    """The JSON-RPC message in an MCP response body, or None.

    Streamable HTTP may answer with the JSON object directly, or with SSE frames.
    In the SSE case the `endpoint` frame (session id) comes first and is not an
    answer, so prefer the frame whose event is `message`, then any frame that
    parses as a JSON-RPC object at all.
    """
    text = body.decode("utf-8", "replace") if isinstance(body, bytes) else body
    try:
        obj = json.loads(text)
        if isinstance(obj, dict):
            return obj
    except ValueError:
        pass
    candidates = []
    event = None
    for line in text.splitlines():
        if line.startswith("event:"):
            event = line[len("event:"):].strip()
        elif line.startswith("data:"):
            data = line[len("data:"):].strip()
            try:
                obj = json.loads(data)
            except ValueError:
                continue
            if isinstance(obj, dict):
                candidates.append((event == "message", "result" in obj or "error" in obj, obj))
            event = None
    for is_message, has_payload, obj in sorted(candidates, key=lambda c: (not c[0], not c[1])):
        return obj
    return None


def parse_file(path):
    with open(path, "rb") as handle:
        obj = extract(handle.read())
    if obj is None:
        sys.stderr.write("denoise-mcp-probe.py: no JSON-RPC message in %s\n" % path)
        return 4
    print(json.dumps(obj, separators=(",", ":"), sort_keys=True))
    return 0


def evaluate(tools_reply, service_reply, expect_tools, expect_fingerprint):
    """Verdict lines: tools/list first, then service_info.

    `ok` means the tool set is right; it is reported even when service_info is
    unhappy, so one broken half never hides the state of the other.
    """
    verdicts = []
    if "error" in tools_reply:
        verdicts.append("jsonrpc_error:%s" % tools_reply["error"].get("code"))
    else:
        tools = (tools_reply.get("result") or {}).get("tools")
        if not isinstance(tools, list):
            verdicts.append("bad_tools_list")
        else:
            names = {t.get("name") for t in tools if isinstance(t, dict)}
            for name in expect_tools:
                if name not in names:
                    verdicts.append("missing_tool:%s" % name)
        if not verdicts:
            verdicts.append("ok")
    if "error" in service_reply:
        verdicts.append("jsonrpc_error:%s" % service_reply["error"].get("code"))
        verdicts.append("bad_service_info")
        return list(dict.fromkeys(verdicts))
    structured = (service_reply.get("result") or {}).get("structuredContent")
    fingerprint = None
    if isinstance(structured, dict):
        # Two shapes, so the probe is right before and after the WCMC contract envelope ships
        # (impossible-mass-denoise #48): the old bare structuredContent.fingerprint, and the new
        # structuredContent.data.fingerprint.
        data = structured.get("data")
        fingerprint = structured.get("fingerprint") or (
            data.get("fingerprint") if isinstance(data, dict) else None)
    if not fingerprint:
        verdicts.append("bad_service_info")
    else:
        # The observed fingerprint is always reported; the mismatch verdict only
        # appears when something is pinned, so an unpinned probe can never go red
        # on a release.
        verdicts.append("fingerprint:%s" % fingerprint)
        if expect_fingerprint and fingerprint != expect_fingerprint:
            verdicts.append("fingerprint_mismatch:%s" % fingerprint)
    return list(dict.fromkeys(verdicts))


def tool_count(tools_reply):
    tools = (tools_reply.get("result") or {}).get("tools")
    return len(tools) if isinstance(tools, list) else 0


def render(verdicts, tools, duration):
    """Prometheus textfile exposition for those verdicts."""
    up, service_up, fingerprint, matches = 1, 1, None, None
    for verdict in verdicts:
        if verdict == "ok":
            continue
        if verdict in ("unreachable", "jsonrpc_error") or verdict.startswith("jsonrpc_error:"):
            # The endpoint is not answering the protocol; neither half is up.
            up, service_up = 0, 0
        elif verdict.startswith("fingerprint:"):
            fingerprint = verdict.split(":", 1)[1]
        elif verdict.startswith("fingerprint_mismatch:"):
            fingerprint = verdict.split(":", 1)[1]
            matches = 0                                   # a rollout question, not an outage
        elif verdict.startswith("missing_tool:") or verdict == "bad_tools_list":
            up = 0                                        # tool set wrong; the endpoint still answers
        elif verdict == "bad_service_info":
            service_up = 0
        else:
            sys.stderr.write("denoise-mcp-probe.py: " + UNRECOGNISED % verdict + "\n")
            return None
    lines = []
    for metric, value in (("denoise_mcp_up", up), ("denoise_mcp_service_info_up", service_up),
                          ("denoise_mcp_tools", tools)):
        lines.append("# HELP %s %s" % (metric, HELP[metric]))
        lines.append("# TYPE %s gauge" % metric)
        lines.append("%s %s" % (metric, value))
    if fingerprint is not None:
        lines.append("# HELP %s %s" % ("denoise_mcp_fingerprint", HELP["denoise_mcp_fingerprint"]))
        lines.append("# TYPE denoise_mcp_fingerprint gauge")
        lines.append('denoise_mcp_fingerprint{fingerprint="%s"} 1' % fingerprint.replace('"', ""))
    if matches is not None:
        lines.append("# HELP %s %s" % ("denoise_mcp_fingerprint_matches",
                                       HELP["denoise_mcp_fingerprint_matches"]))
        lines.append("# TYPE denoise_mcp_fingerprint_matches gauge")
        lines.append("denoise_mcp_fingerprint_matches %d" % matches)
    lines.append("# HELP %s %s" % ("denoise_mcp_probe_duration_seconds",
                                   HELP["denoise_mcp_probe_duration_seconds"]))
    lines.append("# TYPE denoise_mcp_probe_duration_seconds gauge")
    lines.append("denoise_mcp_probe_duration_seconds %s" % duration)
    return "\n".join(lines) + "\n"


def write_prom(text, path):
    """Write the metrics file atomically (node_exporter reads it at any moment)."""
    tmp = path + ".tmp"
    with open(tmp, "w") as handle:
        handle.write(text)
    os.replace(tmp, path)


def post(url, payload, host_header, timeout):
    body = json.dumps(payload).encode()
    headers = {"Content-Type": "application/json",
               "Accept": "application/json, text/event-stream"}
    if host_header:
        headers["Host"] = host_header
    request = urllib.request.Request(url, data=body, headers=headers, method="POST")
    with urllib.request.urlopen(request, timeout=timeout) as response:   # nosec B310 - operator-configured URL
        return extract(response.read())


def probe(args):
    started = time.time()
    tools_args = {"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}}
    info_args = {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                 "params": {"name": "service_info", "arguments": {}}}
    replies = []
    verdicts = []
    for payload in (tools_args, info_args):
        try:
            reply = post(args.url, payload, args.host_header, args.timeout)
        except (urllib.error.URLError, urllib.error.HTTPError, OSError, ValueError) as exc:
            sys.stderr.write("denoise-mcp-probe.py: %s: %s\n" % (args.url, exc))
            verdicts.append("unreachable")
            reply = {}
        replies.append(reply or {})
    if not verdicts:
        verdicts = evaluate(replies[0], replies[1], args.expect_tool or [],
                            args.expect_fingerprint or "")
        tools = tool_count(replies[0])
    else:
        tools = 0
    text = render(verdicts, tools, "%.3f" % (time.time() - started))
    if text is None:
        return 2
    sys.stdout.write(text)
    if args.prom:
        write_prom(text, args.prom)
    return 0 if all(v in ("ok", ) or v.startswith("fingerprint:") for v in verdicts) else 1


def main(argv):
    parser = argparse.ArgumentParser(prog="denoise-mcp-probe.py", description=__doc__.split("\n")[1])
    parser.add_argument("--parse-file", metavar="FILE", help="response body to extract a message from")
    parser.add_argument("--evaluate", action="store_true")
    parser.add_argument("--tools-list", metavar="FILE")
    parser.add_argument("--service-info", metavar="FILE")
    parser.add_argument("--expect-tool", action="append", default=[], metavar="NAME")
    parser.add_argument("--expect-fingerprint", metavar="FP", default="")
    parser.add_argument("--render", action="store_true")
    parser.add_argument("--verdicts", metavar="FILE", help="verdict lines (default: stdin)")
    parser.add_argument("--tools-count", default="0")
    parser.add_argument("--duration", default="0")
    parser.add_argument("--prom", metavar="FILE", help="write metrics here, atomically")
    parser.add_argument("--probe", action="store_true")
    parser.add_argument("--url", metavar="URL")
    parser.add_argument("--host-header", metavar="HOST")
    parser.add_argument("--timeout", type=float, default=10.0)
    args = parser.parse_args([a for a in argv if a != "--"])

    if args.parse_file:
        return parse_file(args.parse_file)
    if args.evaluate:
        if not args.tools_list or not args.service_info:
            parser.error("--evaluate needs --tools-list and --service-info")
        with open(args.tools_list, "rb") as handle:
            tools_reply = extract(handle.read()) or {}
        with open(args.service_info, "rb") as handle:
            service_reply = extract(handle.read()) or {}
        verdicts = evaluate(tools_reply, service_reply, args.expect_tool, args.expect_fingerprint)
        for verdict in verdicts:
            print(verdict)
        return 0 if all(v == "ok" or v.startswith("fingerprint:") for v in verdicts) else 1
    if args.render:
        if args.verdicts:
            with open(args.verdicts) as handle:
                lines = handle.read().splitlines()
        else:
            lines = sys.stdin.read().splitlines()
        text = render([line for line in lines if line.strip()], args.tools_count, args.duration)
        if text is None:
            return 2
        sys.stdout.write(text)
        if args.prom:
            write_prom(text, args.prom)
        return 0
    if args.probe:
        if not args.url:
            parser.error("--probe needs --url")
        return probe(args)
    parser.error("nothing to do: pick --parse-file, --evaluate, --render or --probe")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
