# Patched MariaDB LTS image: digest-pinned upstream + build-time apt security upgrades
# (see docs/SECURITY.md "Image CVE gate policy"). MariaDB's own packages are held so the
# upgrade only patches the Ubuntu base and never moves the server off the pinned release.
FROM mariadb:13.1.2@sha256:396c449ce655b679f6abca2ecbcf7c2dfe1df233b3f22d83f2db17d5fcd1006c

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3005
RUN dpkg-query -W -f '${Package}\n' | grep -E '^(mariadb|libmariadb|galera)' | xargs -r apt-mark hold \
      && apt-get update && apt-get upgrade -y --no-install-recommends \
      && rm -rf /var/lib/apt/lists/*
