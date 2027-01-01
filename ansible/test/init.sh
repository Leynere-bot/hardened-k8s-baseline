#!/usr/bin/env bash
# The first process of the container of `task test-ansible`, at each start: puts
# a copy over the settings of the kernel, then starts systemd. So a role can
# write them, and the machine that runs the test keeps its own.
set -euo pipefail
umask 022

# With this file, os_hardening takes the server for a container and skips every sysctl.
rm -f /.dockerenv
# Docker mounts it read-only, and systemd writes there.
mount -o remount,rw /sys/fs/cgroup

rm -rf --one-file-system /stand-in
mkdir -p /stand-in/proc
for part in kernel fs vm; do
  # Some keys can only be written: cp reports them, and copies the others.
  cp -R "/proc/sys/$part" "/stand-in/$part" 2>/dev/null || true
done
# Debian's kernel has these keys, and the one of this machine may not. Without
# them, Ansible would report a change at each run.
mkdir -p /stand-in/kernel/yama
for key in kexec_load_disabled sysrq yama/ptrace_scope unprivileged_userns_clone; do
  [[ -e "/stand-in/kernel/$key" ]] || echo 0 >"/stand-in/kernel/$key"
done
for part in kernel fs vm; do
  mount --bind "/stand-in/$part" "/proc/sys/$part"
done

# The network settings are the real ones: they belong to this container only.
# Docker mounts them read-only, and a new proc has them writable.
mount -t proc proc /stand-in/proc
mount --bind /stand-in/proc/sys/net /proc/sys/net
umount /stand-in/proc

exec /sbin/init
