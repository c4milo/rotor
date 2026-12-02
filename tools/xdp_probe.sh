#!/usr/bin/env bash
# xdp_probe.sh: runs tools/xdp_probe.zig, the AF_XDP probe of decision 36, over a veth pair. The
# far end of the pair is in a network namespace of its own, so a datagram the probe sends to its
# own side crosses the pair and is not delivered over the loopback device. The script removes the
# pair and the namespace when it exits, whatever the probe printed.
#
# Run it as root from the root of the tree: bash tools/xdp_probe.sh
# It needs iproute2 and a kernel with CONFIG_XDP_SOCKETS and CONFIG_VETH. No gate runs it: it adds
# a device to the host, and Docker's default capabilities do not allow that.
set -euo pipefail

namespace=rotor-xdp-probe
near=rxdp0
far=rxdp1
near_address=10.77.0.1
far_address=10.77.0.2
prefix_bits=24

remove() {
  # Deleting the namespace removes its end of the pair, and with it the near end, but the kernel
  # does that later. Deleting the near end first removes both at once.
  ip link del "$near" 2> /dev/null || true
  ip netns del "$namespace" 2> /dev/null || true
}

if [ "$(id -u)" -ne 0 ]; then
  echo "xdp_probe.sh: run as root: the probe loads a BPF program and adds a device" >&2
  exit 1
fi

make_pair() {
  ip netns add "$namespace"
  ip link add "$near" type veth peer name "$far" netns "$namespace"
  ip addr add "$near_address/$prefix_bits" dev "$near"
  ip link set "$near" up
  ip -n "$namespace" addr add "$far_address/$prefix_bits" dev "$far"
  ip -n "$namespace" link set "$far" up
  ip -n "$namespace" link set lo up
}

zig build xdp-probe
trap remove EXIT
# A process chooses its backend once, so the probe runs once for each Linux backend of rotor's loop.
# Each run gets a new pair: the kernel frees a closed AF_XDP socket's hold on its queue later than
# the close, and a bind to the same queue at once answered EBUSY on 2026-12-02.
status=0
for backend in io_uring epoll; do
  remove
  make_pair
  ifindex=$(cat "/sys/class/net/$near/ifindex")
  zig-out/bin/xdp_probe "$ifindex" "/var/run/netns/$namespace" "$near_address" "$far_address" \
    "$backend" || status=$?
done
exit "$status"
