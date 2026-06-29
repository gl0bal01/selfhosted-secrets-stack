#!/usr/bin/env bash
# =============================================================================
# generate-secrets.sh — create .env from .env.example with strong secrets.
#
# - Idempotency guard: refuses to overwrite an existing .env (use --force).
# - umask 077 so the file is created private; final chmod 600.
# - DB passwords use `openssl rand -hex 32` (no / or = → URI/shell safe).
# - INFISICAL_ENCRYPTION_KEY: `openssl rand -hex 16` (128-bit).
# - AUTH_SECRET: `openssl rand -base64 32` (not used in a URI → base64 is fine).
# - Values are written via awk/ENVIRON (literal, never through sed) so special
#   characters can never corrupt the output.
# =============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PROJECT_DIR="$(cd -- "${SCRIPT_DIR}/.." >/dev/null 2>&1 && pwd)"
cd "${PROJECT_DIR}"

EXAMPLE_FILE=".env.example"
ENV_FILE=".env"
FORCE=0

for arg in "$@"; do
  case "${arg}" in
    --force) FORCE=1 ;;
    -h|--help)
      echo "Usage: $0 [--force]"
      echo "  --force   Overwrite an existing .env (DESTRUCTIVE: rotates all secrets)."
      exit 0
      ;;
    *) echo "Unknown argument: ${arg}" >&2; exit 2 ;;
  esac
done

if [[ ! -f "${EXAMPLE_FILE}" ]]; then
  echo "ERROR: ${EXAMPLE_FILE} not found in ${PROJECT_DIR}" >&2
  exit 1
fi

if [[ -f "${ENV_FILE}" && "${FORCE}" -ne 1 ]]; then
  echo "ERROR: ${ENV_FILE} already exists. Refusing to overwrite." >&2
  echo "       Rotating master keys can make existing data UNRECOVERABLE." >&2
  echo "       Re-run with --force only if you understand the consequences." >&2
  exit 1
fi

command -v openssl >/dev/null 2>&1 || { echo "ERROR: openssl not found." >&2; exit 1; }

# Generate secrets and export them as GEN_<KEY> for awk's ENVIRON lookup.
# Declare then assign separately so a failed openssl run can't be masked.
GEN_PASSBOLT_DB_ROOT_PASSWORD="$(openssl rand -hex 32)"
GEN_PASSBOLT_DB_PASSWORD="$(openssl rand -hex 32)"
GEN_INFISICAL_DB_PASSWORD="$(openssl rand -hex 32)"
GEN_INFISICAL_ENCRYPTION_KEY="$(openssl rand -hex 16)"
GEN_INFISICAL_AUTH_SECRET="$(openssl rand -base64 32)"
GEN_REDIS_PASSWORD="$(openssl rand -hex 32)"
export GEN_PASSBOLT_DB_ROOT_PASSWORD GEN_PASSBOLT_DB_PASSWORD \
  GEN_INFISICAL_DB_PASSWORD GEN_INFISICAL_ENCRYPTION_KEY GEN_INFISICAL_AUTH_SECRET \
  GEN_REDIS_PASSWORD

SECRET_KEYS="PASSBOLT_DB_ROOT_PASSWORD PASSBOLT_DB_PASSWORD INFISICAL_DB_PASSWORD INFISICAL_ENCRYPTION_KEY INFISICAL_AUTH_SECRET REDIS_PASSWORD"

TMP_FILE="$(mktemp "${PROJECT_DIR}/.env.tmp.XXXXXX")"
trap 'rm -f "${TMP_FILE}"' EXIT

# Walk .env.example; for each secret key, replace the value with the generated
# one (read literally from the environment — no regex substitution of values).
awk -v keys="${SECRET_KEYS}" '
  BEGIN { n = split(keys, a, " "); for (i = 1; i <= n; i++) sk[a[i]] = 1 }
  {
    line = $0
    if (line ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
      key = line; sub(/=.*/, "", key)
      if (key in sk) {
        print key "=" ENVIRON["GEN_" key]
        next
      }
    }
    print line
  }
' "${EXAMPLE_FILE}" > "${TMP_FILE}"

mv -f "${TMP_FILE}" "${ENV_FILE}"
trap - EXIT
chmod 600 "${ENV_FILE}"

echo "Wrote ${ENV_FILE} (chmod 600) with freshly generated secrets."
echo
echo "NEXT STEPS:"
echo "  1. Edit ${ENV_FILE}: set PASSBOLT_DOMAIN, INFISICAL_DOMAIN, ACME_EMAIL,"
echo "     DNS_API_TOKEN, ADMIN_EMAIL, SMTP_*, AGE_RECIPIENT, backup targets."
echo "  2. Back up ${ENV_FILE} OFFLINE — INFISICAL_ENCRYPTION_KEY is the master key."
echo "  3. docker compose build && docker compose up -d"
