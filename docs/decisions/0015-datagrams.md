# 15. Datagrams

Status: **accepted** on 2026-09-20, by Camilo, who asked for datagrams and named two consumers:
colibri's and chapulin's QUIC transport. Three of its questions Camilo answered directly, recorded
under "What Camilo has decided"; the rest are at the end with a proposed answer each, and the
implementation follows the proposed answer until he rules otherwise.

The probe that section demanded has since run, and it **corrected this record**: the payload sits
at a constant offset taken from the reserve asked for, not from the lengths the kernel writes.
The layout below is measured. Three of its four measurements are still open and are marked so.

## Why this reverses decision 2

Decision 2 puts UDP in "Not in version one" and gives the reason:

> **UDP and Unix sockets.** No consumer needs them yet. colibri's QUIC will want UDP, but colibri
> owns no I/O, so the need arrives with whoever embeds colibri.

That is a trigger, not a refusal, and Camilo fired it. Two consumers need datagrams, not one:
colibri's QUIC transport and chapulin's. The second matters to the record, because a surface with
two consumers is settled by what both need and not by what one happens to do first.

This record supersedes the UDP half of that row. Unix sockets stay out, and no consumer asks for
them.

## What QUIC needs, which is more than "UDP"

A datagram arm on `Operation.Kind` is the easy part. Four things carry the performance:

1. **The peer address on every received datagram.** The kernel writes it into `msg_name`, so this
   needs `recvmsg` and no control message.
2. **The local address**, so a server on a wildcard address answers from the address the client
   wrote to. Clients on multi-homed paths break without it.
3. **The ECN codepoint**, both directions. QUIC's congestion control reads it; without it the
   stack runs a weaker controller than the specification assumes.
4. **Segmentation**, so one syscall carries many datagrams. Without it a QUIC stack does one
   syscall per packet and loses to TCP, which would be an odd result for this project to ship.

Items 2, 3 and 4 arrive and leave as **control messages**. That is the whole difficulty: a control
message is a kernel type, `Event` is 16 bytes with no room for one, and rotor's surface names no
kernel type.

## The decision

### Two operations, and no change to the twelve that exist

```zig
pub const Code = enum(u8) {
    accept, connect, receive, send, shutdown, close,
    read, write, fdatasync, timer, post, nop,
    receive_from, send_to,
};

/// Result: the bytes of one datagram, and 0 for a datagram that carries none. A datagram socket
/// does not close, so 0 is not an end of stream as it is for `receive`. One event per datagram,
/// each naming its own buffer of the group, until it is cancelled or fails.
///
/// It takes a group and is multishot, always: see "Two layouts, and only one of them is rotor's".
pub const ReceiveFrom = struct { socket: Descriptor, target: Target, multishot: bool = false };

/// Result: the bytes sent, which is every byte of `buffer` or none: a datagram send is not short.
/// `to` says where the datagram goes, what address to send it from, what codepoint to mark it
/// with, and whether to cut it into segments. It belongs to the loop until the final event
/// (decision 5, rule 3), as `Connect.address` does.
pub const SendTo = struct { socket: Descriptor, buffer: ConstBuffer, to: *const Outbound };
```

Adding two arms to the closed union is a compile error in every backend switch that does not
handle them, which is the union working as designed.

### What a received datagram carries

`src/core/datagram.zig` is new, and names no kernel type:

```zig
/// The two congestion bits of the IP header (RFC 3168). The values are the codepoints the bits
/// hold, so nothing turns one into the other.
pub const Ecn = enum(u8) { not_ect = 0, ect1 = 1, ect0 = 2, ce = 3 };

/// What one received datagram carries beside its bytes. Returned **by value**: a caller that
/// keeps the peer address does not keep the buffer, so a reply copies 24 bytes instead of
/// pinning a 64 KiB receive buffer for the life of the answer.
pub const Received = extern struct {
    /// Where the datagram came from.
    peer: Address,
    /// The address of this host it was sent to, when `flags.local`. `port` is 0: the kernel
    /// reports the address, and the port is the socket's.
    local: Address,
    /// The bytes of each segment when the kernel coalesced several datagrams into one, or 0 when
    /// it did not. Every segment but the last holds exactly this many bytes.
    segment_bytes: u16,
    ecn: Ecn,
    flags: Flags,
    reserved: [reserved_bytes]u8 = @splat(0),

    pub const Flags = packed struct(u8) {
        local: bool = false,
        ecn: bool = false,
        /// The datagram was longer than the buffer and the rest is gone.
        truncated: bool = false,
        reserved: u5 = 0,
    };
};
```

