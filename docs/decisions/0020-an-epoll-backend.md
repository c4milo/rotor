# 20. An epoll backend

Status: **accepted** on 2026-09-22, by Camilo, who ruled for it after a consumer could not run
rotor at all in its continuous integration.

## Why this reverses decision 2

Decision 2 puts an epoll backend in "Not in version one" and gives the reason:

> **An epoll backend.** A Linux host that refuses `io_uring_setup` gets `error.Unsupported`
> from init. That has a real cost: Docker's default seccomp profile refuses io_uring, which is
> why stompy's Linux tests run with `seccomp=unconfined`. The alternative is a third backend to
> write, simulate and benchmark, for hosts where rotor's speed sources do not exist anyway.

That is a refusal and not a trigger, unlike the UDP row decision 15 fired. So this record reverses
it, and owes an account of what changed. Three things did.

**The cost the row named arrived.** cocuyo reported on 2026-09-22 that its tests could not run
rotor. The row had already named the mechanism: Docker's default seccomp profile refuses
`io_uring_setup` with EPERM. Every environment rotor now cannot enter is one that row predicted.

**The row's own estimate of the work was wrong in two ways.** It says "a third backend to write,
simulate and benchmark". There is nothing to simulate: decision 10 dropped the simulator, and one
conformance suite runs against every backend. And it is not a third design. epoll is a readiness
interface, which is kqueue's shape: `src/kqueue/` already performs every transfer itself when
readiness arrives, and already emulates multishot and provided buffer groups in user space because
kqueue has neither. This backend follows decision 12 and not decision 11.

**What the row got right stands, and is not softened here.** epoll gets none of decision 3's speed
sources: no registered descriptors, no provided buffer rings, no multishot, no batched submission
for socket I/O, no one syscall per tick. rotor on epoll is shaped like libuv on epoll. **No speed
claim is made for this backend, now or later**, and the comparison does not gain a row for it. It
exists so that rotor runs where io_uring does not.

## What it is for

One sentence: a consumer can run rotor in a container it does not control.

The environments this reaches, each verified or named:

| environment | io_uring | why |
|---|---|---|
| Docker, default seccomp | refused | the profile denies `io_uring_setup`, EPERM |
| Docker, `seccomp=unconfined` | works | what rotor's own Linux gate passes |
| GitHub-hosted `ubuntu-24.04`, no container | works | measured 2026-09-22: rows C7 and C17 of `docs/costs.md` |
| a kernel with `io_uring_disabled` at 2 | refused | the 6.6 sysctl, set by some hardened builds |
| gVisor and similar sandboxes | refused, recalled and not verified here | they implement a subset of syscalls |

The third row matters because it corrects a misreading. GitHub's runners do **not** disable
io_uring; a container on them does. `.github/workflows/ci.yml` prints both facts so no one has to
guess again.

## The shape

epoll reports readiness, so this backend is decision 12's design with three organs replaced.

| what | kqueue | epoll |
|---|---|---|
| readiness call | `kevent`, changelist rides in the wait | `epoll_wait`, changes need their own calls |
| registration | one changelist entry, batched up to 256 | one `epoll_ctl` per change, not batched |
| cross-thread wake | `EVFILT_USER` with `NOTE_TRIGGER` | `eventfd`, one write |
| timers | the loop's own heap, decision 5 rule 5 | the same heap, unchanged |
| a transfer | performed inline when ready | the same |
| multishot | emulated: the filter is kept | the same, by not clearing the registration |
| provided buffers | emulated in user space | the same, `core` holds the group |
| files | not reported ready, decision 18 offload | the same, and for the same reason |

Everything in the right column that says "the same" is code this backend takes from `core` or
mirrors from `src/kqueue/`, which is why the estimate in decision 2 was too high.

**What became `core`'s rather than being copied**, on 2026-09-22 as the build reached each one. A
file moved when it names no kernel type, because both readiness backends then need the same code and
two copies drift:

| file | was | why it moved |
|---|---|---|
| `core/waiters.zig` | `src/kqueue/kqueue_waiters.zig` | open addressing over the caller's memory, no kernel type |
| `core/mailbox.zig` | `src/kqueue/kqueue_mailbox.zig` | neither kernel has `msg_ring`, so both cross in user space |
| `core/errno.zig` | `src/kqueue/kqueue_errno.zig` | both backends make their own calls; the map matches by name |
| `core.offload.init_rings` | `kqueue_offload.zig` | the same rings out of the same caller memory |

Each backend re-exports what a caller reaches, so the public module was untouched by the move. Two kinds of file
stayed put: one whose calls take a `*Loop`, because `core` would have to be generic over it
(`epoll_buffers.zig` is `kqueue_buffers.zig` copied for that reason), and one that names the target's
own kernel types (the sync helpers, the address helpers, `perform`). The threaded mailbox tests also
stayed in `src/kqueue/`: they need a deadline, and `core` reads no clock.

On 2026-09-23 a simplification pass moved three more pieces that take no `*Loop` out of both
readiness backends: the post of a message (`core.remote.send`), the drain of an offload's rings
(`core.offload.drain` and `pending`), and the buffer group with its layout and errors
(`core/buffer_group.zig`). `epoll_buffers.zig` keeps only the three calls that take a `*Loop`. The
same pass moved the types of the sync calls of all three backends to `core/sync.zig`; the calls
stay where they are, because they name the kernel's types.

Moving `core.offload.init_rings` found a gap rather than just saving lines. Nothing had ever handed
it memory that was 64-byte aligned and not 128-byte aligned, so the skip forward it exists for had
never run, and aligning the rings to 64 passed every test. It has a test now.

**The one real loss against kqueue is registration.** kqueue carries up to 256 changes in the call
that waits; epoll needs one `epoll_ctl` per change and has no way to batch without io_uring, which
is the thing that is missing. libuv batches them through an io_uring ring when one exists
(`docs/decisions/0003-speed-sources.md` cites `src/unix/linux.c:651`), and that route is closed
here by definition. So a tick that registers N descriptors makes N+1 syscalls.

This record first said that registrations left in place turn most re-arms into no syscall at all.
The build showed that was wrong, and why. The loop cannot keep a record of what it registered: a
descriptor the caller closes with `sync.close_now` leaves the epoll instance with it, and its number
can come back as another socket, so a record in user space would be wrong exactly when it matters.
So the kernel is asked each time, and the rules the backend settled on are these
(`epoll_queue.zig`, `epoll_reap.zig`, `epoll_cancel.zig`):

- **An operation that waits costs one `epoll_ctl` or more**: a modify, and an add when the kernel
  answers that it holds nothing. Measured on `orbstack` on 2026-09-22
  (`bench/results/calls-orbstack-2026-09-22.md`), per echo at 64 KiB: a receive that is re-armed per
  message waited 0.505 times and cost 0.652 `epoll_ctl`, more than one per wait, because bytes that
  arrive while nobody receives are taken out by the reap and the next receive then adds its
  registration again. A multishot receive keeps its registration and cost none. At 4 KiB the
  re-armed receive waited 0.115 times and cost 0.208.
- **The read direction stays registered after a receive or an accept completes**, because the next
  one on that descriptor is the common case and finds it there.
- **The write direction is taken out as soon as nobody waits on it.** A socket is writable almost
  all the time, so a write registration left in place ends the very next wait, for nobody.
- **A cancel, and a multishot operation that ends, take their direction out at once**, as kqueue
  removes the filter a multishot operation kept.
- **A direction the kernel reports with nobody waiting is taken out by the reap**, or a
  level-triggered registration would report it on every wait.
- **A single-shot receive from a group is tried at the flush**, as a receive into the caller's own
  buffer is, since 2026-09-23. Before, every receive from a group waited, because the finished list
  could not name a buffer, so each paid at least one `epoll_ctl`. The finished list now holds the
  buffer id in the slot's `len`, which a receive from a group leaves unused
  (`Tables.finish_local_buffer`). A receive whose group has no free buffer still waits, so it fails
  with `buffers_exhausted` only if the group is still empty when bytes come.

