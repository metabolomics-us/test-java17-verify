#!/usr/bin/env python3
"""cert-expiry-probe.py -- how many days each certificate on this host has left.

    cert-expiry-probe.py [--live-dir DIR] [--prom PATH] [--required NAME,...]
                         [--warn-days N] [--crit-days N] [--now EPOCH]

Why a probe and not `certbot renew --dry-run` in a timer: renewal success is not
the failure this cluster has actually had. The lineages on this head are split
between DNS-01 (`certbot_dns_certs`) and webroot (`certbot_webroot_lineages`),
and the webroot ones came from `--standalone`, which an unprivileged certbot
cannot do. The certificate does not complain when its authenticator is wrong --
it keeps serving, and it keeps validating, for 90 days, and then TLS breaks on a
Tuesday. Days-remaining is the only signal that is independent of whether the
renewal machinery believes it is working.

Why the metrics come out of `openssl x509 -enddate` rather than Python: the
stdlib cannot read a PEM it is not going to use as a client, `cryptography` is
not in the base install on the head, and `openssl` is guaranteed present because
certbot itself calls it.

Three behaviours this file has to get right, and scripts/test-cert-expiry-probe.sh
holds it to:

  1. ONE BAD CERTIFICATE MUST NOT HIDE THE REST. A lineage whose file cannot be
     parsed gets `cert_parse_error{cert=...} 1` and its own exit path; the other
     lineages are still reported. A probe that dies on the first unreadable file
     is worse than no probe, because the stale file it leaves behind keeps
     reporting the last good days-remaining forever.

  2. NOTHING IS WRITTEN THAT LOOKS HEALTHY WHEN NOTHING WAS READ. If openssl is
     missing or no lineage parsed, the file says `cert_expiry_probe_up 0` and
     carries no per-certificate series, so old series go stale instead of
     continuing to look young.

  3. A REQUIRED LINEAGE THAT DISAPPEARS IS A FINDING. `--required` names are
     emitted as `cert_present{cert=...} 0` rather than being silently absent, so
     "the certificate was deleted/renamed" alerts separately from "the renewal
     stopped working".

--now exists so the days arithmetic and the expired case are testable without
waiting for a certificate to age; the unit does not set it.

Python 3.6-compatible: no f-strings. The head runs this with platform python3.
"""

import argparse
import os
import subprocess
import sys
import time

ENDATE_FORMAT = "%b %d %H:%M:%S %Y GMT"
DAY_SECONDS = 86400.0


