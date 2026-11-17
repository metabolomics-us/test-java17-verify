#!/usr/bin/env bash
# woodpecker-server-capability.sh — does THIS woodpecker-server build honour forward-auth?
#
# The problem this answers: /etc/woodpecker/server.env can say
# WOODPECKER_FORWARD_AUTH=true while the running build is stock upstream, which
# does not know that setting. The server starts without complaint, ignores it,
# and every person who passes Cognito is shown Woodpecker's own forge login.
# From outside that looks exactly like "Cognito stopped working" (see
# docs/runbooks/woodpecker-forward-auth.md), and nothing in the unit's status
# says so. Upstream carries no forward-auth flag: cmd/server/flags.go at v3.18.1
# and at v3.20.1 ends at forge-oauth-* / session-expires / prometheus-auth-token,
# and no WOODPECKER_FORWARD_* name exists anywhere in either tree (0 matching
# files over *.go/*.md at both tags). The bare word "forward" does occur in
# unrelated code, so the claim is made on the names: the option set of the pinned
# version is recorded in
# scripts/fixtures/woodpecker-options-<version>.json and
# scripts/test-woodpecker-env-options.sh asserts these three names stay absent
# from it. Only the fork build ships it.
#
# So the check is against the build that will actually run, judged from its own
# `--help`, not against documentation and not against the env file.
#
# USAGE
#   woodpecker-server-capability.sh [--require f1,f2] --help-file FILE
#   woodpecker-server-capability.sh [--require f1,f2] --run CMD [ARG ...]
#
#   --require   comma-separated flag names, without the leading "--".
#               Default: forward-auth,forward-auth-header,forward-auth-forge-token
#               -- the three the role writes into server.env, named after their
#               env vars (WOODPECKER_FORWARD_AUTH, ..._HEADER, ..._FORGE_TOKEN).
#   --help-file Judge captured `--help` output.
#   --run       Run "CMD ... --help" and judge what it printed. The role passes
#               the exec prefix for its runtime, e.g.
#               --run /usr/bin/apptainer exec <sif> /bin/woodpecker-server
#
# OUTPUT AND EXIT
#   supported: <flags>                     0   every required flag is in the build
#   missing: <absent> (present: <found>)   1    the build cannot do forward-auth
#   cannot-judge: <reason>                 2    no help output to read (a failing
#                                              or wrong binary is NOT evidence of
#                                              an unsupported build)
set -uo pipefail

require="forward-auth,forward-auth-header,forward-auth-forge-token"
help_file=""
run_cmd=()

die(){ printf 'cannot-judge: %s\n' "$*"; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --require)    [ $# -ge 2 ] || die "--require needs a value"; require="$2"; shift 2 ;;
    --help-file)  [ $# -ge 2 ] || die "--help-file needs a value"; help_file="$2"; shift 2 ;;
    --run)        shift; run_cmd=("$@"); break ;;
    -h|--usage)   sed -n '2,40p' "$0"; exit 0 ;;
    *)            die "unknown argument: $1" ;;
  esac
done

if [ ${#run_cmd[@]} -eq 0 ] && [ -z "$help_file" ]; then
  die "nothing to judge: pass --help-file FILE or --run CMD [ARG ...]"
fi

text=""
if [ ${#run_cmd[@]} -gt 0 ]; then
  command -v "${run_cmd[0]}" >/dev/null 2>&1 || die "cannot run ${run_cmd[0]}: not found"
  text="$("${run_cmd[@]}" --help 2>&1)" || die "${run_cmd[*]} --help exited non-zero, so the build says nothing"
else
  [ -r "$help_file" ] || die "cannot read $help_file"
  text="$(cat "$help_file")"
fi

[ -n "$text" ] || die "empty --help output"
# A build whose help lists no flags at all is the wrong binary or a truncated
# capture; classifying that as "unsupported" would blame the build for a harness
# fault, so it is reported as unjudgeable instead.
printf '%s\n' "$text" | grep -qE -- '--[a-z][a-z0-9-]*' || die "--help output lists no flags"

present=""; absent=""
IFS=',' read -r -a flags <<< "$require"
for f in "${flags[@]}"; do
  [ -n "$f" ] || continue
  # "--forward-auth" must not be satisfied by "--forward-auth-forge-token", and
  # prose that merely mentions the name must not count either: the flag has to
  # appear as a whole option token, delimited on both sides.
  if printf '%s\n' "$text" | grep -qE -- "(^|[[:space:]])--${f}([[:space:],]|$)"; then
    present="$present $f"
  else
    absent="$absent $f"
  fi
done

if [ -n "$absent" ]; then
  printf 'missing:%s (present:%s)\n' "$absent" "${present:- none}"
  exit 1
fi
printf 'supported:%s\n' "$present"
