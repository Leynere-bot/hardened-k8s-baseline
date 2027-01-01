#!/usr/bin/env bash
# Tests the daily updates in the container of `task test-ansible`, and the hour
# of the reboot. It starts in the time zone of Paris: access.sh sets it. A reboot
# is only scheduled here, then cancelled.
set -euo pipefail

required=/run/reboot-required
scheduled=/run/systemd/shutdown/scheduled
tmp="$(mktemp -d)"
trap 'shutdown -c; rm -rf "$required" "$tmp"' EXIT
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

# runs <timer>: now, and after a restart.
runs() { systemctl is-enabled "$1" && systemctl is-active "$1"; }

# set_to <line>: one of the settings that apt reads, all files together.
set_to() {
  apt-config dump >"$tmp/config"
  grep -E '^(APT::Periodic|Unattended-Upgrade)::' "$tmp/config"
  grep -qxF -- "$1" "$tmp/config"
}

# Whether a reboot is scheduled, and when.
reboot_at() {
  cat "$scheduled" || return 1
  grep -qx MODE=reboot "$scheduled" || return 1
  local usec
  usec="$(sed -n 's/^USEC=//p' "$scheduled")"
  diff <(echo "$1") <(date -u -d "@$((usec / 1000000))" +%H:%M)
}

for timer in apt-daily.timer apt-daily-upgrade.timer; do
  expect "$timer runs" 0 runs "$timer"
done
# From here on, only this test starts an update.
systemctl stop apt-daily{,-upgrade}.{timer,service}

expect "the lists of packages are updated every day" 0 \
  set_to 'APT::Periodic::Update-Package-Lists "1";'
expect "the updates are installed every day" 0 set_to 'APT::Periodic::Unattended-Upgrade "1";'
# apt-config prints the name of the release as Debian's file has it: a variable.
# shellcheck disable=SC2016
expect "they include the security archive" 0 set_to \
  'Unattended-Upgrade::Origins-Pattern:: "origin=Debian,codename=${distro_codename},label=Debian-Security";'

# An update of the container itself can ask for a restart: it goes first.
expect "the updates are installed" 0 unattended-upgrade
rm -f "$required"
shutdown -c

expect "without a need for a restart: the updates run" 0 unattended-upgrade
expect "without a need for a restart: none is scheduled" 1 test -e "$scheduled"
touch "$required"
expect "when an update needs a restart: the updates run" 0 unattended-upgrade
expect "when an update needs a restart: it is scheduled for 04:00 UTC" 0 reboot_at 04:00

if ((failures > 0)); then
  echo "$failures update test(s) failed" >&2
  exit 1
fi
echo "all update tests passed"
