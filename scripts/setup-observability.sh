#!/usr/bin/env bash
# Node exporter + Wazuh agent + admin user (SSH key + TOTP, sudo password) + console hardening.
# Called by DataGate Server Control after install-vpn-host.sh. Idempotent.
#
#   sudo ./scripts/setup-observability.sh \
#     --user LINUX_USER \
#     --password-file /path \
#     --totp-secret-file /path \
#     --totp-out /path \
#     --wazuh-manager MANAGER_IP \
#     --wazuh-password-file /path \
#     --agent-name dg-host \
#     --wazuh-version 4.14.5 \
#     --node-exporter-version 1.8.2 \
#     --prometheus-ip PROMETHEUS_IP \
#     [--grub-password-file /path]   # omitted → console TOTP + idle timeout without a GRUB password
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ADMIN_USER=""
PASSWORD_FILE=""
TOTP_SECRET_FILE=""
TOTP_OUT=""
WAZUH_MANAGER=""
WAZUH_PASSWORD_FILE=""
WAZUH_CLIENT_KEY_FILE=""
AGENT_NAME=""
SERVER_ROLE="vpn"
WAZUH_VERSION="4.14.5"
NODE_EXPORTER_VERSION="1.8.2"
PROMETHEUS_IP=""
NODE_EXPORTER_PORT="9100"
GRUB_PASSWORD_FILE=""

die() { echo "ERROR: $*" >&2; exit 1; }
info() { echo "==> $*"; }

cleanup() {
  [[ -n "${PASSWORD_FILE:-}" ]] && rm -f "$PASSWORD_FILE"
  [[ -n "${TOTP_SECRET_FILE:-}" ]] && rm -f "$TOTP_SECRET_FILE"
  [[ -n "${WAZUH_PASSWORD_FILE:-}" ]] && rm -f "$WAZUH_PASSWORD_FILE"
  [[ -n "${GRUB_PASSWORD_FILE:-}" ]] && rm -f "$GRUB_PASSWORD_FILE"
  # An EXIT trap's status becomes the script's exit code — a skipped `&&` above must not turn success into 1.
  return 0
}
trap cleanup EXIT

# Options that take a value: fail with a clear message instead of "unbound variable" / a silent `shift 2`.
need_value() { [[ -n "${2:-}" && "${2:0:2}" != "--" ]] || die "$1 needs a value"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) need_value "$1" "${2:-}"; ADMIN_USER="$2"; shift 2 ;;
    --password-file) need_value "$1" "${2:-}"; PASSWORD_FILE="$2"; shift 2 ;;
    --totp-secret-file) need_value "$1" "${2:-}"; TOTP_SECRET_FILE="$2"; shift 2 ;;
    --totp-out) need_value "$1" "${2:-}"; TOTP_OUT="$2"; shift 2 ;;
    --wazuh-manager) need_value "$1" "${2:-}"; WAZUH_MANAGER="$2"; shift 2 ;;
    --wazuh-password-file) need_value "$1" "${2:-}"; WAZUH_PASSWORD_FILE="$2"; shift 2 ;;
    --wazuh-client-key-file) need_value "$1" "${2:-}"; WAZUH_CLIENT_KEY_FILE="$2"; shift 2 ;;
    --agent-name) need_value "$1" "${2:-}"; AGENT_NAME="$2"; shift 2 ;;
    --server-role) need_value "$1" "${2:-}"; SERVER_ROLE="$2"; shift 2 ;;
    --wazuh-version) need_value "$1" "${2:-}"; WAZUH_VERSION="$2"; shift 2 ;;
    --node-exporter-version) need_value "$1" "${2:-}"; NODE_EXPORTER_VERSION="$2"; shift 2 ;;
    --prometheus-ip) need_value "$1" "${2:-}"; PROMETHEUS_IP="$2"; shift 2 ;;
    --node-exporter-port) need_value "$1" "${2:-}"; NODE_EXPORTER_PORT="$2"; shift 2 ;;
    --grub-password-file) need_value "$1" "${2:-}"; GRUB_PASSWORD_FILE="$2"; shift 2 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[[ -n "$ADMIN_USER" && -n "$PASSWORD_FILE" && -n "$TOTP_SECRET_FILE" && -n "$TOTP_OUT" ]] || die "user, password file, totp files are required"
[[ -n "$WAZUH_MANAGER" && -n "$AGENT_NAME" && -n "$PROMETHEUS_IP" ]] || die "wazuh manager, agent name, and prometheus IP are required"
[[ "$AGENT_NAME" =~ ^[a-z0-9][a-z0-9._-]{0,62}$ ]] || die "invalid agent name: $AGENT_NAME"
[[ "$(id -u)" -eq 0 ]] || die "run as root"
# unattended-upgrades often holds the dpkg lock on a fresh VM: make every apt-get wait for it instead of failing.
echo 'DPkg::Lock::Timeout "900";' > /etc/apt/apt.conf.d/90dgsc-lock-wait
[[ -x "$SCRIPT_DIR/setup-host-ssh.sh" || -f "$SCRIPT_DIR/setup-host-ssh.sh" ]] || die "missing setup-host-ssh.sh"
[[ -f "$SCRIPT_DIR/setup-host-console.sh" ]] || die "missing setup-host-console.sh"

