# Self-Hosted Secrets Stack

> A reproducible, zero-exposure reference deployment for self-hosting **both human
> and machine secrets** on hardware you own — reachable only over a private
> WireGuard mesh, served with browser-valid TLS, and **never exposing an inbound
> port**.

[![CI](https://github.com/gl0bal01/selfhosted-secrets-stack/actions/workflows/ci.yml/badge.svg)](https://github.com/gl0bal01/selfhosted-secrets-stack/actions/workflows/ci.yml)
[![Image scan](https://github.com/gl0bal01/selfhosted-secrets-stack/actions/workflows/scan.yml/badge.svg)](https://github.com/gl0bal01/selfhosted-secrets-stack/actions/workflows/scan.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Shell](https://img.shields.io/badge/shell-bash-121011?logo=gnu-bash&logoColor=white)
![Docker Compose](https://img.shields.io/badge/Docker%20Compose-2496ED?logo=docker&logoColor=white)

Most teams either pay a SaaS vault rent or run one carelessly exposed to the public
internet. This repository demonstrates a third option: a small, auditable stack —
**[Passbolt](https://www.passbolt.com/) for people, [Infisical](https://infisical.com/)
for machines** — placed entirely behind a [Tailscale](https://tailscale.com/) tailnet,
fronted by [Caddy](https://caddyserver.com/) obtaining publicly-trusted certificates
through the **ACME DNS‑01** challenge, so no port is ever opened on the router. It
targets any always‑on Linux host (Raspberry Pi, mini‑PC/NUC, or VPS), ships
`age`‑encrypted off‑site backups with a tested restore path, and is hardened and
linted in CI.

## Architecture

```text
  laptop / phone ──► Tailscale (WireGuard) ──► host (no inbound ports)
                                                 └─ Caddy ── TLS via ACME DNS‑01
                                                     ├─► Passbolt  + MariaDB
                                                     └─► Infisical + PostgreSQL + Redis
                                                 backups ── age‑encrypted ──► NAS + cloud
```

## Design rationale

- **Private by construction.** Services bind to the Tailscale interface; only
  enrolled devices can reach them. On a VPS, `CADDY_BIND_IP` + `harden.sh`
  enforce this on the public NIC and push SSH onto the tailnet too. Note that
  Docker-published ports bypass ufw entirely, so `harden.sh` also installs
  `DOCKER-USER` firewall rules — plain `ufw default-deny` is not enough.
- **DNS‑01, not `*.ts.net`.** MagicDNS grants a node exactly one FQDN, so
  sub‑subdomains get no certificate. Caddy instead proves domain control via a DNS
  TXT record against **your own domain** — any subdomain, publicly‑trusted certs, no
  custom CA, and crucially **no inbound port**. Tailscale stays the network layer.
- **Two stores, one model.** Passbolt (GPG, end‑to‑end) for human passwords;
  Infisical for API keys, `.env`, and tokens. Both invite‑only, both behind the mesh.
- **Recoverable.** Backups bundle the databases *and* Passbolt's GPG/JWT keys *and*
  Infisical's master key, encrypt with `age` before touching disk, and ship off‑site;
  restore is a documented, drilled procedure — not an afterthought.

> No domain? Tailscale Serve can expose the single `*.ts.net` FQDN with a valid cert,
> at the cost of per‑service subdomains and the Caddy layer — out of scope here;
> owning a domain + DNS‑01 is the recommended path.

## Quickstart

```bash
git clone https://github.com/gl0bal01/selfhosted-secrets-stack.git
cd selfhosted-secrets-stack

make preflight                 # verify docker / age / tailscale / openssl
make secrets                   # generate .env with strong secrets (won't clobber)
$EDITOR .env                   # set domains, DNS_API_TOKEN, SMTP_*, AGE_RECIPIENT, ...
make deploy                    # preflight → validate → build → up, then status
make admin                     # create the first Passbolt admin (reads ADMIN_EMAIL)
```

Then open `https://$PASSBOLT_DOMAIN` and `https://$INFISICAL_DOMAIN` from any tailnet
device. The full, gated production walkthrough lives in
**[docs/GO-LIVE.md](docs/GO-LIVE.md)**.

## Configuration

Everything is parameterised in `.env` — **zero hardcoded domains or secrets**.

| Variable             | Example                             | Notes                              |
| -------------------- | ----------------------------------- | ---------------------------------- |
| `PASSBOLT_DOMAIN`    | `passbolt.me.example.com`           | subdomain of a zone you control    |
| `INFISICAL_DOMAIN`   | `infisical.me.example.com`          | same or different zone             |
| `CADDY_DNS_PROVIDER` | `github.com/caddy-dns/cloudflare`   | match your DNS host                |
| `DNS_API_TOKEN`      | _(secret)_                          | scoped to edit DNS for that zone   |

The DNS zone must use a provider Caddy supports for DNS‑01 (Cloudflare, Route53,
DigitalOcean, Gandi, OVH, deSEC, Hetzner, …). The default build targets Cloudflare;
to switch, change `CADDY_DNS_PROVIDER` **and** the `dns <provider>` line in
`caddy/Caddyfile`.

## Operations

A `Makefile` wraps every step (`make help` lists all targets); the raw
`scripts/*.sh` and `docker compose` commands remain available.

| Target                | Purpose                                            |
| --------------------- | -------------------------------------------------- |
| `make deploy`         | preflight → validate → build → launch              |
| `make harden`         | ufw + fail2ban + SSH hardening (sudo)              |
| `make backup`         | `age`‑encrypted, off‑site backup with verification |
| `make restore FILE=…` | restore from an encrypted archive                  |
| `make scan`           | Trivy CVE scan (gates HIGH/CRITICAL; ignores unpatched CVEs) |
| `make secrets-scan`   | gitleaks working‑tree secret scan                  |
| `make lint`           | shellcheck + compose validate + yamllint           |

## Security model

- No inbound ports; reachable only over Tailscale, with `harden.sh` (ufw + fail2ban
  + key‑only SSH) and a sample tailnet ACL.
- Secrets live only in `.env` (`chmod 600`); committed leaks are blocked by a
  gitleaks pre‑commit hook and CI job.
- Backups are `age`‑encrypted before leaving the disk; the private identity stays
  offline.
- Master keys (Infisical `ENCRYPTION_KEY`, Passbolt GPG/JWT) are **never** rotated —
  rotating them is irreversible data loss.
- Defense in depth: the data tier (databases + Redis) sits on an internal‑only
  Docker network with no internet egress, Redis is password‑protected, images are
  pinned by digest and CI Actions by commit SHA, and every service runs with
  `no‑new‑privileges` and a memory cap.

See **[docs/SECURITY.md](docs/SECURITY.md)** for the threat model, ACL sample,
key‑expiry handling, rotation policy, and break‑glass recovery — and the go‑live
checklist for the per‑host sign‑off.

## Backups & disaster recovery

`make backup` dumps both databases consistently, captures Passbolt's GPG/JWT keys and
`.env`, verifies the bundle, encrypts it with `age`, shreds the plaintext, then
replicates the `.age` file off‑site (Synology via rsync, Proton via rclone) with
retention pruning. A systemd timer automates it; an `OnFailure` unit and an optional
dead‑man's‑switch ping surface a backup that never ran. Full restore runbook:
**[docs/RESTORE.md](docs/RESTORE.md)**.

By default, verification confirms dump size, that the plaintext bundle lists every
critical member, and that the encrypted output carries the `age` v1 header — it does
**not** decrypt the archive. Set `AGE_VERIFY_IDENTITY` to a read‑only verify identity
to additionally round‑trip‑decrypt every archive (the strongest proof it will open
during a real restore). The disaster‑recovery drill in
[docs/GO-LIVE.md](docs/GO-LIVE.md) remains the definitive end‑to‑end test.

## Pinned versions

| Component   | Image                            |
| ----------- | -------------------------------- |
| Caddy       | `caddy:2.11.9` (+ DNS plugin)    |
| Passbolt CE | `passbolt/passbolt:5.15.0-1-ce` (custom build: digest-pinned upstream + apt security upgrades) |
| MariaDB     | `mariadb:11.8.10` (LTS; custom build: digest-pinned upstream + apt security upgrades) |
| Infisical   | `infisical/infisical:v0.162.24`  |
| PostgreSQL  | `postgres:16.16-alpine` (custom build: digest-pinned upstream + apk security upgrades) |
| Redis       | `redis:8.12.2-alpine` (custom build: digest-pinned upstream + apk security upgrades) |

Images are pinned by tag **and** content digest (`tag@sha256:…`), so an upstream
re-push can't silently change what runs; GitHub Actions are pinned by commit SHA
for the same reason. Dependabot proposes bumps for both.

## Documentation

| Document                            | Contents                                            |
| ----------------------------------- | --------------------------------------------------- |
| [docs/GO-LIVE.md](docs/GO-LIVE.md)  | ordered, gated production deployment checklist      |
| [docs/SECURITY.md](docs/SECURITY.md)| threat model, ACLs, rotation policy, break‑glass    |
| [docs/RESTORE.md](docs/RESTORE.md)  | disaster‑recovery runbook                           |

## License

MIT — see [LICENSE](LICENSE).
