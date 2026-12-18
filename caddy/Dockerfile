# =============================================================================
# Custom Caddy build with an ACME DNS-01 provider plugin (default: Cloudflare).
# DNS-01 lets Caddy obtain valid public certs for ANY subdomain of YOUR domain
# without opening any inbound port — the stack stays fully private.
# =============================================================================
#
# The DNS provider is swappable at build time via the DNS_PROVIDER build arg
# (mirrored by CADDY_DNS_PROVIDER in docker-compose.yml). Pick the module that
# matches your registrar/DNS host, then update the `dns <provider>` line in
# caddy/Caddyfile to the matching directive name.
#
# Common alternatives (https://caddyserver.com/download lists all):
# Use the FULL Go module path (xcaddy passes it to `go get`):
#   github.com/caddy-dns/cloudflare    -> Caddyfile: dns cloudflare {env.DNS_API_TOKEN}
#   github.com/caddy-dns/route53       -> dns route53            (uses AWS_* env vars)
#   github.com/caddy-dns/digitalocean  -> dns digitalocean {env.DNS_API_TOKEN}
#   github.com/caddy-dns/gandi         -> dns gandi {env.DNS_API_TOKEN}
#   github.com/caddy-dns/ovh           -> dns ovh ...
#   github.com/caddy-dns/desec         -> dns desec {env.DNS_API_TOKEN}
#   github.com/caddy-dns/hetzner       -> dns hetzner {env.DNS_API_TOKEN}
#
# xcaddy is bundled (pinned) inside the official caddy:*-builder image, so the
# Caddy version below pins both Caddy and its build toolchain together.
# =============================================================================

ARG CADDY_VERSION=2.11.9
ARG DNS_PROVIDER=github.com/caddy-dns/cloudflare

# Base images are pinned by digest (M2). The digests below correspond to the
# CADDY_VERSION tag above; keep them in sync when bumping (Dependabot does this).
# A digest is authoritative — it overrides the tag if the two ever disagree.
FROM caddy:${CADDY_VERSION}-builder-alpine@sha256:9b3b78b3c3217d80a9c3b1ed0bef225f88a08b13b6ab49d2acb9c25236ce2d8b AS builder
ARG CADDY_VERSION
ARG DNS_PROVIDER
# Build Caddy with the DNS plugin, pinning dependency modules that the Caddy
# release pins at CVE-vulnerable versions (trivy flags them inside the binary).
# This generates xcaddy's plugin skeleton ourselves and uses `go get` requires
# (MVS picks the max version) — xcaddy's `--with` replace mechanism breaks on
# golang.org/x/* downgrades ("cannot find module providing package").
# Bump/drop the pinned modules when upstream Caddy ships a release with fixed
# deps. (hadolint DL3062 ignored: versions are pinned — the plugin tracks
# @latest by design, mirroring xcaddy.)
# hadolint ignore=DL3062
RUN set -eux; \
    printf 'package main\n\nimport (\n\tcaddycmd "github.com/caddyserver/caddy/v2/cmd"\n\n\t_ "%s"\n\t_ "github.com/caddyserver/caddy/v2/modules/standard"\n)\n\nfunc main() { caddycmd.Main() }\n' \
      "${DNS_PROVIDER}" > main.go; \
    go mod init caddy-custom-build; \
    go get \
      "github.com/caddyserver/caddy/v2@v${CADDY_VERSION}" \
      "${DNS_PROVIDER}@latest" \
      github.com/go-jose/go-jose/v4@v4.1.9 \
      github.com/klauspost/compress@v1.21.0 \
      golang.org/x/net@v0.65.0 \
      golang.org/x/text@v0.45.0 \
      google.golang.org/grpc@v1.86.0; \
    go mod tidy; \
    go build -trimpath -ldflags "-s -w -X github.com/caddyserver/caddy/v2/customVersion=${CADDY_VERSION}-custom" -o /out/caddy .

FROM caddy:${CADDY_VERSION}-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0
# Pull patched alpine packages (c-ares, curl/libcurl, ...). The base tag is
# digest-pinned, so it lags behind alpine security fixes between upstream
# re-pushes; upgrading at build time keeps the CVE gate green without
# un-pinning the base.
RUN apk upgrade --no-cache
COPY --from=builder /out/caddy /usr/bin/caddy
