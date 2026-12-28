#!/usr/bin/env bash
# Back up a GitLab instance that runs with Compose to ./backups/<timestamp>_<gitlab-version>/ on the host.
#
# Online (default, no downtime):
#   - GitLab app backup tar (repos, DB, uploads, CI artifacts/logs, LFS, packages,
#     Pages sites), checksum-checked after the copy
#   - all of /etc/gitlab: gitlab-secrets.json (needed to decrypt CI variables,
#     2FA, runner tokens), gitlab.rb, SSH host keys, trusted certs
#   - GitLab Pages config (/var/opt/gitlab/gitlab-pages)
#   - Runner config (/etc/gitlab-runner: config.toml holds the runner token)
#   - compose.yaml and .env (if any)
#   - MANIFEST.txt (versions, what's inside) and SHA256SUMS
#
# Full (VOLUMES=1, DOWNTIME of ~5 min): everything above, then it stops GitLab and
# the runner, exports their named volumes to volumes/*.tar.gz, and starts them again.
#
# Everything written here is secret (tokens, keys): the folder is owner-only.
#
# Usage: ./backup.sh                 online backup, keeps the newest 5
#        VOLUMES=1 ./backup.sh       full backup with volume export (downtime)
#        KEEP=10 ./backup.sh
#        COMPOSE="docker compose" ./backup.sh     same, on Docker
#
# Expects, next to this script, a compose.yaml with the services `gitlab` and
# `gitlab-runner` (container names: the same). Check the volume names with
# `podman volume ls` and change GITLAB_VOLUMES below if yours are different.
#
# Pruning only ever deletes folders that this script finished (they hold a
# .made-by-backup-sh marker). Manual or older folders in backups/ are never touched.
set -euo pipefail

cd "$(dirname "$0")"
KEEP="${KEEP:-5}"
BACKUP_ROOT="${BACKUP_ROOT:-./backups}"
VOLUMES="${VOLUMES:-0}"
HELPER_IMAGE="${HELPER_IMAGE:-docker.io/library/alpine:3.20}"
MARKER=".made-by-backup-sh"

# Compose command: podman compose by default; override with COMPOSE="docker compose".
read -r -a CMD <<<"${COMPOSE:-podman compose}"
ENGINE="${CMD[0]}"   # podman (or docker) for plain run/inspect calls

GITLAB_VOLUMES=(gitlab-lab_gitlab-config gitlab-lab_gitlab-logs gitlab-lab_gitlab-data gitlab-lab_runner-config)

umask 077
log()  { echo "==> $*"; }
warn() { echo "!!  $*" >&2; }

# One run at a time.
mkdir -p "$BACKUP_ROOT"
LOCK="$BACKUP_ROOT/.backup.lock"
mkdir "$LOCK" 2>/dev/null || { echo "Another backup is running (remove $LOCK if not)" >&2; exit 1; }
trap 'rmdir "$LOCK"' EXIT

running() { local s; s="$("${CMD[@]}" ps --status running --services 2>/dev/null)" || return 1; grep -qx "$1" <<<"$s"; }
running gitlab || { echo "The gitlab service is not running: start it first" >&2; exit 1; }

VERSION="$("${CMD[@]}" exec -T gitlab cat /opt/gitlab/embedded/service/gitlab-rails/VERSION | tr -d '\r\n')"
STAMP="$(date +%Y%m%d-%H%M%S)"
DEST="$BACKUP_ROOT/${STAMP}_${VERSION}"
mkdir -p "$DEST"
log "Backup folder: $DEST (GitLab $VERSION, mode: $([[ $VOLUMES == 1 ]] && echo full || echo online))"

# --- 1. GitLab app backup -----------------------------------------------------
log "Creating GitLab backup inside the container"
# STRATEGY=copy avoids 'file changed as we read it' errors on a live instance.
"${CMD[@]}" exec -T gitlab gitlab-backup create STRATEGY=copy

TAR="$("${CMD[@]}" exec -T gitlab sh -c 'ls -1t /var/opt/gitlab/backups/*_gitlab_backup.tar | head -n1' | tr -d '\r')"
[[ -n "$TAR" ]] || { echo "No backup tar found" >&2; exit 1; }
TAR_NAME="$(basename "$TAR")"
log "Copying $TAR_NAME"
"${CMD[@]}" cp "gitlab:$TAR" "$DEST/"

SUM_IN="$("${CMD[@]}" exec -T gitlab sha256sum "$TAR" | awk '{print $1}')"
SUM_OUT="$(shasum -a 256 "$DEST/$TAR_NAME" | awk '{print $1}')"
[[ "$SUM_IN" == "$SUM_OUT" ]] || { echo "Checksum mismatch for $TAR_NAME" >&2; exit 1; }
tar -tf "$DEST/$TAR_NAME" > "$DEST/.tar-list"
for item in backup_information.yml db/database.sql.gz; do
  grep -Eq "^(\./)?${item}\$" "$DEST/.tar-list" || { echo "$TAR_NAME has no $item" >&2; exit 1; }