`Outbound` is the same shape for a send, with `peer` read rather than written.

### Where the kernel's bytes live: in front of the datagram, not in `Event`

A received datagram's buffer holds the kernel's own head, then the address, then the control
messages, then the datagram's bytes. That is the layout io_uring's multishot `recvmsg` already
writes, so on Linux rotor asks for the shape the kernel produces rather than copying out of it.
The kqueue backend writes the same head itself from its `msghdr`.

**Measured, and not as this record first guessed.** `tools/uring_probe_datagram.zig` ran it on
`orbstack`, Linux 7.0.14, on 2026-09-20:

```text
recvmsg_out: namelen 16, controllen 56, payloadlen 20, flags 0x0
prefix asked 112 (head 16 + name 32 + control 64); prefix written 88
cqe.res 132; payload sent 20; cqe.res - prefix 20
```

The kernel lays the payload out after the space the submission **asked for**, and writes the
bytes it **used** into the head. The two differ whenever the address or the control block is
shorter than its reserve: a `sockaddr.in` reports `namelen` 16 against a reserve of 32. An offset
computed from the written lengths lands at 88, which is 24 bytes short of the payload and inside
the control block. The first version of this record would have computed exactly that.

So the payload sits at a **constant offset**, fixed per buffer group at registration:

```text
prefix = @sizeOf(io_uring_recvmsg_out) + name_reserve + control_reserve
```

Two bytes of control per datagram were measured as 56 for IPv4 with `IP_PKTINFO` and
`IP_RECVTOS`, which is `CMSG_SPACE(12) + CMSG_SPACE(1)` = 32 + 24 on a 64-bit kernel.

### Two layouts, and only one of them is rotor's

**Measured on 2026-09-20, after the conformance suite refused to pass.** A *single-shot* `recvmsg`
with a provided buffer writes the datagram at the **front** of the buffer and answers the address
through the submission's own `msghdr`. A *multishot* one writes the head, the address and the
control block in front of the datagram. The probe shows it plainly: the head a single-shot receive
leaves is the datagram's own text read as integers.

```text
single-shot: recvmsg_out namelen 1869901682, controllen 1633951858, flags 0x70206d61
             cqe.res 20; payload sent 20
multishot:   recvmsg_out namelen 16, controllen 56, payloadlen 20
             cqe.res 132; cqe.res - prefix 20
```

So `receive_from` **takes a group and is multishot**, and `assert_valid` halts on anything else.
One accessor cannot read two layouts, and a surface whose buffer sometimes carries a prefix is
worse than one whose buffer always does. A QUIC stack wants multishot regardless. The kqueue
backend writes the multishot layout whatever shape it is given, so the two agree.

This was found by the conformance suite failing on io_uring after passing on kqueue, which is
what decision 10's one-suite rule is for.

One accessor turns the buffer into rotor's types, and it is the only supported reader:

```zig
pub const Delivery = struct { from: Received, bytes: []u8 };

/// The datagram an event names. `buffer` is the caller's buffer, or the provided buffer the
/// event named, which `provided_buffer` returns.
pub fn datagram(loop: *const Loop, buffer: []u8, event: Event) Delivery;
```

The bytes before the datagram are a reserve whose size is chosen at registration, by a new
`provide_datagram_buffers` and not by a change to `provide_buffers`. A fourth control message
later therefore costs no existing caller a layout change, and no TCP caller gains a precondition.

### What `Event.result` counts

**The datagram's own bytes**, as a TCP receive counts the bytes it received. `try event.outcome()`
means the same thing for every transfer in the surface.

The probe settled what that costs: `cqe.res` less the prefix **is** the payload length, so the
reap subtracts one constant the group already fixed. No dependent load into the buffer, no read
of the head on the hot path. It is one subtract in `uring_reap.complete` and one in kqueue's
`serve`. That function is four statements today and is the path decision 8's experiment measures,
so milestone 3 must know it moved. The alternative — reporting the bytes the datagram occupies, leaving the reap path
untouched — was rejected by Camilo: it would hand a caller who writes
`parse(buffer[0..try event.outcome()])` rotor's head as packet bytes, and rotor cannot assert its
way out of a mistake in the caller's code.

