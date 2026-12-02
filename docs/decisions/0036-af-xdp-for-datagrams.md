# 36. AF_XDP for datagrams

Status: **accepted** on 2026-12-02, by Camilo, who asked for rotor to use AF_XDP for speed. He
answered each of the seven open questions with the proposed answer, and asked for step 1 of the
build order to be built. This record says where AF_XDP fits, what it costs, and what a probe found
on a real kernel.

## Rulings, 2026-12-02

Camilo ruled each open question as this record proposed it:

1. AF_XDP lives in rotor, as the module `xdp`, which a program names as `rotor.xdp`.
2. rotor reads and writes UDP over IPv4 and IPv6, and does no neighbour or route lookup.
3. The caller names zero-copy or copy, and a device that refuses zero-copy is an error.
4. rotor checks every received UDP checksum, and a caller cannot turn the check off.
5. `transmit` sends with `MSG_DONTWAIT`, and answers `would_block` when the kernel stopped.
6. `readable` and `transmit` are kinds of `Operation`, so each goes through the loop.
7. rotor attaches one XDP program to a device, and refuses a second.

He also accepted the scope change of decision 2, the module and its three edges, the two kinds,
the files the module adds to decision 7's list, and the capabilities of the conformance container.

## Amendment, 2026-12-02: `readable` is single-shot, and its result is 0

The sketch below gave `readable` a `multishot` field and the kernel's poll bits as its result. The
work on step 1 found that the backends cannot agree on either:

- A multishot io_uring poll reports each wakeup of the descriptor. epoll's registrations are level
  triggered, and the reap tries each waiter at every report (`epoll_reap.zig`), so a multishot
  `readable` there would end every wait while the descriptor stays readable. kqueue arms its
  filters with `EV_ONESHOT`. Decision 10 runs one suite on every backend, and the three would
  disagree.
- The readiness backends learn that a descriptor is ready from the report, not from its bits, and
  a backend would need a `poll` call to read them.

So `readable` ends with one event, once the descriptor is readable, and at once when it already is,
on every backend. Its result is 0, and an error or a hang-up that a read would report counts as
readable. A caller that wants the next readiness submits `readable` again, which costs a
submission entry (C8) for each round. A multishot form would need an edge-triggered registration in
both readiness backends, and is a later amendment if a measurement asks for it.

A probe ran before this record was written: `tools/xdp_probe.zig`, which `tools/xdp_probe.sh` runs
as root over a veth pair. "What the probe found" gives its answers. They are answers about how the
kernel behaves. None is a speed number, because the probe ran on a machine this project has not
named, on a device that has no zero-copy driver.

## Why this extends decision 2

Decision 2's table has no row for AF_XDP. Decision 15 added datagrams, which go through a kernel
UDP socket. This record adds a second path for datagrams on Linux, beside that one. It changes the
scope, so it waits for Camilo's ruling. It also adds a module and three edges to the module graph,
and two kinds to `Operation`, and each of those needs his ruling too.

## Context

### What AF_XDP is

An AF_XDP socket moves Ethernet frames between a device and memory that the program registered.
That memory is the UMEM: a run of frames of one size. Four rings, which the kernel maps into the
process as it maps io_uring's, carry the frames' addresses:

| ring | producer | consumer | what an entry says |
|---|---|---|---|
| fill | the program | the kernel | this frame is free for a received frame |
| RX | the kernel | the program | this frame holds a received frame of this length |
| TX | the program | the kernel | send this frame, of this length |
| completion | the kernel | the program | this frame was sent and is free again |

An XDP program decides which frames go to a socket. It runs in the device's driver for each frame
before the kernel makes a socket buffer. It returns `XDP_PASS` to give a frame to the kernel's
stack, or redirects the frame through a map of type `BPF_MAP_TYPE_XSKMAP` to the socket of the
receive queue the frame came in on.

A driver that supports zero-copy writes received frames into the UMEM and sends from it, and the
kernel copies nothing. Intel's i40e, ice and ixgbe and NVIDIA's mlx5 have it, among others
(recalled). Every other device runs AF_XDP by copy: the kernel copies each received frame into
the UMEM, and makes a socket buffer for each frame it sends (recalled).

