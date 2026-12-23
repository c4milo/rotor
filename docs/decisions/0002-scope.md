# 2. Scope of version one

Status: accepted for implementation on 2026-09-19. Camilo gave the instruction to implement and
did not rule on the open questions below, so the implementation follows the proposed answer to
each until a ruling changes it.

Amended on 2026-11-11 by decision 33, step 3. The rows "tasks", "cross-core calls", "scheduling
groups" and "shared loop" stay in version one. Each is now a part of the reactor, the module
`reactor` under `src/reactor/`. A program gets them from `rotor.Reactor(rotor.Loop)`, and a plain
`rotor.Loop` has none of them. The records with callbacks and the pollers of decision 26 are the
reactor's too. The row "stalls" stays the core's, on a plain loop and on a reactor.

Amended on 2026-12-02 by decision 36, which Camilo accepted that day. The row "AF_XDP" joins the
table: UDP over IPv4 and IPv6 on Linux, through an AF_XDP socket, beside the kernel's UDP socket of
decision 15.

Amended on 2026-12-23 by decision 37. The row "Unix sockets" joins the table: stream sockets by
path, on every backend.

## Context

The proposal: Linux io_uring and macOS kqueue, TCP sockets, regular files with O_DIRECT, timers,
and cancellation. No TLS, no DNS, no Windows, no process spawning.

## Decision

Accept the proposal, with four additions, two exclusions it did not name, and one correction.

### In version one

| area | operations |
|---|---|
| TCP | listen, accept (single and multishot), connect, receive (single and multishot with provided buffers), send, shutdown, close |
| Unix sockets | since 2026-12-23, stream sockets by path: listen and connect. Accept, receive, send, shutdown and close are the TCP row's (`0037-unix-stream-sockets.md`) |
| regular files | positional read, positional write, `fdatasync`, `fsync`, close; synchronous open, size, preallocate and directory sync |
| timers | arm, cancel |
| cancellation | cancel one operation by handle; cancel every operation of one descriptor (`0005-cancellation.md`) |
| cross-core | post one message into another loop (`0004-threading.md`), in the same process or, since 2026-09-25, in another process of the same group (`0021-loops-in-several-processes.md`) |
| registration | buffers and descriptors, once, before use (`0003-speed-sources.md`) |
| tasks | since 2026-11-06, a library's task, which the loop runs once in the `end` of a tick, a FIFO with a budget in tasks (`0027-a-task-queue.md`) |
| cross-core calls | since 2026-11-07, a call from one loop to another loop of the process, whose handler answers once, at most `calls_per_pair_max` out for each pair, in a named group the caller chooses. A call between processes stays out (`0032-a-cross-core-call-helper.md`) |
| scheduling groups | since 2026-11-07, task queues with shares on one loop, served by deficit round robin in the cost units each task states, and named groups that are the same on every loop. A time quota and preemption stay out (`0030-scheduling-groups.md`) |
| shared loop | since 2026-11-06, `SharedLoop`, the view of a loop that the program hands each library. The calls that only the program makes fail to compile on it (`0028-correct-use-and-stalls.md`) |
| stalls | since 2026-11-06, an exact count of the loop's turns at or above a threshold, and a heartbeat that a thread of the program reads to name the callback that holds the loop (`0028-correct-use-and-stalls.md`) |
| AF_XDP | since 2026-12-02, on Linux: a wait until a descriptor is readable, a send of no bytes that starts the kernel on an AF_XDP socket's TX ring, and the module `xdp`, which a program names as `rotor.xdp` (`0036-af-xdp-for-datagrams.md`) |

The four additions:

1. **`fdatasync`.** The proposal lists files with O_DIRECT and no way to make a write durable.
   stompy is the first consumer and its journal calls `fdatasync` after every batch of writes.

   **Amended on 2026-09-26, by Camilo's ruling of that day: `fsync` too.** `fdatasync` makes the
   data durable and may leave metadata such as the file's times behind; `fsync` makes all of it
   durable. `std.Io`'s `fileSync` is `fsync`, and a caller that needs a file's times or
   permissions to survive a crash has had no way to ask for it. io_uring makes it the same opcode
   as `fdatasync` without the data-only flag, epoll calls `fsync(2)`, and kqueue makes both
   `F_FULLFSYNC`, which already wrote all of it (decision 12, point 5).
2. **The synchronous file calls stompy's layer has**: open with O_DIRECT, file size,
   `fallocate`, directory `fsync`. They run at startup and are not hot. They are in scope
   because a backend that the simulator replaces must own every call that touches the disk.
