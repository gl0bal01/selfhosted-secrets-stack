#!/usr/bin/env bash
# =============================================================================
# restore.sh — disaster recovery from an age-encrypted backup.
#
# CRITICAL ORDER (why this script exists): Passbolt auto-generates a NEW GPG
# server key on first start if /etc/passbolt/gpg is empty. If that happens,
# every client sees a changed server key and existing data is lost. Therefore
# we restore GPG/JWT keys and import the databases BEFORE the apps ever start.
#
# Prerequisites already in place on the new host:
#   - docker + compose, age
#   - this repo checked out (docker-compose.yml, caddy/)
#   - the age PRIVATE identity available at AGE_IDENTITY_FILE
#
# See docs/RESTORE.md for the full runbook.
# =============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"
cd "${PROJECT_DIR}"

# Read a key from .env WITHOUT `source`-ing it (values may contain spaces).
get_env() {
  [[ -f .env ]] || return 0
  local line; line="$(grep -E "^$1=" .env | tail -n1)" || return 0
  line="${line#*=}"; line="${line%$'\r'}"
  line="${line%\"}"; line="${line#\"}"; line="${line%\'}"; line="${line#\'}"
  printf '%s' "${line}"
}

usage() { echo "Usage: $0 <backup.tar.gz.age> [--identity <age-key-file>]"; }

ARCHIVE_ENC="${1:-}"
[[ -n "${ARCHIVE_ENC}" && -f "${ARCHIVE_ENC}" ]] || { usage; echo "ERROR: backup file not found." >&2; exit 1; }
shift || true

# Precedence: env var > .env default > --identity flag (applied below, wins).
IDENTITY="${AGE_IDENTITY_FILE:-}"
[[ -z "${IDENTITY}" ]] && IDENTITY="$(get_env AGE_IDENTITY_FILE)"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --identity) IDENTITY="$2"; shift 2 ;;
    *) usage; exit 2 ;;
  esac
done
[[ -n "${IDENTITY}" && -f "${IDENTITY}" ]] || { echo "ERROR: age identity file not found (--identity or AGE_IDENTITY_FILE)." >&2; exit 1; }

for bin in docker age tar; do
  command -v "${bin}" >/dev/null 2>&1 || { echo "ERROR: '${bin}' not found." >&2; exit 1; }
done
DC="docker compose"

WORK="$(mktemp -d "${PROJECT_DIR}/restore-XXXXXX")"
cleanup() {
  find "${WORK}" -type f -exec shred -u -z {} + 2>/dev/null || true
  rm -rf "${WORK}"
}
trap cleanup EXIT

echo "[1/8] Decrypting and extracting backup ..."
age -d -i "${IDENTITY}" "${ARCHIVE_ENC}" | tar -xzf - -C "${WORK}"

echo "[2/8] Restoring .env (master keys) ..."
if [[ -f "${WORK}/secrets-stack.env" ]]; then
  if [[ -f .env ]]; then
    echo "      .env already present — leaving it untouched (backup copy at ${WORK}/secrets-stack.env)."
  else
    cp -a "${WORK}/secrets-stack.env" .env
    chmod 600 .env
  fi
fi
PASSBOLT_DB_PASSWORD="$(get_env PASSBOLT_DB_PASSWORD)"
INFISICAL_DB_PASSWORD="$(get_env INFISICAL_DB_PASSWORD)"
PASSBOLT_DOMAIN="$(get_env PASSBOLT_DOMAIN)"
INFISICAL_DOMAIN="$(get_env INFISICAL_DOMAIN)"
: "${PASSBOLT_DB_PASSWORD:?missing in .env}"
: "${INFISICAL_DB_PASSWORD:?missing in .env}"

echo "[3/8] Bringing up databases ONLY ..."
${DC} up -d passbolt-db infisical-db

echo "      Waiting for databases to become healthy ..."
for svc in passbolt-db infisical-db; do
  for i in $(seq 1 60); do
    status="$(${DC} ps --format '{{.Service}} {{.Health}}' 2>/dev/null | awk -v s="${svc}" '$1==s{print $2}')"
    [[ "${status}" == "healthy" ]] && break
    sleep 3
    [[ "${i}" -eq 60 ]] && { echo "ERROR: ${svc} did not become healthy." >&2; exit 1; }
  done
