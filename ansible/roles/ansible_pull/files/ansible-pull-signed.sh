#!/usr/bin/env bash
# Applies the last commit of main to this server, when the maintainer signed it.
#
#   ansible-pull-signed <repository> <inventory, relative to the repository>
#
# It fetches main once, and keeps the full hash of that commit: what is checked is
# what runs, whatever is pushed in the meantime. The commit is refused unless the
# maintainer's key signed it and it descends from the last one applied, and from the
# last one started: a run that fails can have changed the server already.
#
# What the server trusts is in /etc/ansible-pull, and the last commit applied in
# /var/lib/ansible-pull/commit. The first-boot script (#52) writes them. The last
# commit started is next to it, in `started`: this script alone writes it.
#
# After a success, it calls the address in /etc/ansible-pull/heartbeat-url, when
# there is one: a dead man's switch, which warns when the calls stop.
set -euo pipefail
export LC_ALL=C.UTF-8 # an encoding that Ansible takes
# No setting of git from elsewhere: one could name another program than gpg.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0

trusted=/etc/ansible-pull
state=/var/lib/ansible-pull
# Far above the whole history, which is under 1 MB: this repository is text.
fetch_limit_mb=50

if (($# != 2)); then
  echo "usage: ansible-pull-signed <repository> <inventory>" >&2
  exit 2
fi
repository="$1"
inventory="$2"

refuse() {
  echo "refused: $1. Nothing was applied." >&2
  exit 1
}

# record <file>: keeps $commit there. On the disk before it takes the place of the
# old one: a power cut leaves one of the two, never an empty file that refuses every
# later run. Then the folder, so that the new one is there before what follows.
record() {
  echo "$commit" >"$state/$1.new"
  sync "$state/$1.new"
  mv "$state/$1.new" "$state/$1"
  sync "$state"
}

# The whole fingerprint: a short key ID can be forged.
fingerprint="$(cat "$trusted/signing-key.fingerprint")" ||
  refuse "the fingerprint of the signing key is missing"
[[ "$fingerprint" =~ ^[0-9A-F]{40}$ ]] ||
  refuse "the fingerprint of the signing key is not 40 capital hex digits"
[[ -s "$trusted/signing-key.asc" ]] || refuse "the signing key is missing"
applied="$(cat "$state/commit")" || refuse "the last commit applied is missing"
[[ "$applied" =~ ^[0-9a-f]{40}$ ]] || refuse "the last commit applied is not a full hash"
# Not there before the first run.
started="$applied"
if [[ -e "$state/started" ]]; then started="$(cat "$state/started")"; fi
[[ "$started" =~ ^[0-9a-f]{40}$ ]] || refuse "the last commit started is not a full hash"

# What a run fetches goes with it, so a refused commit does not stay on the disk.
# The name is always the same: the next run deletes what a power cut left there,
# such as a lock of git or an empty object, which would refuse every later run.
run="$state/run"
trap 'rm -rf "$run"' EXIT
rm -rf "$run"
mkdir -m 0700 "$run"

# The only fetch from the repository. From here on, only $commit counts.
# The limit is one of each file: unpackLimit keeps the download in a single one.
fetched="$run/repo.git"
git init --quiet --bare "$fetched"
(
  ulimit -f $((fetch_limit_mb * 1024))
  git -C "$fetched" -c fetch.unpackLimit=1 fetch --quiet --no-tags "$repository" \
    +refs/heads/main:refs/heads/main
) || refuse "main cannot be fetched, or is over $fetch_limit_mb MB"
commit="$(git -C "$fetched" rev-parse --verify 'refs/heads/main^{commit}')"

# A keyring for this check alone, with nothing but the key of the server.
keyring="$run/keyring"
mkdir -m 0700 "$keyring"
# --no-autostart: there is no gpg-agent, and a public key needs none.
GNUPGHOME="$keyring" gpg --batch --quiet --no-autostart --import "$trusted/signing-key.asc" ||
  refuse "the signing key cannot be read"
signature="$(GNUPGHOME="$keyring" git -C "$fetched" verify-commit --raw "$commit" 2>&1)" ||
  refuse "$commit has no valid signature of the maintainer"
# GOODSIG: not the one of a key that is expired or revoked. The last field of
# VALIDSIG is the fingerprint of the primary key, also when a subkey signed.
awk -v want="$fingerprint" '
  $1 == "[GNUPG:]" && $2 == "GOODSIG" { good++ }
  $1 == "[GNUPG:]" && $2 == "VALIDSIG" { valid++; key = $NF }
  END { exit !(good == 1 && valid == 1 && key == want) }' <<<"$signature" ||
  refuse "$commit has no valid signature of the maintainer"

# The same commit passes: each run puts back what was changed by hand.
git -C "$fetched" merge-base --is-ancestor "$applied" "$commit" ||
  refuse "$commit does not descend from $applied, the last commit applied"
git -C "$fetched" merge-base --is-ancestor "$started" "$commit" ||
  refuse "$commit does not descend from $started, the last commit started"
record started

# Nothing of the commit was used before this line.
checkout="$run/checkout"
git clone --quiet --no-checkout "$fetched" "$checkout"
git -C "$checkout" checkout --quiet --force --detach "$commit"

# Kept between the runs, and installed only when their hashes change: an outage of
# Galaxy must not stop every run. The copy of the hashes goes first and comes back
# last, once the collections are on the disk: a power cut means a new install.
hashes="$checkout/ansible/requirements.sha256"
collections="$state/collections"
if ! cmp --quiet "$hashes" "$collections.sha256"; then
  bash "$checkout/scripts/collections.sh" install
  rm -f "$collections.sha256"
  rm -rf "$collections"
  mv "$checkout/ansible/collections" "$collections"
  sync --file-system "$state"
  cp "$hashes" "$collections.sha256"
fi
# In place of the path in ansible.cfg, which is in the checkout.
export ANSIBLE_COLLECTIONS_PATH="$collections"

# From this folder, where the relative path of the inventory leads nowhere:
# ansible-pull would use an inventory that it finds before its checkout, match no
# host, and skip the checkout without a word. Without --limit, it looks for the
# name of this machine, which the inventory does not have. Never --force: it runs
# the playbook even when the checkout failed.
cd "$state"
ansible-pull --url "$fetched" --checkout "$commit" --directory "$checkout" \
  --inventory "$inventory" --limit server ansible/site.yml

record commit
echo "applied: $commit"

# The address is a secret: whoever has it can hide that the runs stopped. curl
# reads it on its standard input, so it is on no command line, and what curl says
# is dropped, since it can quote it. The commit is applied: no failure from here
# on is one of the run. A redirect is a failure: curl does not follow it, and exits
# 0 all the same.
address="$(tr -d '[:space:]' 2>/dev/null <"$trusted/heartbeat-url")" || address=
if [[ -z "$address" ]]; then
  echo "no heartbeat: $trusted/heartbeat-url is missing or blank"
  exit 0
fi
called=0
answer="$(printf 'url = "%s"\n' "$address" |
  curl --config - --proto '=https' --fail --silent --max-time 10 --retry 3 \
    --output /dev/null --write-out '%{http_code}' 2>/dev/null)" || called=$?
if ((called == 0)) && [[ "$answer" == 2?? ]]; then
  echo "heartbeat: sent"
else
  echo "heartbeat: the call failed, curl exit $called, HTTP status ${answer:-none}" >&2
fi
