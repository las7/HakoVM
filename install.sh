#!/bin/sh
# HakoVM installer: downloads the latest signed hako release, then runs `hako setup`.
#   curl -fsSL https://raw.githubusercontent.com/las7/hakovm/main/install.sh | sh
set -eu
REPO="las7/hakovm"
BIN_DIR="${HAKO_BIN_DIR:-$HOME/.local/bin}"

[ "$(uname -s)" = "Darwin" ] || { echo "hako needs macOS"; exit 1; }
[ "$(uname -m)" = "arm64" ] || { echo "hako needs Apple Silicon"; exit 1; }
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 26 ] || { echo "hako needs macOS 26 or later (found $(sw_vers -productVersion))"; exit 1; }

tag=$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -1)
[ -n "$tag" ] || { echo "could not resolve latest release"; exit 1; }
url="https://github.com/$REPO/releases/download/$tag/hako-$tag-arm64.tar.gz"

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
echo "Downloading hako $tag..."
curl -fsSL "$url" | tar -xz -C "$tmp"
mkdir -p "$BIN_DIR"
install -m 755 "$tmp/hako" "$BIN_DIR/hako"
# The tarball is signed with the virtualization entitlement, but re-sign locally
# in case the download path stripped it.
codesign --force --sign - --timestamp=none --entitlements "$tmp/vz.entitlements" "$BIN_DIR/hako" 2>/dev/null || true
echo "Installed $BIN_DIR/hako"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "Add to PATH:  export PATH=\"$BIN_DIR:\$PATH\"";; esac

"$BIN_DIR/hako" setup