## What it costs in memory: nothing in `Slot`, nothing in `Event`

- **`Event` stays 16 bytes.** No field, no flag bit. Its `buffer`, `more` and `buffer_id` bits
  keep their io_uring positions and their comptime assert.
- **`Slot` stays 64 bytes, one cache line, with both reserved bytes still reserved.** A
  `receive_from` stores what a `receive` stores. A `send_to` stores the `Outbound` pointer where a
  send stores its buffer pointer.
- **No pool, no `Options.datagrams`, no new limit on operations in flight.** The kernel copies
  `msg_name` when the submission is prepared, which is the fact `Extra.address` already rests on
  (recalled, and on the list to probe). The outbound control bytes, which the kernel reads later,
  live in a declared reserve inside the caller's own `Outbound` — decision 5, rule 3 already
  governs that memory, by the precedent `Connect.address` set.

So the change adds no allocation, no field to a hot structure, and no comptime assert to relax.

## macOS

macOS carries everything a QUIC stack needs to work, read from the SDK on 2026-09-20:

| need | option | note |
|---|---|---|
| local address in and out | `IP_PKTINFO` 26 | the header says "set src on sent dgram"; `struct in_pktinfo` is declared |
| ECN in | `IP_RECVTOS` 27, `IPV6_RECVTCLASS` 35 | |
| ECN out | `IP_TOS` 3, `IPV6_TCLASS` 36 | |
| do not fragment | `IP_DONTFRAG` 28, `IPV6_DONTFRAG` 62 | |

The IPv6 names sit behind `__APPLE_USE_RFC_3542`, which Zig does not define. That gates the C
header and not the kernel, and rotor passes the level and name as integers already.
`tools/macos_probe.zig` — the first macOS probe this tree has ever had — confirmed it on
2026-09-20, and found two things reading the header could not:

- **46 is a control message's type, not a socket option.** `IPV6_PKTINFO` is what the report
  arrives as; `IPV6_RECVPKTINFO`, 61, is what turns the report on. The backend set 46 with
  `setsockopt`, got EINVAL, ignored it, and reported no packet info on IPv6 at all. No test could
  have caught it: the suite's scenarios are IPv4, and the failure was silent by construction.
- **The type-of-service byte survives macOS loopback.** A datagram sent with TOS 0x2A arrives with
  TOS 0x2A, so its codepoint does too, and an IPv6 datagram keeps its traffic class. Measured on
  macOS 26.6.2 on 2026-09-23.

**Corrected on 2026-09-23.** The second finding used to read the other way: that the byte does not
survive macOS loopback, so a QUIC stack on macOS runs without ECN. That came from rotor's own
code. The probe and the backend both declared `IP_TOS` as 1, which is Linux's number and macOS's
`IP_OPTIONS`; the header this record cites, `netinet/in.h:407`, says 3. So the probe never set the
type of service, and every IPv4 datagram kqueue marked carried an `IP_OPTIONS` control message
instead. The probe also compared the codepoint it read with the whole byte it sent, so it could
not have passed. `src/conformance/conformance_families.zig` found it: its IPv4 datagram scenario
sends ECT(0) and requires ECT(0) back, on every backend, and failed on kqueue until the number was
3. The suite now asserts the codepoint on every host, for both families.

**What macOS does not have is segmentation.** `netinet/udp.h` defines exactly one option,
`UDP_NOCKSUM`. There is no GSO and no GRO. So:

- **`segment_bytes` above 0 is refused on kqueue**, with `unsupported`. Camilo ruled on this.
- The suite's scenario for it has two arms that both assert — segmentation on Linux, the refusal
  on macOS — rather than one that compiles away on one side. Decision 10 runs one suite on both
  backends so the two cannot drift unnoticed, and a scenario that vanishes is how they would.
- `sendmsg_x` and `recvmsg_x` exist as syscalls 480 and 481 and send many datagrams in one call,
  which is `sendmmsg` and not GSO. They are declared in no public header and Zig does not expose
  them, so using them means hand-declaring a private kernel structure. rotor does not, and this
  record names the door in case a later one wants it.

**Amended on 2026-09-22.** This paragraph used to read that macOS is a development platform and
that no macOS datagram throughput number is published as a claim. Decision 2 now says macOS is a
production platform, so a macOS datagram number is a claim like any other. What stands is the
capability difference above: a QUIC stack on macOS sends one datagram per call and marks no
codepoint, and a row measured there is measuring that.

