#!/usr/bin/env bash
# Sets up a Debian 13 container as the server: installs the collections, then
# runs the playbook with the ansible-core of Debian: once where it fails near its
# end, then twice without the age key, then with it: twice without a token, where
# it fails too, and twice with one. The second run of a pair that works has to
# change nothing, and the container restarts after it. Before that last restart,
# pull.sh gives commits to the script that applies only signed ones, and runs this
# playbook from one of them. Needs Docker and the network.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
folder="$repo/ansible/test"
image="$(docker build --quiet "$folder")"
base="$(sed -n 's/^FROM //p' "$folder/Dockerfile")"
# SYS_ADMIN gives rights on this machine. Only the pinned base image and
# container.sh have them: they put the server, with the packages and the
# collections, in a user namespace, where root has none.
options=(--cap-add SYS_ADMIN --security-opt apparmor=unconfined
  --security-opt systempaths=unconfined --cgroupns private --tmpfs /run
  --volume /server --volume "$folder:/test:ro")
if [[ -n "${SSL_CERT_FILE:-}" ]]; then
  options+=(--env SSL_CERT_FILE=/proxy.crt)
fi

server="$(docker run --detach "${options[@]}" "$base" bash /test/container.sh)"
trap 'docker rm --force --volumes "$server" >/dev/null' EXIT

# Before the server starts: a command on its files, with the rights of its root.
prepare() {
  # shellcheck disable=SC2016
  docker exec --interactive "$server" bash -euc '
    until [[ -s /run/holder.pid ]]; do sleep 0.1; done
    exec nsenter --user --target "$(cat /run/holder.pid)" \
      bash -euo pipefail -c "umask 022; cd /server; $1"' - "$1"
}

# `docker exec` can start with umask 0, and sudo refuses a file that everyone can write.
inside() {
  # shellcheck disable=SC2016
  docker exec "$server" bash -euc '
    exec nsenter --all --target "$(cat /run/server.pid)" \
      bash -euo pipefail -c "umask 022; cd /work; $1"' - "$1"
}

booted() {
  local state='' pid address gateway
  for _ in {1..60}; do
    state="$(inside 'systemctl is-system-running' 2>/dev/null || true)"
    if [[ "$state" == running || "$state" == degraded ]]; then break; fi
    sleep 1
  done
  if [[ "$state" != running && "$state" != degraded ]]; then
    docker logs "$server" >&2
    echo "FAIL systemd did not start within 60 s: ${state:-no answer}" >&2
    return 1
  fi
  # The server cannot take the network card of Docker: it is given to it.
  # ip opens /proc/<pid>/ns/net, a file of a process that no AppArmor profile
  # confines. Docker's default profile refuses that, where AppArmor is on, as on
  # GitHub's runner.
  pid="$(docker exec "$server" cat /run/server.pid)"
  docker run --rm --network "container:$server" --pid "container:$server" \
    --cap-drop ALL --cap-add NET_ADMIN --security-opt apparmor=unconfined \
    "$image" ip link set eth0 netns "$pid"
  read -r address gateway < <(docker inspect --format \
    '{{range .NetworkSettings.Networks}}{{.IPAddress}}/{{.IPPrefixLen}} {{.Gateway}}{{end}}' "$server")
  inside "ip address add $address dev eth0; ip link set eth0 up; ip route add default via $gateway"
}

# molecule_yml is the switch of os_hardening that leaves auditd alone: it cannot
# start in a container.
# pull.sh makes the repository: the service of the test never contacts GitHub.
# ansible.log keeps what Ansible prints: cloudflared.sh looks for the token in it.
play='ANSIBLE_LOG_PATH=/root/ansible.log ansible-playbook -i ansible/inventory/example.yml ansible/site.yml \
  --extra-vars "{\"molecule_yml\": {\"driver\": {\"name\": \"docker\"}}, \
    \"cloudflared_releases\": \"file:///srv/cloudflared\", \
    \"ansible_pull_repository\": \"/srv/ansible-pull.git\"}"'
# One role alone: its name follows.
role='ansible node -i ansible/inventory/example.yml --playbook-dir ansible --become \
  --module-name include_role --args'

# unchanged <name of the run>: runs the playbook, which has to change nothing.
unchanged() {
  local output recap
  output="$(inside "$play" 2>&1)" || { echo "$output"; return 1; }
  recap="$(sed -n '/^PLAY RECAP/,$p' <<<"$output")"
  echo "$recap"
  if ! grep -qw "changed=0" <<<"$recap" || ! grep -qw "failed=0" <<<"$recap"; then
    awk '/^TASK/ { task = $0 } /^changed:/ && task { print task; task = "" }' <<<"$output"
    echo "FAIL $1 of the playbook is not without a change" >&2
    return 1
  fi
  echo "ok   $1 of the playbook changes nothing"
}

docker run --rm "$image" tar -c -C / --exclude=./.dockerenv --exclude='./dev/*' \
  --exclude='./proc/*' --exclude='./sys/*' . | prepare 'tar -x; mkdir work'
tar -c -C "$repo" --exclude=ansible/collections ansible.cfg ansible scripts |
  prepare 'tar -x -C work --no-same-owner --no-same-permissions'
# The certificates of a proxy that reads HTTPS, such as the one of the agent sandbox.
if [[ -n "${SSL_CERT_FILE:-}" ]]; then prepare 'cat >proxy.crt' <"$SSL_CERT_FILE"; fi
docker exec "$server" touch /filled
booted

