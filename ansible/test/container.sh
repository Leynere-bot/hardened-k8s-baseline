#!/usr/bin/env bash
# The first process of the container of `task test-ansible`, at each start. It
# runs init.sh, and with it all that the test installs, in a user namespace: root
# has no right there on the machine that runs the test, as with a rootless Docker.
# Only this image, pinned, and the scripts of this folder run outside of it.
set -euo pipefail
umask 022

# What root and the 65535 accounts after it are on the machine: no real account
# has a number that high.
first=1000000000
cgroup=/sys/fs/cgroup/server

# Docker's own is read-only: the kernel would refuse one to the server.
umount /sys/fs/cgroup /sys
mount -t sysfs sysfs /sys
mount -t cgroup2 cgroup2 /sys/fs/cgroup
mkdir -p "$cgroup"
chown "$first:$first" /server "$cgroup" "$cgroup"/cgroup.{procs,subtree_control,threads}

# A copy to put over the settings of the kernel, so that a role can write them:
# the real ones refuse. It is made here, since only the root of the machine can
# read them all, and never in /server, where a link could lead elsewhere.
mkdir /run/stand-in
for part in kernel fs vm; do
  # Some keys can only be written: cp reports them, and copies the others.
  cp -R "/proc/sys/$part" "/run/stand-in/$part" 2>/dev/null || true
done
# Debian's kernel has these keys, and the one of this machine may not. Without
# them, Ansible would report a change at each run.
mkdir -p /run/stand-in/kernel/yama
for key in kexec_load_disabled sysrq yama/ptrace_scope unprivileged_userns_clone; do
  [[ -e "/run/stand-in/kernel/$key" ]] || echo 0 >"/run/stand-in/kernel/$key"
done
chown -R "$first:$first" /run/stand-in

unshare --user sleep infinity &
holder=$!
until [[ "$(readlink "/proc/$holder/ns/user")" != "$(readlink /proc/self/ns/user)" ]]; do sleep 0.1; done
echo "0 $first 65536" >"/proc/$holder/uid_map"
echo "0 $first 65536" >"/proc/$holder/gid_map"

# scripts/test-ansible.sh puts the files of the server in /server once, with it.
echo "$holder" >/run/holder.pid
until [[ -e /filled ]]; do sleep 0.1; done

# The other namespaces are made from inside that one, so they belong to it.
(
  echo "$BASHPID" >"$cgroup/cgroup.procs"
  exec nsenter --user --target "$holder" \
    unshare --mount --net --ipc --uts --cgroup --pid --fork bash -s </test/init.sh
) &
unshare=$!
server=
until [[ -n "$server" ]]; do
  sleep 0.1
  kill -0 "$unshare"
  read -r server <"/proc/$unshare/task/$unshare/children" || true
done
kill "$holder"
echo "$server" >/run/server.pid

# How systemd is asked to stop.
trap 'kill -s RTMIN+3 "$server"' TERM
while kill -0 "$unshare" 2>/dev/null; do wait "$unshare" || true; done