One correction worth recording, because it changes where macOS datagram work should go: the
missing GSO is not the kqueue backend's largest datagram cost. `kqueue_reap.zig` yields at most
one event per readiness and `serve` attempts one transfer, so a multishot datagram receive drains
one datagram per socket per tick, while `kevent`'s `data` field carries the waiting byte count and
is only ever written as 0. That is rotor's own code and a later record may fix it.

**Fixed on 2026-09-23.** The reap now serves a readiness until the amount in `data` is used
(decision 12, point 3). `bench/datagram/rotor_datagram.zig` reports the ticks a run took, which
shows how many datagrams one readiness served. epoll's readiness carries no amount, and decision 20
records the measurement that kept its reap at one operation per direction. Since that record's
amendment of 2026-11-06, a datagram receive the reap before also served takes a batch of up to 8
with one `recvmmsg`.

## Alternatives it beat

**Keep the metadata in `Event`.** It does not fit. `Event` is 16 bytes so a reap of 32 reads 512
contiguous bytes, and an `Address` alone is 24.

**A pool of control blocks inside the loop, indexed from the slot.** It needs a new limit, a new
`Options` field, a new error when the pool empties, and 16 bits of a full `Slot`. It exists only
because the send's control bytes must outlive the submission — and the caller's own `Outbound`
already outlives it under a rule decision 5 wrote for `Connect.address`.

**Put the whole thing at a fixed offset in the buffer, one global constant.** The offset then has
to be right for every group. A per-group reserve chosen at registration costs one argument and
survives a fourth control message.

**Do not add UDP at all; let the QUIC stack drive its own socket and use rotor for timers.** It
gives up the thing rotor is for. A QUIC stack with its own socket runs its own event loop beside
rotor's, which is two loops on one thread, and decision 4 says a loop belongs to one thread and
starts nothing.

**A `datagram` flag on the existing `receive` and `send`.** One kind would then mean two things,
and every backend switch would branch on a bool it cannot see in the tag. The union is closed so
that a kind means something.

## What must be measured before it is built

1. **Done, 2026-09-20.** `tools/uring_probe_datagram.zig` answered the payload offset, what
   `cqe.res` counts, that the single-shot and multishot layouts differ, and that `UDP_SEGMENT`,
   `UDP_GRO`, `IP_PKTINFO` and `IP_RECVTOS` are all present on `orbstack`. It corrected this
   record twice; the layout above is measured, not recalled.
2. **Open.** Whether the outbound control buffer must outlive `io_uring_enter`. Until it answers,
   the send path keeps that memory alive to the final event, which is what decision 5's rule 3
   already promises for every buffer an operation names, so a "no" costs nothing and a "yes" is
   already handled.
3. **Open.** A first macOS probe: that the RFC 3542 options are honoured when named by integer.
   rotor has no macOS probe today.
4. **Open.** Two rows of `docs/costs.md`: `recvmsg` with three control messages against `recv`,
   per datagram; `sendmsg` with one against `send`. Milestone 3 fills them.

## What is built, and what is not

Built and passing on both kernels as of 2026-09-20: the two operations, the core types, both
backends, `provide_datagram_buffers`, `open_datagram`, the accessor, six conformance scenarios and
five halt scenarios.

Not built, and each one is a separate piece of work:

- The macOS probe of point 3 above. The RFC 3542 options are set by their numbers and the
  conformance suite passes, which is evidence and not the probe this record asked for.
- `IORING_RECVSEND_BUNDLE` and incremental buffer consumption, both above the 6.1 floor this was
  written against. Decision 2's floor is 6.17 since 2026-09-27, which has both.
- A datagram workload in `bench/` for milestone 4. No speed claim is made for any of this.

## How it is checked

Every check is on the real kernel, on both backends: rotor has no simulator (decision 10).

1. `conformance_udp.zig`: a datagram crosses and its peer address is right; a wildcard socket
   answers from the address it was written to; a datagram larger than the buffer reports
   `truncated`; a multishot receive names a buffer per datagram and ends with one final event.
   This item used to list an ECN codepoint surviving both directions, and no scenario checked one
   until `conformance_families.zig` on 2026-09-23. It found kqueue marking IPv4 datagrams with the
   wrong option (section "macOS").
2. The segmentation scenario, two arms, both asserting: Linux segments, macOS refuses.
3. The coalescing scenario tolerates GRO rather than requiring it: the segments must reassemble
   to what was sent, whether the kernel handed over one datagram or ten.
