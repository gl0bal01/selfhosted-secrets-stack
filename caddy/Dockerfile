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

ARG CADDY_VERSION=2.11.4
ARG DNS_PROVIDER=github.com/caddy-dns/cloudflare

# Base images are pinned by digest (M2). The digests below correspond to the
# CADDY_VERSION tag above; keep them in sync when bumping (Dependabot does this).
# A digest is authoritative — it overrides the tag if the two ever disagree.
FROM caddy:${CADDY_VERSION}-builder-alpine@sha256:b6a94e74b72261bd536b35acdd22f3577d4e466a9550f2c8d6c8ed6413085d72 AS builder
ARG DNS_PROVIDER
RUN xcaddy build --with "${DNS_PROVIDER}"

FROM caddy:${CADDY_VERSION}-alpine@sha256:5f5c8640aae01df9654968d946d8f1a56c497f1dd5c5cda4cf95ab7c14d58648
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
