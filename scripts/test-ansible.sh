#!/usr/bin/env bash
# Installs the collections and runs the playbook in a Debian 13 container, with
# the ansible-core of Debian, as on the server. Needs Docker and the network.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="$(docker build --quiet "$repo/ansible/test")"
options=(--rm --volume "$repo/ansible.cfg:/repo/ansible.cfg:ro"
  --volume "$repo/ansible:/repo/ansible:ro" --volume "$repo/scripts:/repo/scripts:ro")
# The certificates of a proxy that reads HTTPS, such as the one of the agent sandbox.
if [[ -n "${SSL_CERT_FILE:-}" ]]; then
  options+=(--volume "$SSL_CERT_FILE:/proxy.crt:ro" --env SSL_CERT_FILE=/proxy.crt)
fi

docker run "${options[@]}" "$image" bash -euc '
  cp -r /repo /work
  cd /work
  rm -rf ansible/collections
  ansible --version | head -n 1
  bash scripts/collections.sh install
  play() { ansible-playbook -i ansible/inventory/example.yml ansible/site.yml; }
  play

  # The same playbook has to fail when a collection needs a newer Ansible.
  echo "requires_ansible: \">=99\"" >ansible/collections/ansible_collections/ansible/posix/meta/runtime.yml
  if play >/tmp/out 2>&1 || ! grep -q "ansible.posix does not support Ansible version" /tmp/out; then
    cat /tmp/out
    echo "FAIL a collection that needs a newer Ansible is not refused" >&2
    exit 1
  fi
  echo "ok   a collection that needs a newer Ansible is refused"
'
