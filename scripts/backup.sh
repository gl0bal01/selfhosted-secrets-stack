#!/usr/bin/env bash
# =============================================================================
# backup.sh — encrypted, offsite-safe backup of the secrets stack.
#
# What it protects (losing ANY of these = unrecoverable data):
#   - Passbolt MariaDB dump        (--single-transaction, consistent)
#   - Infisical PostgreSQL dump
#   - Passbolt GPG server keys      (/etc/passbolt/gpg)
#   - Passbolt JWT keys             (/etc/passbolt/jwt)
#   - .env                          (INFISICAL_ENCRYPTION_KEY = master key)
#
# Security model:
#   - Everything is bundled then encrypted with `age` to AGE_RECIPIENT BEFORE
#     it leaves the disk. Only the .age file is ever copied off-box.
#   - Plaintext intermediates are shredded. Staging dir is mode 700, files 600.
#   - The age PRIVATE identity is NEVER stored on the host (kept offline).
# =============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"
cd "${PROJECT_DIR}"   # backup commands rely on running inside the project dir

# --- Load configuration ------------------------------------------------------
# Read specific keys WITHOUT `source`-ing .env: compose-format values may hold
# spaces (e.g. SMTP_FROM_NAME=Secrets Stack) that break `source` under set -e.
[[ -f .env ]] || { echo "ERROR: .env not found in ${PROJECT_DIR}" >&2; exit 1; }
get_env() {
  local line; line="$(grep -E "^$1=" .env | tail -n1)" || return 0
  line="${line#*=}"; line="${line%$'\r'}"
  line="${line%\"}"; line="${line#\"}"; line="${line%\'}"; line="${line#\'}"
  printf '%s' "${line}"
}

AGE_RECIPIENT="$(get_env AGE_RECIPIENT)"
PASSBOLT_DB_PASSWORD="$(get_env PASSBOLT_DB_PASSWORD)"
INFISICAL_DB_PASSWORD="$(get_env INFISICAL_DB_PASSWORD)"
SYNOLOGY_DEST="$(get_env SYNOLOGY_DEST)"
PROTON_RCLONE_REMOTE="$(get_env PROTON_RCLONE_REMOTE)"
RETENTION="$(get_env BACKUP_RETENTION)"; RETENTION="${RETENTION:-14}"
# Optional alerting + verification (all skip silently when unset).
HEALTHCHECK_PING_URL="${HEALTHCHECK_PING_URL:-$(get_env HEALTHCHECK_PING_URL)}"
AGE_VERIFY_IDENTITY="${AGE_VERIFY_IDENTITY:-$(get_env AGE_VERIFY_IDENTITY)}"

: "${AGE_RECIPIENT:?AGE_RECIPIENT must be set in .env}"
: "${PASSBOLT_DB_PASSWORD:?missing}"
: "${INFISICAL_DB_PASSWORD:?missing}"

for bin in docker age shred tar; do
  command -v "${bin}" >/dev/null 2>&1 || { echo "ERROR: '${bin}' not found." >&2; exit 1; }
done

DC="docker compose"

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_ROOT="${PROJECT_DIR}/backups"
STAGE="${BACKUP_ROOT}/stage-${TS}"
ARCHIVE_PLAIN="${BACKUP_ROOT}/secrets-stack-${TS}.tar.gz"
ARCHIVE_ENC="${BACKUP_ROOT}/secrets-stack-${TS}.tar.gz.age"
VERIFIED=0   # set to 1 only once the encrypted archive passes all checks

install -d -m 700 "${BACKUP_ROOT}"
install -d -m 700 "${STAGE}"

# Optional dead-man's-switch ping. Pass "/fail" to signal failure; no arg for
# success. Skips silently when HEALTHCHECK_PING_URL is unset or curl is absent.
healthcheck_ping() {
  local suffix="${1:-}"
  [[ -n "${HEALTHCHECK_PING_URL}" ]] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  curl -fsS --max-time 15 "${HEALTHCHECK_PING_URL}${suffix}" >/dev/null 2>&1 || true
}

cleanup() {
  # Shred any plaintext that may remain, then remove staging.
  if [[ -d "${STAGE}" ]]; then
    find "${STAGE}" -type f -exec shred -u -z {} + 2>/dev/null || true
    rm -rf "${STAGE}"
  fi
  [[ -f "${ARCHIVE_PLAIN}" ]] && shred -u -z "${ARCHIVE_PLAIN}" 2>/dev/null || true
}

