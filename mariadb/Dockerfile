# Patched MariaDB LTS image: digest-pinned upstream + build-time apt security upgrades
# (see docs/SECURITY.md "Image CVE gate policy"). MariaDB's own packages are held so the
# upgrade only patches the Ubuntu base and never moves the server off the pinned release.
FROM mariadb:11.8.10@sha256:2b25eed044d8a905fc485627cd479a424b44561ae5f5a39b63cc3e89edbb20d8

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3005
RUN dpkg-query -W -f '${Package}\n' | grep -E '^(mariadb|libmariadb|galera)' | xargs -r apt-mark hold \
      && apt-get update && apt-get upgrade -y --no-install-recommends \
      && rm -rf /var/lib/apt/lists/*
