#!/usr/bin/env bash
#
# test-flasheic-deploy-run.sh -- run the REAL rendered flasheic-deploy-run
# against a real temporary git repo and a recording deploy.sh (a real script
# that logs its argv), and assert the order of deploy.sh calls:
#   already current : --verify, --site (once each, nothing else)
#   normal          : --build, --roll, --verify, --site
#   --site fails    : the run fails and --rollback is NOT called
#   roll fails      : --rollback is called and --site is not
#   no --site yet   : the site step is skipped, the deploy succeeds
# Needs jinja2 (ships with ansible); skips like the other tool-dependent tests.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TPL="$ROOT/ansible/roles/flasheic_deploy/templates/flasheic-deploy-run.j2"
ok=0; bad=0
good(){ ok=$((ok+1)); echo "  ok: $*"; }
nope(){ bad=$((bad+1)); echo "  FAIL: $*"; }

if ! python3 -c 'import jinja2' 2>/dev/null; then
  if [ "${STRICT_TOOLS:-0}" = "1" ]; then echo "FAIL: jinja2 missing"; exit 1; fi
  echo "SKIP: jinja2 not installed"; exit 0
fi
if ! command -v flock >/dev/null 2>&1; then
  if [ "${STRICT_TOOLS:-0}" = "1" ]; then echo "FAIL: flock missing"; exit 1; fi
  echo "SKIP: flock not installed (the script under test takes a flock)"; exit 0
fi
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

render(){ # render <dir> -> $T/run.sh
  python3 - "$TPL" "$1" > "$T/run.sh" <<'PY'
import sys, jinja2
tpl, d = sys.argv[1:3]
env = jinja2.Environment(trim_blocks=True, keep_trailing_newline=True)
print(env.from_string(open(tpl).read()).render(
    ansible_managed="test", flasheic_deploy_dir=d,
    flasheic_deploy_repo=d + "/origin.git",
    flasheic_deploy_current_sif=d + "/sif/current.sif",
    flasheic_deploy_lock=d + "/lock"), end="")
PY
}

# <name> <with_site:1|0> -> builds $T/<name>/ with origin.git + repo + sif
scenario(){
  local d="$T/$1"; mkdir -p "$d/sif" "$d/work"
  git init -q --bare -b main "$d/origin.git"
  git -C "$d/work" init -q -b main
  git -C "$d/work" config user.email t@t; git -C "$d/work" config user.name t
  mkdir -p "$d/work/deploy/whiteale"
  cat > "$d/work/deploy/whiteale/deploy.sh" <<'DS'
#!/usr/bin/env bash
echo "$1" >> "$CALLS"
[ "$1" = "${FAIL_ON:-}" ] && exit 1
exit 0
DS
  if [ "$2" = 1 ]; then echo '# --site) do_site ;;' >> "$d/work/deploy/whiteale/deploy.sh"; fi
  chmod +x "$d/work/deploy/whiteale/deploy.sh"
  git -C "$d/work" add -A; git -C "$d/work" commit -q -m c
  git -C "$d/work" push -q "$d/origin.git" main
  git clone -q --no-checkout "$d/origin.git" "$d/repo"
  SHA=$(git -C "$d/work" rev-parse HEAD)
  render "$d"
  bash -n "$T/run.sh" || nope "rendered script has a syntax error"
}
run(){ # run <scenario> -> sets CALLS file, RC
  CALLS="$T/$1/calls"; : > "$CALLS"; export CALLS
  bash "$T/run.sh" "$SHA" > "$T/$1/out" 2>&1; RC=$?
}
calls(){ tr '\n' ' ' < "$CALLS" | sed 's/ $//'; }
expect(){ # expect <label> <rc> <calls>
  if [ "$RC" = "$2" ] && [ "$(calls)" = "$3" ]; then good "$1 (rc=$RC: $(calls))"
  else nope "$1: rc=$RC calls='$(calls)', want rc=$2 calls='$3'"; sed 's/^/        /' "$T/$curr/out"; fi
}

curr=current; scenario current 1
ln -s "$T/current/sif/flasheic-20261115T000000Z-${SHA:0:12}.sif" "$T/current/sif/current.sif"
touch "$T/current/sif/flasheic-20261115T000000Z-${SHA:0:12}.sif"
run current; expect "already current verifies then releases the site" 0 "--verify --site"

curr=normal; scenario normal 1
ln -s "$T/normal/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif" "$T/normal/sif/current.sif"
touch "$T/normal/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif"
run normal; expect "normal deploy order" 0 "--build --roll --verify --site"

curr=sitefail; scenario sitefail 1
ln -s "$T/sitefail/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif" "$T/sitefail/sif/current.sif"
touch "$T/sitefail/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif"
FAIL_ON=--site run sitefail; expect "failing --site fails the run without --rollback" 1 "--build --roll --verify --site"
unset FAIL_ON

curr=rollfail; scenario rollfail 1
ln -s "$T/rollfail/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif" "$T/rollfail/sif/current.sif"
touch "$T/rollfail/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif"
FAIL_ON=--roll run rollfail; expect "failing --roll rolls back and skips the site" 1 "--build --roll --rollback"
unset FAIL_ON

curr=nosite; scenario nosite 0
ln -s "$T/nosite/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif" "$T/nosite/sif/current.sif"
touch "$T/nosite/sif/flasheic-20250101T000000Z-aaaaaaaaaaaa.sif"
run nosite; expect "a deploy.sh without --site skips the site" 0 "--build --roll --verify"

# superseded: the asked sha is an ancestor of main's tip -> exit 0, no deploy.sh call
curr=superseded; scenario superseded 1
OLD=$SHA
git -C "$T/superseded/work" commit -q --allow-empty -m newer
git -C "$T/superseded/work" push -q "$T/superseded/origin.git" main
SHA=$OLD run superseded; expect "an ancestor of the tip is superseded, nothing is deployed" 0 ""

# refused: a sha that is not on origin/main at all -> exit 65, no deploy.sh call
curr=refused; scenario refused 1
git -C "$T/refused/work" checkout -q -b unrelated
git -C "$T/refused/work" commit -q --allow-empty -m unpushed
SHA=$(git -C "$T/refused/work" rev-parse HEAD)
git -C "$T/refused/repo" fetch -q "$T/refused/work" unrelated
run refused; expect "a sha that is not on main is refused" 65 ""

[ "$bad" -eq 0 ] && { echo "test-flasheic-deploy-run.sh: ok ($ok)"; exit 0; }
echo "test-flasheic-deploy-run.sh: FAILED ($bad)"; exit 1
