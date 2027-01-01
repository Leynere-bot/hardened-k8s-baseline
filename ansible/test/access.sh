#!/usr/bin/env bash
# Tests who gets in, in the container of `task test-ansible`, over real SSH
# connections.
#
#   access.sh before   ahead of the playbook: makes the default account as
#                      cloud-init does, and shows what the hardening has to change
#   access.sh failed   once the playbook failed after the hardening of SSH, with no
#                      restart of the container
#   access.sh after    once the playbook ran and the container restarted
#
# The key is made here, and stays in the container.
set -euo pipefail

mode="${1:-}"
if [[ "$mode" != before && "$mode" != failed && "$mode" != after ]]; then
  echo "usage: access.sh before|failed|after" >&2
  exit 2
fi
state=/root/access
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=ansible/test/expect.sh
source "$here/expect.sh"

# login <account> <ssh option or command>...: with the key, and the host key
# seen before the hardening. The settings of the server's own client are left out.
login() {
  local account="$1"
  shift
  ssh -F none -i "$state/key" -o UserKnownHostsFile="$state/known_hosts" \
    -o StrictHostKeyChecking=yes -o ConnectTimeout=10 "$account@127.0.0.1" "$@" </dev/null
}

# prints <wanted output> <command...>: what goes to stderr, such as a warning of
# sudo, is shown but not compared.
prints() {
  local want="$1"
  shift
  diff <(echo "$want") <("$@")
}

# says <text> <command...>: the command fails, and its output has the text.
says() {
  local want="$1" got=0
  shift
  "$@" >"$tmp/said" 2>&1 || got=$?
  cat "$tmp/said"
  [[ "$got" != 0 ]] && grep -qF -- "$want" "$tmp/said"
}

sudo_works() { prints root login debian -o BatchMode=yes sudo -n id -un; }
max_age() { getent shadow "$1" | cut -d: -f5; }
host_keys() { ssh-keyscan 127.0.0.1 2>/dev/null | grep -v '^#'; }
root_is_refused() {
  says "Permission denied (publickey)." login root -o BatchMode=yes id -un
}

if [[ "$mode" == before ]]; then
  # Not UTC, for updates.sh: the playbook has to set it.
  ln -sf /usr/share/zoneinfo/Europe/Paris /etc/localtime

  # As cloud-init makes it: a locked password, a key, and sudo without a password.
  useradd --uid 1000 --create-home --shell /bin/bash debian
  echo 'debian ALL=(ALL) NOPASSWD:ALL' >/etc/sudoers.d/90-cloud-init-users
  chmod 0440 /etc/sudoers.d/90-cloud-init-users
  mkdir -m 0700 "$state"
  ssh-keygen -q -t ed25519 -N '' -f "$state/key"
  for account in debian root; do
    home="$(getent passwd "$account" | cut -d: -f6)"
    install -d -m 0700 -o "$account" -g "$account" "$home/.ssh"
    install -m 0600 -o "$account" -g "$account" "$state/key.pub" "$home/.ssh/authorized_keys"
  done
  echo "127.0.0.1 $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)" >"$state/known_hosts"

  expect "before: the password of the default account is locked" 0 \
    prints '!' bash -c "getent shadow debian | cut -d: -f2"
  expect "before: the default account logs in with its key, and uses sudo" 0 sudo_works
  expect "before: root logs in with the key" 0 prints root login root -o BatchMode=yes id -un
  expect "before: SSH takes passwords" 0 bash -c "sshd -T | grep -x 'passwordauthentication yes'"
  changed="$(getent shadow debian | cut -d: -f3)"
  chage -d 2020-01-01 -M 60 debian
  expect "before: an expired password shuts the default account out" 0 \
    says expired login debian -o BatchMode=yes sudo -n id -un
  chage -d "$changed" -M 99999 debian
elif [[ "$mode" == failed ]]; then
  expect "after a failed run: the default account logs in, and uses sudo" 0 sudo_works
  expect "after a failed run: the SSH server that runs refuses root" 0 root_is_refused
else
  expect "the password of the default account does not expire" 0 prints 99999 max_age debian
  useradd later
  expect "nor does the one of an account created later" 0 prints 99999 max_age later
  userdel later

  expect "the default account logs in with its key, and uses sudo" 0 sudo_works
  chage -d 2020-01-01 -M 60 debian
  expect "it still does once its password has expired" 0 sudo_works
  chage -d 0 debian
  expect "it still does when its password has to be changed" 0 sudo_works

  expect "SSH offers the ed25519 host key from before, and no other" 0 \
    diff "$state/known_hosts" <(host_keys)
  expect "IP forwarding is on, for the pods" 0 prints 1 cat /proc/sys/net/ipv4/ip_forward

  # Last: sshd makes an address wait after a few refusals.
  expect "root is refused, with the key that worked before" 0 root_is_refused
  expect "passwords are refused" 0 says "Permission denied (publickey)." \
    login debian -o PreferredAuthentications=password,keyboard-interactive id -un
fi

finish access
