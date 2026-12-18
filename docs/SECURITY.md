# Security Model & Operations

This document covers the threat model, the Tailscale ACL, node-key expiry, the
secret-rotation policy (and what must **never** be rotated), and break-glass
recovery.

---

## Threat model

**Assets**
- Passbolt: human passwords (E2E-encrypted with per-user GPG keys).
- Passbolt **GPG server key** + **JWT key** — without them, the database is dead
  weight and clients can't authenticate.
- Infisical: machine secrets, encrypted at rest with `INFISICAL_ENCRYPTION_KEY`.
- `INFISICAL_ENCRYPTION_KEY` — **master key**; decrypts the entire Infisical DB.
- Database credentials, SMTP credentials.
- Backups (encrypted archives) + the **age private identity**.

**Adversaries & mitigations**

| Threat                                   | Mitigation                                                                 |
| ---------------------------------------- | -------------------------------------------------------------------------- |
| Internet attacker / port scan            | No public ports. Services bound to TS IP + `DOCKER-USER` tailnet-only rules (plain ufw does NOT cover Docker-published ports). |
| Compromised tailnet device               | Tailscale ACL restricts which devices reach which service (below).         |
| Stolen backup archive (NAS/Proton)       | Archives are `age`-encrypted before leaving disk; key is offline.          |
| Stolen/seized disk or VPS volume snapshot | DB creds + master key sit in `.env` (600) in PLAINTEXT, and `shred` gives no real guarantee on journaled/SSD/COW storage — full-disk encryption (LUKS) is the only effective control here; treat it as required for this threat. |
| SSH brute force                          | Key-only auth, no root, fail2ban, reachable only over the tailnet.         |
| Lost Passbolt server key                 | Backed up (GPG/JWT) and restored *before* app start (see RESTORE.md).      |
| Lost Infisical master key                | `.env` backed up offline; key is **never** rotated.                        |
| Tailnet lockout (node-key expiry)        | Expiry disabled for this node + LAN break-glass (below).                   |

---

## Network exposure

- **Preferred:** set `CADDY_BIND_IP` to the host's Tailscale IP (`100.x.y.z`) so
  Caddy publishes ports **only** on the tailnet interface. This is the primary
  control; everything below is defense in depth.
- **Docker bypasses ufw — this matters.** Docker publishes container ports via
  DNAT in the `FORWARD` path, which is evaluated *before* ufw's chains. A port
  published on `0.0.0.0` is reachable on **every interface even with
  `ufw default deny incoming` active**. The only chain Docker guarantees to
  honor is `DOCKER-USER`; `harden.sh` therefore appends tailnet-only rules to
  `/etc/ufw/after.rules` (allow `tailscale0` + container-originated traffic,
  drop all other NEW forwarded connections). Verify with
  `sudo iptables -S DOCKER-USER`.
- **Defense in depth:** run `sudo ./scripts/harden.sh` to enable ufw
  (`allow in on tailscale0`, default-deny — protects host services like SSH),
  install the `DOCKER-USER` rules above, plus fail2ban and SSH hardening.
  Use both this and `CADDY_BIND_IP`.
- **Network segmentation (Compose):** services are split across two Docker
  networks — `secrets_proxy` (Caddy + the two apps, internet-capable for ACME and
  SMTP) and `secrets_data` (MariaDB, PostgreSQL, Redis), the latter marked
  `internal: true` so it has **no gateway and no internet egress**. A compromised
  database/Redis container therefore has no path to phone home, and the DBs are
  never adjacent to the proxy tier. This matters on a shared host running other
  projects: nothing outside this stack sits on `secrets_data` by default. (It is
  not an absolute wall — an attacker with the Docker socket can still
  `docker network connect`; pair it with Redis auth and no published DB ports.)