The change was counted on `orbstack` with `rotor_epoll --shape group_single`, a single-shot receive
from the group per piece, two alternating runs of each build
(`bench/results/calls-group-single-orbstack-2026-09-23.md`). Calls per echo:

| payload | build | reads | `epoll_ctl` | both |
|---:|---|---:|---:|---:|
| 4096 | receive from a group waits | 1.000, 1.000 | 1.460, 1.395 | 2.460, 2.395 |
| 4096 | tried at the flush | 1.206, 1.214 | 0.364, 0.368 | 1.570, 1.582 |
| 65536 | receive from a group waits | 1.000, 1.000 | 1.189, 1.251 | 2.189, 2.251 |
| 65536 | tried at the flush | 1.512, 1.548 | 0.681, 0.715 | 2.193, 2.263 |

At 4 KiB most receives find their bytes already there, and a third of the calls go. At 64 KiB about
half find nothing yet, and each of those pays a read that answers EAGAIN for the `epoll_ctl` it
saves, so the count comes out even. Times are not given: the `mac` machine's load average fell
from 27 to 7 across the runs.

The conformance suite decided the third and fourth rules: each was first written the other way,
and a scenario in which a tick must take its whole wait failed until it was changed.

## What it emulates, and what it refuses

This record first said that `register_descriptors` and registered buffers answer `Unsupported`.
That was wrong, and it contradicted this record's own gate: kqueue emulates both so that one program
runs on every backend, and the conformance suite requires them of every backend. So epoll does what
kqueue does:

- **`register_descriptors`** keeps a table of the caller's descriptors and swaps an index for its
  descriptor at the flush (`epoll_descriptors.zig`). Nothing is gained, and nothing is claimed.
- **A registered buffer** is recorded and nothing else: epoll pins no pages.
- **A file operation** follows decision 18: `file_policy` defaults to `refuse`, and a caller that
  wants one hands the loop a thread pool or asks for `blocking`.

A capability that is a socket option rather than a ring feature is kept, because it is the kernel's
and not io_uring's: decision 15's datagram surface, GSO, GRO and ECN included, works here, and a
segmented send is carried where kqueue answers `unsupported`.

## The gate

The same conformance suite, with `backend` bound to `epoll`, and it runs **in Docker under the
default seccomp profile**. That is the point of the backend, so it is the environment the gate
proves it in. `tools/linux_test.sh` keeps `seccomp=unconfined` for the io_uring suite; the epoll
suite must pass without it, and a run that needed the flag would be measuring nothing.

The cost gates of `src/conformance/conformance_cost.zig` run against it like any backend. They pass
with the bounds every backend has; none needed one of its own.

The gate passed on 2026-09-22, on OrbStack's Linux 7.0.14:

| run | executable | passed | skipped | failed |
|---|---|---:|---:|---:|
| `tools/linux_test.sh`, default seccomp | `epoll` | 51 | 1 | 0 |
| `tools/linux_test.sh`, default seccomp | `conformance-epoll` | 53 | 1 | 0 |
| `tools/race_test.sh`, ThreadSanitizer | `conformance-epoll` | 50 | 4 | 0 |

The skipped scenario in the Linux gate is the io_uring backend's own. The race gate skips more
because it runs the Debug executable with the sanitizer, where the cost gates do not apply.

## What building it found

Four things outside this backend, each fixed or recorded where it belongs:

- **kqueue left its poll trigger set.** A tick whose events were already full still added the
  trigger, which the kernel applied and could not deliver, so it ended the next waiting tick at
  once. The multishot accept scenario caught it once its late connection came from a second loop
  (`kqueue_tick.zig`).
- **Decision 18's teardown order had a second half.** A worker still inside `run` reads the loop
  after its result is visible, so a caller stops its offload before `deinit`. ThreadSanitizer found
  it in this suite, the first conformance suite whose loops use the mailbox rings under it.
