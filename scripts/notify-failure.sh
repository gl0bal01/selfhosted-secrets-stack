#!/usr/bin/env bash
# =============================================================================
# notify-failure.sh — fire an alert when the secrets-stack backup fails.
#
# Invoked by systemd (secrets-backup-failure.service via OnFailure=). Kept
# dependency-light: needs only bash + curl. If neither NTFY_URL nor
# HEALTHCHECK_PING_URL is configured in .env (or curl is missing), it just
# logs to the journal so the failure is still visible in `journalctl`.
# =============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"
cd "${PROJECT_DIR}"

# Read a single key from .env WITHOUT sourcing it (quote-safe) — same pattern
# as scripts/backup.sh. Missing .env or key yields an empty string.
get_env() {
  [[ -f .env ]] || return 0
  local line; line="$(grep -E "^$1=" .env | tail -n1)" || return 0
  line="${line#*=}"; line="${line%$'\r'}"
  line="${line%\"}"; line="${line#\"}"; line="${line%\'}"; line="${line#\'}"
  printf '%s' "${line}"
}

HOST="$(hostname)"
MSG="secrets-stack backup FAILED on ${HOST} at $(date -Is)"

NTFY_URL="$(get_env NTFY_URL)"
HEALTHCHECK_PING_URL="$(get_env HEALTHCHECK_PING_URL)"

sent=0
if command -v curl >/dev/null 2>&1; then
  # ntfy.sh-style push (topic URL). Tolerates any 2xx; never aborts on error.
  if [[ -n "${NTFY_URL}" ]]; then
    curl -fsS --max-time 15 \
      -H "Title: secrets-stack backup failed" \
      -H "Priority: urgent" \
      -H "Tags: warning,backup" \
      -d "${MSG}" "${NTFY_URL}" >/dev/null 2>&1 && sent=1 || true
  fi
  # Healthchecks.io-style dead-man's-switch: hit the /fail endpoint.
  if [[ -n "${HEALTHCHECK_PING_URL}" ]]; then
    curl -fsS --max-time 15 --data-raw "${MSG}" \
      "${HEALTHCHECK_PING_URL}/fail" >/dev/null 2>&1 && sent=1 || true
  fi
fi

if [[ "${sent}" -eq 0 ]]; then
  echo "${MSG} (no NTFY_URL/HEALTHCHECK_PING_URL set or curl missing)" >&2
fi
