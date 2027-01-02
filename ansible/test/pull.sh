#!/usr/bin/env bash
# Tests what applies the signed commits, in the container of `task test-ansible`,
# on a local repository with a small playbook. The keys are made here, and
# trusted by nothing else.
#
#   pull.sh on      once the playbook ran with the age key and the token
set -euo pipefail

mode="${1:-}"
if [[ "$mode" != on ]]; then
  echo "usage: pull.sh on" >&2
  exit 2
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
trusted=/etc/ansible-pull
state=/var/lib/ansible-pull
# shellcheck source=ansible/test/expect.sh
source "$here/expect.sh"

# What the playbook of each commit writes: one line for a run of it.
ran="$tmp/ran"
# One line for each install of the collections.
collections="$tmp/collections"
origin="$tmp/origin.git"
source="$tmp/source"
keys="$tmp/keys"

# new_key <name> [<option of gpg>...]: makes a key, and writes its public part and
# its fingerprint. A subkey signs, as with a key whose primary part is kept away.
new_key() {
  local name="$1" expiry=never
  shift
  if [[ "$name" == expired ]]; then expiry=1y; fi
  local make=(gpg --batch --quiet --pinentry-mode loopback --passphrase '' "$@")
  "${make[@]}" --quick-generate-key "$name <$name@example.com>" ed25519 cert "$expiry"
  gpg --list-keys --with-colons "$name@example.com" |
    awk -F: '$1 == "fpr" && !found { print $10; found = 1 }' >"$tmp/$name.fingerprint"
  "${make[@]}" --quick-add-key "$(cat "$tmp/$name.fingerprint")" ed25519 sign "$expiry"
  gpg --armor --export "$name@example.com" >"$tmp/$name.asc"
}

# commit <label> <key, or unsigned> <parent, or none> [<text of the hashes>]: makes
# a commit whose playbook writes its label, and keeps its hash in ${hash[<label>]}.
declare -A hash
commit() {
  local label="$1" key="$2" parent="$3" hashes="${4:-first}" tree options=()
  {
    printf '%s\n' '- hosts: server' '  gather_facts: false' '  tasks:' "    - shell: echo $label >>$ran"
    # The playbook of this one runs, then fails.
    if [[ "$label" == broken ]]; then echo '    - fail:'; fi
  } >"$source/ansible/site.yml"
  echo "$hashes" >"$source/ansible/requirements.sha256"
  git -C "$source" add --all
  tree="$(git -C "$source" write-tree)"
  if [[ "$parent" != none ]]; then options+=(-p "${hash[$parent]}"); fi
  if [[ "$key" != unsigned ]]; then options+=("-S$key@example.com"); fi
  hash[$label]="$(git -C "$source" -c gpg.program="$tmp/gpg-$key" \
    commit-tree "${options[@]}" -m "$label" "$tree")"
}

push() { git -C "$source" push --quiet --force "$origin" "${hash[$1]}:refs/heads/main"; }

# trust <name of the key>: as the first-boot script will do.
trust() {
  cp "$tmp/$1.asc" "$trusted/signing-key.asc"
  cp "$tmp/$1.fingerprint" "$trusted/signing-key.fingerprint"
}

pull() { /usr/local/sbin/ansible-pull-signed "$origin" ansible/inventory/example.yml; }

# What a refusal leaves as it was.
traces() { cat "$ran" "$collections" "$state/commit" 2>&1 || true; }

# refused <reason>: the run fails, says why, and applies nothing.
refused() {
  local got=0 before
  before="$(traces)"
  pull >"$tmp/pull" 2>&1 || got=$?
  cat "$tmp/pull"
  diff <(echo 1) <(echo "$got") && diff <(echo "$before") <(traces) &&
    grep "^refused: .*$1.*\. Nothing was applied\.$" "$tmp/pull"
}

# applied <label>...: these playbooks ran since the last call, and the last one is recorded.
applied() {
  local got=0
  diff <(printf '%s\n' "$@") "$ran" && diff <(echo "${hash[${!#}]}") "$state/commit" || got=1
  : >"$ran"
  return "$got"
}

installs() { diff <(echo "$1") <(wc -l <"$collections"); }

# pushed_meanwhile <label>: runs the script. This commit is pushed once the check is
# done, right before the real ansible-pull starts.
pushed_meanwhile() {
  cat >"$tmp/bin/ansible-pull" <<END
#!/usr/bin/env bash
set -e
git -C "$source" push --quiet --force "$origin" "${hash[$1]}:refs/heads/main"
exec /usr/bin/ansible-pull "\$@"
END
  chmod +x "$tmp/bin/ansible-pull"
  PATH="$tmp/bin:$PATH" pull && diff <(echo "${hash[$1]}") <(git -C "$origin" rev-parse main)
}

# The expired key signed while it was valid: only its date is wrong.
expired_signature() {
  GNUPGHOME="$keys" git -C "$source" verify-commit --raw "${hash[expired]}" >"$tmp/raw" 2>&1 || true
  cat "$tmp/raw"
  grep -q '^\[GNUPG:\] EXPKEYSIG ' "$tmp/raw" &&
    grep -q "^\[GNUPG:\] VALIDSIG .* $(cat "$tmp/expired.fingerprint")$" "$tmp/raw"
}

