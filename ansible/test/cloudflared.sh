#!/usr/bin/env bash
# Tests cloudflared as a service in the container of `task test-ansible`. A
# stand-in takes the place of its binary, then the real one starts without a
# network. The token is invented and made here.
#
#   cloudflared.sh before      ahead of the playbook: starts version 1 as the
#                              first-boot script will do, then pins version 2
#   cloudflared.sh held        once the playbook ran without the age key
#   cloudflared.sh restarted   then once the container restarted: installs version 3
#   cloudflared.sh missing     with the age key, runs the playbook without a token
#   cloudflared.sh blank       the same, with a token of spaces and empty lines
#   cloudflared.sh on          once the playbook ran with the age key and the token
#   cloudflared.sh after       then once the container restarted
#
# For `missing` and `blank`, test-ansible.sh gives the function `play`, which runs
# the playbook.
set -euo pipefail

mode="${1:-}"
if [[ "$mode" != before && "$mode" != held && "$mode" != restarted &&
  "$mode" != missing && "$mode" != blank && "$mode" != on && "$mode" != after ]]; then
  echo "usage: cloudflared.sh before|held|restarted|missing|blank|on|after" >&2
  exit 2
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
files="$here/../roles/cloudflared/files"
binary=/usr/local/bin/cloudflared
token=/etc/cloudflared/token
state=/root/cloudflared
# Each run of test-ansible.sh writes here what it prints, and the ones below too.
log=/root/ansible.log
# The address that test-ansible.sh gives to the playbook.
releases=/srv/cloudflared
# A hash that no file has.
zeros="$(printf '0%.0s' {1..64})"
# shellcheck source=ansible/test/expect.sh
source "$here/expect.sh"

# pin <version> [<hash>]: the role has to install this version of the stand-in.
pin() {
  local release="$releases/$1/cloudflared-linux-amd64"
  mkdir -p "${release%/*}"
  sed "s/VERSION/$1/" "$here/cloudflared.py" >"$release"
  printf 'CLOUDFLARED_VERSION=%s\nCLOUDFLARED_SHA256=%s\n' \
    "$1" "${2:-$(sha256sum "$release" | cut -d' ' -f1)}" >"$files/version.env"
}

# The role alone: its variables follow, in JSON.
role=(env ANSIBLE_LOG_PATH="$log" ansible node -i ansible/inventory/example.yml
  --playbook-dir ansible --become --module-name include_role --args name=cloudflared --extra-vars)
with_restart='{"cloudflared_restart": true, "cloudflared_releases": "file://'"$releases"'"}'
without_restart='{"cloudflared_restart": false, "cloudflared_releases": "file://'"$releases"'"}'

invocation() { systemctl show --property InvocationID --value cloudflared.service; }
status() { systemctl show --property ActiveState --value cloudflared.service; }
# Not --boot: a restart of the container is not a boot of its kernel.
journal() {
  journalctl --sync
  journalctl --unit cloudflared.service --output cat \
    --since "$(systemctl show --timestamp=unix --property UserspaceTimestamp --value)"
}
versions() { journal | grep '^stand-in '; }
on_disk() { diff <(echo "stand-in $1") <("$binary" --version); }

# started <version>...: the service runs, and these are all its starts since the boot.
started() {
  diff <(echo active) <(status) && diff <(printf 'stand-in %s\n' "$@") <(versions)
}

# restarts <number> <command...>: the command works, and the service starts again
# as many times.
restarts() {
  local want="$1" before after
  shift
  before="$(versions | wc -l)"
  "$@" || return 1
  after="$(versions | wc -l)"
  diff <(echo "$want") <(echo $((after - before))) && diff <(echo active) <(status)
}

# same <command...>: whatever its exit, the process and the binary stay the same.
# Its exit is the one of the command.
same() {
  local got=0 before after
  before="$(invocation; status; sha256sum "$binary")"
  "$@" || got=$?
  after="$(invocation; status; sha256sum "$binary")"
  diff <(echo "$before") <(echo "$after") || return 99
  return "$got"
}

# says <text> <command...>: its output has the text. Its exit is the one of the command.
says() {
  local want="$1" got=0
  shift
  "$@" >"$tmp/said" 2>&1 || got=$?
  cat "$tmp/said"
  grep -qF -- "$want" "$tmp/said" || return 99
  return "$got"
}

# lose_token <missing|empty|blank>: keeps the token apart. `mv` brings it back.
lose_token() {
  mv "$token" "$state/token"
  case "$1" in
    empty) touch "$token" ;;
    blank) printf ' \n\t\n' >"$token" ;;
  esac
}

# with_token: names each place that holds the token, and never shows it. It fails
# when there is none.
with_token() {
  journalctl --sync && journalctl --all --output export >"$tmp/journal" || return 2
  # A process can end meanwhile: -s.
  grep -rlsaF -f "$token" -- "$tmp/journal" "$log" /var/log "$@" \
    /proc/[0-9]*/{cmdline,environ} >"$tmp/found" || true
  cat "$tmp/found"
  [[ -s "$tmp/found" ]]
}