# Single EXIT trap: always shred plaintext; ping /fail on any non-zero exit so
# an aborted backup raises the "missing backup" alarm (systemd OnFailure also
# fires, but this covers ad-hoc/manual runs).
on_exit() {
  local rc=$?
  cleanup
  if [[ "${rc}" -ne 0 ]]; then
    # An unverified encrypted archive is unusable; remove it so it can't linger
    # in backups/ and age out a good copy via retention. A verified archive that
    # only failed off-box replication (VERIFIED=1) is kept — it's still valid.
    [[ "${VERIFIED}" -eq 0 ]] && rm -f "${ARCHIVE_ENC}" 2>/dev/null || true
    healthcheck_ping "/fail"
  fi
}
trap on_exit EXIT

echo "[1/6] Dumping Passbolt MariaDB ..."
${DC} exec -T -e MYSQL_PWD="${PASSBOLT_DB_PASSWORD}" passbolt-db \
  mariadb-dump --single-transaction --quick \
  -u passbolt passbolt > "${STAGE}/passbolt.sql"

echo "[2/6] Dumping Infisical PostgreSQL ..."
${DC} exec -T -e PGPASSWORD="${INFISICAL_DB_PASSWORD}" infisical-db \
  pg_dump -U infisical -d infisical > "${STAGE}/infisical.sql"

echo "[3/6] Copying Passbolt GPG + JWT keys ..."
${DC} cp passbolt:/etc/passbolt/gpg "${STAGE}/passbolt-gpg"
${DC} cp passbolt:/etc/passbolt/jwt "${STAGE}/passbolt-jwt"

echo "[4/6] Including config (.env, compose, caddy) ..."
cp -a .env "${STAGE}/secrets-stack.env"
cp -a docker-compose.yml "${STAGE}/docker-compose.yml"
# Copy only the Caddy build inputs (Caddyfile + Dockerfile). Exclude any local
# data/ or config/ a stray `caddy run` may have created — runtime state lives in
# named volumes, not here, and must not bloat the backup.
mkdir -p "${STAGE}/caddy"
cp -a caddy/. "${STAGE}/caddy/"
rm -rf "${STAGE}/caddy/data" "${STAGE}/caddy/config"
chmod -R go-rwx "${STAGE}"

# Fail fast on an empty/truncated dump that still exited 0: a real Passbolt or
# Infisical dump is many KiB (schema alone), so anything under 1 KiB is broken.
for f in passbolt.sql infisical.sql; do
  sz="$(stat -c%s "${STAGE}/${f}" 2>/dev/null || echo 0)"
  [[ "${sz}" -ge 1024 ]] \
    || { echo "ERROR: ${f} is ${sz} bytes (<1KiB) — dump empty/truncated, aborting." >&2; exit 1; }
done

echo "[5/6] Building archive and encrypting to ${AGE_RECIPIENT} ..."
tar -czf "${ARCHIVE_PLAIN}" -C "${STAGE}" .

# Verify the plaintext bundle BEFORE it is shredded: a corrupt or incomplete
# archive must never become the only copy we keep. Confirm the gzip stream is
# readable AND that every critical member is present.
echo "  Verifying archive integrity ..."
ARCHIVE_LIST="$(tar -tzf "${ARCHIVE_PLAIN}")" \
  || { echo "ERROR: plaintext archive is not a readable tar.gz — aborting." >&2; exit 1; }
for member in passbolt.sql infisical.sql passbolt-gpg passbolt-jwt secrets-stack.env; do
  grep -Eq "(^|/)${member}(/|\$)" <<<"${ARCHIVE_LIST}" \
    || { echo "ERROR: backup archive is missing '${member}' — aborting." >&2; exit 1; }
done

age -r "${AGE_RECIPIENT}" -o "${ARCHIVE_ENC}" "${ARCHIVE_PLAIN}"
chmod 600 "${ARCHIVE_ENC}"

# Verify the ENCRYPTED output before we destroy the plaintext: it must be
# non-empty and carry the age header magic on its first line.
[[ -s "${ARCHIVE_ENC}" ]] \
  || { echo "ERROR: encrypted archive ${ARCHIVE_ENC} is empty — aborting." >&2; exit 1; }