done
log "Archive checksum matches the container copy; db and backup_information present"

# --- 2. GitLab config, secrets, SSH host keys, Pages config ----------------------
log "Copying /etc/gitlab and the Pages config"
"${CMD[@]}" cp gitlab:/etc/gitlab "$DEST/etc-gitlab"
"${CMD[@]}" cp gitlab:/var/opt/gitlab/gitlab-pages "$DEST/gitlab-pages"
[[ -f "$DEST/etc-gitlab/gitlab-secrets.json" ]] || { echo "gitlab-secrets.json missing" >&2; exit 1; }

# --- 3. Runner config ----------------------------------------------------------
if running gitlab-runner; then
  log "Copying /etc/gitlab-runner (config.toml holds the runner token)"
  "${CMD[@]}" cp gitlab-runner:/etc/gitlab-runner "$DEST/runner-config"
else
  warn "gitlab-runner is not running: runner config NOT copied (VOLUMES=1 still exports its volume)"
fi

# --- 4. Compose files on the host ------------------------------------------------------
log "Copying compose.yaml and .env"
cp -p compose.yaml "$DEST/"
if [[ -f .env ]]; then cp -p .env "$DEST/"; fi

# --- 5. Optional: export every named volume (downtime) ------------------------------
if [[ "$VOLUMES" == 1 ]]; then
  restart_all() {
    log "Starting GitLab and the runner again"
    "${CMD[@]}" start || warn "podman compose start failed"
  }
  log "Stopping GitLab and the runner (running CI jobs will be killed)"
  trap 'restart_all; rmdir "$LOCK"' EXIT
  "${CMD[@]}" stop

  mkdir -p "$DEST/volumes"
  for vol in "${GITLAB_VOLUMES[@]}"; do
    if ! "$ENGINE" volume inspect "$vol" >/dev/null 2>&1; then warn "volume $vol not found, skipped"; continue; fi
    log "Exporting volume $vol"
    # The app backup tars inside gitlab-data are already copied above: skip them.
    "$ENGINE" run --rm -v "$vol:/vol:ro" "$HELPER_IMAGE" \
      tar -C /vol --exclude='./backups/*_gitlab_backup.tar' -czf - . > "$DEST/volumes/$vol.tar.gz"
    tar -tzf "$DEST/volumes/$vol.tar.gz" > /dev/null
  done

  restart_all
  trap 'rmdir "$LOCK"' EXIT
  log "Waiting for GitLab to report healthy (up to 10 min)"
  for _ in $(seq 60); do
    [[ "$("$ENGINE" inspect -f '{{.State.Health.Status}}' gitlab 2>/dev/null)" == healthy ]] && { log "GitLab is healthy"; break; }
    sleep 10
  done
fi

# --- 6. Manifest, checksums, permissions --------------------------------------------
{
  echo "Created:       $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "Mode:          $([[ $VOLUMES == 1 ]] && echo 'full (volumes exported)' || echo online)"
  echo "GitLab:        $VERSION ($("$ENGINE" inspect -f '{{.Config.Image}}' gitlab 2>/dev/null))"
  echo "Runner:        $("$ENGINE" inspect -f '{{.Config.Image}}' gitlab-runner 2>/dev/null || echo 'not found')"
  echo "Engine:        $("$ENGINE" --version)"
  echo "Git repo:      $(git rev-parse --short HEAD 2>/dev/null || echo n/a)$(git diff --quiet 2>/dev/null || echo ' (uncommitted changes)')"
  echo "App backup:    $TAR_NAME (sha256 $SUM_OUT)"
  echo
  echo "Contents:"
  (cd "$DEST" && ls -1A | grep -v '^\.tar-list$' | sed 's/^/  /')
} > "$DEST/MANIFEST.txt"
rm -f "$DEST/.tar-list"
(cd "$DEST" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 shasum -a 256 > SHA256SUMS)
chmod -R go-rwx "$DEST"
touch "$DEST/$MARKER"

# --- 7. Prune: only folders this script completed ------------------------------------
log "Pruning: keeping the newest $KEEP folders made by backup.sh"
# (macOS ships bash 3.2: no mapfile.) Folder names start with the timestamp, so a
# reverse name sort is newest first.
n=0
for d in "$BACKUP_ROOT"/*/; do if [[ -f "$d$MARKER" ]]; then echo "${d%/}"; fi; done | sort -r |
while IFS= read -r old; do
  n=$((n + 1))
  if (( n > KEEP )); then log "Removing $old"; rm -rf "$old"; fi
done

log "Done: $DEST ($(du -sh "$DEST" | awk '{print $1}'))"
cat "$DEST/MANIFEST.txt"
