# Disaster Recovery Runbook

How to rebuild the entire secrets stack from an `age`-encrypted backup on a fresh
host (Raspberry Pi, mini-PC/NUC, or VPS). Read this **before** you need it.

> **The single most important rule:** restore Passbolt's GPG/JWT keys and import
> both databases **before the application containers start**. Passbolt
> auto-generates a *new* GPG server key if `/etc/passbolt/gpg` is empty on first
> boot — that permanently breaks trust with all clients and orphans your data.
> `scripts/restore.sh` enforces this ordering; the manual steps below mirror it.

---

## What a backup contains

Each `secrets-stack-<timestamp>.tar.gz.age` decrypts to:

| File / dir              | Purpose                                              |
| ----------------------- | ---------------------------------------------------- |
| `passbolt.sql`          | Passbolt MariaDB dump (`--single-transaction`)       |
| `infisical.sql`         | Infisical PostgreSQL dump                            |
| `passbolt-gpg/`         | Passbolt GPG server keyring (**critical**)           |
| `passbolt-jwt/`         | Passbolt JWT keys (**critical**)                     |
| `secrets-stack.env`     | `.env` incl. `INFISICAL_ENCRYPTION_KEY` (**master**) |
| `docker-compose.yml`    | Service definitions at backup time                   |
| `caddy/`                | Caddyfile + Dockerfile                               |

You also need (kept **offline**, never in the backup): the **age private
identity** that decrypts the archive.

---

## Prerequisites on the recovery host

The automated restore is deliberately **fresh-host only**. It refuses to run if
this Compose project already has containers, because importing into populated
databases (or while an application is still writing) can create an inconsistent
hybrid rather than a restore. To replace an existing deployment, take a final
backup, verify it, then explicitly remove that project's containers and volumes
with `docker compose down -v` before continuing. This command permanently
deletes the current local data.

```bash
# Docker + compose, Tailscale, age, Python 3
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker "$USER"
curl -fsSL https://tailscale.com/install.sh | sh && sudo tailscale up
sudo apt install -y age
sudo apt install -y python3

# Get this repo
git clone https://github.com/gl0bal01/selfhosted-secrets-stack.git
cd selfhosted-secrets-stack

# Make the age private identity available (e.g. from offline media)
#   -> referenced as AGE_IDENTITY_FILE
```

If a `.env` already exists, the automated restore requires it to be byte-for-byte
identical to the copy inside the backup. This prevents a database from being
paired with the wrong Infisical master key or database passwords. Move a stale
or bootstrap `.env` aside and retry so the backed-up configuration is restored.

---

## Automated restore (recommended)

```bash
# Decrypts, recreates .env, brings up DBs only, imports dumps, restores
# GPG/JWT into the volumes (chown www-data), THEN starts the apps, then verifies.
./scripts/restore.sh /path/to/secrets-stack-YYYYMMDD-HHMMSS.tar.gz.age \
  --identity /path/to/secrets-stack-age.key
```

Skip to [Verification](#verification) afterward.

---

## Manual restore (step by step)

### 1. Decrypt and extract

```bash
mkdir -p restore && cd restore
age -d -i /path/to/secrets-stack-age.key \
  /path/to/secrets-stack-YYYYMMDD-HHMMSS.tar.gz.age | tar -xzf -
cd ..
```

### 2. Recreate configuration

```bash
cp restore/secrets-stack.env .env
chmod 600 .env
# (docker-compose.yml and caddy/ are already in the repo; the backup copies are
#  there if you need to compare versions.)
set -a; source .env; set +a
```

### 3. Start ONLY the databases

```bash
docker compose up -d passbolt-db infisical-db
# Wait until both report healthy:
watch -n3 'docker compose ps'
```

### 4. Import the databases (apps still stopped)

```bash
# Passbolt (MariaDB)
docker compose exec -T passbolt-db \
  mariadb -u passbolt -p"$PASSBOLT_DB_PASSWORD" passbolt < restore/passbolt.sql

# Infisical (PostgreSQL)
docker compose exec -T -e PGPASSWORD="$INFISICAL_DB_PASSWORD" infisical-db \
  psql -U infisical -d infisical -f - < restore/infisical.sql
```

### 5. Restore Passbolt GPG + JWT keys into their volumes

Passbolt runs as `www-data` (uid 33). Create the Passbolt container (which
registers its named volumes) **without starting it**, then populate the volumes
and fix ownership **before** the app runs:

```bash
# Create the container + its empty volumes, but do NOT start it yet.
docker compose create passbolt

# Resolve the real volume names (the compose project prefix keeps hyphens).
GPG_VOL=$(docker volume ls --format '{{.Name}}' | grep -E '_passbolt_gpg$' | head -n1)
JWT_VOL=$(docker volume ls --format '{{.Name}}' | grep -E '_passbolt_jwt$' | head -n1)

docker run --rm -v "$GPG_VOL:/dest" -v "$PWD/restore/passbolt-gpg:/src:ro" \
  alpine:3.20 sh -c 'rm -rf /dest/* && cp -a /src/. /dest/ && chown -R 33:33 /dest'

docker run --rm -v "$JWT_VOL:/dest" -v "$PWD/restore/passbolt-jwt:/src:ro" \
  alpine:3.20 sh -c 'rm -rf /dest/* && cp -a /src/. /dest/ && chown -R 33:33 /dest'
```

### 6. Start the full stack

```bash
docker compose up -d --build
docker compose logs -f caddy   # confirm certs reissue via DNS-01
```

---

## Verification

1. **Passbolt GPG fingerprint** matches your recorded value (clients must NOT be
   warned about a changed server key):

   ```bash
   docker compose exec -T passbolt \
     gpg --homedir /etc/passbolt/gpg --list-keys --fingerprint
   ```

   Log in from a previously enrolled device — no "server key changed" warning.

2. **Infisical decrypts** existing secrets:

   ```bash
   curl -fsS "https://$INFISICAL_DOMAIN/api/status"
   ```

   Log in and open a project; confirm a stored secret renders in plaintext
   (proves `INFISICAL_ENCRYPTION_KEY` matches the restored DB).

3. **Backups resume**: run `./scripts/backup.sh` once and confirm a new `.age`
   file is produced and replicated.

---

## Clean up

```bash
# Securely remove the decrypted plaintext working copy.
find restore -type f -exec shred -u -z {} + && rm -rf restore
```

---

## Failure: Passbolt reports a changed server key

If clients warn that the server key changed, the GPG volume was empty when
Passbolt first started (it generated a fresh key). Recover by:

1. Stop the app: `docker compose stop passbolt`.
2. Redo **step 5** to overwrite the volume with the backed-up `passbolt-gpg/`.
3. `docker compose up -d passbolt` and re-verify the fingerprint.

If you have no GPG backup, the encrypted secrets cannot be recovered — this is
why the GPG/JWT keys are backed up on every run.