- **SIGPIPE cannot end a Zig test.** `std.Io.Threaded` installs a handler that does nothing for it,
  so a missing `MSG_NOSIGNAL` passed unseen. The scenario for a closed peer counts the signal now,
  and it holds on every backend.
- **A Linux system call on a Mac runs some other call.** macOS reads the call number from another
  register, so `zig build halt-check` cannot prove an epoll assertion whose path, once the assertion
  is deleted, reaches one (`tools/halt/epoll_scenarios.zig`). Since 2026-09-22 the Linux gate runs
  a halt check of its own for such scenarios (`tools/halt/epoll_linux_scenarios.zig`).

## A tick with events and nothing waiting polls nothing

Since 2026-09-24, a tick that already has events to hand over, and has no operation waiting for
readiness, does not call `epoll_pwait2`. The call could report only the loop's own wake, and what a
wake announces is read from the mailbox rings anyway. A wake left unread ends the next tick that
waits at once, which decision 12, point 6 allows. A loop that only posts, such as the cross-core
ping-pong, made two waits per message, one of them this poll. Counted with
`bench/calls/count_post.sh` on `orbstack`, three alternating rounds each
(`bench/results/calls-crosscore-epoll-orbstack-2026-09-24.md`):

| build | calls per message | `epoll_pwait2` per message |
|---|---:|---:|
| the poll made | 4.05 to 4.17 | 2.05 to 2.09 |
| the poll skipped | 3.147 to 3.150 | 1.049 to 1.050 |

**Amended on 2026-11-07, by Camilo's ruling on W3, the fair tick order.** epoll's tick shares its
events as kqueue's does (decision 11, point 4, and decision 12, point 6, both amended). A tick with
a waiter keeps `K` places for `epoll_pwait2`, two of them for the wake eventfd and the wait timer
(`own_entries_max`). So its room is never 0 while a descriptor can be ready. A tick with no waiter
and no pending split keeps no place for the kernel, and still makes no call. A pending split keeps
`K` places, because the reap serves it first (decision 15, amendment of 2026-11-07).

## A readiness serves one operation per direction

Since 2026-09-23 kqueue's reap serves a readiness until the amount in its `data` is used: the
connections a listener has waiting, or the bytes a socket can read or send (decision 12, point 3).
The same change was built for epoll and measured the same day, and it was dropped.

epoll's readiness carries no amount, so that change served a direction until a call would block,
fails, or moves nothing. The last attempt of every readiness was then a call that answered EAGAIN.
The measurement is `rotor_datagram_epoll` on `orbstack`, under Docker's default seccomp profile,
five rounds of 2 seconds each, alternating the two builds
(`bench/results/datagram-reap-orbstack-2026-09-23.md`):

| in flight | build | median round trips per second | spread percent | median p50 µs | ticks per round trip |
|---:|---|---:|---:|---:|---:|
| 1 | one operation per direction | 373,866 | 6 | 2.4 | 2.000 |
| 1 | until a call would block | 326,534 | 12 | 2.8 | 2.000 |
| 64 | one operation per direction | 413,925 | 4 | 142.1 | 1.000 |
| 64 | until a call would block | 434,462 | 10 | 126.9 | 0.031 |

- **At 1 in flight the change lost 13 percent**, and every one of its runs was slower than every
  run of the build before it. Each readiness had one datagram, so the change made the same calls
  and one more that answered EAGAIN.
- **At 64 in flight it served 32 datagrams per readiness where the build before served one**, and
  gained 5 percent, which is inside its 10 percent spread.

The `mac` machine's load average was about 11 during the run, so these times are not a claim. They
decided this anyway, because one message at a time is the common case and the loss was in every
round. Open question 2 makes the same argument against edge triggering, which also needs a call
that answers EAGAIN. A later attempt needs a way to know a socket is empty without that call.

**Amended on 2026-11-06, by Camilo's choice: a datagram receive takes a batch with `recvmmsg`.**
`recvmmsg` fills several buffers in one call, and a count below the request shows that the socket
is empty, so no call answers EAGAIN. The rule above stays for every other operation.