- **VPS caveat:** a VPS has a public interface, so both of the above are
  **mandatory** — `CADDY_BIND_IP` keeps the services off the public NIC, the
  `DOCKER-USER` rules block published ports on it at the Docker layer, and
  `harden.sh`'s `ufw default-deny except tailscale0` blocks host services
  (including public-IP SSH, forcing SSH over Tailscale). Remember that ufw
  alone protects only host-level services, never Docker-published ports. On a
  home Pi behind NAT the same steps are defense-in-depth rather than
  load-bearing.
- **ufw scope trade-off:** `harden.sh` runs `ufw allow in on tailscale0`, which
  permits **all** inbound ports on the tailnet interface (not just 22/80/443).
  This is intentional ops flexibility, but it means any future `docker run -p
  9999:9999` becomes tailnet-reachable. For a stricter posture, replace that rule
  with explicit per-port allows (`ufw allow in on tailscale0 to any port 22,80,443
  proto tcp`) and rely on the Tailscale ACL below as the primary segmentation.

---

## Tailscale ACL (sample)

Restrict the three team devices to only the secrets services. Adapt tags/users
in the Tailscale admin console (Access Controls). This assumes the host is tagged
`tag:secrets` and serves Caddy on 443; SSH is allowed only from admins.

```jsonc
{
  "tagOwners": {
    "tag:secrets": ["autogroup:admin"],
    "tag:team":    ["autogroup:admin"]
  },
  "acls": [
    // Team devices may reach the secrets services over HTTPS only.
    {
      "action": "accept",
      "src": ["tag:team", "autogroup:admin"],
      "dst": ["tag:secrets:443", "tag:secrets:80"]
    },
    // Admins may SSH to the host (over Tailscale) for maintenance.
    {
      "action": "accept",
      "src": ["autogroup:admin"],
      "dst": ["tag:secrets:22"]
    }
    // Everything else is denied by default.
  ],
  "ssh": [
    {
      "action": "accept",
      "src": ["autogroup:admin"],
      "dst": ["tag:secrets"],
      "users": ["pi"]  // example: the host's login user (e.g. "pi", "ubuntu", "debian")
    }
  ],
  "tests": [
    {
      "src": "tag:team",
      "accept": ["tag:secrets:443"],
      "deny":   ["tag:secrets:22"]
    }
  ]
}
```

Apply the `tag:secrets` tag to the host (`sudo tailscale up --advertise-tags=tag:secrets`)
and `tag:team` to member devices.

---

## Node-key expiry (critical)

Tailscale node keys expire by default (~180 days). With **no public port**, an
expired key means the host drops off the tailnet and the team is locked out.

**Disable key expiry for this node:**
- Tailscale admin console → **Machines** → this node → **⋯** → **Disable key expiry**.

Do this for this node at minimum. Re-check after any tailnet policy change.

### Break-glass (if you still get locked out)

You need a path that does **not** depend on Tailscale:

1. Keep one LAN path to the host (monitor + keyboard, or serial console, or a
   temporary ufw rule for a trusted LAN subnet — commented in `harden.sh`).
2. From the LAN/console: `sudo tailscale up` to re-auth the node and re-issue a
   key. (Have a reusable/auth key or admin login ready.)
3. If `harden.sh` blocked LAN SSH, use the local console to add the break-glass
   ufw rule temporarily:
   ```bash
   sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp comment "break-glass"
   # remove it again once the tailnet is restored
   sudo ufw delete allow from 192.168.1.0/24 to any port 22 proto tcp
   ```

---

## Secret rotation policy

Rotation reduces blast radius — **except** for keys that decrypt existing data.
Rotating those without a coordinated re-encryption **destroys data**.

### NEVER rotate (master / identity keys)

- `INFISICAL_ENCRYPTION_KEY` — decrypts every Infisical secret. Losing/changing
  it makes all stored secrets unrecoverable.
- **Passbolt GPG server key** (`/etc/passbolt/gpg`) — identity of the Passbolt
  server to all clients. Changing it breaks every user's trust + login.
- **Passbolt JWT key** (`/etc/passbolt/jwt`) — rotate only via Passbolt's own
  supported procedure, never ad hoc.

