#!/usr/bin/env bash
# Writes the SHA-256 of cloudflared's pinned version in version.env, after a
# change of this version. A download that fails changes nothing.
set -euo pipefail

pin="$(dirname "${BASH_SOURCE[0]}")/../ansible/roles/cloudflared/files/version.env"
# shellcheck source=ansible/roles/cloudflared/files/version.env
source "$pin"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

curl --fail --location --proto =https --proto-redir =https --silent --show-error \
  --output "$tmp/cloudflared" \
  "https://github.com/cloudflare/cloudflared/releases/download/$CLOUDFLARED_VERSION/cloudflared-linux-amd64"
hash="$(sha256sum "$tmp/cloudflared" | cut -d' ' -f1)"
sed -i "s/^CLOUDFLARED_SHA256=.*/CLOUDFLARED_SHA256=$hash/" "$pin"