mkdir -m 0700 "$keys"
mkdir -p "$tmp/bin" "$source"/{scripts,ansible/inventory}
touch "$ran" "$collections"

# gpg-agent is there to sign only: the script has to work with the packages of the role.
apt-get install -y --no-install-recommends gpg-agent >"$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
(
  export GNUPGHOME="$keys"
  new_key maintainer
  new_key other
  new_key expired --faked-system-time 20240101T000000
) >"$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }
for name in maintainer other expired; do
  faked=
  if [[ "$name" == expired ]]; then faked='--faked-system-time 20240601T000000'; fi
  printf '#!/bin/sh\nexec gpg --homedir "%s" %s "$@"\n' "$keys" "$faked" >"$tmp/gpg-$name"
  chmod +x "$tmp/gpg-$name"
done
cat "$tmp"/{maintainer,other}.asc >"$tmp/both.asc"

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
git init --quiet --bare --initial-branch=main "$origin"
git init --quiet --initial-branch=main "$source"
echo 'ansible/collections/' >"$source/.gitignore"
cp "$here/../../ansible.cfg" "$source/"
cat >"$source/ansible/inventory/example.yml" <<'YAML'
server:
  hosts:
    node:
      ansible_connection: local
YAML
# In place of the real one, which downloads them: it deletes the old ones too.
cat >"$source/scripts/collections.sh" <<END
cd "\$(dirname "\$0")/../ansible"
rm -rf collections
mkdir collections
echo "\$1" >>"$collections"
END

commit start maintainer none
commit good maintainer start
commit unsigned unsigned start
commit other other start
commit expired expired start
commit unrelated maintainer none
commit newer maintainer good
commit hashes maintainer newer second
commit late unsigned hashes second
commit broken maintainer hashes second
commit fixed maintainer broken second
apt-get purge -y gpg-agent >"$tmp/out" 2>&1 || { cat "$tmp/out"; exit 1; }

push good
trust maintainer
expect "without a starting point: refused" 0 refused 'the last commit applied is missing'
echo "${hash[start]}" >"$state/commit"
rm "$trusted/signing-key.fingerprint"
expect "without a fingerprint: refused" 0 refused 'fingerprint of the signing key is missing'
tail -c 17 "$tmp/maintainer.fingerprint" >"$trusted/signing-key.fingerprint"
expect "a short key ID as the fingerprint: refused" 0 refused 'not 40 capital hex digits'
trust maintainer
rm "$trusted/signing-key.asc"
expect "without the signing key: refused" 0 refused 'the signing key is missing'
trust maintainer

push unsigned
expect "an unsigned commit: refused" 0 refused 'no valid signature'
push other
expect "a commit signed by another key: refused" 0 refused 'no valid signature'
cp "$tmp/both.asc" "$trusted/signing-key.asc"
expect "a commit signed by another key of the key file: refused" 0 refused 'no valid signature'
push expired
trust expired
expect "the commit of the expired key has its whole signature" 0 expired_signature
expect "a commit signed by an expired key: refused" 0 refused 'no valid signature'
trust maintainer

push good
expect "a good commit: the run works" 0 pull
expect "a good commit: applied once, and recorded" 0 applied good
expect "a good commit: the collections are installed" 0 installs 1
expect "the same commit again: the run works" 0 pull
expect "the same commit again: applied again" 0 applied good
expect "the same commit again: the collections are not installed again" 0 installs 1

push start
expect "an older signed commit forced onto main: refused" 0 refused 'does not descend from'
push unrelated
expect "a signed commit of a rewritten history: refused" 0 refused 'does not descend from'

push newer
expect "a signed push between the check and the run: the run works" 0 pushed_meanwhile hashes
expect "a signed push between the check and the run: only the checked commit is applied" 0 \
  applied newer
expect "a signed push between the check and the run: the next run works" 0 pull
expect "a signed push between the check and the run: the next run applies it" 0 applied hashes
expect "other hashes: the collections are installed once more" 0 installs 2
expect "an unsigned push between the check and the run: the run works" 0 pushed_meanwhile late
expect "an unsigned push between the check and the run: only the checked commit is applied" 0 \
  applied hashes
expect "an unsigned push between the check and the run: the next run is refused" 0 \
  refused 'no valid signature'

push broken
expect "a playbook that fails: the run fails" 2 pull
expect "a playbook that fails: it ran" 0 diff <(echo broken) "$ran"
expect "a playbook that fails: its commit is not recorded" 0 \
  diff <(echo "${hash[hashes]}") "$state/commit"
: >"$ran"
push fixed
expect "a fix on top of it: the run works" 0 pull
expect "a fix on top of it: applied, and recorded" 0 applied fixed

# Without them, a later run is refused.
rm "$trusted"/signing-key.{asc,fingerprint} "$state/commit"
rm -r "${state:?}"/{repo.git,checkout}

finish ansible-pull