4. Fabricated control blocks for the paths a kernel will not produce on demand, one table per
   backend against one table of expectations.
5. Halt scenarios: a buffer no larger than the reserve, a segment count over the cap, a `send_to`
   whose families disagree, a multishot `receive_from` with no group, and a zero-length send.
6. `conformance_families.zig`: over IPv4 and over IPv6, a datagram carries its peer, the local
   address it was sent to and its ECN codepoint, and the reply goes back. And a socket bound to
   `::` serving an IPv4 client carries the codepoint both ways. Linux needs IPv4's options for
   that client, which colibri found on 2026-09-24: Linux sends to an IPv4-mapped peer through its
   IPv4 path, which reads `IP_TOS` and ignores `IPV6_TCLASS`, and reports an IPv4 datagram's
   codepoint only when `IP_RECVTOS` is set, even on an IPv6 socket. So `linux_shared_datagram.zig`
   marks a mapped peer with `IP_TOS`, and sets `IP_RECVTOS` on every IPv6 socket. macOS carries
   both directions with the IPv6 options, and kqueue needed no change.
7. Mutations, reported `CAUGHT` or `NOT CAUGHT`: the head length left out of `Event.result`, the
   peer address read from the wrong offset, `truncated` left off, the ECN codepoint reported as
   the raw TOS byte, `segment_bytes` accepted on kqueue.

## What Camilo has decided

1. `Event.result` for a `receive_from` counts the datagram's own bytes, and both reap paths pay
   the subtract.
2. kqueue refuses `segment_bytes`, because macOS has no equivalent.
3. One record decides both operations and both land together.

## Open questions

The implementation follows the proposed answer to each until Camilo rules.

1. Does a datagram group get a new `provide_datagram_buffers`, leaving `provide_buffers` and its
   callers untouched? **Proposed: yes.**
   **Answered on 2026-09-27: yes, as proposed.** No stream caller gained a precondition.
2. Is the control reserve chosen per group at registration, rather than by one global constant?
   **Proposed: yes.** **Answered on 2026-09-26: one shape per loop.** Camilo ruled it after the
   open questions were read against the code. The reserve is chosen at registration, as proposed,
   but a loop reads every datagram at the offset one shape gives, whichever group its buffer came
   from. So a second group with a different reserve would have moved where the first group's
   datagrams are read, and nothing refused it. Now the first `provide_datagram_buffers` fixes the
   shape (`core.datagram.Shape`), and a later call with a different one halts. The scenario is
   `tools/halt/datagram_shapes.zig`, run by each backend's halt scenarios. A reserve per group
   would make the prefix a lookup per completion; a record that needs one can ask for it.
3. Does `sync.open_datagram` set `IP_DONTFRAG` by default, so an oversized datagram returns
   `message_too_long` instead of being fragmented? **Proposed: yes; QUIC needs the DF bit for
   path MTU discovery, and `EMSGSIZE` maps to `unexpected` today either way.**
   **Answered on 2026-09-27: yes, as proposed.** The open ignores a refusal, so a test on each
   kernel reads the option back (`linux_shared_sync_socket.zig`, `kqueue_sync_socket_test.zig`), and
   on macOS sends a datagram larger than the loopback's MTU, which only the bit refuses. `EMSGSIZE`
   maps to `message_too_long` since this record added that code.
4. Does `send_to` refuse a zero-length datagram, as `assert_transfer` refuses every zero-length
   transfer today? **Proposed: yes, and the record notes QUIC never sends one.**
   **Answered on 2026-09-27: yes, as proposed.** `tools/halt/core_scenarios.zig` holds it: a
   `send_to` of no bytes halts.
5. Is it accepted that a datagram spends a whole provided buffer, so a burst of small datagrams
   can empty a group sized for coalescing and end a multishot receive with `buffers_exhausted`?
   **Proposed: yes, until a record raises the floor for incremental buffer consumption, which is
   recalled as above Linux 6.1.**
   **Answered on 2026-09-27: yes, as proposed.** A caller sizes the group for its datagrams and
   submits the receive again on `buffers_exhausted`.
   The floor is 6.17 since 2026-09-27, which has incremental consumption; using it is a change of
   its own.