### What it removes, and what it does not

For each datagram the kernel's path today does this work, which rotor does not see and cannot
make smaller:

- On receive: a socket buffer, the work on the IP and UDP headers, the lookup of the socket, its
  queue, the copy into rotor's provided buffer, and the control messages of decision 15.
- On send: the copy from the caller's buffer, a socket buffer, the work on the UDP and IP headers,
  the route and the neighbour lookup, and the queue discipline.

Zero-copy AF_XDP removes all of it. In its place the caller's side does three things: it reads and
writes the Ethernet, IP and UDP headers, it computes and checks the UDP checksum, and it moves
16-byte descriptors through the rings. Copy mode keeps one copy on receive and a socket buffer for
each frame it sends, so it removes less.

AF_XDP helps datagrams alone. It carries frames, and TCP over it needs a TCP stack in user space
(alternative 3). colibri's h3 and QUIC, cocuyo's DNS and paila's load over h3 all send datagrams.

### What decision 15 already has

The kernel path is not one system call per datagram. Decision 15 built multishot `recvmsg` with
GRO and `sendmsg` with GSO, so one receive or one send carries up to 64 KiB of datagrams of one
size. AF_XDP must beat that path, and not a path of one datagram for each call. Copy mode sends
one socket buffer for each frame, with no segmentation, so on send it may lose to GSO (a prior,
not measured).

## What the probe found

`tools/xdp_probe.sh` makes a veth pair. The far end is in a network namespace of its own, so a
datagram that crosses the pair is not delivered over the loopback device. The probe attaches its
XDP program to the near end, binds a socket to queue 0, and sends datagrams from a kernel socket at
the far end. It ran on 2026-12-02 on a virtual machine of a cloud session: Linux 6.18.44, x86-64,
4 CPUs. That machine is not a named machine of `docs/costs.md`, so the probe reports no number of
time.

| # | question | answer |
|---|---|---|
| 1 | Does the kernel load an XDP program that rotor writes as BPF instructions, with no compiler and no library? | Yes. The program is 32 instructions, which `xdp_probe_program.zig` writes with std's `BPF.Insn`. The verifier took both the IPv4 and the IPv6 branch. No IPv6 frame crossed, because this machine's kernel has IPv6 off at boot |
| 2 | Does it attach through a link? | Yes, in driver mode on veth. Generic mode was not tried, because driver mode worked |
| 3 | Does a socket bind with a UMEM in memory the program owns? | Yes, by copy: 128 frames of 2,048 bytes in a static array. A zero-copy bind on veth answered `EOPNOTSUPP` |
| 4 | Does a multishot io_uring poll on the socket complete when a frame arrives? | Yes, with `POLLIN`, on a ring set up with `SINGLE_ISSUER` and `DEFER_TASKRUN` as a loop's ring is, and it stayed armed |
| 5 | Where in its frame does a received frame start? | 256 bytes in, in copy mode with a headroom of 0: `XDP_PACKET_HEADROOM` |
| 6 | Does the other traffic still reach the kernel? | Yes. ARP, and a datagram to another port, reached the kernel's stack. The kernel's socket on the XDP program's port got nothing |
| 7 | Does the received UDP checksum hold? | No. The sender was on the same host, and its veth end has `tx-checksum-ip-generic` on, so the checksum was partial. The first replies, sent with that checksum, reached no socket: the peer's stack counted 49 `InCsumErrors` |
| 8 | Does an io_uring send of no bytes start the kernel on the TX ring? | Yes, with `MSG_DONTWAIT`: it answered 0. The TX ring's `XDP_RING_NEED_WAKEUP` flag was set, as copy mode always sets it (recalled). The frame was on the completion ring when the send's completion arrived. A send that named an address the process does not map answered `EFAULT`, though its length was 0 |
| 9 | How many frames does one send move? | 32 by copy. With 48 frames on the ring, the first send took 32 and answered `EAGAIN`, and a second send took the other 16. Without `MSG_DONTWAIT`, one send took all 48 and answered 0: io_uring met `EAGAIN`, armed a poll, and sent again when the socket could take more |
| 10 | Does a close of the link detach the XDP program? | Yes. The next datagram to the XDP program's port reached the kernel's socket, and the RX ring stayed empty. A process that exits leaves no XDP program on the device |