- **Only a receive the reap before also served batches.** Its socket stayed ready, so its batch
  doubles each reap, from 2 up to `receive_batch_max`, 8. Any other receive asks for 1 and makes
  one `recvmsg`, as before. A first build that always asked for 8 lost 4.4 to 5.7 percent at one
  datagram in flight, because each readiness there held one datagram.
- **A batch is bounded by the group's free buffers and the caller's events**, at
  `coalesced_segments_max` events for each datagram, so a coalesced datagram always fits.
- **An error ends the receive in the batch.** `recvmmsg` has taken the socket's error, so a second
  call would not see it.
- **The loop holds the call's headers**, in `Loop.batch`, about 900 bytes at its end. On the stack,
  ReleaseSafe would fill them on every batch. `Loop.reaps` counts reaps for the rule above.

Measured on GitHub's Linux runners on 2026-11-06, `rotor_datagram_epoll` at the change against
`54ea0c1`, four alternating pairs in each of six jobs (`bench/results/datagram-batch-epoll-github-2026-11-06.md`).
Each cell is the range of the six jobs' medians:

| workload | change against `54ea0c1` | ticks per round trip, or datagrams per tick |
|---|---|---|
| round trips, 1 in flight | -1.1 to +0.0 percent | 2.000, as before |
| round trips, 64 in flight | +12.5 to +20.5 percent | 0.125, from 1.000 |
| bursts of 4, coalescing off | 5.86 to 6.11 times | 8, from 1 |
| bursts of 16, coalescing off | 6.61 to 6.80 times | 8, from 1 |
| bursts of 4, coalescing on | 3.27 to 3.43 times | 16, from 4 |
| bursts of 16, coalescing on | 3.03 to 3.13 times | 64, from 16 |

At one datagram in flight every job's lowest and highest pair crossed zero. cachegrind still counts
about 110 more instructions per round trip there, 4,720 against 4,612, from the reap's added layers;
the kernel calls are the same.

## The wait timer

**Added on 2026-09-26: an `epoll_pwait2` call that blocks carries no timeout.** Linux arms an
hrtimer when a thread sleeps with a timeout and cancels it when the thread wakes, and a tick always
blocked with one, because its wait is bounded (`wait_ns_max`) even when no deadline is due. This is
decision 12, point 7, on Linux. Measured without rotor, with two threads on two epoll instances
waking each other through an eventfd each, 200,000 round trips a run, five runs a mode. The kernel
was the `orbstack` machine's, Linux 7.0.14, booted under QEMU with a plugin that counts every
instruction the two threads execute, user and kernel together, because the `orbstack` virtual
machine offers no hardware counters. The change is per blocking wait, against the same call with no
timeout:

| how each side bounds its wait | instructions per wait |
|---|---:|
| `epoll_pwait2` with a 1 ms timeout | +900 |
| `epoll_pwait2` with a 10 s timeout | +881 |
| no timeout, and a timerfd in the set armed once | +3 |
| no timeout, and a timerfd armed again before every wait | +1,146 |

So an armed timerfd costs a wait nothing, and arming it costs more than a timeout, because arming is
a `timerfd_settime` call of its own. kqueue arms its timer in the changelist of the call that waits.
The design is kqueue's all the same, which arms the timer rarely:

- Each loop has one timerfd, registered at init edge triggered, so an expiry is reported once and
  the reap need not read it. `timerfd_settime` clears an expiry nobody read when it arms the timer
  again. `Loop.wait_timer_deadline_ns` records when the timer fires, or 0 when it is not armed.
- A tick that blocks arms the timer and calls `epoll_pwait2` with no timeout. The timer is left in
  place when it fires no later than this wait's deadline and has not fired yet, so a loop that waits
  often, such as the two loops of a ping-pong, arms it about once per wait bound.
- A timer an earlier tick armed can fire before this tick's deadline. When its readiness is all the
  call returned, the tick arms the timer for the time left and waits again, at most
  `wait_timer_rearms_max` times, so a quiet tick still takes its whole wait.
