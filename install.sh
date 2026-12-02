#!/bin/sh
# HakoVM installer: downloads a signed hako release, checks it, then runs `hako setup`.
#   curl -fsSL https://raw.githubusercontent.com/las7/HakoVM/main/install.sh | sh
# Options (environment):
#   HAKO_VERSION=v0.4.0   install this release instead of the latest
#   HAKO_BIN_DIR=DIR      install here instead of ~/.local/bin
#   HAKO_NO_SETUP=1       skip `hako setup` (kernel and base image download)
set -eu
REPO="las7/HakoVM"
BIN_DIR="${HAKO_BIN_DIR:-$HOME/.local/bin}"

[ "$(uname -s)" = "Darwin" ] || { echo "hako needs macOS"; exit 1; }
[ "$(uname -m)" = "arm64" ] || { echo "hako needs Apple Silicon"; exit 1; }
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 26 ] || { echo "hako needs macOS 26 or later (found $(sw_vers -productVersion))"; exit 1; }

tag="${HAKO_VERSION:-}"
if [ -z "$tag" ]; then
  # The redirect of /releases/latest names the tag and, unlike the API, has no rate limit.
  tag=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" | sed -n 's|.*/releases/tag/||p')
fi
case "$tag" in v[0-9]*) ;; *) echo "could not resolve the latest release (got '$tag'); set HAKO_VERSION=vX.Y.Z"; exit 1;; esac
asset="hako-$tag-arm64.tar.gz"
url="https://github.com/$REPO/releases/download/$tag/$asset"

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
echo "Downloading hako $tag..."
curl -fsSL -o "$tmp/$asset" "$url"
curl -fsSL -o "$tmp/$asset.sha256" "$url.sha256"

# A download cut short or swapped on the way fails here instead of being installed.
want=$(awk '{print $1; exit}' "$tmp/$asset.sha256")
have=$(shasum -a 256 "$tmp/$asset" | awk '{print $1}')
[ -n "$want" ] && [ "$want" = "$have" ] || { echo "checksum mismatch for $asset: expected $want, got $have"; exit 1; }

# Releases from v0.4.0 carry a build attestation. Check it when the GitHub CLI is here.
if command -v gh >/dev/null 2>&1 && gh attestation verify "$tmp/$asset" --repo "$REPO" >/dev/null 2>&1; then
  echo "Verified: built by $REPO's release workflow"
else
  echo "Checksum OK. To also check where it was built: gh attestation verify $asset --repo $REPO"
fi

mkdir "$tmp/pkg"
tar -xzf "$tmp/$asset" -C "$tmp/pkg"
mkdir -p "$BIN_DIR"
install -m 755 "$tmp/pkg/hako" "$BIN_DIR/hako"
# hako needs the virtualization entitlement. The release is already signed with
# it; sign again here in case the copy dropped the signature.
codesign --force --sign - --timestamp=none --entitlements "$tmp/pkg/vz.entitlements" "$BIN_DIR/hako" 2>/dev/null || true
echo "Installed $BIN_DIR/hako ($("$BIN_DIR/hako" --version 2>/dev/null || echo "$tag"))"
case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "Add to PATH:  export PATH=\"$BIN_DIR:\$PATH\"";; esac

[ -n "${HAKO_NO_SETUP:-}" ] || "$BIN_DIR/hako" setup