6. `Event.Code` gains `message_too_long` and `unsupported`, appended so no published value moves.
   **Proposed: yes.**
   **Answered on 2026-09-27: yes, as proposed.** Appending kept every published value's meaning.
7. Does the kqueue drain loop named above belong to this record or a later one? **Proposed: a
   later one, because it changes the TCP path too and has no measurement behind it yet.**
   **Closed on 2026-09-27.** The drain loop was done later, as proposed, and decision 12 records it.
8. Two files must be split before this is written: `uring_sync.zig` is at 498 lines of 500 and
   `kqueue_sync_socket.zig` would cross it. Are those splits their own commits? **Proposed: yes,
   landed first and separately.**
   **Closed on 2026-09-27.** The splits were done in the proposed order.
9. Is it accepted that no cell of `docs/costs.md` is filled until this lands, because the paths it
   touches are the paths that table measures? **Proposed: yes, which is the order Camilo
   already gave: finish the implementation, then benchmark.**
   **Closed on 2026-09-27.** It was done in the proposed order.

## Amendment, 2026-10-26: GRO is turned on by an option

Until this date the Linux backends read a UDP_GRO control message. No code set the UDP_GRO socket
option, so no socket received a coalesced datagram. `segment_bytes` on a receive was always 0.
colibri's h3 server found the gap. Camilo approved the fix on 2026-10-26.

1. `DatagramOptions.coalesce` sets UDP_GRO at open on both Linux backends. It is false by default,
   so a socket that names no option stays as it was. A coalesced datagram needs a buffer of up to
   64 KiB.
2. On macOS the option does nothing. macOS has no GRO (section "macOS").
3. A coalesced datagram larger than its buffer reports `truncated`, and the buffer holds its first
   bytes. The kernel discards the remaining bytes. That last point is recalled from the kernel's
   UDP receive, and no scenario measures it.
4. One segmented send carries at most 65,507 bytes over IPv4, in at most `segments_max` segments.
   One byte more ends with `message_too_long`.
5. On io_uring a multishot receive can end with a success. The kernel ended one after 32
   datagrams, and the 32nd datagram was the final event. The remaining datagrams stayed in the
   socket. epoll took all 64 segments in one receive. A caller submits the receive again after a
   final event that carries bytes.
6. `conformance_udp_coalesce.zig` holds the scenarios. On Linux a small segmented send on loopback
   reaches a coalescing socket as one datagram, so the scenarios require coalescence there. On
   loopback the largest send reached a coalescing socket as separate datagrams. So its scenario
   uses a socket that does not coalesce, and counts the bytes and the datagrams.

## Amendment, 2026-11-05: the loop splits a coalesced datagram

Until this date a coalesced datagram reached the caller as one event, with its datagrams' size in
`Received.segment_bytes`, and the caller cut it up. Camilo ruled on 2026-11-05 that rotor does that
itself, so a caller never sees the coalescing and can still turn it off.

1. **One event per datagram.** The reap reads the segment size from the control block in front of
   a received datagram, and hands each datagram over as an event of its own. Every such event names
   the same buffer, with its datagram's index in `Event.flags.segment`, six bits taken from the
   reserved ones, and its datagram's length as its result. `Loop.datagram` returns that datagram's
   bytes and a `segment_bytes` of 0. The last datagram's event is the operation's final one when the
   coalesced datagram's was. `core/datagram_split.zig` holds the splitting.
2. **The group counts the events that name a buffer.** A group gains one byte per buffer between
   its bookkeeping and its buffers (`buffer_group.holder_bytes`), so `group_bytes` grows by about a
   byte per buffer. Each event's `give_back_buffer` counts one, and the buffer goes back to its group
   at the last.
3. **Events that do not fit a tick wait for the next.** The loop holds what is left of one split,
   32 bytes, and the next tick hands it over before any new completion. On io_uring the reap stops
   consuming completions while a split waits. On epoll the readiness it leaves unserved is level
   triggered, so the kernel reports it again.
4. **Coalescing is on by default.** `DatagramOptions.coalesce` is true. The alternative was to keep
   it off and split only when a caller turned it on.
