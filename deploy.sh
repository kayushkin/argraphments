#!/usr/bin/env bash
set -euo pipefail

# One shared gate decides whether this tree may be deployed (main clone, default
# branch, clean, pushed, not behind, and the same for every tree the build reads).
# It lives in healthcheck/scripts/deploy-gate.sh. Do not inline or copy it.
( cd "$(dirname "$0")" && "$HOME/bin/deploy-gate" check )

# Builds argraphments, installs the binary AND the systemd unit, restarts the
# service, and refuses to report success unless the thing actually answers.
#
# It replaces update-argraphments.sh, which rsync'd this tree over ssh to a
# remote "kayushkin.com" and rebuilt it there under ~/argraphments. That remote
# is this box, and ~/argraphments no longer exists -- but the live unit still
# pointed at it as WorkingDirectory/EnvironmentFile, so systemd could not chdir
# or read the env and failed every start with an opaque `result: resources`.
# Restart=always + RestartSec=3 turned that into a silent crash loop that ran up
# 838,924 restarts before anyone looked. The in-repo unit template had been
# corrected months earlier; nothing ever copied it onto the live unit.
#
# Hence the rule this script enforces: the unit template in this repo is the
# single source of truth, and deploying installs it. The live unit cannot drift
# from the template without the next deploy pulling it back.

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
UNIT_NAME="argraphments.service"
REPO_UNIT="$REPO_DIR/$UNIT_NAME"
LIVE_UNIT="/etc/systemd/system/$UNIT_NAME"

cd "$REPO_DIR"

# mise's shim re-reads its config from CWD and will not exec go from an
# untrusted path; resolve the real binary the way the build guard does.
export PATH="$HOME/.local/share/mise/shims:$PATH"

[ -f "$REPO_UNIT" ] || { echo "ERROR: no unit template at $REPO_UNIT"; exit 1; }

# Everything the deploy needs is already declared in the unit. Read it from
# there rather than restating it here -- a second copy is a second thing to
# drift. (A sibling repo's deploy.sh hardcoded a BIN_NAME it had inherited from
# the repo it was cloned from, and would have overwritten another live service's
# binary.)
unit_field() { grep -E "^$1=" "$REPO_UNIT" | head -1 | cut -d= -f2-; }
BINARY_PATH="$(unit_field ExecStart)"
BINARY_NAME="$(basename "$BINARY_PATH")"
WORK_DIR="$(unit_field WorkingDirectory)"
LISTEN_ADDRESS="$(grep -E '^Environment=ARGRAPHMENTS_ADDR=' "$REPO_UNIT" | head -1 | cut -d= -f3)"
PORT="${LISTEN_ADDRESS##*:}"
# The auth-store settings are host-local: a root-only drop-in beside the live
# unit, never this repo. The service reads both model keys from auth-store.
SECRETS_DROP_IN="$LIVE_UNIT.d/auth-store.conf"

echo "==> Unit declares:"
echo "    ExecStart         = $BINARY_PATH"
echo "    WorkingDirectory  = $WORK_DIR"
echo "    ARGRAPHMENTS_ADDR = $LISTEN_ADDRESS"
echo "    secrets drop-in   = $SECRETS_DROP_IN"

# Preflight the two paths systemd will need. Both were wrong on the live unit for
# months, and systemd reports either as `result: resources` with no clue which --
# so check them here, where we can say which one is missing, before we restart
# anything. This is the check that would have caught the crash loop on day one.
echo "==> Preflight..."
[ -d "$WORK_DIR" ]  || { echo "ERROR: WorkingDirectory $WORK_DIR does not exist -- systemd cannot chdir and will crash-loop"; exit 1; }
[ -n "$PORT" ] || { echo "ERROR: the unit sets no Environment=ARGRAPHMENTS_ADDR=host:port, so there is nothing to check after the restart"; exit 1; }
for variable in ARGRAPHMENTS_AUTH_STORE_URL ARGRAPHMENTS_AUTH_STORE_TOKEN ARGRAPHMENTS_ANTHROPIC_CREDENTIAL_ID ARGRAPHMENTS_OPENAI_CREDENTIAL_ID; do
  sudo grep -q "^Environment=$variable=." "$SECRETS_DROP_IN" 2>/dev/null \
    || { echo "ERROR: $SECRETS_DROP_IN does not set $variable -- the service would refuse to start"; exit 1; }
done
echo "    WorkingDirectory exists; the drop-in sets all four auth-store settings"

echo "==> Building $BINARY_NAME..."
go build -o "$BINARY_NAME" .
echo "    built: $(ls -lh "$BINARY_NAME" | awk '{print $5}')"

# Checked BEFORE the install, for the same reason the smokes are: an unidentifiable
# binary compiles perfectly and reads clean in the log, so installing first would put
# it in front of live sessions and only then tell us it cannot be traced to a commit.
echo "==> Checking provenance..."
buildinfo="$(go version -m "$BINARY_NAME")"
vcs_revision="$(printf '%s\n' "$buildinfo" | awk -F= '$1 ~ /[[:space:]]vcs\.revision$/ {{print $2}}')"
vcs_modified="$(printf '%s\n' "$buildinfo" | awk -F= '$1 ~ /[[:space:]]vcs\.modified$/ {{print $2}}')"
if [ -z "$vcs_revision" ]; then
    echo "    REFUSING TO INSTALL: this binary carries no vcs.revision, so nothing can tie" >&2
    echo "    it back to a commit. 'go build' writes no VCS stamp when it cannot find a .git" >&2
    echo "    DIRECTORY, and it does not fail when that happens -- not even with -buildvcs=true." >&2
    echo "    The usual cause is building from a git worktree, whose .git is a pointer file." >&2
    echo "    Build from a real clone or checkout instead." >&2
    exit 1