Protect these by **backing them up offline**, not by rotating them.

### DO rotate (periodically, e.g. every 90 days)

- Database passwords (`PASSBOLT_DB_PASSWORD`, `PASSBOLT_DB_ROOT_PASSWORD`,
  `INFISICAL_DB_PASSWORD`) — update the DB user, then `.env`, then restart.
- SMTP credentials.
- `DNS_API_TOKEN` (re-issue at your DNS provider).
- User-level credentials and 2FA devices (per your team policy).
- `INFISICAL_AUTH_SECRET` may be rotated; it invalidates active sessions
  (users simply re-login) but does **not** touch encrypted data.

#### Rotating a database password (example: Infisical)

```bash
cd /path/to/selfhosted-secrets-stack
set -a; source .env; set +a
NEW=$(openssl rand -hex 32)
# Pass the new password as a psql variable and quote it with :'pw' so the value
# can never break out of the SQL string (parameterised, not interpolated).
docker compose exec -T -e PGPASSWORD="$INFISICAL_DB_PASSWORD" infisical-db \
  psql -U infisical -v "pw=$NEW" -c "ALTER USER infisical WITH PASSWORD :'pw';"
# update INFISICAL_DB_PASSWORD in .env to $NEW (this also updates DB_CONNECTION_URI)
docker compose up -d infisical
```

Always take a fresh backup immediately before and after any rotation.

---

## Image CVE gate policy

`scripts/scan.sh` (and the weekly `image-scan` workflow) fails on any **fixable**
HIGH/CRITICAL vulnerability, with two documented, deliberate exceptions:

1. **`/usr/local/bin/gosu` is skipped in all images.** Every current official
   MariaDB/PostgreSQL image bundles a `gosu` built against an outdated Go
   stdlib, so scanners permanently flag fixable TLS/URL/DNS CVEs inside it.
   `gosu` executes once at container start to drop root privileges and never
   opens a socket — the flagged code paths are unreachable. The *file* is
   skipped rather than an ever-growing per-CVE ignore list. Revisit whenever
   base images are bumped (Dependabot PRs).
2. **`infisical/infisical` is scanned REPORT-ONLY.** Its findings live in
   upstream-bundled application dependencies (`node_modules`, bundled agent
   binaries). No tag we can pin removes them; only an Infisical release can.
   Blocking the gate on them would mean never deploying any Infisical version.
   Compensating controls: the instance is reachable only over the tailnet, the
   database tier has no internet egress, and the weekly scheduled scan plus
   Dependabot keep the findings visible so the image is bumped as soon as
   upstream ships fixes.

Everything else — OS packages, the custom Caddy build, Redis, Passbolt — is
hard-gated: a fixable HIGH/CRITICAL fails CI and blocks deploy.

When an upstream tag we pin lags behind distro security fixes (the tag is
digest-pinned, so it cannot silently pick them up), we patch **at build time**
instead of un-pinning: `caddy/Dockerfile` overrides vulnerable Go modules in
the xcaddy build, and `passbolt/`, `mariadb/`, `postgres/` and `redis/`
Dockerfiles apt/apk-upgrade the digest-pinned upstream image (holding the
application's own packages so its version never moves). Rebuilds (CI, `make build`) always pick up the latest patched
packages; drop the module overrides when upstream Caddy ships fixed deps.

---

## Operational hygiene

- 2FA mandatory on all accounts (Passbolt + Infisical).
- `PASSBOLT_REGISTRATION_PUBLIC=false` — invite-only.
- Infisical signup disabled via **Server Admin Console → "Allow Signup" off**
  (no env var exists for this; it is a UI/DB setting — verify after deploy by
  attempting a signup from a tailnet device).
- Dedicated host; never co-host public SaaS.
- Keep image tags pinned; review upstream advisories before bumping.
- Test a full restore (RESTORE.md) at least once, and after major upgrades.