The probe makes its replies from the received frames: it exchanges the two hardware addresses, the
two IP addresses and the two ports. A server's reply needs no neighbour table and no route this
way, because the request names the peer at every layer. After answer 7, the probe also computes
the UDP checksum of each reply again, and the peer then read every reply.

Step 1 added question 7: rotor's own loop drives the socket with `readable` and `transmit`, once
on io_uring and once on epoll. Both answered yes on 2026-12-02. A `readable` ended once the RX ring
held a frame. One `transmit` sent the reply, and with 48 frames on the ring the first `transmit`
ended with `would_block` and the second sent the rest. The second run first answered `EBUSY` at
its bind: the kernel frees a closed AF_XDP socket's hold on its queue some time after the close,
and the run bound the same queue at once. So the script now makes a new veth pair for each run, and
step 2's `Queue` must expect a bind that is refused for a while after a close.

Thirteen mutations of the probe were made, and each one failed its check: eight failed the probe's
unit tests and five failed a run of the probe on the kernel. The commit that adds the probe lists
them.

## The decision, as proposed

### A Linux module, `xdp`, which a program names as `rotor.xdp`

`src/xdp/` is a module of its own. It imports `core` and `linux_shared`, and the public module
imports it on Linux. A program that names `rotor.xdp` gets it. A program that does not name it
compiles none of the module, because Zig compiles only what a program refers to. So decision 35
needs no field for it. The two operation kinds below are the exception: each backend handles them,
as it handles every kind. On macOS `rotor.xdp` holds a `@compileError`.

The module holds:

- **The XDP program**, as instructions that rotor writes, with no compiler and no library. It is
  the probe's XDP program, with a map of ports in place of one constant.
- **`Device`**: the XDP program, its XSKMAP and its link on one network device, for a set of UDP
  ports, and a kernel datagram socket on each port. `deinit` closes the link, which detaches the
  XDP program.
- **`Queue`**: one AF_XDP socket bound to one receive queue of a `Device`, with its UMEM in memory
  the caller hands it and its four rings. One loop owns each `Queue`.
- **The headers**: a read of a received frame's Ethernet, IP and UDP headers, over IPv4 and IPv6,
  and a write of them for a reply and for a datagram to a peer whose hardware address the caller
  gives. Each read returns
  decision 15's `Received`, with the peer, the local address and the ECN codepoint, so a caller
  reads one type from both paths.

### What rotor does not do

- **No neighbour table and no route.** A reply takes its addresses from the request. A datagram to
  a new peer takes the next hop's hardware address from the caller. A server answers every request
  this way. A client that sends first must learn the hardware address itself, for example from the
  kernel's neighbour table.
- **No VLAN tag, no IP fragment, and no IPv6 extension header.** The XDP program passes such a
  frame, and the next section says where it goes.
- **No change to the device's settings.** The count of queues and the spread of flows across
  them are the host's settings, which `ethtool` makes.
- **No second XDP program on a device.** A device runs one XDP program in each mode (recalled).
  rotor does not chain XDP programs.

### Every frame the XDP program does not take reaches the kernel's socket on the same port

The XDP program redirects only the frames rotor reads: UDP over IPv4 with no options, or over IPv6
with no extension header, to a port of the `Device`, on a queue whose socket is in the map. It
passes every other frame. When a queue has no socket, `bpf_redirect_map` passes the frame too, by
the flags the probe's XDP program gives it.

`Device` holds a kernel datagram socket of decision 15 on each port. That socket keeps the port
from another process, and it gets every datagram the XDP program passed. The caller reads it with
`receive_from`, as today. So a fragment, a frame with a VLAN tag, or a frame on a queue that no loop
took reaches the caller by the slower path, and none is lost. The count of datagrams on that socket
says how much traffic took the slower path.

### Two new kinds of `Operation`

