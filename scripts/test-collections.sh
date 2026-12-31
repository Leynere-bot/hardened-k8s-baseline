#!/usr/bin/env bash
# Tests collections.sh in a scratch folder, with the real ansible-galaxy and two
# invented collections, read from files: it needs no network.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
ansible="$tmp/repo/ansible"
hashes="$ansible/requirements.sha256"
installed="$ansible/collections/ansible_collections/test"
export ANSIBLE_HOME="$tmp/home" ANSIBLE_GALAXY_SERVER=http://127.0.0.1:9
failures=0

# expect <name> <wanted exit> <command...>
expect() {
  local name="$1" want="$2" got=0
  shift 2
  "$@" >"$tmp/out" 2>&1 || got=$?
  if [[ "$got" == "$want" ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $got, wanted $want)"
    sed 's/^/  | /' "$tmp/out"
    failures=$((failures + 1))
  fi
}

collections() {
  bash "$tmp/repo/scripts/collections.sh" "$@"
}

# archive <name> <text>: an archive whose README holds the text. It depends on a
# collection that does not exist, which --no-deps has to leave alone.
archive() {
  mkdir -p "$tmp/$1"
  printf '%s\n' "$2" >"$tmp/$1/README.md"
  printf '%s\n' "namespace: test" "name: $1" "version: 1.0.0" "readme: README.md" "authors: [test]" \
    'dependencies: {"test.absent": "1.0.0"}' >"$tmp/$1/galaxy.yml"
  ansible-galaxy collection build --force --output-path "$tmp" "$tmp/$1" >/dev/null 2>&1
}

mkdir -p "$tmp/repo/scripts" "$ansible"
cp "$repo/scripts/collections.sh" "$tmp/repo/scripts/"
printf 'collections:\n' >"$ansible/requirements.yml"
for name in one two; do
  archive "$name" first
  printf '  - {name: %s, type: file}\n' "$tmp/test-$name-1.0.0.tar.gz" >>"$ansible/requirements.yml"
done

expect "no file of hashes: refused" 1 collections install
expect "nothing is installed" 1 test -e "$ansible/collections"

expect "update writes the hashes" 0 collections update
cp "$hashes" "$tmp/good"
expect "they are the ones of the archives" 0 bash -c 'cd "$1" && sha256sum --check --strict "$2"' _ "$tmp" "$hashes"

sed -i 1d "$hashes"
expect "a missing hash: refused" 1 collections install
expect "nothing is installed" 1 test -e "$ansible/collections"

{ cat "$tmp/good"; sed -n '1s/one/three/p' "$tmp/good"; } >"$hashes"
expect "a hash without its archive: refused" 1 collections install

cp "$tmp/good" "$hashes"
archive two changed
expect "a changed archive: refused" 1 collections install
expect "nothing is installed" 1 test -e "$ansible/collections"

archive two first
collections update >/dev/null 2>&1
mkdir -p "$installed/removed"
expect "the right hashes: installed" 0 collections install
expect "both are there" 0 test -e "$installed/one/README.md" -a -e "$installed/two/README.md"
expect "a collection that is not in the list is gone" 1 test -e "$installed/removed"

archive two changed
expect "a changed archive, once installed: refused" 1 collections install
expect "the installed one stays" 0 grep -qx first "$installed/two/README.md"
# ansible-galaxy also reads the user's own folder: it must not count what is there as installed.
archive two first
collections update >/dev/null 2>&1
ansible-galaxy collection install --offline --no-deps --collections-path "$ANSIBLE_HOME/collections" \
  "$tmp"/test-*.tar.gz >/dev/null 2>&1
expect "the user's folder has both" 0 test -e "$ANSIBLE_HOME/collections/ansible_collections/test/one/README.md" \
  -a -e "$ANSIBLE_HOME/collections/ansible_collections/test/two/README.md"
expect "the same ones in the user's folder: installed" 0 collections install
expect "both are there" 0 test -e "$installed/one/README.md" -a -e "$installed/two/README.md"
expect "no temporary folder is left" 1 compgen -G "$ansible/.collections.*"

if ((failures > 0)); then
  echo "$failures collection test(s) failed" >&2
  exit 1
fi
echo "all collection tests passed"
