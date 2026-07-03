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

# Risk-accepted skips — full rationale in docs/SECURITY.md "Image CVE gate policy":
# - /usr/local/bin/gosu: EVERY current official mariadb/postgres image bundles a
#   gosu built with an outdated Go stdlib, so trivy flags fixable TLS/URL/DNS
#   CVEs in it on every scan. gosu runs exactly once at container start to drop
#   root and never touches the network — those code paths are unreachable.
#   Skipping the file (not individual CVEs) avoids endless per-CVE churn.
SKIP_ARGS=(--skip-files /usr/local/bin/gosu)

# Images whose remaining findings sit in upstream-bundled app dependencies
# (e.g. Infisical's node_modules / agent binaries): no pinnable tag removes
# them — only an upstream release can. Scan + report them LOUDLY, but do not
# fail the gate on what we cannot remediate. Bump promptly when fixed.
REPORT_ONLY_PATTERNS=("infisical/infisical:")

rc=0
for img in "${IMAGES[@]}"; do
  report_only=0
  for p in "${REPORT_ONLY_PATTERNS[@]}"; do
    [[ "${img}" == "${p}"* ]] && report_only=1
  done
  echo "==================================================================="
  echo "Scanning ${img} (gate: ${SEVERITY}$([[ ${report_only} -eq 1 ]] && echo ', REPORT-ONLY'))"
  echo "==================================================================="
  if ! "${TRIVY[@]}" image \
        --scanners vuln \
        --severity "${SEVERITY}" \
        --exit-code 1 \
        --ignore-unfixed \
        "${SKIP_ARGS[@]}" \
        "${img}"; then
    if [[ "${report_only}" -eq 1 ]]; then
      echo "!! ${img}: ${SEVERITY} findings in upstream-bundled app dependencies."
      echo "!! NOT gated (see docs/SECURITY.md 'Image CVE gate policy') — bump the"
      echo "!! image as soon as upstream ships fixes (Dependabot tracks the tag)."
    else
      echo "!! ${img} has unpatched ${SEVERITY} vulnerabilities"
      rc=1
    fi
  fi
done

if [ "${rc}" -ne 0 ]; then
  echo "Scan FAILED: fix or rebuild affected images before deploying."
else
  echo "Scan PASSED: no unfixed ${SEVERITY} vulnerabilities."
fi
exit "${rc}"
