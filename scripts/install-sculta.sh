#!/usr/bin/env bash
set -euo pipefail

SCULTA_VERSION="${SCULTA_VERSION:-v0.4.7}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/.local/bin}"

OS="$(uname -s)"
ARCH="$(uname -m)"

case "${OS}:${ARCH}" in
  Darwin:arm64)  ASSET="sculta-macos-aarch64" ;;
  Darwin:x86_64) ASSET="sculta-macos-x86_64" ;;
  Linux:x86_64)  ASSET="sculta-linux-x86_64-musl" ;;
  Linux:aarch64) ASSET="sculta-linux-aarch64-musl" ;;
  *)
    echo "Unsupported platform: ${OS}/${ARCH}" >&2
    exit 1
    ;;
esac

BASE_URL="https://github.com/wrong-nebula/sculta/releases/download/${SCULTA_VERSION}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading ${ASSET}.tar.gz (${SCULTA_VERSION})..."
curl -fsSL "${BASE_URL}/${ASSET}.tar.gz" -o "${TMP_DIR}/${ASSET}.tar.gz"
curl -fsSL "${BASE_URL}/${ASSET}.sha256" -o "${TMP_DIR}/${ASSET}.sha256"

echo "Verifying SHA-256..."
grep "  ${ASSET}.tar.gz\$" "${TMP_DIR}/${ASSET}.sha256" > "${TMP_DIR}/expected.sha256"
(
  cd "$TMP_DIR"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -c expected.sha256
  else
    sha256sum -c expected.sha256
  fi
)

mkdir -p "$INSTALL_DIR"
tar -xzf "${TMP_DIR}/${ASSET}.tar.gz" -C "$TMP_DIR"
install -m 0755 "${TMP_DIR}/sculta" "${INSTALL_DIR}/sculta"
xattr -d com.apple.quarantine "${INSTALL_DIR}/sculta" >/dev/null 2>&1 || true
if ! "${INSTALL_DIR}/sculta" --version >/dev/null 2>&1; then
  codesign --force --sign - "${INSTALL_DIR}/sculta" >/dev/null 2>&1 || true
fi
if [[ -f "${TMP_DIR}/sculta-mcp" ]]; then
  install -m 0755 "${TMP_DIR}/sculta-mcp" "${INSTALL_DIR}/sculta-mcp"
  xattr -d com.apple.quarantine "${INSTALL_DIR}/sculta-mcp" >/dev/null 2>&1 || true
fi

echo "Installed: $("${INSTALL_DIR}/sculta" --version) -> ${INSTALL_DIR}/sculta"
