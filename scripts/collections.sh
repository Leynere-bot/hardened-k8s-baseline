#!/usr/bin/env bash
# Installs the Ansible collections of ansible/requirements.yml, or updates their hashes.
#
#   collections.sh install   downloads the archives, compares their SHA-256 with
#                            ansible/requirements.sha256, then installs them offline
#   collections.sh update    downloads the archives and writes their SHA-256
#
# The list of hashes has to be the exact one of the archives: a hash that is
# wrong, missing or left over stops the script before it installs anything. The
# collections are installed next to the old ones, then take their place, so a
# run that fails changes nothing.
set -euo pipefail
export LC_ALL=C.UTF-8 # the order of the archives, in an encoding that Ansible takes

cd "$(dirname "${BASH_SOURCE[0]}")/../ansible"
hashes=requirements.sha256
mode="${1:-}"
if [[ "$mode" != install && "$mode" != update ]]; then
  echo "usage: collections.sh install|update" >&2
  exit 2
fi

tmp="$(mktemp -d "$PWD/.collections.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

ansible-galaxy collection download --no-deps --requirements-file requirements.yml --download-path "$tmp/archives"
found="$(cd "$tmp/archives" && sha256sum -- *.tar.gz)"

if [[ "$mode" == update ]]; then
  printf '%s\n' "$found" >"$hashes"
  exit 0
fi

if ! diff -u --label "$hashes" --label downloaded "$hashes" - <<<"$found"; then
  echo "refused: the archives are not the ones of ansible/$hashes. Nothing was installed." >&2
  exit 1
fi
# --force: without it, a collection that is already in the user's own folder is
# not installed here.
ansible-galaxy collection install --force --offline --no-deps --collections-path "$tmp/new" "$tmp"/archives/*.tar.gz
rm -rf collections
mv "$tmp/new" collections
