# Patched PostgreSQL image: digest-pinned upstream + build-time apk security upgrades
# (see docs/SECURITY.md "Image CVE gate policy"). PostgreSQL itself is compiled into the
# image, not an apk package, so the upgrade only touches the Alpine base.
FROM postgres:16.16-alpine@sha256:e7642ac3e515e24afb33f63eb6a21f3326e4c0ae6110129f5ef206ee48502c93

RUN apk upgrade --no-cache
