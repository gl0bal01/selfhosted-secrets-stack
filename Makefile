# =============================================================================
# Self-hosted secrets stack — task runner.
# Thin wrapper over scripts/ + docker compose. Run `make` (or `make help`)
# to list targets. Mirrors the phases in docs/GO-LIVE.md.
# =============================================================================
SHELL := /bin/bash
COMPOSE := docker compose

# Read a value from .env without sourcing it (quote-safe).
env = $(shell [ -f .env ] && grep -E '^$(1)=' .env | tail -n1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$$//')

.DEFAULT_GOAL := help

# --- Help --------------------------------------------------------------------
.PHONY: help
help: ## Show this help
	@echo "Self-hosted secrets stack — make targets:"
	@grep -E '^[a-zA-Z0-9_-]+:.*## ' $(MAKEFILE_LIST) \
	  | sort \
	  | awk 'BEGIN{FS=":.*## "} {printf "  \033[1m%-16s\033[0m %s\n", $$1, $$2}'
	@echo
	@echo "Typical first run:  make preflight && make secrets && \$$EDITOR .env && make deploy"

# --- Phase 0/2: prerequisites + secrets --------------------------------------
.PHONY: preflight
preflight: ## Check required tools are installed
	@missing=0; for b in docker age tailscale openssl; do \
	  command -v $$b >/dev/null 2>&1 || { echo "MISSING: $$b"; missing=1; }; done; \
	$(COMPOSE) version >/dev/null 2>&1 || { echo "MISSING: docker compose v2"; missing=1; }; \
	[ $$missing -eq 0 ] && echo "preflight OK: all required tools present" || \
	  { echo "Install the missing tools (see README Prerequisites)."; exit 1; }

.PHONY: secrets
secrets: ## Generate .env with strong secrets (refuses to clobber)
	./scripts/generate-secrets.sh

.PHONY: secrets-force
secrets-force: ## DANGER: regenerate .env, rotating ALL secrets (data loss risk)
	./scripts/generate-secrets.sh --force

.PHONY: config
config: ## Validate docker-compose + .env interpolation
	$(COMPOSE) config -q && echo "compose config VALID"
	@# The Caddyfile `dns <provider>` directive must match the plugin compiled
	@# in via CADDY_DNS_PROVIDER — a mismatch only surfaces at cert-issuance time.
	@provider="$$(grep -E '^CADDY_DNS_PROVIDER=' .env 2>/dev/null | tail -n1 | cut -d= -f2-)"; \
	provider="$${provider:-github.com/caddy-dns/cloudflare}"; \
	want="$${provider##*/}"; \
	if grep -Eq "^[[:space:]]*dns[[:space:]]+$$want([[:space:]]|$$)" caddy/Caddyfile; then \
	  echo "caddy DNS provider OK: $$want"; \
	else \
	  echo "ERROR: caddy/Caddyfile 'dns' directive does not match CADDY_DNS_PROVIDER ($$provider)."; \
	  echo "       Update the 'dns <provider>' lines in caddy/Caddyfile to 'dns $$want'."; \
	  exit 1; \
	fi

# --- Phase 1: host hardening -------------------------------------------------
.PHONY: harden
harden: ## Apply ufw + fail2ban + SSH hardening (sudo, interactive)
	sudo ./scripts/harden.sh

# --- Phase 3: build + launch -------------------------------------------------
.PHONY: build
build: ## Build the custom images (Caddy DNS-01 plugin, patched Passbolt/MariaDB/PostgreSQL/Redis)
	$(COMPOSE) build

.PHONY: up
up: ## Start the whole stack (detached)
	$(COMPOSE) up -d

.PHONY: down
down: ## Stop the stack (keeps data volumes)
	$(COMPOSE) down

.PHONY: restart
restart: ## Restart the stack
	$(COMPOSE) restart

.PHONY: ps
ps: ## Show service status / health
	$(COMPOSE) ps

.PHONY: logs
logs: ## Tail logs (optional: make logs SERVICE=caddy)
	$(COMPOSE) logs -f $(SERVICE)

.PHONY: deploy
deploy: preflight config build up ## Preflight → validate → build → launch, then show status
	@echo "Waiting for services to settle..."; $(COMPOSE) ps

# --- Phase 4: app bootstrap --------------------------------------------------
.PHONY: admin
admin: ## Create the first Passbolt admin (uses ADMIN_EMAIL from .env)
	@email='$(call env,ADMIN_EMAIL)'; \
	[ -n "$$email" ] || { echo "ERROR: ADMIN_EMAIL not set in .env"; exit 1; }; \
	echo "Registering Passbolt admin: $$email"; \
	$(COMPOSE) exec -T passbolt su -m -s /bin/sh www-data -c \
	  'exec /usr/share/php/passbolt/bin/cake passbolt register_user -u "$$1" -f Admin -l Owner -r admin' \
	  _ "$$email"

# --- Phase 5: backups + restore ----------------------------------------------
.PHONY: backup
backup: ## Run an encrypted, off-box backup now
	./scripts/backup.sh

.PHONY: restore
restore: ## Restore from a backup: make restore FILE=path.age [IDENTITY=key]
	@[ -n "$(FILE)" ] || { echo "Usage: make restore FILE=<backup.tar.gz.age> [IDENTITY=<age-key>]"; exit 2; }
	./scripts/restore.sh "$(FILE)" $(if $(IDENTITY),--identity "$(IDENTITY)",)

.PHONY: timer-install
timer-install: ## Install + enable the daily backup systemd timer (sudo)
	@# Template User= and the repo path into the units so they match THIS
	@# deployment instead of the /home/pi defaults baked into the files.
	@u="$$(id -un)"; d="$(CURDIR)"; \
	for f in secrets-backup.service secrets-backup-failure.service; do \
	  sed -e "s|^User=.*|User=$$u|" \
	      -e "s|/home/pi/selfhosted-secrets-stack|$$d|g" \
	      "systemd/$$f" | sudo tee "/etc/systemd/system/$$f" >/dev/null; \
	done
	sudo cp systemd/secrets-backup.timer /etc/systemd/system/
	sudo systemctl daemon-reload
	sudo systemctl enable --now secrets-backup.timer
	@echo "Installed for user $$(id -un), project $(CURDIR)."

# --- Phase 6: security scan --------------------------------------------------
.PHONY: scan
scan: ## CVE-scan all images with trivy (gates HIGH/CRITICAL)
	./scripts/scan.sh

.PHONY: secrets-scan
secrets-scan: ## Scan working tree for committed secrets (gitleaks)
	@if command -v gitleaks >/dev/null 2>&1; then \
	  gitleaks detect --source . --redact --verbose; \
	elif command -v docker >/dev/null 2>&1; then \
	  echo "gitleaks not installed; using ghcr.io/gitleaks/gitleaks image."; \
	  docker run --rm -v "$(PWD):/repo" -w /repo ghcr.io/gitleaks/gitleaks:latest \
	    detect --source . --redact --verbose; \
	else \
	  echo "ERROR: need gitleaks or docker to scan for secrets."; exit 1; \
	fi

# --- Lint (best-effort: native tool, else docker, else skip) -----------------
.PHONY: lint
lint: ## Run shellcheck + compose validate + yaml lint locally
	@echo "== shellcheck =="; \
	if command -v shellcheck >/dev/null 2>&1; then \
	  shellcheck --severity=warning scripts/*.sh; \
	elif command -v docker >/dev/null 2>&1; then \
	  docker run --rm -v "$(PWD):/mnt" -w /mnt koalaman/shellcheck:stable \
	    --severity=warning scripts/*.sh; \
	else \
	  echo "skip: neither shellcheck nor docker installed"; \
	fi
	@echo "== compose validate =="; \
	if command -v docker >/dev/null 2>&1; then \
	  $(COMPOSE) --env-file .env.example config -q && echo "compose config VALID"; \
	else \
	  echo "skip: docker not installed"; \
	fi
	@echo "== yamllint =="; \
	if command -v yamllint >/dev/null 2>&1; then \
	  yamllint -c .yamllint .github/workflows docker-compose.yml; \
	elif command -v docker >/dev/null 2>&1; then \
	  docker run --rm -v "$(PWD):/data" -w /data cytopia/yamllint:latest \
	    -c .yamllint .github/workflows docker-compose.yml; \
	else \
	  echo "skip: neither yamllint nor docker installed"; \
	fi

# --- Teardown ----------------------------------------------------------------
.PHONY: destroy
destroy: ## DANGER: stop stack AND delete all data volumes
	@read -r -p "Delete ALL stack data volumes? Type 'yes': " a; \
	[ "$$a" = "yes" ] && $(COMPOSE) down -v || echo "Aborted."
