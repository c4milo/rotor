#!/usr/bin/env bash
# xdp_check.sh: runs tools/xdp_check.zig, the check of rotor.xdp (decision 36, step 2), over a veth
# pair whose far end is in a network namespace of its own, once for each Linux backend of rotor's
# loop. Each run gets a new pair, because the kernel frees a closed AF_XDP socket's hold on its
# queue later than the close. The far end sends with its checksum offload off: a sender on the
# same host otherwise leaves the UDP checksum partial, and rotor.xdp refuses the frame. The script
# removes the pair and the namespace when it exits.
#
# Run it as root from the root of the tree: bash tools/xdp_check.sh
# It needs iproute2, ethtool and a kernel with CONFIG_XDP_SOCKETS and CONFIG_VETH. No gate runs it:
# it adds a device to the host, and Docker's default capabilities do not allow that.
set -euo pipefail

namespace=rotor-xdp-check
near=rxdc0
far=rxdc1
near_address=10.78.0.1
far_address=10.78.0.2
prefix_bits=24

remove() {
  ip link del "$near" 2> /dev/null || true
  ip netns del "$namespace" 2> /dev/null || true
}

make_pair() {
  ip netns add "$namespace"
  ip link add "$near" type veth peer name "$far" netns "$namespace"
  ip addr add "$near_address/$prefix_bits" dev "$near"
  ip link set "$near" up
  ip -n "$namespace" addr add "$far_address/$prefix_bits" dev "$far"
  ip -n "$namespace" link set "$far" up
  ip -n "$namespace" link set lo up
  ip netns exec "$namespace" ethtool -K "$far" tx off > /dev/null
}

if [ "$(id -u)" -ne 0 ]; then
  echo "xdp_check.sh: run as root: the check loads a BPF program and adds a device" >&2
  exit 1
fi

zig build xdp-check
trap remove EXIT
status=0
for backend in io_uring epoll; do
  remove
  make_pair
  ifindex=$(cat "/sys/class/net/$near/ifindex")
  zig-out/bin/xdp_check "$ifindex" "/var/run/netns/$namespace" "$near_address" "$far_address" \
    "$backend" || status=$?
done
exit "$status"
