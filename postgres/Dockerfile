# Patched PostgreSQL image: digest-pinned upstream + build-time apk security upgrades
# (see docs/SECURITY.md "Image CVE gate policy"). PostgreSQL itself is compiled into the
# image, not an apk package, so the upgrade only touches the Alpine base.
FROM postgres:18.6-alpine@sha256:9ba53c7d41ea093baf5c1ba635ba5434c4f979880527d49bb7d9237d3193085b

RUN apk upgrade --no-cache
