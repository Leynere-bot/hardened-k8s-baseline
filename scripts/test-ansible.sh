#!/usr/bin/env bash
# Sets up a Debian 13 container as the server: installs the collections, then
# runs the playbook twice, with the ansible-core of Debian. The second run has to
# change nothing. Then restarts it and tests it. Needs Docker and the network.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="$(docker build --quiet "$repo/ansible/test")"
# What systemd needs, and no --privileged: the container could then change the
# kernel of this machine. ansible/test/init.sh says what it writes instead.
options=(--cap-add NET_ADMIN --cap-add SYS_ADMIN --security-opt apparmor=unconfined
  --cgroupns private --tmpfs /run --tmpfs /run/lock --tmpfs /tmp:exec
  --volume "$repo/ansible.cfg:/repo/ansible.cfg:ro"
  --volume "$repo/ansible:/repo/ansible:ro" --volume "$repo/scripts:/repo/scripts:ro")
# The certificates of a proxy that reads HTTPS, such as the one of the agent sandbox.
if [[ -n "${SSL_CERT_FILE:-}" ]]; then
  options+=(--volume "$SSL_CERT_FILE:/proxy.crt:ro" --env SSL_CERT_FILE=/proxy.crt)
fi

server="$(docker run --detach "${options[@]}" "$image")"
trap 'docker rm --force "$server" >/dev/null' EXIT

# `docker exec` can start with umask 0, and sudo refuses a file that everyone can write.
inside() { docker exec "$server" bash -euo pipefail -c "umask 022; cd /work; $1"; }

booted() {
  local state=
  for _ in {1..60}; do
    state="$(docker exec "$server" systemctl is-system-running 2>/dev/null || true)"
    if [[ "$state" == running || "$state" == degraded ]]; then return; fi
    sleep 1
  done
  docker logs "$server" >&2
  echo "FAIL systemd did not start within 60 s: ${state:-no answer}" >&2
  return 1
}

# molecule_yml is the switch of os_hardening that leaves auditd alone: it cannot
# start in a container.
play='ansible-playbook -i ansible/inventory/example.yml ansible/site.yml \
  --extra-vars "{\"molecule_yml\": {\"driver\": {\"name\": \"docker\"}}}"'

booted
docker exec "$server" bash -c 'umask 022; cp -r /repo /work'
inside 'rm -rf ansible/collections; ansible --version | head -n 1; bash scripts/collections.sh install'

inside 'bash ansible/test/access.sh before'
inside "$play"
second="$(inside "$play" 2>&1)" || { echo "$second"; exit 1; }
recap="$(sed -n '/^PLAY RECAP/,$p' <<<"$second")"
echo "$recap"
if ! grep -qw "changed=0" <<<"$recap" || ! grep -qw "failed=0" <<<"$recap"; then
  awk '/^TASK/ { task = $0 } /^changed:/ && task { print task; task = "" }' <<<"$second"
  echo "FAIL the second run of the playbook is not without a change" >&2
  exit 1
fi
echo "ok   the second run of the playbook changes nothing"

docker restart "$server" >/dev/null
booted
inside 'bash ansible/test/access.sh after'
inside 'bash ansible/test/updates.sh'
inside 'bash ansible/test/network.sh'

inside '
  nft delete table inet firewall
  ansible node -i ansible/inventory/example.yml --playbook-dir ansible --become \
    --module-name include_role --args name=firewall >/tmp/out 2>&1 || { cat /tmp/out; exit 1; }
  if ! grep -c "| CHANGED" /tmp/out | grep -qx 1 || ! nft list table inet firewall >/dev/null; then
    cat /tmp/out
    echo "FAIL Ansible does not put back a table deleted by hand, or does not report it" >&2
    exit 1
  fi
  echo "ok   Ansible puts back a table deleted by hand, and reports it"
'

inside '
  if ansible node -i ansible/inventory/example.yml --playbook-dir ansible --become \
    --module-name include_role --args name=updates --extra-vars updates_reboot_time=25:00 \
    >/tmp/out 2>&1 || ! grep -q "updates_reboot_time has to be a time in quotes" /tmp/out; then
    cat /tmp/out
    echo "FAIL a wrong hour for the reboot is not refused" >&2
    exit 1
  fi
  echo "ok   a wrong hour for the reboot is refused"
'

# The same playbook has to fail when a collection needs a newer Ansible.
inside '
  echo "requires_ansible: \">=99\"" >ansible/collections/ansible_collections/ansible/posix/meta/runtime.yml
  if '"$play"' >/tmp/out 2>&1 || ! grep -q "ansible.posix does not support Ansible version" /tmp/out; then
    cat /tmp/out
    echo "FAIL a collection that needs a newer Ansible is not refused" >&2
    exit 1
  fi
  echo "ok   a collection that needs a newer Ansible is refused"
'
