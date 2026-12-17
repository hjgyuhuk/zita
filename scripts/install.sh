#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MODE="user"
ACTION="install"
RUN_TESTS=1

usage() {
  cat <<'EOF'
Usage: scripts/install.sh [options]

Options:
  --user       Install to ~/.local (default, no sudo required)
  --system     Install to /usr/local (requires root / sudo)
  --uninstall  Remove installed binary and systemd user service
  --no-test    Skip `zig build test` before building
  -h, --help   Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) MODE="user" ;;
    --system) MODE="system" ;;
    --uninstall) ACTION="uninstall" ;;
    --no-test) RUN_TESTS=0 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [[ "$MODE" == "system" ]]; then
  if [[ "$EUID" -ne 0 ]]; then
    echo "Error: --system requires root privileges (run with sudo)." >&2
    exit 1
  fi
  BIN_DIR="/usr/local/bin"
  SHARE_DIR="/usr/local/share/zita"
  SERVICE_DIR="/usr/local/lib/systemd/user"
else
  BIN_DIR="${HOME}/.local/bin"
  SHARE_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/zita"
  SERVICE_DIR="${XDG_CONFIG_HOME:-${HOME}/.config}/systemd/user"
fi

BIN_PATH="${BIN_DIR}/zita"
SERVICE_PATH="${SERVICE_DIR}/zita.service"
USER_CONF="${XDG_CONFIG_HOME:-${HOME}/.config}/zita/zita.conf"

do_uninstall() {
  if [[ "$MODE" == "user" ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl --user disable --now zita.service 2>/dev/null || true
  fi

  rm -f "${BIN_PATH}" "${SERVICE_PATH}" "${SHARE_DIR}/zita.conf.example"

  if [[ "$MODE" == "user" ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload 2>/dev/null || true
  fi

  echo "==> Uninstalled zita (${MODE} mode)."
  echo "    User config (${USER_CONF}) and Rime data were preserved."
}

if [[ "$ACTION" == "uninstall" ]]; then
  do_uninstall
  exit 0
fi

# Check required build tools
for tool in zig wayland-scanner; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Error: required build tool '$tool' not found in PATH." >&2
    exit 1
  fi
done

echo "==> Building zita (ReleaseFast, stripped)..."
cd "${ROOT_DIR}"

if [[ "$RUN_TESTS" -eq 1 ]]; then
  zig build test
fi

BUILD_PREFIX="$(mktemp -d "${TMPDIR:-/tmp}/zita-install.XXXXXX")"
trap 'rm -rf "${BUILD_PREFIX}"' EXIT

zig build -Doptimize=ReleaseFast -Dstrip=true --prefix "${BUILD_PREFIX}"

echo "==> Installing files (${MODE} mode)..."
install -Dm755 "${BUILD_PREFIX}/bin/zita" "${BIN_PATH}"
install -Dm644 "${ROOT_DIR}/config/zita.conf.example" "${SHARE_DIR}/zita.conf.example"

# Install systemd user service with ExecStart pointing to the actual binary path
install -d "${SERVICE_DIR}"
sed "s|^ExecStart=.*|ExecStart=${BIN_PATH}|" \
  "${ROOT_DIR}/packaging/systemd/zita.service" > "${SERVICE_PATH}"
chmod 644 "${SERVICE_PATH}"

if [[ "$MODE" == "user" ]]; then
  if [[ ! -f "${USER_CONF}" ]]; then
    install -Dm644 "${ROOT_DIR}/config/zita.conf.example" "${USER_CONF}"
    echo "==> Created default config at ${USER_CONF}"
  else
    echo "==> Kept existing config at ${USER_CONF}"
  fi

  if command -v systemctl >/dev/null 2>&1; then
    systemctl --user daemon-reload 2>/dev/null || true
    if systemctl --user is-active --quiet zita.service 2>/dev/null; then
      echo "==> Restarting running zita.service..."
      systemctl --user restart zita.service
    fi
  fi
fi

cat <<EOF

==> Zita installed successfully!
    Binary  : ${BIN_PATH}
    Service : ${SERVICE_PATH}
    Example : ${SHARE_DIR}/zita.conf.example

Next steps:
  1. Ensure no competing Wayland IME (fcitx5 / ibus) is running.
  2. Enable and start the systemd user service:
       systemctl --user daemon-reload
       systemctl --user enable --now zita.service
  3. Check status / logs:
       systemctl --user status zita.service
       journalctl --user -u zita.service -f
EOF
