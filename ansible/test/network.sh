#!/usr/bin/env bash
# Tests the firewall in the container of `task test-ansible`, once it restarted.
# Two network namespaces stand for the outside and for a pod, and a nat table
# does what Kubernetes does. Each probe that has to fail is first seen to work
# without the firewall. Every address is one of the documentation, or of k3s.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rules="$here/../roles/firewall/files/firewall.nft"
tmp="$(mktemp -d)"
listeners=()
trap 'kill "${listeners[@]}" 2>/dev/null || true; rm -rf "$tmp"' EXIT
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

# from <server|outside|pod> <command...>
from() {
  local place="$1"
  shift
  if [[ "$place" == server ]]; then "$@"; else ip netns exec "$place" "$@"; fi
}

probe() { from "$1" python3 "$here/probe.py" "${@:2}"; }

# answers <place> <address> <port>: waits until it does.
answers() {
  for _ in {1..50}; do
    if probe "$1" tcp "$2" "$3" >/dev/null; then return; fi
    sleep 0.1
  done
  cat "$tmp"/*.log >&2
  echo "FAIL no answer from $2, port $3, to $1" >&2
  return 1
}

# listen <place> <port>
listen() {
  from "$1" python3 "$here/probe.py" listen "$2" >>"$tmp/$1.log" 2>&1 &
  listeners+=("$!")
  answers "$1" 127.0.0.1 "$2"
}

# Scans every TCP port from the outside, over IPv4 and IPv6 at the same time.
# With fewer retries, a busy machine misses open ports.
scan() {
  local options=(-n -Pn -sS -p- --reason --min-rate 20000 --max-retries 10) ipv4
  from outside nmap "${options[@]}" 192.0.2.1 >"$tmp/scan4" &
  ipv4=$!
  from outside nmap -6 "${options[@]}" 2001:db8:1::1 >"$tmp/scan6"
  wait "$ipv4"
}

# found <4|6> <ports>: the scan found these ports open, and no other.
found() {
  diff <(echo "$2") <(awk '$2 == "open" { sub("/tcp", "", $1); print $1 }' "$tmp/scan$1" | xargs)
}

silent() {
  cat "$tmp/scan$1"
  grep -qF "Not shown: 65535 filtered tcp ports (no-response)" "$tmp/scan$1"
}

# A datagram with the address of a pod, from the outside. Its answer would go to
# the pods, so the log of the server says whether it arrived.
spoof() {
  : >"$tmp/server.log"
  probe outside udp 192.0.2.1 6443 10.42.0.99 || true
  cat "$tmp/server.log"
  grep -q "^10.42.0.99 hello$" "$tmp/server.log"
}

# Everything that could refuse in place of the firewall is off. The playbook has
# turned on IPv4 forwarding already.
for setting in ipv6.conf.{all,default}.disable_ipv6=0 ipv4.conf.{all,default}.rp_filter=0 \
  ipv6.conf.all.forwarding=1; do
  sysctl -qw "net.$setting"
done

ip netns add outside
ip link add public0 type veth peer name eth0 netns outside
ip address add 192.0.2.1/24 dev public0
ip address add 2001:db8:1::1/64 dev public0 nodad
ip link set public0 up
ip -n outside address add 192.0.2.2/24 dev eth0
ip -n outside address add 2001:db8:1::2/64 dev eth0 nodad
ip -n outside address add 10.42.0.99/32 dev eth0
ip -n outside link set lo up
ip -n outside link set eth0 up
ip -n outside route add 10.42.0.0/16 via 192.0.2.1
ip -n outside route add 2001:db8:42::/64 via 2001:db8:1::1

ip netns add pod
ip link add cni0 type bridge
ip link add pod0 type veth peer name eth0 netns pod
ip link set pod0 master cni0
ip address add 10.42.0.1/24 dev cni0
ip address add 2001:db8:42::1/64 dev cni0 nodad
ip link set cni0 up
ip link set pod0 up
ip -n pod address add 10.42.0.2/24 dev eth0
ip -n pod address add 2001:db8:42::2/64 dev eth0 nodad
ip -n pod link set lo up
ip -n pod link set eth0 up
ip -n pod route add default via 10.42.0.1
ip -n pod route add default via 2001:db8:42::1

listen server 6443
listen pod 80
listen outside 443
# A new bridge takes a moment to pass the neighbour discovery of IPv6: the first
# scan would miss the pod.
answers server 2001:db8:42::2 80

nft -f - <<'NFT'
table inet kube {
  chain prerouting {
    type nat hook prerouting priority dstnat;
    iifname "public0" meta nfproto ipv4 tcp dport 30080 dnat ip to 10.42.0.2:80
    iifname "public0" meta nfproto ipv6 tcp dport 30080 dnat ip6 to [2001:db8:42::2]:80
    iifname "public0" meta nfproto ipv4 tcp dport 30443 dnat ip to 192.0.2.1:6443
    iifname "public0" meta nfproto ipv6 tcp dport 30443 dnat ip6 to [2001:db8:1::1]:6443
    ip daddr 10.43.0.1 tcp dport 443 dnat ip to 192.0.2.1:6443
  }
}
NFT
nft list table inet kube >"$tmp/kube"

expect "after a restart, the firewall is there" 0 nft list table inet firewall
cp "$tmp/out" "$tmp/firewall"

nft delete table inet firewall
scan
# Hardened, SSH listens over IPv4 only.
expect "without it: the open and redirected ports answer over IPv4" 0 found 4 "22 6443 30080 30443"
expect "without it: the open and redirected ports answer over IPv6" 0 found 6 "6443 30080 30443"
expect "without it: UDP answers over IPv4" 0 probe outside udp 192.0.2.1 6443
expect "without it: UDP answers over IPv6" 0 probe outside udp 2001:db8:1::1 6443
expect "without it: the pod is reached over IPv4" 0 probe outside tcp 10.42.0.2 80
expect "without it: the pod is reached over IPv6" 0 probe outside tcp 2001:db8:42::2 80
expect "without it: a pod's address from the outside gets in" 0 spoof

expect "the file loads without Ansible" 0 nft -f "$rules"
expect "the rules are the same" 0 diff "$tmp/firewall" <(nft list table inet firewall)
expect "the table of Kubernetes is untouched" 0 diff "$tmp/kube" <(nft list table inet kube)

scan
expect "no TCP port answers over IPv4" 0 silent 4
expect "no TCP port answers over IPv6" 0 silent 6
expect "UDP does not answer over IPv4" 1 probe outside udp 192.0.2.1 6443
expect "UDP does not answer over IPv6" 1 probe outside udp 2001:db8:1::1 6443
expect "the pod is not reached over IPv4" 1 probe outside tcp 10.42.0.2 80
expect "the pod is not reached over IPv6" 1 probe outside tcp 2001:db8:42::2 80
expect "a pod's address from the outside is dropped" 1 spoof

# Each side has to find its neighbours again, through the firewall.
ip neighbour flush all
ip -n outside neighbour flush all
ip -n pod neighbour flush all
expect "the pod reaches the outside" 0 probe pod tcp 192.0.2.2 443
expect "the pod reaches the server" 0 probe pod tcp 10.42.0.1 6443
expect "the pod reaches a service" 0 probe pod tcp 10.43.0.1 443
expect "the server reaches the outside over IPv4" 0 probe server tcp 192.0.2.2 443
expect "the server reaches the outside over IPv6" 0 probe server tcp 2001:db8:1::2 443
expect "the server reaches itself over IPv4" 0 probe server tcp 127.0.0.1 6443
expect "the server reaches itself over IPv6" 0 probe server tcp ::1 6443
expect "the server reaches the pod" 0 probe server tcp 10.42.0.2 80

if ((failures > 0)); then
  echo "$failures network test(s) failed" >&2
  exit 1
fi
echo "all network tests passed"