fi
echo "    vcs.revision=$vcs_revision"
if [ "$vcs_modified" = "true" ]; then
    echo "    WARNING: built from a DIRTY tree (vcs.modified=true). $vcs_revision names the" >&2
    echo "    commit this binary was built NEAR, not the source it was built FROM, and that" >&2
    echo "    source is not recoverable from any commit. Commit first for a reproducible build." >&2
fi

# Gate on vet, not `go test ./...`. TestYouTubeImportAPI calls the live YouTube
# API and fails with "rate limited" on a perfectly good tree; a deploy gate that
# goes red for reasons unrelated to the deploy is one people learn to ignore. vet
# still typechecks the test files, so a test that stops compiling is caught here.
echo "==> Vetting..."
go vet ./...
echo "    vet clean"

echo "==> Installing unit -> $LIVE_UNIT..."
if sudo cmp -s "$REPO_UNIT" "$LIVE_UNIT" 2>/dev/null; then
  echo "    live unit already matches the template"
else
  echo "    live unit differs from the template (or is absent) -- installing:"
  sudo diff "$LIVE_UNIT" "$REPO_UNIT" 2>/dev/null | sed 's/^/      /' || true
  sudo cp "$REPO_UNIT" "$LIVE_UNIT"
fi
sudo systemctl daemon-reload

# Stage next to the target and rename into place. A plain `cp` over the live
# binary fails with ETXTBSY ("text file busy") because the running service still
# has it open for execution; rename(2) is atomic, swaps the inode, and leaves the
# running process on the old one until we restart it below. Same filesystem, so
# the mv cannot degrade into a copy.
echo "==> Installing binary -> $BINARY_PATH..."
sudo cp "$BINARY_NAME" "$BINARY_PATH.new"
sudo chmod 755 "$BINARY_PATH.new"
sudo mv "$BINARY_PATH.new" "$BINARY_PATH"

echo "==> Restarting $UNIT_NAME..."
sudo systemctl reset-failed "$UNIT_NAME" 2>/dev/null || true
sudo systemctl restart "$UNIT_NAME"

# Poll for readiness; do not sleep and hope. A fixed sleep either races a slow
# start (deploy.sh exits 1 on a good binary it has already installed, which is
# indistinguishable from reporting no deploys at all) or pads every good deploy.
echo "==> Waiting for :$PORT to answer..."
READY_TIMEOUT=45
for i in $(seq 1 "$READY_TIMEOUT"); do
  if curl -fsS --max-time 5 "http://localhost:$PORT/" >/dev/null 2>&1; then
    echo "    ready after ${i}s"
    break
  fi
  if ! systemctl is-active --quiet "$UNIT_NAME"; then
    echo "ERROR: $UNIT_NAME died while starting up"
    sudo journalctl -u "$UNIT_NAME" -n 30 --no-pager
    exit 1
  fi
  if [ "$i" -eq "$READY_TIMEOUT" ]; then
    echo "ERROR: $UNIT_NAME still not answering :$PORT after ${READY_TIMEOUT}s"
    sudo journalctl -u "$UNIT_NAME" -n 30 --no-pager
    exit 1
  fi
  sleep 1
done

# Smoke the two halves of the sign-in rule. The page shell is public and is
# read from static/dist under the WorkingDirectory the unit just handed it; the
# API answers an anonymous caller 401 with the sign-in page sign-in-store named.
# A 200 here would mean the API is open to anyone, so it fails the deploy.
echo "==> Smoke test..."
PAGE_STATUS="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "http://localhost:$PORT/argraphments/")"
[ "$PAGE_STATUS" = 200 ] || { echo "ERROR: the page shell answered $PAGE_STATUS, want 200"; exit 1; }
echo "    /argraphments/ answered 200"
API_BODY_FILE="$(mktemp)"
trap 'rm -f "$API_BODY_FILE"' EXIT
API_STATUS="$(curl -sS -o "$API_BODY_FILE" -w '%{http_code}' --max-time 10 "http://localhost:$PORT/api/transcripts")"
[ "$API_STATUS" = 401 ] || { echo "ERROR: an anonymous GET /api/transcripts answered $API_STATUS, want 401"; exit 1; }
grep -q '"sign_in_page_url":"https://' "$API_BODY_FILE" \
  || { echo "ERROR: the 401 names no sign-in page; got: $(head -c 200 "$API_BODY_FILE")"; exit 1; }
echo "    anonymous /api/transcripts answered 401 with a sign-in page"

# is-active is the last word: a unit that is up now but scheduled to restart is
# not a successful deploy.
systemctl is-active --quiet "$UNIT_NAME" || { echo "ERROR: $UNIT_NAME is not active"; exit 1; }
RESTARTS="$(systemctl show "$UNIT_NAME" -p NRestarts --value)"
echo "    $UNIT_NAME active, NRestarts=$RESTARTS"
echo "    smoke test OK"

# The vhost is what puts argraphments.com on the internet: TLS, the HTTP->HTTPS
# redirect, the ACME challenge root and the 50M upload limit the audio uploads
# need. It is part of the deploy, not something to hand-edit in /etc/nginx — a
# vhost no repo tracks survives only as long as this box does.
echo "==> Installing nginx vhost..."
./deploy/nginx/install.sh

echo "==> Done."

# Last act: write this deploy to repo-store's ledger, so the next agent sees what is live.
# Pass the revision read from the binary built above, so the row names what went
# out rather than the commit the check saw.
( cd "$(dirname "$0")" && DEPLOY_GATE_BUILT_REVISION="$vcs_revision" DEPLOY_GATE_BUILT_MODIFIED="$vcs_modified" "$HOME/bin/deploy-gate" record )
