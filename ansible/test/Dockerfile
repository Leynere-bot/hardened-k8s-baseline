# The system of the server, with its own Ansible, for `task test-ansible`.
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
RUN apt-get update && apt-get install -y --no-install-recommends \
  ansible-core ca-certificates systemd systemd-sysv dbus openssh-server sudo iproute2 nmap tzdata
COPY init.sh /init.sh
# How systemd is asked to stop.
STOPSIGNAL SIGRTMIN+3
CMD ["bash", "/init.sh"]
