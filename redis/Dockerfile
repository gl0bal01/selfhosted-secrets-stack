# Patched Redis image: digest-pinned upstream + build-time apk security upgrades
# (see docs/SECURITY.md "Image CVE gate policy"). Redis itself is compiled into the
# image, not an apk package, so the upgrade only touches the Alpine base.
FROM redis:8.12.2-alpine@sha256:7c001f908c1ff6b7cb87fabf75dce17abea4de0f4a4a1e26d94a43a7c2a4ddb2

RUN apk upgrade --no-cache
