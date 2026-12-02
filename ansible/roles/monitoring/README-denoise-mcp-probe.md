# Denoise MCP endpoint probe

`denoise.mcp.metabolomics.us` is the Streamable HTTP MCP endpoint for the Denoise
mass-spectrum cleaning service (repo `metabolomics-us/impossible-mass-denoise`,
service `denoise-mcp.service`). It has **no `/health` route** and exposes **no
`/metrics`**, so nothing here can be scraped the usual way:

| request on the MCP endpoint | what happens |
| --- | --- |
| `GET /mcp` | 404 - there is no health route |
| `GET /mcp` with `Accept: application/json, text/event-stream` | opens the MCP stream and **stays open** - never let a monitor do this |
| `POST /mcp {"method":"tools/list"}` | answers - this is the liveness probe |
| `POST /mcp {"method":"tools/call","params":{"name":"service_info"}}` | answers with `structuredContent` including the build `fingerprint` (bare, or under `data` in the contract envelope; the probe reads both) - this is the readiness probe |

`denoise-mcp-probe.py` performs those two POSTs on a timer and writes
`/var/lib/node_exporter/textfile_collector/denoise_mcp.prom`, so the endpoint shows
up in Prometheus through node_exporter like every other textfile collector here.
It needs no credentials (the endpoint is public), so there is no env file and no
vault entry.

## Metrics

| metric | meaning |
| --- | --- |
| `denoise_mcp_up` | 1 when `tools/list` answered with every expected tool |
| `denoise_mcp_service_info_up` | 1 when `service_info` returned `structuredContent` |
| `denoise_mcp_tools` | how many tools the endpoint advertises |
| `denoise_mcp_fingerprint{fingerprint="..."}` | the build the endpoint reports |
| `denoise_mcp_fingerprint_matches` | only present when a pin is configured; 0 means a different build is serving this hostname |
| `denoise_mcp_probe_duration_seconds` | wall time of the probe |

A fingerprint mismatch leaves `denoise_mcp_up` at 1 on purpose: an unexpected build
is a rollout question, not an outage. A release should not page anyone.

## Knobs (`group_vars/all/main.yml`)

| variable | default | notes |
| --- | --- | --- |
| `denoise_mcp_probe_url` | `https://denoise.mcp.metabolomics.us/mcp` | probes through nginx, so TLS and the vhost are covered too |
| `denoise_mcp_probe_expected_tools` | `clean_spectrum, clean_batch, explain_ion, service_info` | an extra tool the list does not name is not an error |
| `denoise_mcp_probe_expected_fingerprint` | `""` | empty reports the fingerprint without comparing it; set it to catch a wrong build |
| `denoise_mcp_probe_interval` | `5min` | timer |
| `denoise_mcp_probe_timeout` | `10` | seconds per POST |

## Alerts (`/etc/prometheus/denoise-mcp-alerts.yml`)

- `DenoiseMcpDown` (critical) - `tools/list` failing, or no answer, for 10m.
- `DenoiseMcpServiceInfoDown` (warning) - tools answer but `service_info` does not, for 15m: a tool-level regression.
- `DenoiseMcpFingerprintUnexpected` (warning) - a build nobody pinned, for 30m.
- `DenoiseMcpFingerprintChanged` (info) - the build reported now is one no scrape reported in the last 30m. Resolves on its own; see below for why this exists instead of a pin.
- `DenoiseMcpProbeNotRunning` (warning) - `absent(denoise_mcp_up)` for 30m: the monitor itself is dead, which is not the same as an endpoint being down.

### Why the fingerprint pin is empty by default

`denoise_mcp_probe_expected_fingerprint` ships empty, so a converge writes no
`--expect-fingerprint` flag and `denoise_mcp_fingerprint_matches` is not emitted
at all. A pin is an assertion about the future: it catches a wrong build serving
the hostname, and it also fires on every legitimate release until somebody
updates the pin. That trade is worth making per release, not per converge.

`DenoiseMcpFingerprintChanged` covers the half that matters without it: it says
"a build appeared that was not serving 30m ago", which is true both for a release
(expected, so info) and for something else answering on the hostname (not
expected, so go look). It cannot use `changes()` -- a new fingerprint label value
is a new series, so `changes()` on the old one stays 0 -- and it cannot count the
two builds together, because node_exporter reads the textfile whole and a scrape
carries exactly one fingerprint. It asks instead for a label set that did not
exist 30m ago (`unless ... offset 30m`), gated on a fingerprint having existed
30m ago so that a monitor returning from a half-hour gap is not mistaken for a
release.

To arm the hard expectation instead: set `denoise_mcp_probe_expected_fingerprint`
(vault or `-e`) and converge; `DenoiseMcpFingerprintUnexpected` then fires 30m
after the endpoint serves anything else.

## By hand

```bash
systemctl start denoise-mcp-probe.service          # one run now
journalctl -u denoise-mcp-probe.service --since -1h
cat /var/lib/node_exporter/textfile_collector/denoise_mcp.prom
```

The probe's decision logic is pure and tested offline by
`scripts/test-denoise-mcp-probe.sh` (`--parse-file`, `--evaluate`, `--render`);
`--probe` is those modes plus two HTTP POSTs. The response contract itself is
tested against the real MCP library in impossible-mass-denoise's
`denoise_mcp/tests/test_deploy_contract.py`.