# The search finds the token in a file, and in the environment of a process.
search_works() {
  local pid got=1
  TOKEN="$(cat "$token")" sleep 60 &
  pid=$!
  for _ in {1..50}; do
    if with_token "$token" && grep -qxF "$token" "$tmp/found" &&
      grep -qxF "/proc/$pid/environ" "$tmp/found"; then
      got=0
      break
    fi
    sleep 0.1
  done
  kill "$pid"
  wait "$pid" 2>/dev/null || true
  return "$got"
}

no_token() {
  expect "$1: the search finds a token" 0 search_works
  expect "$1: no token in a log, an output of Ansible or a process" 1 with_token
}

# no_rights <pid>: not root, no capability, and no new one.
no_rights() {
  cat "/proc/$1/status"
  awk '$1 == "Uid:" { uid = $2 && $3 && $4 && $5 }
    $1 ~ /^Cap(Inh|Prm|Eff|Bnd|Amb):$/ && $2 ~ /^0+$/ { none++ }
    $1 == "NoNewPrivs:" { no_new = $2 }
    END { exit !(uid && none == 5 && no_new == 1) }' "/proc/$1/status"
}

# as_service <pid> <command...>: with the user and the group of this process.
as_service() {
  local uid gid
  uid="$(awk '$1 == "Uid:" { print $2 }' "/proc/$1/status")"
  gid="$(awk '$1 == "Gid:" { print $2 }' "/proc/$1/status")"
  shift
  setpriv --reuid "$uid" --regid "$gid" --clear-groups "$@"
}

# Runs the role over SSH, and kills the client while the service stops. Ansible
# ends with its session, but for the process that waits for systemctl: it is killed
# too, so that only systemd is left to end the restart.
cut_session() {
  local client rest='ansible node|ansible-tmp|systemctl restart cloudflared'
  ssh -F none -i /root/access/key -o UserKnownHostsFile=/root/access/known_hosts \
    -o BatchMode=yes -tt debian@127.0.0.1 \
    "cd $PWD && sudo $(printf '%q ' "${role[@]}" "$with_restart")" </dev/null >/dev/null &
  client=$!
  for _ in {1..1200}; do
    if [[ "$(status)" == deactivating ]]; then break; fi
    sleep 0.05
  done
  pgrep -f '^sudo .*ansible node' || { echo "Ansible does not run"; return 1; }
  kill -KILL "$client"
  wait "$client" 2>/dev/null || true
  while pgrep -f '^sudo .*ansible node'; do
    if [[ "$(status)" != deactivating ]]; then
      echo "Ansible did not end with its session"
      return 1
    fi
    sleep 0.05
  done
  while pkill -KILL -f "$rest"; do sleep 0.05; done
  diff <(echo deactivating) <(status)
}

# becomes <state>: waits until the service is in this state.
becomes() {
  for _ in {1..100}; do
    if [[ "$(status)" == "$1" ]]; then return; fi
    sleep 0.1
  done
  status
  return 1
}

# The real binary, with no network: it contacts nobody.
real_starts() {
  mkdir -p /run/systemd/system/cloudflared.service.d
  printf '[Service]\nPrivateNetwork=yes\n' >/run/systemd/system/cloudflared.service.d/test.conf
  systemctl daemon-reload
  systemctl restart --no-block cloudflared.service
  for _ in {1..200}; do
    if journal | grep -F 'Settings: ' >"$tmp/settings"; then break; fi
    sleep 0.1
  done
  journal | tail -n 20
  grep -qF 'protocol:http2' "$tmp/settings" && grep -qF 'no-autoupdate:true' "$tmp/settings"
}