install_node_exporter() {
  local arch cur=""
  case "$(uname -m)" in
    x86_64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac

  if [[ -x /usr/local/bin/node_exporter ]]; then
    cur="$(/usr/local/bin/node_exporter --version 2>&1 | awk 'NR==1 {print $3}' || true)"
  fi
  if [[ "$cur" != "$NODE_EXPORTER_VERSION" ]]; then
    info "Installing node_exporter ${NODE_EXPORTER_VERSION} (${arch})"
    local tmp url
    tmp="$(mktemp -d)"
    url="https://github.com/prometheus/node_exporter/releases/download/v${NODE_EXPORTER_VERSION}/node_exporter-${NODE_EXPORTER_VERSION}.linux-${arch}.tar.gz"
    curl -fsSL --retry 3 --retry-delay 2 -o "$tmp/ne.tar.gz" "$url"
    tar -C "$tmp" -xzf "$tmp/ne.tar.gz"
    install -m 0755 "$tmp/node_exporter-${NODE_EXPORTER_VERSION}.linux-${arch}/node_exporter" /usr/local/bin/node_exporter
    rm -rf "$tmp"
  else
    info "node_exporter ${NODE_EXPORTER_VERSION} already installed"
  fi

  cat >/etc/systemd/system/node_exporter.service <<'EOF'
[Unit]
Description=Prometheus node exporter
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=nobody
ExecStart=/usr/local/bin/node_exporter --web.listen-address=:9100
Restart=on-failure
RestartSec=5
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
  # shellcheck disable=SC2016
  sed -i "s/:9100/:${NODE_EXPORTER_PORT}/" /etc/systemd/system/node_exporter.service
  systemctl daemon-reload
  systemctl enable node_exporter
  systemctl restart node_exporter
  info "node_exporter listening on :${NODE_EXPORTER_PORT}"

  if command -v ufw >/dev/null 2>&1; then
    if ! ufw status | grep -q "${PROMETHEUS_IP}.*${NODE_EXPORTER_PORT}"; then
      ufw allow from "$PROMETHEUS_IP" to any port "$NODE_EXPORTER_PORT" proto tcp comment 'prometheus' || true
      info "UFW allows ${PROMETHEUS_IP} to :${NODE_EXPORTER_PORT}"
    fi
  fi
}

install_wazuh_agent() {
  [[ -f "$SCRIPT_DIR/setup-wazuh-agent.sh" ]] || die "missing setup-wazuh-agent.sh"
  local args=(--manager "$WAZUH_MANAGER" --agent-name "$AGENT_NAME" --version "$WAZUH_VERSION" --role "$SERVER_ROLE")
  [[ -z "$WAZUH_PASSWORD_FILE" ]] || args+=(--password-file "$WAZUH_PASSWORD_FILE")
  [[ -z "$WAZUH_CLIENT_KEY_FILE" ]] || args+=(--client-key-file "$WAZUH_CLIENT_KEY_FILE")
  local status=0
  bash "$SCRIPT_DIR/setup-wazuh-agent.sh" "${args[@]}" || status=$?
  # 3 = installed but not connected: already warned, SSH 2FA and console hardening still run.
  [[ "$status" == 0 || "$status" == 3 ]] || exit "$status"
}

write_sudoers() {
  local tmp f
  tmp="$(mktemp)"
  f=/etc/sudoers.d/datagate-installer
  cat > "$tmp" <<EOF
# Server Control re-install after SSH is key + TOTP. Interactive sudo still asks for the password.
${ADMIN_USER} ALL=(root) NOPASSWD: ${ROOT_DIR}/scripts/install-vpn-host.sh, ${ROOT_DIR}/scripts/install-dashboard-host.sh, ${ROOT_DIR}/scripts/setup-observability.sh, ${ROOT_DIR}/scripts/setup-host-ssh.sh, ${ROOT_DIR}/scripts/setup-host-console.sh
EOF
  visudo -cf "$tmp"
  install -m 0440 "$tmp" "$f"
  rm -f "$tmp"
  info "Passwordless sudo limited to the installer scripts for ${ADMIN_USER}"
}

install_node_exporter
install_wazuh_agent
write_sudoers

info "Creating ${ADMIN_USER} (SSH key + TOTP, sudo password)"
bash "$SCRIPT_DIR/setup-host-ssh.sh" \
  --user "$ADMIN_USER" \
  --password-file "$PASSWORD_FILE" \
  --totp-secret-file "$TOTP_SECRET_FILE" \
  --totp-out "$TOTP_OUT"

info "Hardening the console for ${ADMIN_USER} (TOTP on console login, GRUB password, idle timeout)"
if [[ -n "$GRUB_PASSWORD_FILE" ]]; then
  bash "$SCRIPT_DIR/setup-host-console.sh" --user "$ADMIN_USER" --grub-password-file "$GRUB_PASSWORD_FILE"
else
  bash "$SCRIPT_DIR/setup-host-console.sh" --user "$ADMIN_USER" --skip-grub
fi

info "Observability, SSH 2FA and console hardening finished"
