#!/usr/bin/env bash
# =============================================================================
# harden.sh — host hardening for a Tailscale-only secrets host.
#
# Applies (idempotent):
#   - ufw: deny all inbound EXCEPT on the tailscale0 interface
#   - fail2ban: sshd jail
#   - sshd: PermitRootLogin no, PasswordAuthentication no (drop-in file)
#
# DESTRUCTIVE sshd changes are gated behind an explicit confirmation, because a
# misconfiguration on a headless, public-port-less host can lock you out. Make
# sure you have a working SSH KEY over Tailscale (and a LAN break-glass path,
# see docs/SECURITY.md) BEFORE confirming.
#
# Run with sudo:  sudo ./scripts/harden.sh
# =============================================================================
set -euo pipefail

[[ "${EUID}" -eq 0 ]] || { echo "ERROR: run as root (sudo $0)." >&2; exit 1; }

TS_IFACE="tailscale0"

confirm() {
  local prompt="$1" ans
  read -r -p "${prompt} [y/N] " ans </dev/tty || true
  [[ "${ans}" =~ ^[Yy]$ ]]
}

# Refresh package lists once if anything needs installing.
if ! command -v ufw >/dev/null 2>&1 || ! command -v fail2ban-server >/dev/null 2>&1; then
  apt-get update -qq
fi

# --- 1. ufw ------------------------------------------------------------------
echo "== ufw =="
if ! command -v ufw >/dev/null 2>&1; then
  echo "Installing ufw ..."; apt-get install -y -qq ufw
fi
# Default-deny inbound, allow all outbound.
ufw --force default deny incoming
ufw --force default allow outgoing
# Allow ALL inbound only over the Tailscale interface (SSH + service ports).
ufw allow in on "${TS_IFACE}" comment "tailnet only"
# Break-glass (commented): allow SSH from your LAN if you lose the tailnet.
#   ufw allow from 192.168.1.0/24 to any port 22 proto tcp comment "LAN break-glass"
if ufw status | grep -q "Status: active"; then
  ufw reload
else
  # Enabling default-deny is a lockout risk: once active, only tailscale0 is
  # allowed inbound. If the tailnet is down, REFUSE by default (the operator may
  # be connected over the LAN and would lock themselves out of a headless host).
  skip_enable=0
  if ! ip link show "${TS_IFACE}" >/dev/null 2>&1 || ! tailscale status >/dev/null 2>&1; then
    if [[ "${FORCE_UFW:-0}" == "1" ]]; then
      echo "WARNING: ${TS_IFACE} down, but FORCE_UFW=1 — proceeding." >&2
    else
      echo "REFUSING to enable ufw: ${TS_IFACE} is not up / tailscale not connected." >&2
      echo "  Enabling now would allow inbound ONLY on ${TS_IFACE} and could lock you" >&2
      echo "  out of this headless host. Fix the tailnet first, or re-run with FORCE_UFW=1" >&2
      echo "  if you have LAN/console access. Rules are staged; later: sudo ufw enable" >&2
      skip_enable=1
    fi
  fi
  if [[ "${skip_enable}" -eq 0 ]] && confirm "Enable ufw default-deny now (inbound allowed only on ${TS_IFACE})?"; then
    ufw --force enable
  else
    echo "Skipped enable. Rules are staged; enable later with: sudo ufw enable"
  fi
fi
ufw status verbose || true

# --- 2. fail2ban -------------------------------------------------------------
echo "== fail2ban =="
if ! command -v fail2ban-server >/dev/null 2>&1; then
  echo "Installing fail2ban ..."; apt-get install -y -qq fail2ban
fi
JAIL="/etc/fail2ban/jail.d/sshd-hardening.local"
if [[ ! -f "${JAIL}" ]]; then
  cat > "${JAIL}" <<'EOF'
[sshd]
enabled  = true
backend  = systemd
maxretry = 4
findtime = 10m
bantime  = 1h
EOF
  echo "Wrote ${JAIL}"
fi
systemctl enable --now fail2ban
systemctl restart fail2ban

# --- 3. sshd hardening (gated) ----------------------------------------------
echo "== sshd =="
SSHD_DROPIN="/etc/ssh/sshd_config.d/99-hardening.conf"
DESIRED=$(cat <<'EOF'
# Managed by harden.sh — secrets stack
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
X11Forwarding no
MaxAuthTries 3
EOF
)
if [[ -f "${SSHD_DROPIN}" ]] && diff -q <(printf '%s\n' "${DESIRED}") "${SSHD_DROPIN}" >/dev/null 2>&1; then
  echo "sshd drop-in already up to date: ${SSHD_DROPIN}"
else
  echo "About to install ${SSHD_DROPIN}:"
  printf '%s\n' "${DESIRED}" | sed 's/^/    /'
  echo
  echo "WARNING: this disables password & root SSH login. Confirm you can log in"
  echo "         with an SSH KEY over Tailscale, and have a LAN break-glass path."
  if confirm "Apply sshd hardening now?"; then
    printf '%s\n' "${DESIRED}" > "${SSHD_DROPIN}"
    if sshd -t; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
      echo "sshd hardening applied and reloaded."
    else
      echo "ERROR: sshd config test failed — reverting." >&2
      rm -f "${SSHD_DROPIN}"
      exit 1
    fi
  else
    echo "Skipped sshd hardening (no changes made)."
  fi
fi

echo
echo "Hardening complete. Reminder: on the Tailscale admin console disable key"
echo "expiry for THIS node, and apply the ACL in docs/SECURITY.md."
