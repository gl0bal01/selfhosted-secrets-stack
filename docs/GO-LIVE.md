# GO-LIVE Checklist

Run **on the host** (Raspberry Pi, mini-PC/NUC, or VPS), in order. Each phase has a **verify** gate — do not
proceed until it passes. Everything before this point (code, config, image build,
local boot) is already done and verified; this doc covers what can only run on the
real host with real secrets.

Estimated time: ~45–90 min (most of it Caddy cert issuance + a restore drill).

> Each phase maps to a `make` target — run `make help` for the list. The raw
> commands below still work if you prefer them. Quick path:
> `make preflight && make secrets && $EDITOR .env && make deploy && make admin`.

---

## Phase 0 — Prerequisites

- [ ] An always-on Linux host — Raspberry Pi, mini-PC/NUC, or VPS. On a Raspberry
      Pi specifically: boot from SSD (not an SD card) and prefer 8 GB RAM.
- [ ] A **domain you control** with DNS hosted at a provider Caddy has a module for
      (default: Cloudflare). You need an **API token scoped to edit DNS** for that zone.
- [ ] A **mail relay** (SMTP host/user/pass/from) — Passbolt and Infisical both need it.
- [ ] An **`age` keypair** for backup encryption: `age-keygen -o age-identity.key`
      → keep `age-identity.key` OFFLINE (NOT on the host long-term); put its public
      `age1...` recipient in `.env`.
- [ ] Tailscale account + the 3 team devices enrolled.

**Verify:** `docker --version`, `tailscale status`, and `dig +short <your-domain>`
all succeed.

---

## Phase 1 — System prep + hardening

```bash
sudo apt update && sudo apt upgrade -y
# Docker + Tailscale already installed per README Step 1; if not, do that first.

# Apply firewall / fail2ban / SSH hardening:
./scripts/harden.sh
```

Then in the **Tailscale admin console**:
- [ ] Disable **key expiry** for this node (else the stack goes unreachable in ~180 days).
- [ ] Apply an **ACL** restricting the 3 devices to only these services (sample in
      [SECURITY.md](SECURITY.md)).
- [ ] Enable **HTTPS / MagicDNS** (only needed if you use the Tailscale-Serve fallback;
      not required for the DNS-01 path).

**Verify:**
- [ ] `sudo ufw status` shows inbound allowed **only on `tailscale0`**.
- [ ] `sudo iptables -S DOCKER-USER` shows the secrets-stack rules (tailnet
      RETURN + final NEW DROP) — Docker-published ports bypass ufw, so this
      chain is what actually blocks them off-tailnet.
- [ ] `sudo fail2ban-client status sshd` is active.
- [ ] From a device NOT on the tailnet: SSH and app ports are unreachable.
- [ ] From a tailnet device: you can still reach the host.

---

## Phase 2 — Configure secrets

```bash
cd ~/secrets-stack          # wherever you cloned the repo
./scripts/generate-secrets.sh   # writes .env (hex secrets), refuses if .env exists
```

Then edit `.env` and set the **non-generated** values:
- [ ] `PASSBOLT_DOMAIN`, `INFISICAL_DOMAIN` (real subdomains of your zone)
- [ ] `ACME_EMAIL` (Let's Encrypt contact)
- [ ] `CADDY_DNS_PROVIDER` (keep `github.com/caddy-dns/cloudflare`, or your provider's
      full module path) + matching `dns <provider>` line in `caddy/Caddyfile`
- [ ] `DNS_API_TOKEN`
- [ ] `ADMIN_EMAIL`
- [ ] `SMTP_HOST/PORT/USERNAME/PASSWORD/FROM_ADDRESS/FROM_NAME/SECURE`
- [ ] `AGE_RECIPIENT` (the `age1...` public key)
- [ ] Backup targets (Synology rsync path, Proton rclone remote)

**CRITICAL:** back up `.env` **offline now** — `INFISICAL_ENCRYPTION_KEY` is the master
key; lose it and every stored secret is unrecoverable.

**Verify:**
- [ ] `stat -c '%a' .env` returns `600`.
- [ ] `docker compose config -q` exits clean (no blank-variable warnings).

---

## Phase 3 — Build + launch

```bash
docker compose build          # compiles Caddy (+DNS plugin) and the patched Passbolt image
docker compose up -d
docker compose ps             # watch until all services are (healthy)
docker compose logs -f caddy  # watch ACME cert issuance
```

**Verify:**
- [ ] All 6 services report `(healthy)`.
- [ ] Caddy log shows **certificate obtained** for both domains (DNS-01, no inbound port).
- [ ] In a tailnet browser: `https://$PASSBOLT_DOMAIN` and `https://$INFISICAL_DOMAIN`
      load with a **valid** cert (no warning).

> If cert issuance fails: check `DNS_API_TOKEN` scope and that the `dns <provider>`
> line in the Caddyfile matches the module compiled into the image.

---

## Phase 4 — App bootstrap

```bash
# Passbolt admin (uses ADMIN_EMAIL from your env):
docker compose exec -T passbolt su -m -s /bin/sh www-data -c \
  'exec /usr/share/php/passbolt/bin/cake passbolt register_user -u "$1" -f Admin -l Owner -r admin' \
  _ "$ADMIN_EMAIL"
```

- [ ] Complete Passbolt setup via the emailed link → **confirms SMTP works**.
- [ ] Infisical: create the first admin in the web UI — the first account becomes
      the **server admin**.
- [ ] Infisical: **immediately disable public signup** — Server Admin Console →
      turn off "Allow Signup". There is NO env var for this (`ALLOW_SIGNUP` is
      not a real Infisical setting); until you flip it, anyone who can reach the
      instance can self-register. Then invite the other 2 teammates.
- [ ] Enable **2FA** on all accounts in both apps.

**Verify:**
- [ ] Admin invite email actually arrives (Passbolt + Infisical).
- [ ] Both teammates can log in over Tailscale only.

---

## Phase 5 — Backups + restore drill (do NOT skip)

```bash
# First real backup:
./scripts/backup.sh

# Install the daily timer:
sudo cp systemd/secrets-backup.* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now secrets-backup.timer
```

Then **prove restore works on a throwaway host** (a VM or a spare box) following
[RESTORE.md](RESTORE.md):
- [ ] Decrypt the `.age` archive with your offline `age` identity.
- [ ] Restore keys + DBs **before** first app start.
- [ ] Confirm the Passbolt **GPG server fingerprint is unchanged** (browsers must not
      warn about a server-key change).
- [ ] Confirm Infisical secrets decrypt (proves `ENCRYPTION_KEY` round-trips).

**Verify:**
- [ ] `systemctl list-timers secrets-backup.timer` shows it scheduled.
- [ ] An encrypted `*.age` landed on **both** Synology and Proton.
- [ ] The restore on the throwaway host produced a working, in-sync stack.

---

## Phase 6 — Pre-flight scan + final gate

```bash
./scripts/scan.sh             # trivy CVE scan; fails on unfixed HIGH/CRITICAL
```

- [ ] Scan passes (or you've consciously accepted any findings).
- [ ] Re-read [SECURITY.md](SECURITY.md) rotation policy — confirm master keys
      (`INFISICAL_ENCRYPTION_KEY`, Passbolt GPG/JWT) are **excluded** from the 90-day rotation.

---

## Production sign-off

You are live when **every box above is checked** — in particular:
valid certs observed, real invite emails delivered, and a **restore actually
replayed end-to-end**. A deploy that has not survived a restore drill is not in
production; it is a single disk failure away from total loss.