done

echo "[4/8] Importing Passbolt MariaDB dump ..."
# Password via env (MYSQL_PWD — the only password env var the MariaDB client
# reads; MARIADB_PWD does NOT exist), not argv, so it never shows in `ps`.
${DC} exec -T -e MYSQL_PWD="${PASSBOLT_DB_PASSWORD}" passbolt-db \
  mariadb -u passbolt passbolt < "${WORK}/passbolt.sql"

echo "[5/8] Importing Infisical PostgreSQL dump ..."
# ON_ERROR_STOP + single-transaction: fail loudly instead of a half-restored DB.
${DC} exec -T -e PGPASSWORD="${INFISICAL_DB_PASSWORD}" infisical-db \
  psql -v ON_ERROR_STOP=1 --single-transaction -U infisical -d infisical -f - < "${WORK}/infisical.sql"

echo "[6/8] Restoring Passbolt GPG + JWT keys into volumes (BEFORE app start) ..."
# Create the Passbolt container WITHOUT starting it so its named volumes exist
# (and keep them empty) before we populate them.
${DC} create passbolt
# Populate the named volumes via a throwaway container, then fix ownership to
# www-data (uid 33 in the Passbolt image).
# Resolve the ACTUAL named-volume names rather than guessing the compose
# project prefix (which preserves hyphens, e.g. selfhosted-secrets-stack_...).
# Anchor to THIS compose project's prefix so we never match another project's
# same-suffixed volume on a shared host.
# Precedence mirrors docker compose itself: process env > .env > directory
# name; then normalize exactly the way compose-go does (lowercase, REMOVE
# chars outside [a-z0-9_-], trim leading non-alphanumerics).
PROJECT="${COMPOSE_PROJECT_NAME:-$(get_env COMPOSE_PROJECT_NAME)}"
[[ -n "${PROJECT}" ]] || PROJECT="$(basename "${PROJECT_DIR}")"
PROJECT="$(printf '%s' "${PROJECT}" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9_-]//g' -e 's/^[^a-z0-9]*//')"
[[ -n "${PROJECT}" ]] || { echo "ERROR: could not derive compose project name." >&2; exit 1; }
detect_volume() {
  local suffix="$1"
  docker volume ls --format '{{.Name}}' | grep -E "^${PROJECT}_${suffix}\$" | head -n1
}
restore_into_volume() {
  local src="$1" vol="$2"
  [[ -d "${src}" ]] || { echo "WARN: ${src} missing in backup; skipping." >&2; return; }
  [[ -n "${vol}" ]] || { echo "ERROR: could not locate target volume for ${src}." >&2; exit 1; }
  docker run --rm \
    -v "${vol}:/dest" \
    -v "${src}:/src:ro" \
    alpine:3.20 sh -c "rm -rf /dest/* && cp -a /src/. /dest/ && chown -R 33:33 /dest"
}
# Ensure the volumes exist (compose creates them on `up -d` of the DBs above).
restore_into_volume "${WORK}/passbolt-gpg" "$(detect_volume passbolt_gpg)"
restore_into_volume "${WORK}/passbolt-jwt" "$(detect_volume passbolt_jwt)"

echo "[7/8] Starting the full stack ..."
${DC} up -d --build

echo "[8/8] Verification ..."
echo "  - Passbolt GPG server fingerprint (compare against your records):"
${DC} exec -T passbolt \
  gpg --homedir /etc/passbolt/gpg --list-keys --fingerprint 2>/dev/null \
  | grep -A1 'pub' || echo "    (run manually once Passbolt is up)"
echo "  - Infisical status endpoint:"
${DC} exec -T infisical wget -qO- http://127.0.0.1:8080/api/status 2>/dev/null || \
  echo "    (give Infisical ~60s, then: curl https://\${INFISICAL_DOMAIN}/api/status)"

cat <<EOF

RESTORE COMPLETE.
Verify in a browser:
  - https://${PASSBOLT_DOMAIN}        (clients must NOT warn about a changed server key)
  - https://${INFISICAL_DOMAIN}       (log in; confirm a stored secret decrypts)
If clients report a changed Passbolt server key, the GPG volume was NOT restored
correctly — re-run steps 6-7 before anyone logs in. See docs/RESTORE.md.
EOF
