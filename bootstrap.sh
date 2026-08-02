#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

SFTP_KEY_FILE=""
SSH_PORT="22"
ENABLE_UFW=true

usage() {
    cat <<'EOF'
Usage:
  sudo ./bootstrap.sh --sftp-key /path/to/id_ed25519.pub [--ssh-port PORT] [--no-ufw]

Installs Docker Engine with Compose, Caddy, Fail2ban, UFW and a jailed
public-key-only SFTP account named foundry-admin. Ubuntu 24.04 is supported.
EOF
}

while (($#)); do
    case "$1" in
        --sftp-key) SFTP_KEY_FILE="${2:-}"; shift 2 ;;
        --ssh-port) SSH_PORT="${2:-}"; shift 2 ;;
        --no-ufw) ENABLE_UFW=false; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown argument: $1" ;;
    esac
done

require_root
[[ -f "$SFTP_KEY_FILE" ]] || die "--sftp-key must point to an SSH public key."
grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp)' "$SFTP_KEY_FILE" ||
    die "The supplied file does not look like an SSH public key."
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || ! (( SSH_PORT >= 1 && SSH_PORT <= 65535 )); then
    die "--ssh-port must be between 1 and 65535."
fi

source /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "Only Ubuntu is currently supported."
[[ "${VERSION_ID:-}" == "24.04" ]] ||
    warn "Designed and tested for Ubuntu 24.04; detected ${VERSION_ID:-unknown}."

log "Installing base packages..."
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    ca-certificates curl gnupg jq openssh-server fail2ban ufw

if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
    log "Installing Docker Engine and Docker Compose..."
    install -d -m 0755 /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    printf '%s\n' \
        "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
        > /etc/apt/sources.list.d/docker.list
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

if ! command -v caddy >/dev/null 2>&1; then
    log "Installing Caddy..."
    install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key \
        | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
        -o /etc/apt/sources.list.d/caddy-stable.list
    chmod 0644 /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    chmod 0644 /etc/apt/sources.list.d/caddy-stable.list
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y caddy
fi

log "Creating Foundry directories and the SFTP account..."
getent group foundry-data >/dev/null || groupadd --system foundry-data

if ! id foundry-admin >/dev/null 2>&1; then
    useradd --system --home-dir / --shell /usr/sbin/nologin \
        --groups foundry-data foundry-admin
else
    usermod -aG foundry-data foundry-admin
fi

install -d -o root -g root -m 0755 "$FOUNDRY_ETC"
install -d -o root -g root -m 0755 "$FOUNDRY_VERSIONS_ETC"
install -d -o root -g root -m 0755 "$FOUNDRY_INSTANCES_ETC"
install -d -o root -g root -m 0700 "$FOUNDRY_SECRETS_ETC"
install -d -o root -g root -m 0755 "$FOUNDRY_DATA_ROOT"
install -d -o root -g foundry-data -m 0770 "$FOUNDRY_BACKUP_ROOT"
install -d -o root -g root -m 0755 "$CADDY_SNIPPETS_DIR"
install -d -o root -g root -m 0755 "$SSH_KEYS_DIR"
install -d -o root -g root -m 0755 /usr/local/lib/foundry-server
install -d -o root -g root -m 0755 /usr/local/lib/foundry-server/lib
install -d -o root -g root -m 0755 /usr/local/lib/foundry-server/templates
install -d -o caddy -g caddy -m 0750 /var/log/caddy

install -o root -g root -m 0600 "$SFTP_KEY_FILE" "$SSH_KEYS_DIR/foundry-admin"
install -o root -g root -m 0755 "$SCRIPT_DIR/foundryctl" /usr/local/sbin/foundryctl
install -o root -g root -m 0644 "$SCRIPT_DIR/lib/common.sh" \
    /usr/local/lib/foundry-server/lib/common.sh
install -o root -g root -m 0644 "$SCRIPT_DIR/templates/foundry@.service" \
    /etc/systemd/system/foundry@.service
install -o root -g root -m 0644 "$SCRIPT_DIR/templates/sshd-foundry.conf" \
    /etc/ssh/sshd_config.d/90-foundry-sftp.conf
install -o root -g root -m 0644 "$SCRIPT_DIR/templates/jail.local" \
    /etc/fail2ban/jail.d/foundry-server.local
install -o root -g root -m 0644 "$SCRIPT_DIR/templates/placeholder.caddy" \
    "$CADDY_SNIPPETS_DIR/00-placeholder.caddy"
cp -a "$SCRIPT_DIR/templates/." /usr/local/lib/foundry-server/templates/
chmod 0644 /usr/local/lib/foundry-server/templates/*

if [[ ! -f /etc/caddy/Caddyfile.foundry-server-backup ]]; then
    cp -a /etc/caddy/Caddyfile /etc/caddy/Caddyfile.foundry-server-backup 2>/dev/null || true
fi
install -o root -g root -m 0644 "$SCRIPT_DIR/templates/Caddyfile" /etc/caddy/Caddyfile

sshd -t
caddy validate --config /etc/caddy/Caddyfile
docker compose version >/dev/null

systemctl daemon-reload
systemctl enable --now docker ssh fail2ban caddy

if $ENABLE_UFW; then
    log "Configuring UFW..."
    ufw allow "${SSH_PORT}/tcp" comment 'SSH and Foundry SFTP'
    ufw allow 80/tcp comment 'Caddy HTTP'
    ufw allow 443/tcp comment 'Caddy HTTPS'
    ufw --force enable
else
    warn "Skipping UFW configuration."
fi

log "Bootstrap complete."
cat <<'EOF'

SFTP account: foundry-admin (public-key only, jailed in /srv/foundry)
Next: install an image tag with `foundryctl version install ...`, then create an instance.
EOF