A loop must sleep until a socket's RX ring holds frames, and must start the kernel on the TX ring
in the tick's one system call (decision 3, source 4). The surface has no kind for either: no
operation waits for a descriptor to be readable, and `assert_transfer` halts on a `send` of no
bytes.

```zig
/// Result: 0, once the descriptor is readable. Single-shot: see the amendment of 2026-12-02.
pub const Readable = struct { descriptor: Descriptor };

/// Result: 0 when the kernel took every frame the TX ring held, or `would_block` when it took
/// some and stopped. A send of no bytes, with `MSG_DONTWAIT`, on an AF_XDP socket.
pub const Transmit = struct { socket: Descriptor };
```

`readable` is general: a loop can wait on any descriptor, such as an eventfd or an inotify
descriptor. On io_uring it is `IORING_OP_POLL_ADD`, on epoll the readiness the waiters table
already serves, and on kqueue `EVFILT_READ`. On io_uring `transmit` is an `IORING_OP_SEND` of no
bytes. The epoll backend makes the same send inline, and the kqueue backend refuses it.

The two kinds are appended last, as `fsync` was, so that every tag keeps its value. A twin fails to
compile until it handles both, which is what the closed union is for (decision 15).

### Zero-copy or copy: the caller names it

`Queue.Options.mode` is `.zero_copy` or `.copy`, with no default. A device that refuses zero-copy
makes `Queue.init` return `error.Unsupported`. Decision 2 refuses a move to a slower path that
is not reported ("Minimum kernel"). Here the caller names the mode, so rotor makes no move. Copy
mode is still useful: it runs on every device, veth included, and it is what the conformance suite
can run.

### Checksums

- **On send**, rotor computes the UDP checksum of each datagram in software. Linux 6.8 lets a
  program ask the device to compute it, through the TX metadata of a frame (recalled), on drivers
  that support it. That is a later change, behind a measurement.
- **On receive**, rotor checks the UDP checksum. It discards a datagram whose checksum is not 0
  and does not hold, and counts it in the `Queue`'s statistics. A host must discard such a
  datagram (RFC 1122, section 4.1.3.4, recalled: rotor holds no copy of the RFC).

The probe found that a sender on the same host can leave the checksum partial (answer 7). On a
physical device that traffic does not arrive through the device, so the XDP program does not see
it. On veth it does arrive that way, so the conformance suite turns off the checksum offload at the
peer's end, with `ethtool -K <device> tx off`.

### A send of more than 32 frames

`transmit` sends with `MSG_DONTWAIT`. In copy mode one send moves at most 32 frames (answer 9). The
event then says `would_block`, and the caller sends again in the next tick. Without the flag,
io_uring sends again by itself, but the operation then waits inside the kernel for a poll, and
epoll cannot do the same in one call.

That makes `transmit` the one operation whose event carries `would_block`. For every other
operation, EAGAIN means that the backend waits for readiness and tries again, and the caller never
sees it (decision 12, point 1). Here the frames that remain stay on the TX ring, which the caller
owns, so the caller decides when to send again. Open question 5 asks about it.

### One `Queue` for each loop, and one loop for each queue

A device spreads flows over its receive queues by a hash of their addresses. One loop owns the
socket of one queue, so a flow stays on one core and no frame crosses between loops (decision 4).
A host that gives a device as many queues as the program has loops sends every datagram of the
fast path to its loop. A queue with no loop sends its frames to the kernel's socket, which is
correct and slower.

### Privileges

The XDP program's load and its link need `CAP_BPF` and `CAP_NET_ADMIN`, and the socket needs
`CAP_NET_RAW` (recalled). A caller can make its `Device` and its `Queue`s at start and then give
up the capabilities: the link and the sockets stay valid (recalled, and a question for the probe).
A process that exits detaches its XDP program (answer 10).

## What it costs

### In time

`docs/costs.md` has no row for the CPU the kernel spends on one datagram, so this record cannot
estimate the gain from measured rows. These rows are needed, each on one machine:

| row | operation |
|---|---|
| C27 | the CPU of the kernel and the loop for one datagram of 1,200 bytes, received by multishot `recvmsg` with GRO |
| C28 | the same datagram received through a zero-copy AF_XDP socket, with rotor's header read and checksum check |
| C29 | the CPU for one datagram of 1,200 bytes sent by `sendmsg` with GSO, in a send of 32 |
| C30 | the same datagram sent through the TX ring of a zero-copy socket, with rotor's headers and checksum |
| C31 | the UDP checksum of 1,200 bytes, computed in software |

C31 is pure CPU and can be measured on `mac`, `orbstack` and `github`. C27 to C30 need a device
with a zero-copy driver. None of the three named machines has one: `github` is a virtual machine on
Azure, whose device's support for zero-copy is not known. So the speed claim waits for the `linux`
machine, which is not named yet.

The priors are planning estimates, not evidence (`docs/costs.md`, rule 3). The kernel spends on
the order of 1 µs of CPU on one UDP datagram that GRO does not merge (recalled). Zero-copy AF_XDP
receives tens of millions of frames a second on one core when the program drops them, which is
under 100 ns a frame (recalled). With GRO and GSO the kernel's cost per datagram is lower than the
first prior, by an amount nobody here has measured. The claim to test is CPU per datagram, as
decision 3 claims for every source. The arithmetic says nothing about latency.

### In the source

- The module: the probe's six Zig files are 1,420 lines with their tests. The module adds a map
  of ports, IPv6 headers, refusals in place of reports, and a `Queue` that a loop drives. It is
  larger.
- Two kinds of `Operation`, in every backend and every twin.
- The ring code is a hot path. Its atomic loads and stores and its descriptor loops go in files
  that decision 7's list names, with a row in `docs/hot-path-ledger.md` for each use of a
  technique it allows.

### In the gates

- A conformance suite for `xdp`, over a veth pair whose far end is in a network namespace, in copy
  mode. It needs `CAP_NET_ADMIN`, `CAP_BPF` and `CAP_SYS_ADMIN` for the namespace, which the Linux
  gate's container does not have today. So the gate's script gains a container with those
  capabilities, for this suite alone.
- The zero-copy path runs on no hosted runner. A person runs the suite on a named machine with a
  zero-copy driver before the step is called done, and the step's record says what it printed.

## Where it meets the records

| record | how |
|---|---|
| 1, the module graph | Four new edges: `xdp` to `core`, `xdp` to `linux_shared`, `rotor` to `xdp`, and `conformance` to `xdp` (amendment of 2026-12-02) |
| 2, the scope | A new row: AF_XDP for UDP over IPv4 and IPv6, on Linux |
| 3, the speed sources | A source 8 when the rows are measured: the kernel's work on each datagram, removed. No claim before then |
| 4, threading | One `Queue` for each loop, and frames never cross between loops |
| 5, cancellation | `readable` ends with one event, which is its final one |
| 7, hot-path ugliness | The ring files join the list of named files |
| 10, no simulator | The kernel is the test, over veth. A twin handles the two new kinds |
| 13, when a loop sleeps | A loop with a `Queue` sleeps in its usual wait, and `readable` wakes it |
| 15, datagrams | The header read returns `Received`, and the kernel's socket on each port is a socket of decision 15 |
| 18, a caller's thread pool | No thread. Copy mode sends inside the system call, on the loop's thread |
| 20, epoll | An AF_XDP socket reports readiness to epoll as to io_uring |
| 33, the core and the reactor | `xdp` imports `core` and not `reactor` |
| 35, parts left out at build time | Nothing to leave out: a program that does not name `rotor.xdp` compiles none of it |

## Alternatives it beat

1. **AF_XDP inside the io_uring backend, behind `receive_from` and `send_to`.** A caller would see
   no new type. But every `send_to` needs the next hop's hardware address, so the backend would need
   the kernel's route and neighbour tables through netlink, for each new peer. The backend would
   also choose between two paths without the caller's knowledge, which decision 2 refuses.
2. **A package outside rotor, with only `readable` and `transmit` in rotor.** It keeps BPF out of
   this tree, as decision 34 keeps fibers out. The choice is close: the module holds no state of a
   loop, so it could live elsewhere. It is beaten, as proposed, because the harness compares the two
   datagram paths in one tree and one run, as decision 3 compares every source. Open question 1 asks
   again.
