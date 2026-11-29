#!/bin/bash
# Network isolation for the VMs (runs in the "firewall" container).
#
# QEMU's user networking makes every connection of the VM from the network
# namespace of the containers, which the vm container shares with this one
# (network_mode: service:firewall). An nftables table in that namespace lets
# the VMs reach the internet and nothing else:
#
#   - private / LAN, loopback, link-local (cloud metadata), CGNAT, multicast,
#     documentation and other special ranges: rejected (IPv4 and IPv6)
#   - the host's own addresses (RUNNER_HOST_ADDRESSES, written by setup.sh):
#     rejected, also when public
#   - Docker API / Swarm ports (2375, 2376, 2377, 4243, 7946, 4789): rejected
#     on every address
#   - incoming connections: dropped (only replies to own connections pass)
#   - everything that is not IPv4 / IPv6: dropped
#
# DNS does not use the LAN: Docker's resolver in this namespace (127.0.0.11,
# the only loopback address allowed) forwards to the public resolvers of
# compose "dns:" (VM_DNS1 / VM_DNS2), never to the host's resolvers (often the
# LAN router). It sends those queries from this namespace, so the rules below
# apply to them too: a resolver in a blocked range does not work. QEMU
# forwards the VM's DNS to 127.0.0.11.
#
# This container gets NET_ADMIN in its own network namespace only (never the
# host's); the vm container has no capabilities and cannot change the rules.
# When the rules are in place it listens on an abstract UNIX socket (scoped to
# the network namespace); the vm container boots a VM only while it answers.
set -euo pipefail

log() { echo "firewall: $*"; }
die() { echo "firewall: $*" >&2; exit 1; }

TABLE=vm_isolation

blocked4=(
  0.0.0.0/8
  10.0.0.0/8
  100.64.0.0/10
  127.0.0.0/8
  169.254.0.0/16
  172.16.0.0/12
  192.0.0.0/24
  192.0.2.0/24
  192.88.99.0/24
  192.168.0.0/16
  198.18.0.0/15
  198.51.100.0/24
  203.0.113.0/24
  224.0.0.0/4
  240.0.0.0/4
)
blocked6=(
  ::/128
  ::1/128
  ::ffff:0:0/96
  64:ff9b::/96
  64:ff9b:1::/48
  100::/64
  2001:db8::/32
  2001::/23
  2002::/16
  fc00::/7
  fe80::/10
  ff00::/8
)
docker_tcp="2375, 2376, 2377, 4243, 7946"
docker_udp="4789, 7946"

# Comma separated addresses / networks into $v4 and $v6 (nft set elements).
split_nets() {
  local net
  v4="" v6=""
  for net in ${2//,/ }; do
    if [[ "$net" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; then
      v4+="${v4:+, }$net"
    elif [[ "$net" =~ ^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$ ]] && [[ "$net" == *:* ]]; then
      v6+="${v6:+, }$net"
    else
      die "invalid $1 entry: $net (e.g. 192.168.1.10/32,10.0.5.0/24)"
    fi
  done
}
set_def() { # name type elements
  local elements=""
  [ -z "$3" ] || elements=" elements = { $3 };"
  echo "  set $1 { type $2; flags interval; auto-merge;$elements }"
}
join() { local IFS=,; echo "$*" | sed 's/,/, /g'; }

split_nets RUNNER_ALLOW_NETWORKS "${RUNNER_ALLOW_NETWORKS:-}"
allow4=$v4 allow6=$v6
split_nets RUNNER_HOST_ADDRESSES "${RUNNER_HOST_ADDRESSES:-}"
host4=$v4 host6=$v6

command -v nft >/dev/null || die "nft is not installed"
rules="$(
  echo "table inet $TABLE {}"
  echo "delete table inet $TABLE"
  echo "table inet $TABLE {"
  set_def blocked4 ipv4_addr "$(join "${blocked4[@]}")"
  set_def blocked6 ipv6_addr "$(join "${blocked6[@]}")"
  set_def host4 ipv4_addr "$host4"
  set_def host6 ipv6_addr "$host6"
  set_def allow4 ipv4_addr "$allow4"
  set_def allow6 ipv6_addr "$allow6"
  cat <<EOF
  chain output {
    type filter hook output priority filter; policy drop;
    meta nfproto != { ipv4, ipv6 } drop
    # Further packets of connections this chain (or the input chain, which
    # accepts no new connection from outside) already let through, e.g. the
    # answers of Docker's resolver to 127.0.0.1.
    ct state established,related accept
    # The rejections below, which go to our own address: an error or a reset
    # opens no connection.
    oif lo icmp type destination-unreachable accept
    oif lo icmpv6 type destination-unreachable accept
    oif lo tcp flags & (syn | rst) == rst accept
    tcp dport { $docker_tcp } reject with tcp reset
    udp dport { $docker_udp } reject
    ip daddr @host4 reject with icmpx type admin-prohibited
    ip6 daddr @host6 reject with icmpx type admin-prohibited
    # Docker's resolver (forwards to the public resolvers, see above).
    ip daddr 127.0.0.11 accept
    ip daddr @allow4 accept
    ip6 daddr @allow6 accept
    ip daddr @blocked4 reject with icmpx type admin-prohibited
    ip6 daddr @blocked6 reject with icmpx type admin-prohibited
    accept
  }
  chain input {
    type filter hook input priority filter; policy drop;
    ct state established,related accept
    # Queries to Docker's resolver (loopback only).
    iif lo ip daddr 127.0.0.11 accept
    # The rejections of the output chain (sent to ourselves).
    iif lo icmp type destination-unreachable accept
    iif lo icmpv6 type destination-unreachable accept
    iif lo tcp flags & (syn | rst) == rst accept
  }
  chain forward {
    type filter hook forward priority filter; policy drop;
  }
}
EOF
)"
# One transaction: the old table is replaced atomically, or nothing changes.
nft -f - <<<"$rules" || die "nftables rules could not be loaded (needs NET_ADMIN in the container)"

# The rules must be there, and the resolvers must be outside the blocked ranges.
nft list chain inet "$TABLE" output >/dev/null || die "nftables table is missing"
# Docker notes the upstream resolvers of 127.0.0.11 as "# ExtServers: [...]".
dns="$(sed -n 's/^# ExtServers: *\[\(.*\)\]/\1/p' /etc/resolv.conf | head -n1)"
[ -n "$dns" ] || dns="$(awk '$1 == "nameserver" {printf "%s%s", sep, $2; sep=" "}' /etc/resolv.conf)"
[ -n "$dns" ] || die "no DNS server in /etc/resolv.conf (set VM_DNS1 / VM_DNS2)"
# host(...) = Docker would ask the host's resolvers (LAN): compose "dns:" is missing.
[[ "$dns" != *host\(* ]] || die "DNS would go to the host's resolvers ($dns); set public ones (compose dns:, VM_DNS1 / VM_DNS2)"
log "VMs reach only the internet: private / LAN, loopback, link-local, host addresses${host4:+ ($host4${host6:+, $host6})} and Docker API ports blocked${RUNNER_ALLOW_NETWORKS:+; allowed: $RUNNER_ALLOW_NETWORKS}"
log "DNS: $dns"
if ! timeout 10 getent ahosts api.github.com >/dev/null 2>&1; then
  log "WARNING: DNS lookup failed; a resolver in a blocked range (LAN) does not work, use public ones (VM_DNS1 / VM_DNS2)"
fi

exec socat ABSTRACT-LISTEN:gha-runner-egress-filter,fork SYSTEM:'echo ok'