- A timer the kernel refuses to arm makes the call carry the timeout, as before.
- The reap drops the timer's readiness, which names no operation, and sets the deadline back to 0.

What it costs: one descriptor and 8 bytes a loop, and one `timerfd_settime` call about once per
wait bound.

Measured on 2026-09-26 with `post_epoll` in `waiting` mode, the two loops of a ping-pong, 20,000
round trips a run, five runs of each build alternating. The kernel was the `orbstack` machine's
under QEMU, with the plugin counting both threads between markers placed around the measured round
trips in a copy of `rotor_post.zig` built for the count alone. Instructions per round trip, user
and kernel together, median and range:

| build | instructions per round trip |
|---|---:|
| before, `5e376b2` | 14,808 (14,671 to 15,269) |
| with the wait timer | 13,316 (13,223 to 13,793) |

The ranges do not overlap. The kernel's share fell by about 1,500 and user space rose by 16.
Under emulation a round trip takes about five times as long as on the `orbstack` machine, so the
timer, armed for the benchmark's 1 ms wait, fires about five times as often per round trip as it
would there. Ten alternating runs on the `orbstack` machine itself, at a host load average of 14,
did not separate: the peer's CPU per round trip varied by up to twice between runs, and the median
of the paired differences, +168 ns, was inside that noise.

The time was measured on `github`, an AMD EPYC 7763 under Azure with Linux 6.17, on 2026-09-27:
`post_epoll` built at `5e376b2` and with the wait timer, fifteen alternating rounds
(`bench/results/wait-timer-linux-github-2026-09-27.md`). Medians over the rounds, and the median of
the paired differences:

| measure | before | with the wait timer | change | rounds better |
|---|---:|---:|---:|---:|
| the answering loop's CPU per round trip | 16,535 ns | 13,243 ns | -19.9 percent | 15 of 15 |
| messages per second | 65,931 | 81,113 | +24.6 percent | 15 of 15 |
| p50 | 15,935 ns | 12,159 ns | -23.7 percent | 15 of 15 |
| p99 | 18,047 ns | 18,431 ns | +2.1 percent | 0 of 15 |

**Corrected on 2026-09-27: most of that gain is not the wait timer's own.** Two more runs the same
day ask why the time fell by more than the instructions did
(`bench/results/wait-timer-linux-github-2026-09-27-wait.md` and
`bench/results/wait-timer-linux-github-2026-09-27-ticker.md`). Each cell is the median of the paired
differences against the tree before the change, in `post_epoll`:

| run | wait | CPU per round trip | messages per second | p50 | p99 |
|---|---:|---:|---:|---:|---:|
| EPYC 7763, above | 1 ms | -19.9% | +24.6% | -23.7% | +2.1% |
| EPYC 7763, again | 1 ms | -24.0% | +28.5% | -27.4% | +2.0% |
| EPYC 7763, same run | 10 ms | -3.7% | +1.2% | -1.1% | -2.0% |
| Xeon Platinum 8573C | 1 ms | -21.6% | +24.4% | -12.0% | -2.2% |
| Xeon Platinum 8573C, the tree before the change beside a 1 ms ticker | 1 ms | -16.6% | +17.9% | -10.7% | +55.2% |

- The tree before the change measures the same at either wait. The wait timer is ahead by far more
  at a 1 ms wait than at 10 ms, and a saving from leaving the timeout out of every wait would be the
  same at both. So the part of the gain that is this change's own is the 10 ms row: about 4 percent
  of the answering loop's CPU per round trip.
- The rest comes from something that wakes each core about once a millisecond. At a 1 ms wait the
  timer left in place fires that often in each loop. The last row is the tree before the change,
  unchanged, run beside a helper whose two threads, on the benchmark's two cores, only sleep 1 ms at
  a time: it takes 16.6 points of 21.6 of the wait timer's gain in CPU on the same machine. Why
  periodic wakeups help is not measured. One explanation, not tested: a core with a timer due within
  its 1 ms tick keeps the tick running while it idles, where a core with nothing due stops the tick
  and starts it again, and on a virtual machine each is a timer write the hypervisor traps.