3. **Cross-core post.** The threading model is the main claim, and its unit of cost is one
   cross-core message (C17, C18). A version one without it cannot test the claim.

   **Amended on 2026-09-25 by `0021-loops-in-several-processes.md`: a post may cross a process.**
   Camilo asked for loops in several processes that post to each other through shared memory,
   and ruled that they are in version one. The group's processes share the mailbox rings and
   inherit each loop's wake from the process that created the registry; no descriptor moves between
   them after they start.
4. **Registration.** Registered buffers and descriptors are where part of the speed is meant to
   come from, so they are in the first API and not added to it later.

### Not in version one

TLS, DNS, Windows and process spawning, as proposed, and also:

- **UDP and Unix sockets.** No consumer needs them yet. colibri's QUIC will want UDP, but
  colibri owns no I/O, so the need arrives with whoever embeds colibri.

  **Amended on 2026-09-20 by `0015-datagrams.md`: UDP is in version one.** Camilo asked for
  datagrams and named colibri's and chapulin's QUIC transport as the consumers, so the need arrived.
  `receive_from`, `send_to`, a datagram buffer group, multishot receive, GSO, GRO and ECN are built
  and covered by six conformance scenarios. **Unix sockets are still excluded**, and nothing has
  asked for them.

  **Amended on 2026-12-23 by `0037-unix-stream-sockets.md`: Unix stream sockets are in version
  one.** Camilo asked for them, and a PostgreSQL client is the first consumer. Unix datagram
  sockets stay out.
- **The std.Io adapter** (`0001-interface.md`). The core's numbers come first.

  **Noted on 2026-11-11 by `0034-a-package-for-std-io-futures.md`: the adapter stays out of
  rotor.** Decision 22 built it, and Camilo removed it on 2026-11-05. Decision 34 puts a `std.Io` on
  fibers in a package of its own, outside rotor. Decision 1's amendment of that day says that rotor
  holds no `std.Io` table. rotor still holds no `std.Io`, so this row stays.
- **An epoll backend.** A Linux host that refuses `io_uring_setup` gets `error.Unsupported`
  from init. That has a real cost: Docker's default seccomp profile refuses io_uring, which is
  why stompy's Linux tests run with `seccomp=unconfined`. The alternative is a third backend to
  write, simulate and benchmark, for hosts where rotor's speed sources do not exist anyway.

  **Reversed on 2026-09-22 by `0020-an-epoll-backend.md`: epoll is in version one.** The cost this
  row named arrived, at cocuyo, whose tests run in a container. Two parts of the estimate above were
  wrong: there is nothing to simulate since decision 10, and epoll is kqueue's shape rather than a
  third design. What the row got right stands: epoll has none of decision 3's speed sources, and no
  speed claim is made for that backend.
- **A stall hook, and a watch thread that rotor starts** (`0028-correct-use-and-stalls.md`, added
  on 2026-11-06). A hook would run the program's code on the loop's thread because of a clock
  value, which breaks non-negotiable 2, and a stalled loop cannot call it. A thread of rotor's own
  breaks non-negotiable 4. The program reads the count, and starts its own watch thread.
- **Buffered file I/O.** The brief lists O_DIRECT, and stompy uses nothing else. A buffered
  operation that has to wait can also be handed to a kernel worker thread, depending on the
  kernel and the filesystem (recalled), and that is a hidden thread by another name.

### The correction: files on macOS

macOS has no O_DIRECT, and kqueue does not report readiness for regular files: a regular file
is always ready. `EVFILT_AIO` exists on FreeBSD and not on macOS. So the kqueue backend has
three choices for a file operation:

1. Run `pread` or `pwrite` inline at submit on the loop thread, with `F_NOCACHE` set at open,
   and deliver the completion at the next tick.
2. Hand it to a thread pool, as libuv does, and as libxev does for kqueue when the caller hands
   it one (`0003-speed-sources.md` cites both).
3. Refuse it.

The decision is choice 1. It blocks the loop for the duration of the read, which is C12, about
20,000 ns with the prior. That is about one loopback round trip (C14) at the median, and every
connection the loop owns waits that long, and far longer when the device stalls. That is
unacceptable on a server and acceptable on a development machine. Choice 2 breaks the rule that
the loop starts no thread. Choice 3 would stop stompy's journal from running on the machine it is
developed on.

Consequence: **macOS is a development platform.** The kqueue backend exists so that every
consumer builds, tests and debugs on a Mac with real sockets and real files. The harness runs
on macOS and records its numbers, and no file-workload number from macOS is published as a
claim. Socket and timer numbers from macOS are reported as what they are: kqueue on a laptop.

**Amended on 2026-09-20 by `0018-a-caller-supplied-thread-pool.md`.** The three choices above are
four. The fourth is a thread pool the **caller** supplies, which libxev takes and which this
record did not weigh: the loop still starts no thread, and the consumer decides. Choice 1 stays
available and stops being the default, because a measured 2.8 ms stall that nothing reports is
worse than a refusal.