read -r AGE_FIRST_LINE < "${ARCHIVE_ENC}" || true
case "${AGE_FIRST_LINE}" in
  age-encryption.org/v1*) : ;;
  *) echo "ERROR: ${ARCHIVE_ENC} missing age header magic — aborting." >&2; exit 1 ;;
esac

# OPTIONAL full round-trip proof. The age PRIVATE identity is normally kept
# OFFLINE, so this only runs when AGE_VERIFY_IDENTITY points to a readable
# verify-only identity: decrypt the archive and re-read the tar stream.
if [[ -n "${AGE_VERIFY_IDENTITY}" ]]; then
  if [[ -r "${AGE_VERIFY_IDENTITY}" ]]; then
    echo "  Verifying decryptability with ${AGE_VERIFY_IDENTITY} ..."
    age -d -i "${AGE_VERIFY_IDENTITY}" "${ARCHIVE_ENC}" | tar -tz >/dev/null \
      || { echo "ERROR: round-trip decrypt/verify of ${ARCHIVE_ENC} failed — aborting." >&2; exit 1; }
  else
    echo "WARN: AGE_VERIFY_IDENTITY set but not readable; skipping round-trip." >&2
  fi
fi

# All checks passed: the encrypted archive is good. Mark verified so a later
# replication failure does not delete it, then shred the plaintext.
VERIFIED=1
shred -u -z "${ARCHIVE_PLAIN}"

echo "[6/6] Replicating encrypted backup off-box ..."
# A configured target that fails to receive the backup is a hard error: an
# offsite-DR backup that never left the host must not look successful.
# No target configured at all is allowed (bootstrap) but warned about loudly.
REPL_FAILED=0
if [[ -z "${SYNOLOGY_DEST}" && -z "${PROTON_RCLONE_REMOTE}" ]]; then
  echo "WARN: no off-box replication target configured (SYNOLOGY_DEST /" >&2
  echo "      PROTON_RCLONE_REMOTE both empty). Backup stays on this host ONLY" >&2
  echo "      — that is not disaster recovery. Configure at least one target." >&2
fi
# Synology (rsync over SSH). Configure SYNOLOGY_DEST + SSH keys first.
if [[ -n "${SYNOLOGY_DEST}" ]]; then
  if command -v rsync >/dev/null 2>&1; then
    rsync -av --chmod=600 "${ARCHIVE_ENC}" "${SYNOLOGY_DEST}/" \
      || { echo "WARN: rsync to Synology failed (check SYNOLOGY_DEST / SSH key)." >&2; REPL_FAILED=1; }
  else
    echo "WARN: rsync not installed; cannot replicate to Synology." >&2; REPL_FAILED=1
  fi
fi
# Proton Drive (rclone). Run `rclone config` to set up PROTON_RCLONE_REMOTE.
if [[ -n "${PROTON_RCLONE_REMOTE}" ]]; then
  if command -v rclone >/dev/null 2>&1; then
    rclone copy "${ARCHIVE_ENC}" "${PROTON_RCLONE_REMOTE}/" \
      || { echo "WARN: rclone to Proton failed (check PROTON_RCLONE_REMOTE)." >&2; REPL_FAILED=1; }
  else
    echo "WARN: rclone not installed; cannot replicate to Proton." >&2; REPL_FAILED=1
  fi
fi

# --- Retention: keep newest N encrypted backups locally ----------------------
echo "Pruning local backups (keeping newest ${RETENTION}) ..."
mapfile -t OLD < <(ls -1t "${BACKUP_ROOT}"/secrets-stack-*.tar.gz.age 2>/dev/null | tail -n +"$((RETENTION + 1))")
if [[ "${#OLD[@]}" -gt 0 ]]; then
  for f in "${OLD[@]}"; do
    shred -u -z "${f}" 2>/dev/null || true
  done
fi

if [[ "${REPL_FAILED}" -ne 0 ]]; then
  echo "ERROR: backup created (${ARCHIVE_ENC}) but off-box replication FAILED." >&2
  exit 1
fi

echo "DONE: ${ARCHIVE_ENC}"
# Success: ping the dead-man's-switch so a MISSING run is what triggers an alert.
healthcheck_ping
