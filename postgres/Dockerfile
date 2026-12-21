# Patched PostgreSQL image: digest-pinned upstream + build-time apk security upgrades
# (see docs/SECURITY.md "Image CVE gate policy"). PostgreSQL itself is compiled into the
# image, not an apk package, so the upgrade only touches the Alpine base.
FROM postgres:19.0-alpine@sha256:6b82e2d3451fb17269ec8993e3aaad8e02f8d729c8c207a0a3cb83a3e938b6b8

RUN apk upgrade --no-cache