# Of the machine, and not the copy: a new proc has the real ones.
inside '
  mount -t proc proc /mnt
  if [[ ! -e /mnt/sys/kernel/core_pattern || -w /mnt/sys/kernel/core_pattern ]]; then
    echo "FAIL root in the server can change the kernel of this machine" >&2
    exit 1
  fi
  umount /mnt
  echo "ok   root in the server cannot change the kernel of this machine"
'

inside 'ansible --version | head -n 1; bash scripts/collections.sh install'

inside 'bash ansible/test/access.sh before'
inside 'bash ansible/test/cloudflared.sh before'

inside '
  if '"$play"' --extra-vars updates_reboot_time=25:00 >/tmp/out 2>&1 ||
    ! grep -q "updates_reboot_time has to be a time in quotes" /tmp/out ||
    ! grep -qw "changed=0" /tmp/out; then
    cat /tmp/out
    echo "FAIL a wrong hour for the reboot is not refused before the first change" >&2
    exit 1
  fi
  echo "ok   a wrong hour for the reboot is refused, before the first change"
'

# The role `updates` cannot install its package. What the roles before it changed
# has to be in use all the same: the next run does not see that a restart is missing.
inside '
  printf "Package: unattended-upgrades\nPin: version *\nPin-Priority: -1\n" \
    >/etc/apt/preferences.d/test
  if '"$play"' >/tmp/out 2>&1 || ! grep -A 1 "^TASK" /tmp/out | tail -n 2 |
    grep -q "updates : Install unattended-upgrades"; then
    cat /tmp/out
    echo "FAIL the playbook does not fail at the install of unattended-upgrades" >&2
    exit 1
  fi
  rm /etc/apt/preferences.d/test
'
inside 'bash ansible/test/access.sh failed'

# The rebuild is not finished: the age key is not there.
inside "$play"
unchanged 'without the age key, the second run'
inside 'bash ansible/test/cloudflared.sh held'
inside 'bash ansible/test/pull.sh held'
docker restart "$server" >/dev/null
booted
inside 'bash ansible/test/updates.sh held'
inside 'bash ansible/test/pull.sh held'
inside 'bash ansible/test/cloudflared.sh restarted'

# An invented one: only its presence counts.
age_key="$(sed -n 's/^ *age_key_file: //p' "$repo/ansible/site.yml")"
inside "install -D -m 0600 /dev/null '$age_key'; echo invented >'$age_key'"
# Before any other run of the playbook.
inside 'bash ansible/test/pull.sh key'
# The tunnel has no token: the playbook fails, and the updates are held.
for case in missing blank; do
  inside "play() { $play; }; export -f play; bash ansible/test/cloudflared.sh $case"
  inside 'bash ansible/test/updates.sh held'
done
inside "$play"
# shellcheck disable=SC2016
inside '
  for timer in apt-daily.timer apt-daily-upgrade.timer; do
    if ! systemctl is-enabled "$timer" || ! systemctl is-active "$timer"; then
      echo "FAIL the first run with the age key and a token does not turn on $timer" >&2
      exit 1
    fi
  done
  echo "ok   the first run with the age key and a token turns on the daily updates"
'
unchanged 'with the age key, the second run'
inside 'bash ansible/test/cloudflared.sh on'
inside 'bash ansible/test/pull.sh on'

docker restart "$server" >/dev/null
booted
inside 'bash ansible/test/access.sh after'
inside 'bash ansible/test/updates.sh on'
inside 'bash ansible/test/pull.sh after'
inside 'bash ansible/test/cloudflared.sh after'
inside 'bash ansible/test/network.sh'

inside '
  nft delete table inet firewall
  '"$role"' name=firewall >/tmp/out 2>&1 || { cat /tmp/out; exit 1; }
  if ! grep -c "| CHANGED" /tmp/out | grep -qx 1 || ! nft list table inet firewall >/dev/null; then
    cat /tmp/out
    echo "FAIL Ansible does not put back a table deleted by hand, or does not report it" >&2
    exit 1
  fi
  echo "ok   Ansible puts back a table deleted by hand, and reports it"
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

# Nothing may listen when the firewall does not load at boot. Debian's cloud image
# has the two services of systemd too, and both start before sysinit.target.
inside '
  apt-get install -y --no-install-recommends systemd-resolved >/tmp/out 2>&1 || { cat /tmp/out; exit 1; }
  systemctl enable systemd-networkd.service systemd-resolved.service
  # The server gets its network card once it started: nothing may wait for it.
  systemctl mask systemd-networkd-wait-online.service
  echo broken >/etc/firewall.nft
'
docker restart "$server" >/dev/null
booted
# shellcheck disable=SC2016
inside '
  failed=0
  if nft list table inet firewall >/dev/null 2>&1; then
    echo "FAIL the firewall loads from a broken file: the test proves nothing" >&2
    failed=1
  fi
  for unit in {ssh,cloudflared,systemd-networkd,systemd-resolved}.service; do
    # Not is-active: a service that starts, fails and starts again is not active.
    state="$(systemctl show --property ActiveState --value "$unit")"
    if [[ "$state" != inactive ]]; then
      echo "FAIL $unit starts without the firewall: $state" >&2
      failed=1
    fi
  done
  if ss -Htuln | grep .; then
    echo "FAIL the server listens without the firewall" >&2
    failed=1
  fi
  exit "$failed"
'
# A closed port refuses: unlike a silent one, it shows that the scan got there.
address="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$server")"
scan="$(docker run --rm "$image" nmap -n -Pn -sS -p- --max-retries 10 "$address")"
if ! grep -qF 'Not shown: 65535 closed tcp ports (reset)' <<<"$scan"; then
  echo "$scan"
  echo "FAIL a port answers from outside without the firewall" >&2
  exit 1
fi
echo "ok   without the firewall, after a restart, nothing listens and no port answers"
