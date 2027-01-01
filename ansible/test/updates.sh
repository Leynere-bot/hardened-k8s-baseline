#!/usr/bin/env bash
# Tests the daily updates in the container of `task test-ansible`, and the hour
# of the reboot. It starts in the time zone of Paris: access.sh sets it. A reboot
# is only scheduled here, then cancelled.
#
#   updates.sh held   without the age key or the token: nothing runs, and no reboot is
#                     scheduled
#   updates.sh on     once the playbook ran with both
set -euo pipefail

mode="${1:-}"
if [[ "$mode" != held && "$mode" != on ]]; then
  echo "usage: updates.sh held|on" >&2
  exit 2
fi
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
required=/run/reboot-required
scheduled=/run/systemd/shutdown/scheduled
# shellcheck source=ansible/test/expect.sh
source "$here/expect.sh"
conffile=/etc/conffile-test
source_list=/etc/apt/sources.list.d/conffile-test.list
source_allowed=/etc/apt/apt.conf.d/99conffile-test
trap 'shutdown -c; rm -rf "$required" "$source_list" "$source_allowed" "$tmp"' EXIT

# runs <timer>: now, and after a restart.
runs() { systemctl is-enabled "$1" && systemctl is-active "$1"; }

# held <timer>: neither now, nor after a restart.
held() {
  diff <(echo disabled) <(systemctl is-enabled "$1") &&
    diff <(echo inactive) <(systemctl is-active "$1")
}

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

# publish <version>: a package with a file in /etc, in a source of its own that
# unattended-upgrade may install from.
publish() {
  local deb="$tmp/source/test.deb"
  mkdir -p "$tmp/package/DEBIAN" "$tmp/package/etc" "$tmp/source"
  chmod 0755 "$tmp"
  printf '%s\n' 'Package: conffile-test' "Version: $1" 'Architecture: all' \
    'Maintainer: test <test@example.com>' 'Description: test' >"$tmp/package/DEBIAN/control"
  echo "$conffile" >"$tmp/package/DEBIAN/conffiles"
  echo "Debian's, version $1" >"$tmp/package$conffile"
  dpkg-deb --build --root-owner-group "$tmp/package" "$deb"
  {
    dpkg-deb --field "$deb"
    echo "Filename: ./test.deb"
    echo "Size: $(stat -c %s "$deb")"
    echo "SHA256: $(sha256sum "$deb" | cut -d' ' -f1)"
  } >"$tmp/source/Packages"
  printf '%s\n' 'Origin: test' 'SHA256:' \
    " $(sha256sum "$tmp/source/Packages" | cut -d' ' -f1) $(stat -c %s "$tmp/source/Packages") Packages" \
    >"$tmp/source/Release"
  echo "deb [trusted=yes] file:$tmp/source ./" >"$source_list"
  echo 'Unattended-Upgrade::Origins-Pattern:: "origin=test";' >"$source_allowed"
  apt-get update -o Dir::Etc::sourcelist="$source_list" -o Dir::Etc::sourceparts=- \
    -o APT::Get::List-Cleanup=0
}

# The package is at this version, its file is still the one of the server, and the
# one of Debian is next to it.
updated_to() {
  diff <(echo "$1") <(dpkg-query --show --showformat '${Version}\n' conffile-test) &&
    diff <(echo "the server's") "$conffile" &&
    diff <(echo "Debian's, version $1") "$conffile.dpkg-dist"
}

if [[ "$mode" == held ]]; then
  for timer in apt-daily.timer apt-daily-upgrade.timer; do
    expect "while the updates are held: $timer does not run" 0 held "$timer"
  done
  touch "$required"
  expect "while the updates are held: the updates run by hand" 0 unattended-upgrade
  # An update can delete that file, and there would be nothing to ask for.
  expect "while the updates are held: a restart is asked for" 0 test -e "$required"
  expect "while the updates are held: none is scheduled" 1 test -e "$scheduled"
  finish 'held update'
  exit
fi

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

expect "a package with a file in /etc is there" 0 publish 1
expect "it is installed" 0 apt-get install -y conffile-test
echo "the server's" >"$conffile"
expect "an update changes that file too" 0 publish 2
expect "after a change of that file on the server: the updates run" 0 unattended-upgrade
expect "after a change of that file on the server: the package is updated, and the file kept" 0 \
  updated_to 2
rm "$source_list" "$source_allowed"

expect "without a need for a restart: the updates run" 0 unattended-upgrade
expect "without a need for a restart: none is scheduled" 1 test -e "$scheduled"
touch "$required"
expect "when an update asks for a restart: the updates run" 0 unattended-upgrade
expect "when an update asks for a restart: it is scheduled for 04:00 UTC" 0 reboot_at 04:00

finish update
