#!/usr/bin/env bash
# Starts systemd on the files of the server, in /server. container.sh runs it in
# the namespaces of the server.
set -euo pipefail
umask 022

mount --bind /server /server
cd /server
mount -t proc proc proc
mount -t sysfs -o ro sysfs sys
mount -t cgroup2 cgroup2 sys/fs/cgroup
mount -t tmpfs -o mode=755 tmpfs dev
for device in null zero full random urandom tty; do
  touch "dev/$device"
  mount --bind "/dev/$device" "dev/$device"
done
ln -s /proc/self/fd dev/fd
ln -s pts/ptmx dev/ptmx
mkdir dev/pts dev/shm
mount -t devpts -o newinstance,ptmxmode=0666,mode=620 devpts dev/pts
mount -t tmpfs tmpfs dev/shm
mount -t tmpfs -o mode=755 tmpfs run

# The network settings are the real ones: they belong to the server only.
for part in kernel fs vm; do
  mount --bind "/run/stand-in/$part" "proc/sys/$part"
done

# As switch_root does: Docker's seccomp profile refuses pivot_root.
mount --move . /
# As on a real server: systemd gives a service its credentials through a mount.
mount --make-rshared /
exec chroot . /sbin/init
