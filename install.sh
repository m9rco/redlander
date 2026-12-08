#!/usr/bin/env sh
set -eu

REPO="${REDLANDER_REPO:-m9rco/redlander}"
ROLE="agent"
VERSION="latest"
PREFIX=""
CONNECT_CENTER=""

usage() {
  cat <<'EOF'
Usage: install.sh [options]
  --role <agent|center|both>  Components to install (default: agent)
  --version <vX.Y.Z|latest>   Release tag to install (default: latest)
  --prefix <dir>              Install prefix (default: ~/.local or /usr/local for root)
  --connect <center-host>     After installing agent, immediately run `redlander-agent pair --center <host>`
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --role) ROLE="$2"; shift 2 ;;
    --version) VERSION="$2"; shift 2 ;;
    --prefix) PREFIX="$2"; shift 2 ;;
    --connect) CONNECT_CENTER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
  esac
done

if [ -z "$PREFIX" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    PREFIX="/usr/local"
  else
    PREFIX="$HOME/.local"
  fi
fi

OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
case "$OS" in
  darwin) OS="macos" ;;
  linux) OS="linux" ;;
  *) echo "Unsupported OS: $OS" >&2; exit 1 ;;
esac
case "$ARCH" in
  arm64|aarch64) ARCH="aarch64" ;;
  x86_64|amd64) ARCH="x86_64" ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

ARCHIVE="redlander-${OS}-${ARCH}.tar.gz"
if [ "$VERSION" = "latest" ]; then
  BASE_URL="https://github.com/${REPO}/releases/latest/download"
else
  BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading ${ARCHIVE} from ${BASE_URL}..."
curl -fsSL --retry 3 "${BASE_URL}/${ARCHIVE}" -o "${TMP_DIR}/${ARCHIVE}"
curl -fsSL --retry 3 "${BASE_URL}/SHA256SUMS" -o "${TMP_DIR}/SHA256SUMS"

EXPECTED="$(grep "  ${ARCHIVE}\$" "${TMP_DIR}/SHA256SUMS" | awk '{print $1}')"
if [ -z "$EXPECTED" ]; then
  echo "Checksum entry for ${ARCHIVE} not found in SHA256SUMS" >&2
  exit 1
fi

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "${TMP_DIR}/${ARCHIVE}" | awk '{print $1}')"
else
  ACTUAL="$(shasum -a 256 "${TMP_DIR}/${ARCHIVE}" | awk '{print $1}')"
fi

if [ "$EXPECTED" != "$ACTUAL" ]; then
  echo "SHA256 mismatch for ${ARCHIVE}: expected ${EXPECTED}, got ${ACTUAL}" >&2
  exit 1
fi

tar -xzf "${TMP_DIR}/${ARCHIVE}" -C "${TMP_DIR}"
mkdir -p "${PREFIX}/bin"

install_bin() {
  BIN_NAME="$1"
  if [ ! -f "${TMP_DIR}/${BIN_NAME}" ]; then
    echo "Binary ${BIN_NAME} missing from archive" >&2
    exit 1
  fi
  cp "${TMP_DIR}/${BIN_NAME}" "${PREFIX}/bin/${BIN_NAME}.new"
  chmod 755 "${PREFIX}/bin/${BIN_NAME}.new"
  mv "${PREFIX}/bin/${BIN_NAME}.new" "${PREFIX}/bin/${BIN_NAME}"
  echo "Installed ${PREFIX}/bin/${BIN_NAME}"
}

case "$ROLE" in
  agent) install_bin redlander-agent ;;
  center) install_bin redlander-center ;;
  both)
    install_bin redlander-agent
    install_bin redlander-center
    ;;
  *) echo "Invalid --role: $ROLE" >&2; exit 1 ;;
esac

if [ -n "$CONNECT_CENTER" ] && [ "$ROLE" != "center" ]; then
  exec "${PREFIX}/bin/redlander-agent" pair --center "$CONNECT_CENTER"
fi
