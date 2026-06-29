#!/usr/bin/env bash
# =============================================================================
# CVE-scan every image the stack runs, using Trivy.
# Fails (exit 1) on any HIGH/CRITICAL vulnerability so it can gate CI/deploys.
# Run AFTER `docker compose build` so the custom Caddy image exists locally.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
cd "${SCRIPT_DIR}/.."

# Severity gate (override: SEVERITY=CRITICAL ./scripts/scan.sh)
SEVERITY="${SEVERITY:-HIGH,CRITICAL}"

# Image list comes straight from compose — single source of truth, no manual sync.
mapfile -t IMAGES < <(docker compose config --images 2>/dev/null)
[[ "${#IMAGES[@]}" -gt 0 ]] || { echo "ERROR: no images from 'docker compose config'." >&2; exit 1; }

# Resolve a trivy runner: native binary, else the official container.
if command -v trivy >/dev/null 2>&1; then
  TRIVY=(trivy)
else
  echo "trivy not found locally; using aquasec/trivy container."
  TRIVY=(docker run --rm \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${HOME}/.cache/trivy:/root/.cache/trivy" \
    aquasec/trivy:latest)
fi

rc=0
for img in "${IMAGES[@]}"; do
  echo "==================================================================="
  echo "Scanning ${img} (gate: ${SEVERITY})"
  echo "==================================================================="
  if ! "${TRIVY[@]}" image \
        --scanners vuln \
        --severity "${SEVERITY}" \
        --exit-code 1 \
        --ignore-unfixed \
        "${img}"; then
    echo "!! ${img} has unpatched ${SEVERITY} vulnerabilities"
    rc=1
  fi
done

if [ "${rc}" -ne 0 ]; then
  echo "Scan FAILED: fix or rebuild affected images before deploying."
else
  echo "Scan PASSED: no unfixed ${SEVERITY} vulnerabilities."
fi
exit "${rc}"