5. **A small group turns coalescing off.** A coalesced datagram can hold 65,535 bytes
   (`constants.coalesced_bytes_max`, recalled from the kernel's source). A receive from a group
   whose buffers hold less makes one `setsockopt` call that turns UDP_GRO off for its socket, so the
   kernel never cuts a datagram short. The alternatives were to halt such a receive as a caller's
   mistake, and to keep coalescing off by default. A registered descriptor is an index and not a
   socket, so on io_uring its socket keeps the option it was opened with. Datagrams that arrived
   between the socket's open and its first receive may already be coalesced; the window is
   recalled and no scenario measures it.
6. **macOS has no GRO**, so nothing is ever split there. Its groups carry the counts too, so a
   caller sizes one block for every backend.

What it costs and gains, measured on GitHub's Linux runners on io_uring on 2026-11-05
(`bench/results/datagram-coalesce-github-2026-11-05.md`). Where GRO cannot help, one datagram at a
time into small buffers, the reap's second walk of each control block cost 0.5 to 1.6 percent with
64 round trips in flight, at the edge of what those runners show. Where bursts arrive, coalescing
received bursts of 4 datagrams 1.8 times as fast and bursts of 16 3.3 to 3.9 times.

epoll was measured the same way at v0.9.0 (`bench/results/datagram-coalesce-epoll-github-2026-11-05.md`).
Coalescing received bursts of 4 5.3 to 5.5 times as fast there, and bursts of 16 32 to 34 times.
Most of that is decision 20's rule that one readiness serves one operation per direction. With
coalescing off, each tick takes one datagram, the socket buffer fills, and the kernel drops the
rest. One coalesced receive takes the whole burst, and epoll then reached 28 to 34 percent of
io_uring's rate.

The scenarios are in `conformance_udp_coalesce.zig`: a coalesced send of three datagrams arrives
as three events from one buffer, four datagrams arrive one a tick through an events array of one,
and a group of 512-byte buffers receives three datagrams whole where the kernel had cut the
coalesced one to 320 bytes.

Mutations, 13, each CAUGHT. Against the unit tests on macOS: a held buffer that goes back at its
first give-back, a give-back that ignores the counts on each of the three backends, every event of a
split that keeps the whole one's `more`, and a segment read at offset 0. Against the Linux gate: no
split in either Linux reap, a reap that drops the events a split carries to the next tick on either
backend, a small group that keeps coalescing on either backend, and coalescing off by default.

## Amendment, 2026-11-06: a group can be taken back

colibri asked for this in rotor issue 13, and Camilo ruled for it on 2026-11-06. colibri's client
and server will share a loop that the program owns with other libraries. Before this amendment, a
second `provide_datagram_buffers` on one id halted. So a library that stopped and started again
needed a new group id for each start, and a loop holds only `buffer_groups_max` (16) groups.

`release_buffers(group_id)` takes a group back. The rules:

1. **No operation in flight may name the group.** The call halts if a slot that is not free names
   it. A slot names its group until its final event is handed over. A multishot receive from the
   group must reach its final event first, through `cancel` and a tick.
2. **The group's memory is the caller's again**, and the id may be provided again, from any memory.
3. **A buffer the caller holds at the release is plain memory.** Its `give_back_buffer` halts.
4. **The datagram shape stays fixed.** It belongs to the loop and not to a group.
5. **The call is for groups of either kind**, from `provide_buffers` or from
   `provide_datagram_buffers`, so its name does not say "datagram".

The check of rule 1 walks the slot table, which is decision 8's class D. A caller makes the call
once for each group, and never for each operation. On io_uring the call also makes one
`io_uring_register` with `IORING_UNREGISTER_PBUF_RING`. The kernel answers EINVAL for a group it
does not hold, so an assertion on its answer is the check that the group was provided. kqueue and
epoll check that themselves.

The scenario is `conformance_buffer_release.zig`. It receives a datagram into a group, releases the
group and fills its memory, provides the same id from other memory, and receives a datagram there.
The halt scenarios are in `tools/halt/buffer_release.zig`: a release while a receive names the group,
and a release of a group that was never provided.

## Amendment, 2026-11-07: a split takes the kernel's places

By Camilo's ruling of 2026-11-07 on W3, the fair tick order, a tick keeps `K` places for the
kernel's answer (decision 11, point 4, amended). The events of a pending split are the first of
those places. A split of `S` events, at most `coalesced_segments_max`, delays the completions
behind it by at most `ceil(S / K)` ticks. W3 does not cap the split's serve at `K`, because the
split already gets only the kernel's places.

That bound needs `K` above 0 while a split is pending. io_uring keeps `K` in every tick, and kqueue
does not split. epoll kept `K` only while an operation waited for readiness, and a single-shot
receive that began a split waits no more. A tick with a long finished list then gave the split no
place. So epoll's tick counts a pending split as the kernel's answer, as the reap serves it first.
A review of W3 found the gap on 2026-11-07, and a test of `epoll_tick.zig` holds it.

## Amendment, 2026-11-07: a pending split does not block a tick

Camilo asked on 2026-11-07 whether a tick can block while a split is pending, and ruled to fix it.
Until this date it could, on io_uring and on epoll, and the gap was there before W3 too.

The path was this. A tick hands over a split's events only in the reap, after its one kernel call.
A tick whose first drain wrote no event decided to block. On io_uring the enter then waited for a
completion, and on epoll the call waited for readiness. The split's datagrams were already in user
space. So nothing in the kernel ended the wait, and the tick took its whole `wait_ns`. A loop that
ticks with a long wait and no other traffic held the rest of the split for that time.

1. **A pending split makes the tick poll.** Each Linux backend's `wait_for` returns null while
   `loop.split.pending()` is true. The kernel call then does not wait, and the reap hands over the
   split as before.
2. **The check runs only when the first drain wrote no event.** A tick that produced events does
   not block and does not read the split here, so the fast path does not change.
3. **kqueue does not split**, so it needs no check.

The scenario is "a tick does not block while datagrams of a coalesced one wait to be handed over",
in `conformance_udp_coalesce.zig`. It receives the first of four coalesced datagrams into an events
array of one. Then it ticks with a wait of one second and requires each of the three other events
in less than half of that wait. Before the fix, each such tick on both Linux backends waited 1,008
to 1,009 ms.

Mutations, 2, each CAUGHT against the Linux gate: no split check in `uring_tick.zig`'s `wait_for`,
and no split check in `epoll_tick.zig`'s `wait_for`.

## Amendment, 2026-11-25: a datagram socket may share its port

Camilo ruled on 2026-11-25 that a datagram socket may share its port with others, as a listener
may with `ListenOptions.reuse_port`. colibri asked for it
([colibri#155](https://github.com/c4milo/colibri/issues/155)). Its server binds a TCP listener and
an h3 UDP socket on one port. A second server on the port then failed at the UDP bind, and so did
a server that started while the socket of the last run still existed.

1. `DatagramOptions.reuse_port` sets SO_REUSEPORT before the bind, on both Linux backends and on
   kqueue. It is false by default, so a socket that names no option stays as it was.
2. Each socket of the group must ask. A socket that does not ask cannot join a group, and a socket
   that asks cannot join a socket that did not.
3. Linux hands each datagram to one socket of the group by a hash of its addresses and ports. So
   a peer whose address or port changes can reach another socket of the group. A caller that
   keeps state for each peer, as a QUIC server does for each connection, must accept that, or
   steer datagrams itself. rotor does not steer them.

The scenario is "datagram sockets share a port only when each asks for reuse_port", in
`linux_shared_sync_socket_test.zig` and `kqueue_sync_socket_test.zig`. Mutations, 2, each CAUGHT
against `zig build test-linux-shared`: the option never set, and the option set whatever the
caller asks. The kqueue copy runs on macOS alone, and this change was not run there.

Released in v0.12.0 on 2026-12-02.

## Amendment, 2026-12-26: one send of up to 128 datagrams is split

A split held 64 datagrams at most, the number that GRO joins. That number is no bound on what a
socket with UDP_GRO receives. A program on the same machine can cut one send into more datagrams
with UDP_SEGMENT, and over loopback Linux hands the send over whole. Linux 6.18 takes 128 datagrams
in one send and refuses 129. A send of 65 stopped the receiving program at the assertion of
`buffer_group.hold`, so any local program could stop one that receives datagrams.

1. **`coalesced_segments_max` is 128**, and `Event.flags.segment` has seven bits.
2. **A larger count is input and not an error of rotor's.** The first 128 datagrams go over, and the
   rest are lost, as UDP may lose any datagram. No kernel is known to deliver one.
3. **epoll's batch keeps its rule** of `coalesced_segments_max` events for each datagram. So a batch
   of 8 now needs an array of 1,024 events, and an array of 256 events takes a batch of 2. The
   alternative was to keep the limit and drop the rest of each larger send, which loses the same
   datagrams of an honest local sender each time.

The scenario is in `conformance_udp_coalesce.zig`: sends of 65 and of 128 datagrams arrive as one
event each, on io_uring and on epoll.