3. **A TCP stack in user space over AF_XDP.** It is a second TCP implementation to write and to
   prove. TCP's cost on the loop's side is what decision 3's sources already cut.
4. **DPDK.** It is a dependency, it takes the device from the kernel, and it needs huge pages that
   the host sets up. rotor has no dependencies.
5. **libbpf, libxdp, or an XDP program that clang compiles.** Each is a dependency or a build
   step. The XDP program is 32 instructions, and the verifier checks it as it checks clang's.
6. **io_uring's zero-copy receive, `IORING_OP_RECV_ZC`, since Linux 6.15 (recalled).** It is for
   TCP (recalled), so it is not an answer for datagrams. It deserves a record of its own.
7. **Busy poll of the device's queue, through `SO_PREFER_BUSY_POLL` or `IORING_REGISTER_NAPI`
   (recalled).** It changes how a loop waits, not how frames move. It can apply to either path, and
   it is a later record, after the rows exist.

## Amendment, 2026-12-02: the caller opens the kernel's socket on each port

The decision above has `Device` hold a kernel datagram socket on each port. Step 2 found that it
cannot open one right: a socket of the io_uring backend blocks and one of the epoll backend does
not, the backend is the process's choice, and the public module makes it (`rotor_loop_backend.zig`).
The module `xdp` imports `core` and `linux_shared`, and not the public module. So the caller opens a
socket of `sync.open_datagram` on each port, before `Device.init`, as for any datagram socket of
decision 15, and reads it with `receive_from`. `Device` holds no socket. The socket keeps the port
from another process, and gets every datagram the program passes, as this record says.

## Amendment, 2026-12-02: the conformance suite imports `xdp`

Step 3 puts the scenarios of `xdp` in the conformance suite, as "In the gates" asks. A scenario
drives a `Queue` through the loop of the backend under test, so the module `conformance` imports
`xdp`. That is a fourth edge. The rulings name three edges, and this one rests on the ruling that
accepted step 3. The kqueue suite imports `xdp` too, and each scenario skips at compile time off
Linux, so that suite compiles none of the module's calls.

The alternative was a test program outside the graph that imports the public module, as
`tools/xdp_check.zig` does. It would test the backend the process chose, and not each backend
through the suite's harness, and so the suite would not cover the two kinds on a real AF_XDP socket.
If Camilo rules against the edge, the scenarios move to such a program.

## Build order

Each step names the check that proves it, and is done when its check passes.

1. **The two kinds.** `readable` and `transmit` in `core` and in each backend. Proved by
   conformance scenarios on every backend: `readable` on a socket that becomes readable, one that
   already is, one that is cancelled, and one whose deadline passes, and `transmit` on a connected
   socket, refused on kqueue. Halt scenarios refuse each kind with a negative descriptor.
   `tools/xdp_probe.sh` then drives an AF_XDP socket through a `rotor.Loop` with both kinds, on
   io_uring and on epoll.
2. **The module `xdp`.** The XDP program with a map of ports, `Device`, `Queue`, the headers and
   the checksum, with their unit tests and the mutations each must catch. **Built on 2026-12-02.**
   `src/xdp/` holds it, and `rotor.xdp` names it. The program also passes an IPv4 fragment to the
   kernel: a later fragment carries no UDP header, and the probe's program read its payload as a
   port. Beside the unit tests and 18 halt scenarios, `tools/xdp_check.sh` runs the module on veth
   through `rotor.Loop`, with the public API alone, once on io_uring and once on epoll. Both runs
   passed every check: a zero-copy bind refused with `Unsupported`; a datagram read with its
   addresses, ports and payload; its reply sent with one `transmit`; a burst of 48 with
   `would_block` after 32; a datagram of 3,000 bytes, cut into fragments, whole at the kernel's
   socket and not at the queue; and the port back at the kernel's socket after both `deinit`s.