if [[ "$mode" == before ]]; then
  mkdir -m 0700 "$state"
  cp "$files"/* "$state/"
  install -d -m 0700 "${token%/*}"
  # With the form of a real one: cloudflared reads it before it connects.
  (
    umask 077
    python3 -I - >"$token" <<'PYTHON'
import base64, json, secrets, uuid

secret = base64.b64encode(secrets.token_bytes(32)).decode()
fields = {"a": secrets.token_hex(16), "t": str(uuid.uuid4()), "s": secret}
print(base64.b64encode(json.dumps(fields).encode()).decode())
PYTHON
  )
  touch "$log"

  pin 1
  install -m 0755 "$releases/1/cloudflared-linux-amd64" "$binary"
  install -m 0644 "$files/cloudflared.service" /etc/systemd/system/cloudflared.service
  systemctl daemon-reload
  expect "before: cloudflared starts without Ansible" 0 systemctl enable --now cloudflared.service
  expect "before: version 1 runs" 0 started 1
  invocation >"$state/invocation"
  pin 2
elif [[ "$mode" == held ]]; then
  expect "without the age key: version 2 is installed" 0 on_disk 2
  expect "without the age key: version 1 still runs, and never restarted" 0 started 1
  expect "without the age key: it is the same process" 0 diff "$state/invocation" <(invocation)
elif [[ "$mode" == restarted ]]; then
  expect "without the age key: cloudflared starts with the server" 0 started 2
  pin 3
  expect "without the age key: version 3 is installed without a restart" 0 \
    restarts 0 "${role[@]}" "$without_restart"
  expect "without the age key: version 3 is on the disk" 0 on_disk 3
elif [[ "$mode" == missing || "$mode" == blank ]]; then
  lose_token "$mode"
  # As a run with the age key and the token leaves them.
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  sed -i 's/^\(Unattended-Upgrade::Automatic-Reboot\) "false";$/\1 "true";/' \
    /etc/apt/apt.conf.d/52server-updates
  grep -qxF 'Unattended-Upgrade::Automatic-Reboot "true";' /etc/apt/apt.conf.d/52server-updates
  # For the first role of the hardening and the last one to put back.
  nft delete table inet firewall
  echo '# changed' >>/etc/ssh/sshd_config
  expect "a token that is $mode, with the age key: the playbook fails, without a restart" 2 \
    same says "$token is missing or blank" play
  expect "a token that is $mode, with the age key: the restart is still held back" 0 started 2
  expect "a token that is $mode, with the age key: the firewall is put back" 0 \
    nft list table inet firewall
  expect "a token that is $mode, with the age key: the settings of SSH are put back" 1 \
    grep -x '# changed' /etc/ssh/sshd_config
  mv "$state/token" "$token"
elif [[ "$mode" == on ]]; then
  expect "with the age key: the restart that was held back is done, once" 0 started 2 3
else
  expect "after a restart of the server: version 3 runs" 0 started 3
  pid="$(systemctl show --property MainPID --value cloudflared.service)"
  expect "cloudflared runs without any right" 0 no_rights "$pid"
  expect "its user runs a command" 0 as_service "$pid" true
  expect "its user cannot read the token on the disk" 1 as_service "$pid" cat "$token"

  expect "without a change: no restart" 0 restarts 0 "${role[@]}" "$with_restart"
  echo '# changed' >>"$files/cloudflared.service"
  expect "another service file: one restart" 0 restarts 1 "${role[@]}" "$with_restart"
  expect "another service file: no restart the next time" 0 restarts 0 "${role[@]}" "$with_restart"
  pin 4
  expect "another version: one restart" 0 restarts 1 "${role[@]}" "$with_restart"
  expect "another version: no restart the next time" 0 restarts 0 "${role[@]}" "$with_restart"
  expect "another version: it runs" 0 started 3 3 4

  pin 5 "$zeros"
  expect "a wrong hash: refused, with the same binary and the same process" 2 \
    same says 'checksum' "${role[@]}" "$with_restart"
  pin 4

  for case in missing empty blank; do
    lose_token "$case"
    # Something to restart for.
    echo "# $case" >>"$files/cloudflared.service"
    expect "a token that is $case, without the age key: said, without a restart" 0 \
      same says "$token is missing or blank" "${role[@]}" "$without_restart"
    expect "a token that is $case, with the age key: a failure, without a restart" 2 \
      same says "$token is missing or blank" "${role[@]}" "$with_restart"
    mv "$state/token" "$token"
  done

  pin 5
  expect "a session cut during the restart: nothing of Ansible is left before it ends" 0 cut_session
  expect "a session cut during the restart: cloudflared is back" 0 becomes active
  expect "a session cut during the restart: the new version runs" 0 started 3 3 4 5
fi
no_token "$mode"

if [[ "$mode" == after ]]; then
  cp "$state"/{version.env,cloudflared.service} "$files/"

  # The task that follows a new version, on the real releases.
  sed -i "s/^CLOUDFLARED_SHA256=.*/CLOUDFLARED_SHA256=$zeros/" "$files/version.env"
  expect "task update-cloudflared: it works" 0 bash scripts/cloudflared.sh
  expect "task update-cloudflared: it writes the pinned hash, and nothing else" 0 \
    diff "$state/version.env" "$files/version.env"
  sed -i 's/^CLOUDFLARED_VERSION=.*/CLOUDFLARED_VERSION=0.0.0/' "$files/version.env"
  cp "$files/version.env" "$tmp/no-release.env"
  # 22: curl got an error from the server, such as 404.
  expect "task update-cloudflared: a version without a release is refused" 22 \
    bash scripts/cloudflared.sh
  expect "task update-cloudflared: then it changes nothing" 0 \
    diff "$tmp/no-release.env" "$files/version.env"
  cp "$state/version.env" "$files/"

  # shellcheck source=ansible/roles/cloudflared/files/version.env
  source "$files/version.env"
  expect "the pinned hash is the one of the real release" 0 \
    "${role[@]}" '{"cloudflared_restart": false}'
  expect "the real binary has the pinned version" 0 \
    says "cloudflared version $CLOUDFLARED_VERSION " "$binary" --version
  expect "the real binary starts with the rights of the service" 0 real_starts
  no_token 'the real binary'
  systemctl stop cloudflared.service
fi

finish cloudflared