- The p99 moved with the processor: above the tree before the change on the EPYC 7763, below it on
  the Xeon. The ticker's own p99 is its threads taking the benchmark's cores from it.

So the saving this record claims for the wait timer is the 10 ms row, measured on `github`. An
earlier version of this section explained the difference as the cost of reprogramming the timer on a
virtual machine; these runs do not show that.

Tried the same day and dropped: moving a busy loop's timer out before it fires, so that it would not
fire while the loop waits. It removed the wakeups that were helping: against the timer left in
place, on the Xeon, it raised CPU per round trip 13.6 percent and cut the rate 12.9 percent, for a
p99 5.3 percent lower.

Mutations, measured against `zig build test-epoll`, against the `epoll` test executable in the Linux
gate, and against the Linux gate's halt check for the two bounds of `Queue.arm_wait_timer`:

| mutation | caught by | result |
|---|---|---|
| the timer armed again on every wait | `epoll`, Linux gate | CAUGHT |
| no second wait after a timer that fired early | `epoll`, Linux gate | CAUGHT |
| the reap leaves the deadline set | `test-epoll` | CAUGHT |
| no timeout when the kernel refuses the timer | `epoll`, Linux gate: the test hangs | CAUGHT |
| no timeout when the kernel refuses to arm it again | `epoll`, Linux gate: the test hangs | CAUGHT |
| no check that the deadline passed before waiting again | `epoll`, Linux gate | CAUGHT |
| a second wait whatever the call returned | `epoll`, Linux gate | CAUGHT |
| more than the timer counted as only the timer | `test-epoll` | CAUGHT |
| the timer registered level triggered | `epoll`, Linux gate | CAUGHT |
| a timer of 0 ns allowed | the Linux gate's halt check | CAUGHT |
| a timer above `wait_ns_max` allowed | the Linux gate's halt check | CAUGHT |

## The registry keeps the wake eventfd

**Amended on 2026-11-06, by Camilo's ruling of that day.** An epoll loop with a registry does not
make its own eventfd any more. It waits on the eventfd the registry keeps for its id, and never
closes it. The first loop of an id makes the eventfd and hands it to the registry. The application
closes it with `Registry.close_wakes`, after every loop and remote of the registry ended.

Until this day a loop closed its eventfd at `deinit`. A sender that had read the number before then
could write its 8 bytes after it, into whatever the next open got that number: a socket, a pipe or a
file. The write succeeded, so nothing counted it. Decision 4's amendment of the same day says what
was built on every backend, and why kqueue and io_uring needed a copy of their descriptor instead.

`Queue.init_group` is now `Queue.init_borrowed`, because a loop of one process borrows its eventfd
too, as a loop of a group always did (decision 21, point 3). A loop with no registry still makes its
own eventfd and closes it: no other thread holds that number.

## Open questions

Each has a proposed answer, and the implementation follows it until Camilo rules otherwise.

1. **`epoll_wait` or `epoll_pwait2`?** The first takes a timeout in milliseconds, which is coarser
   than every deadline rotor accepts; the second takes a `timespec` and arrived in Linux 5.11, below
   decision 2's floor, 6.1 then and 6.17 since 2026-09-27. *Proposed: `epoll_pwait2`, and `Unsupported` at init on a kernel
   without it, matching how `uring_ring.zig` refuses a kernel missing a flag it needs.*
   **Answered on 2026-09-27: `epoll_pwait2`, as proposed.**
2. **Level or edge triggered?** *Proposed: level triggered. Edge triggering requires draining until
   EAGAIN, which turns one transfer into several syscalls and makes a short read indistinguishable
   from an empty socket. Level triggering costs a re-arm that edge triggering does not need.*
   **Answered on 2026-09-27: level triggered, as proposed.** The measurement of 2026-09-23 under "A
   readiness serves one operation per direction" supports it.