def openssl_enddate(cert_path):
    """(enddate_string, error_string). Runs `openssl x509 -enddate -noout`."""
    try:
        completed = subprocess.run(
            ["openssl", "x509", "-in", cert_path, "-noout", "-enddate"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        return "", "openssl could not be run: %s" % exc
    if completed.returncode != 0:
        detail = (completed.stderr or b"").decode("utf-8", "replace").strip()
        return "", "openssl exited %d: %s" % (completed.returncode, detail.splitlines()[0] if detail else "")
    text = (completed.stdout or b"").decode("utf-8", "replace").strip()
    if not text.startswith("notAfter="):
        return "", "unexpected output %r" % text
    return text[len("notAfter="):].strip(), ""


def parse_enddate(text):
    """notAfter string -> unix seconds. `openssl` pads single-digit days with an
    extra space, which time.strptime will not absorb, so normalise whitespace."""
    try:
        return time.mktime(time.strptime(" ".join(text.split()), ENDATE_FORMAT))
    except (ValueError, OverflowError):
        return None


def lineages(live_dir):
    """(sorted [(name, cert_path)], error) for the lineages under live_dir.

    /etc/nginx-style guesses are avoided on purpose: certbot's live/<name>/ is the
    contract, README is a file not a directory, and a directory without cert.pem
    is not a certificate (a half-deleted lineage is exactly that, and it must not
    look like a healthy one).

    The error is returned rather than swallowed because "I could not look" and "I
    looked and they are not there" are different findings. On the head the live tree
    is 0700 certbot:certbot, so a probe account without traverse permission sees an
    empty directory and must not report the absence of every certificate.
    """
    found = []
    try:
        entries = sorted(os.listdir(live_dir))
    except (IOError, OSError) as exc:
        sys.stderr.write("cannot read %s: %s\n" % (live_dir, exc))
        return [], "live dir unreadable: %s" % exc
    for name in entries:
        directory = os.path.join(live_dir, name)
        if not os.path.isdir(directory):
            continue
        cert = os.path.join(directory, "cert.pem")
        if os.path.exists(cert):
            found.append((name, cert))
        else:
            sys.stderr.write("skipped %s: no cert.pem (half-deleted lineage?)\n" % name)
    return found, ""


def collect(live_dir, required, now):
    """[(name, present, days, not_after, parse_error)] for discovered + required names.

    `present` is None when presence could not be established, which emit() renders as
    no cert_present series at all: absence and ignorance have to stay distinguishable,
    because CertLineageMissing (renamed lineage, dead vhost) and CertUnreadable (mode,
    ACL, SELinux) send an operator to different commands.
    """
    discovered, dir_error = lineages(live_dir)
    rows = []
    for name, cert in discovered:
        enddate, error = openssl_enddate(cert)
        if error:
            rows.append((name, 1, None, None, error))
            continue
        epoch = parse_enddate(enddate)
        if epoch is None:
            rows.append((name, 1, None, None, "unparsable notAfter %r" % enddate))
            continue
        rows.append((name, 1, (epoch - now) / DAY_SECONDS, epoch, ""))
    have = set(name for name, _ in discovered)
    for name in required:
        if name not in have:
            # Looked and not there -> present 0 (CertLineageMissing). Could not look ->
            # no presence series, parse_error set (CertUnreadable).
            rows.append((name, None if dir_error else 0, None, None, dir_error))
    return rows


def emit(rows, out):
    """Write the textfile body. Level metrics only; no histograms here."""
    out.write("# HELP cert_expiry_days Days until the certificate stops validating.\n")
    out.write("# TYPE cert_expiry_days gauge\n")
    out.write("# HELP cert_not_after_timestamp Unix seconds of the certificate's notAfter.\n")
    out.write("# TYPE cert_not_after_timestamp gauge\n")
    out.write("# HELP cert_present 1 when a required lineage exists on this host.\n")
    out.write("# TYPE cert_present gauge\n")
    out.write("# HELP cert_parse_error 1 when a lineage's certificate could not be read.\n")
    out.write("# TYPE cert_parse_error gauge\n")
    for name, present, days, not_after, error in rows:
        escaped = name.replace("\\", "\\\\").replace('"', '\\"')
        if present is not None:
            out.write('cert_present{cert="%s"} %d\n' % (escaped, present))
        if days is not None:
            out.write('cert_expiry_days{cert="%s"} %.3f\n' % (escaped, days))
            out.write('cert_not_after_timestamp{cert="%s"} %d\n' % (escaped, int(not_after)))
        out.write('cert_parse_error{cert="%s"} %d\n' % (escaped, 1 if error else 0))
        if error:
            sys.stderr.write("parse error for %s: %s\n" % (name, error))
    healthy = [row for row in rows if row[4] == "" and row[2] is not None]
    out.write("# HELP cert_expiry_probe_up 1 when at least one certificate was read.\n")
    out.write("# TYPE cert_expiry_probe_up gauge\n")
    out.write("cert_expiry_probe_up %d\n" % (1 if healthy else 0))


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--live-dir", default="/etc/letsencrypt/live")
    parser.add_argument("--prom", default="", help="textfile path to write; empty prints to stdout")
    parser.add_argument("--required", default="", help="comma-separated lineage names that must exist")
    parser.add_argument("--warn-days", type=float, default=21.0)
    parser.add_argument("--crit-days", type=float, default=14.0)
    parser.add_argument("--now", type=float, default=None, help="override the clock (tests only)")
    args = parser.parse_args(argv)

    started = time.time()
    now = started if args.now is None else args.now
    required = [name.strip() for name in args.required.split(",") if name.strip()]
    rows = collect(args.live_dir, required, now)

    body = emit_to_string(rows)
    body += "cert_expiry_probe_duration_seconds %.6f\n" % (time.time() - started)
    body += "# HELP cert_expiry_probe_last_success_timestamp When this probe last wrote the file.\n"
    body += "# TYPE cert_expiry_probe_last_success_timestamp gauge\n"
    body += "cert_expiry_probe_last_success_timestamp %d\n" % int(now)

    if not args.prom:
        sys.stdout.write(body)
        return 0

    # Write-then-rename, so node_exporter never reads half a file. The directory is
    # sticky and group-writable (roles/common), so replace rather than append.
    tmp = args.prom + ".tmp"
    try:
        with open(tmp, "w") as handle:
            handle.write(body)
        os.replace(tmp, args.prom)
    except (IOError, OSError) as exc:
        sys.stderr.write("could not write %s: %s\n" % (args.prom, exc))
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return 1

    # Loud on stdout as well, because `systemctl start cert-expiry-probe.service`
    # is the first thing an operator runs when an alert fires, and it should show
    # the answer rather than a bare prompt.
    for name, present, days, _not_after, error in sorted(rows, key=lambda r: (r[2] is None, r[2])):
        if error:
            print("%-42s UNREADABLE (%s)" % (name, error))
        elif days is None:
            print("%-42s MISSING (required, no lineage directory)" % name)
        else:
            state = "CRITICAL" if days < args.crit_days else ("warning" if days < args.warn_days else "ok")
            print("%-42s %7.1f days  %s" % (name, days, state))
    return 0


def emit_to_string(rows):
    import io
    buffer = io.StringIO()
    emit(rows, buffer)
    return buffer.getvalue()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
