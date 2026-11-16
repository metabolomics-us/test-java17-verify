#!/usr/bin/env python3
"""Publish direct node-exporter observations to existing Kuma push monitors."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import urllib.parse
import urllib.request

TARGETS = [
    (10, 'kvm-node-1', 20), (11, 'kvm-node-3', 22),
    (12, 'kvm-node-4', 23), (13, 'kvm-node-5', 24),
    (14, 'kvm-node-6', 25), (15, 'kvm-node-7', 26),
    (16, 'kvm-node-8', 27), (17, 'kvm-node-9', 28),
    (18, 'kvm-node-10', 29), (19, 'kvm-node-11', 30), (20, 'eclipse', 160),
]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def fetch(url, maximum):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(url, timeout=4) as response:
        body = response.read(maximum + 1)
    if len(body) > maximum:
        raise ValueError('response exceeds limit')
    return body


def observe(host, ip, request=fetch):
    try:
        payload = request(f'http://192.168.5.{ip}:9100/metrics', 2_000_000).decode()
    except Exception:
        return 'down', 'Node exporter unreachable from Whiteale; host availability unverified'
    identities = re.findall(r'^node_uname_info\{([^\n]+)\} 1(?:\.0)?$', payload, re.M)
    if len(identities) != 1 or f'nodename="{host}"' not in identities[0].split(','):
        return 'down', 'Node exporter identity/payload mismatch; host availability unverified'
    return 'up', 'Node exporter reachable with verified identity; not a scheduler readiness check'


def validate_tokens(value):
    expected = {str(target[0]) for target in TARGETS}
    if not isinstance(value, dict) or set(value) != expected:
        raise ValueError('Expected exactly the existing eleven monitor credentials')
    if any(not isinstance(token, str) or not re.fullmatch(r'[A-Za-z0-9_-]{5,128}', token) for token in value.values()):
        raise ValueError('Invalid monitor credential')
    return value


def publish(target, tokens, request=fetch):
    monitor_id, host, ip = target
    status, message = observe(host, ip, request)
    query = urllib.parse.urlencode({'status': status, 'msg': message})
    url = 'https://status.metabolomics.us/api/push/' + tokens[str(monitor_id)] + '?' + query
    try:
        result = json.loads(request(url, 4096))
        if result.get('ok') is not True:
            raise ValueError('Kuma rejected observation')
    except Exception:
        # Never log credential-bearing request URLs or client exception details.
        print(f'{host}: Kuma delivery failed', flush=True)
        return False
    print(f'{host}: {status}: {message}', flush=True)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--tokens', default='/etc/kuma-compute-push/tokens.json')
    args = parser.parse_args()
    try:
        path = Path(args.tokens)
        if path.stat().st_mode & 0o077 or path.stat().st_size > 16384:
            raise ValueError('Credential file must be private and bounded')
        tokens = validate_tokens(json.loads(path.read_text()))
    except Exception:
        print('Private monitor credentials unavailable or invalid; no observations published')
        return 1
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(lambda target: publish(target, tokens), TARGETS))
    return 0 if all(results) else 1


if __name__ == '__main__':
    raise SystemExit(main())