3. **Does `post` between two epoll loops share the mailbox rings?** *Proposed: yes, unchanged from
   decision 4. The rings are `core`'s and the wake is the only backend-specific part, so an eventfd
   write replaces the `EVFILT_USER` trigger and nothing else moves.*
   **Answered on 2026-09-27: yes, as proposed.** Every backend now posts through the mailbox rings.
4. **Does the comparison gain an epoll row?** *Proposed: no. There is no speed claim to make, and a
   row invites one. A person who wants the number runs the harness by hand.*
   **Answered on 2026-09-27: no, as proposed.**
5. **How does a caller get this backend?** Two shapes were put to Camilo: a build option that
   makes the public module wrap `epoll` on Linux, and a fallback at `init` that tries io_uring and
   runs epoll when the kernel refuses it. **Camilo ruled on 2026-09-22: the fallback at init.**
   One binary runs everywhere, as libuv does; the price is a branch per call on Linux and both
   backends linked. What was built (`src/rotor/rotor_loop.zig`, and since 2026-10-12 the choice
   itself in `src/rotor/rotor_loop_backend.zig`):
   - **The choice is made once per process, not per loop.** The sockets `sync` opens before any
     loop exists must suit the backend: uring's block, because the ring does the waiting, and
     epoll's must not. So the first thing that needs the answer asks the kernel, with a ring of one
     entry made the way a loop makes one (`uring.refused`), and one atomic keeps the answer. It is
     the one value rotor keeps outside the memory a caller hands it.
   - **Refused means `PermissionDenied` or `Unsupported`**: seccomp, `io_uring_disabled`, a kernel
     without io_uring or without what the backend requires. A process short of descriptors or
     memory is short of them on either backend, so that is reported and not fallen back from.
   - **It is reported.** `rotor.backend()` answers `.uring`, `.epoll` or `.kqueue`, which keeps
     `uring_ring.zig`'s promise never to fall back to a slower path without saying so.
   - **The flags answer for either backend.** `files_block` and `post_bounded` are true on Linux,
     because a process may run epoll; a caller that sets a file policy and handles `mailbox_full`
     is right on both. Since 2026-09-25 `post_bounded` is true on io_uring too, whose posts go
     through the same mailbox rings (decision 4).
   - **The public module imports `epoll`**, the one edge of the module graph the ruling adds, and
     moved to `src/rotor/` because it is two files now.

   The Linux gate runs the public module's tests twice, with io_uring and under the default seccomp
   profile, so each branch is tested where it is chosen. No build option to pin one backend was
   built: nothing asked for it yet, and the benchmarks use the backends directly.

   **Added on 2026-10-12 by decision 23:** something asked. A program that sleeps in a wait of its
   own, with a loop inside it, cannot use an io_uring loop. Camilo ruled that the process picks its
   backend: `rotor.require_backend` stores the choice before anything else asks, as a call at run
   time and not a build option. The fallback above is unchanged, and is what a process gets when
   it requires nothing.

## Amendment, 2026-12-01: the backend is named `io_uring`

Camilo ruled on 2026-12-01 that `rotor.Backend` names the io_uring backend `.io_uring`, and no
longer `.uring`. A program that prints the tag, as `{t}` does, then writes the name that the kernel
and its documentation use. A benchmark's log says `io_uring`, and its reader does not have to know
that `uring` is the module's name.

- **Only the public name moves.** The module, its build option and `Tag`, the type of the unions in
  `rotor_loop.zig`, keep `uring`. `backend_of` and `tag_of` in `rotor_loop_backend.zig` convert
  between a `Tag` and a `Backend`.
- **It breaks a caller that names the tag.** `require_backend(.uring)` and a comparison with
  `.uring` become `.io_uring`. A caller that compares `@tagName(rotor.backend())` with a string
  compares with `"io_uring"`.
- **Older records name the tag `.uring`.** Decisions 23 and 35 and the text above this section
  keep the name they had when they were written. Read `.uring` there as `.io_uring`.

Released in v0.12.0 on 2026-12-02.