**Amended on 2026-09-22 by Camilo: macOS is a production platform, which happens also to be the
development platform.** The paragraph above it is withdrawn. What that changes:

- **A macOS number is a claim.** It stops being "kqueue on a laptop" and starts being a result the
  project stands behind, for sockets, timers, datagrams and files alike. It still names its machine,
  as every number does.
- **The bar is parity or better.** Camilo set it the same day: on macOS rotor is at least as fast
  as libuv and libxev on every workload of milestone 4. A row where rotor is behind is a defect to
  explain and fix, not a platform to excuse. CLAUDE.md's milestone 4 carries it, and
  `bench/alternatives/README.md` is where each row is read.
- **The file choice is unchanged and is now a production property.** kqueue reports readiness and
  never completes a file operation, so a `read` blocks the loop thread unless the consumer supplies
  threads (decision 18). The default policy refuses, so no stall is silent; a consumer that wants
  parallel file I/O on a Mac supplies a pool, and the measured rows say that pool is level with
  libuv's own.
- **The `linux` column of `docs/costs.md` is unaffected.** It is the deployment target of a Linux
  consumer and is still empty for want of a named machine. macOS having production status does not
  fill it, and an `orbstack` number still cannot.

### Minimum kernel

Linux 6.17, by Camilo's ruling of 2026-09-27 on open question 1; until then, Linux 6.1. The io_uring features version one depends on, with the kernel each arrived in, as
recalled and to be verified by the init probe in milestone 2:

| feature | recalled kernel | used for |
|---|---|---|
| `IORING_FEAT_NODROP`, `IORING_FEAT_EXT_ARG` | 5.5, 5.11 | no lost completion; wait timeout as an argument (stompy requires both today) |
| `IORING_OP_MSG_RING` | 5.18 | waking a loop that sleeps (the post itself since 2026-09-25 goes through a mailbox ring, decision 4) |
| multishot accept | 5.19 | one submission, many accepts |
| provided buffer rings | 5.19 | multishot receive |
| multishot receive | 6.0 | one submission, many receives |
| `IORING_SETUP_SINGLE_ISSUER`, `IORING_SETUP_DEFER_TASKRUN` | 6.0, 6.1 | completions run only when the loop asks |

One interaction is uncertain from memory: posting with `MSG_RING` into a ring set up with
`DEFER_TASKRUN` may need a kernel later than 6.1. The milestone 2 probe posts between two such
rings, and the floor rises if the kernel refuses the post.

Init probes every one of these and returns `error.Unsupported` naming the first that is missing.
It never falls back to a slower path without saying so: a fallback makes the harness's number
depend on which path ran.

**Amended on 2026-09-27: the floor is Linux 6.17.** The first run of rotor on a 6.1 kernel, Debian
12's 6.1.187 under QEMU (`bench/results/linux-6.1-check-2026-09-27.md`), found every feature the
table names, and one difference no probe checks: an io_uring multishot receive ended with
`buffers_exhausted` once its group had no buffer left, though no data waited for one, where the
kernels rotor is tested on end it with 0 when the peer shuts. Camilo set the floor at 6.17, the
kernel GitHub's runners run, so CI tests the floor itself. rotor does not check the version: init
probes the features, as before. Three features above the old floor that this tree has a use for
are within the new one: `IORING_MSG_RING_FLAGS_PASS` (decision 11), and `IORING_RECVSEND_BUNDLE`
and incremental buffer consumption (decision 15). None is used yet.

## Alternatives it beat

**A smaller version one: sockets only.** Faster to ship, but stompy's layer is files only, so
the first consumer could not move, and `0006-stompy-lineage.md` would have nothing to stand on.

**A larger version one: add UDP and the adapter.** Each adds a simulator surface and a harness
workload. Neither changes whether the main claims hold.

**Support kernels before 6.1.** Every feature absent is a second code path and a second
harness column. The target machines are Camilo's own, so the kernel is a choice.

## How it is checked

Each row of the scope table gets a simulator test in milestone 1 and a real-backend test in
milestones 2 and 3. An operation outside the table does not compile: `Operation` is a closed
union.

## Open questions for review

1. Is Linux 6.1 acceptable as the floor? The machine named in `docs/costs.md` decides.
   **Answered on 2026-09-27: no. The floor is Linux 6.17**, as the amendment under "Minimum kernel"
   says.
2. Is inline blocking file I/O on macOS acceptable, given that macOS is development only?
   **Closed on 2026-09-27.** Both premises changed: this record's amendment of 2026-09-22 made macOS
   a production platform, and decision 18 made inline blocking file I/O the `blocking` policy a
   caller names, with `refuse` the default.