3. **The conformance suite of `xdp`**, over veth in copy mode, in a container with the
   capabilities that "In the gates" names. **Built on 2026-12-02, in copy mode.**
   `src/conformance/conformance_xdp.zig` holds seven scenarios. Each makes its own network with
   `conformance_xdp_network.zig`: two network namespaces and a veth pair, made with rtnetlink and
   the ethtool ioctl, and nothing from the container's image. Each suite runs them, and they skip
   where the process may not make a namespace. `zig build test-linux` builds
   `conformance-uring-xdp` and `conformance-epoll-xdp`, the two suites with the scenarios alone.
   `tools/linux_test.sh` runs those two with `NET_ADMIN`, `BPF` and `SYS_ADMIN`, and there a
   refused namespace fails the scenario. On 2026-12-02 both passed in Docker on Linux 6.18.44,
   x86-64, the epoll one under Docker's default seccomp profile. Twelve mutations of `src/xdp/`
   and of the two kinds' paths in the backends each failed a scenario. The zero-copy run is open:
   it needs a named machine with a zero-copy driver and a peer over a wire, and the scenarios make
   their own veth pair and take no device of the caller's.
4. **The rows.** C31 on the named machines, then C27 to C30 on a named machine with a zero-copy
   driver. Only then may a speed claim be made.

## What must be measured before it is built

1. **Done, 2026-12-02.** `tools/xdp_probe.sh` answered the ten questions above on Linux 6.18.
2. **Open.** The same probe on the Linux gate's floor, 6.17, on a GitHub runner, as the CI job's
   kernel. The probe needs root on the runner, and a container with the capabilities above.
3. **Open.** The probe with generic mode, with two queues on veth (`numrxqueues`), with IPv6, and
   after the process gives up `CAP_BPF`, `CAP_NET_ADMIN` and `CAP_NET_RAW`.
4. **Open.** C31 on the three named machines.
5. **Open.** C27 to C30 on a named machine with a zero-copy driver. Until then this record makes no
   speed claim, and the module, once built, is not called faster.

## How it would be checked

- Unit tests of the header read and write and of the checksum, with the mutations each one must
  catch. The probe's tests are the start.
- The conformance suite over veth, in copy mode: a datagram in and its reply out; a datagram to
  another port at the kernel's socket; a frame the program passes, on the same port, at the
  kernel's socket; a burst of more than 32 frames; a received checksum that fails; and
  `Device.deinit`, after which the port's datagrams reach the kernel's socket.
- Halt scenarios for each assertion a caller can reach: a frame address outside the UMEM, a frame
  given back twice, and a `Queue` driven from a loop that does not own it.
- The zero-copy run of the suite, on a named machine, by a person.

## Open questions

Each question had a proposed answer, and Camilo ruled each one as proposed on 2026-12-02.

1. **Where AF_XDP lives.** Proposed: a module of rotor, `rotor.xdp`. The other choice is a package
   outside rotor, with only the two operation kinds in rotor (alternative 2).
2. **The headers.** Proposed: rotor reads and writes UDP over IPv4 and IPv6, for a reply and for a
   next hop the caller gives, and does no neighbour or route lookup. The other choice was frames
   alone, and the caller writes every header.
3. **Zero-copy or copy.** Proposed: the caller names the mode, and a device that refuses zero-copy
   is an error. The other choice was a mode that takes zero-copy where it exists and copy
   elsewhere, and reports which it took.
4. **The received checksum.** Proposed: rotor checks it, and a caller cannot turn the check off. The
   other choice lets a caller whose protocol authenticates every packet, as QUIC does, skip it.
5. **A send of more than 32 frames.** Proposed: `MSG_DONTWAIT`, so `transmit` answers
   `would_block`, and the caller sends again in the next tick. The other choice was no flag, so
   io_uring finishes the send by itself.
6. **The two kinds.** Proposed: `readable` and `transmit`, both through the loop. The other choice
   for `transmit` was a direct `sendto` from the module, which costs one more system call in each
   tick that sends (C6 against C8).
7. **More than one XDP program on a device.** Proposed: refused. A second process that attaches to
   the same device gets the kernel's error.

## Ask before

- A change to the scope of decision 2.
- The module `xdp` and its three edges (decision 1).
- The two kinds of `Operation`, which change every backend and every twin.
- The files the module adds to decision 7's list.
- The capabilities the conformance container needs, beyond the Linux gate's.
