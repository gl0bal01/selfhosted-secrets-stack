# =============================================================================
# Patched Passbolt CE image.
#
# The upstream tag is pinned by digest for immutability, then patched at build
# time: whenever the upstream image lags behind Debian security fixes (e.g. the
# util-linux CVE-2026-53612..53615 family, fixed in 2.41.5-0+deb13u1), the
# apt upgrade below pulls the patched packages so the CVE gate stays green
# without un-pinning the base. docker-compose.yml builds this as
# secrets-stack/passbolt:<version>.
#
# Keep ARG PASSBOLT_VERSION and the digest in FROM in sync when bumping
# (re-resolve with `docker buildx imagetools inspect passbolt/passbolt:<tag>`).
# =============================================================================

ARG PASSBOLT_VERSION=5.15.0-1-ce

FROM passbolt/passbolt:${PASSBOLT_VERSION}@sha256:c6bcb02b342759e8f5479bf052d07e7387a28cbfb73b3e7625df0350f244d0fc

# hadolint ignore=DL3005
RUN apt-get update && apt-get upgrade -y --no-install-recommends \
      && rm -rf /var/lib/apt/lists/*
