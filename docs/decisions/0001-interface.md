# 1. Interface: a completion-based core, with a std.Io adapter over it

Status: accepted for implementation on 2026-09-19. Camilo gave the instruction to implement and
did not rule on the open questions below, so the implementation follows the proposed answer to
each until a ruling changes it.

Amended on 2026-09-19 by decision 10: rotor carries no simulated backend, so the `sim` row of the
module table and the phrase "the three backends" no longer hold. The backends are `uring` and
`kqueue`, and a consumer that needs a deterministic twin of the surface brings its own.

Amended on 2026-09-22 by Camilo: rotor exports one module, `rotor`, and that module chooses
this host's backend itself. The sentence below saying a backend is chosen by the consumer's build
no longer holds for a consumer outside this tree, because the backends are no longer modules it
can name: exporting them would export how a backend performs an operation, which is nobody else's
business. Inside this tree the build still hands a backend to the conformance suite, which is what
that sentence was written for. A consumer that needs a twin still brings its own, as decision 10
says, and imports it in place of `rotor` rather than around it.

Amended on 2026-11-06 by decision 26: an operation may name a `Completion`, a record that the
library owns, and the tick calls it for each event of that operation. The event batch stays the
default, and an operation that names no record is as before. The record replaces the dispatch
helper's table below. A loop also calls up to `pollers_max` pollers once in each tick.

Amended on 2026-11-11 by decision 33, step 3. The module graph and the public module change:

- A new module, `reactor`, under `src/reactor/`, holds the records with callbacks, the pollers, the
  tasks, the scheduling groups, the cross-core calls and `SharedLoop`. It imports `core` alone.
- The graph gains three edges: `reactor` to `core`, `rotor` to `reactor`, and `conformance` to
  `reactor`. No backend imports `reactor`.
- The public module exports the generic `rotor.Reactor(Loop)` beside `Loop`. A program writes
  `rotor.Reactor(rotor.Loop)`, and a twin of decision 10 writes `rotor.Reactor(Twin)`.
- The host's reactor holds a `rotor.Loop` by value, and the reactor's state beside it. Its
  functions are in `src/rotor/rotor_reactor.zig`.
- `rotor.Loop` carries the 28 names of `core/surface.zig` and 6 error sets. It lost 16 names to the
  reactor, and gained `wait_until`.
- `core/surface.zig` also lists the port of decision 33, 8 names that each backend's `Loop`
  declares. `rotor.Loop` does not declare them, so they are not API for a program.
- An operation names a record with `rotor.Completion.mark(&record, operation)`, which replaces
  `Operation.completion`. Only a reactor calls a record or a poller. The event batch stays the
  core's shape.
- Item 9 of the amendment of 2026-11-07 changes again. `AddPollerError` and `ScheduleError` are
  error sets of `rotor.Reactor(rotor.Loop)`, and `rotor.Loop` declares neither.

Amended on 2026-11-11 by decision 34. rotor holds no `std.Io` table. Four parts of this record still
put one in rotor:

- the title, "with a std.Io adapter over it";
- the sentence of "Decision" that puts the adapter over the core, as a separate module;
- the section "The adapter";
- the `adapter` row of the module table.

Decision 22 built that adapter in the public module, and Camilo removed it on 2026-11-05
(`46235cb`). Decision 34 puts a `std.Io` on fibers in a package of its own, `tejedor`, outside
rotor's module graph. rotor does not depend on that package, and no source file of rotor names it.
The four parts stay as they are, the record of what Camilo accepted on 2026-09-19.

Amended on 2026-12-02 by decision 36, steps 2 and 3. A new module, `xdp`, under `src/xdp/`, holds
AF_XDP for datagrams on Linux. The graph gains four edges:

- `xdp` to `core` and `xdp` to `linux_shared`, which Camilo ruled on 2026-12-02.
- `rotor` to `xdp`, which Camilo ruled the same day. The public module names it `rotor.xdp` on
  Linux.
- `conformance` to `xdp`, for the scenarios of decision 36, step 3, which skip off Linux. That
  record's amendment of 2026-12-02 says why the step needs it.

## Context

Zig 0.16 defines `std.Io`, an interface of function pointers. rotor can implement that table
directly, or rotor can be a completion-based core with an adapter that implements the table on
top of it.

The table in the Zig 0.16.0 installed on the development machine holds 109 function pointers,
counted from `std/Io.zig` lines 51 to 255. The brief said 112; the count here is 109. They
divide as follows.

| group | functions | examples | hot path |
|---|---|---|---|
| tasks, groups, futexes, batches | 19 | `async`, `await`, `cancel`, `operate`, `batchAwaitConcurrent` | yes, all of it |
| directories | 26 | `dirOpenFile`, `dirRename`, `dirSetPermissions` | no |
| files | 28 | `fileReadPositional`, `fileWritePositional`, `fileSync`, `fileLock`, `fileMemoryMapCreate` | 3 of 28 |
| processes and stderr | 15 | `processSpawn`, `childWait`, `lockStderr` | no |
| time and randomness | 5 | `now`, `sleep`, `random` | 2 of 5 |
| network | 16 | `netAccept`, `netRead`, `netWrite`, `netSend`, `netLookup` | 6 of 16 |

About 30 functions are hot-path work. The other 79 are paths, permissions, processes and
terminals.

Two facts about the table matter more than its size.

1. **Its calls block the caller.** `netRead` returns the bytes. An implementation therefore needs
   something to suspend: a thread, as `std.Io.Threaded` uses, or a stackful fiber, as
   `std.Io.Uring` and `std.Io.Kqueue` use. Both std implementations allocate fiber stacks from a
   general-purpose allocator, start threads of their own, and move ready fibers between threads
   (both files call `std.Thread.spawn`, and both name `max_steal_ready_search` and take fibers
   from another thread's ready queue). Each of those three breaks a rotor rule:
   no allocation per operation, no hidden threads, no work moving between cores
   (`0004-threading.md`).
2. **Its shape cannot express the speed sources.** No function of the table registers a buffer
   or a file, none arms a multishot accept or receive, and none hands the caller a buffer the
   kernel picked. `grep` finds no `REGISTER_BUFFERS`, no `REGISTER_FILES`, no multishot flag and
   no buffer ring in `std/Io/Uring.zig`. Every gain `0003-speed-sources.md` claims from those
   mechanisms is unreachable through the table.

## Decision

rotor is a completion-based core. A std.Io adapter sits over it, as a separate module that the
core never imports.

### The core

The core's surface is batch-shaped by default.

- `submit(operations: []const Operation) u32` queues a batch and returns how many it took. It
  makes no syscall.
- `tick(events: []Event, wait: Wait) u32` makes the one syscall of the tick: it submits
  everything queued, optionally waits, and copies out up to `events.len` completions.
- An `Event` is 16 bytes: a 64-bit `user_data` the caller chose, a 32-bit result, and 32 bits of
  flags. It is the kernel's completion entry with rotor's error mapping applied.
- An in-flight operation lives in a table the loop owns, sized at init by a named limit. The
  caller holds a 64-bit `Handle`: a 32-bit slot index and a 32-bit generation. The caller does
  not hold a pointer into the loop.
- The one-operation call and the callback style are helpers built on the batch calls, in their
  own file. The dispatch helper reads a callback from a table the caller registers once and
  calls it per event. It is the special case, as the brief asks.

This changes stompy's shape, which is one caller-owned `Completion` per call with a callback
inside it. `0006-stompy-lineage.md` gives the reasons.

### The adapter

The adapter implements the `std.Io` table for code that wants to run on rotor without learning
its API.

- The hot functions, about 30, map to core operations. The adapter suspends the calling fiber,
  submits, and resumes the fiber when the event arrives.
- The other 79 delegate to `std.Io.Threaded`. rotor cannot make `dirRename` or `processSpawn`
  faster, and the brief's rule applies: what cannot beat std.Io delegates to it.
- The adapter needs fibers, so it allocates stacks. That allocation happens in the adapter's
  init from memory the caller hands it, never per operation.
- The adapter is not part of version one (`0002-scope.md`). Its cost is measured before it is
  built: one fiber switch out and one back per blocking call, plus one indirect call (C5).

### Modules

The build enforces the direction (`build/modules.zig`).

| module | imports | holds |
|---|---|---|
| `core` | `assertion_options` only, since 2026-09-24 | `Operation`, `Event`, `Handle`, the slot table, the timer heap, the named limits |
| `sim` | `core` | the simulated backend: op clock, seeded completion order, fault injection |
| `uring` | `core` | the Linux backend |
| `kqueue` | `core` | the macOS backend |
| `adapter` | `core`, one backend | the std.Io table, after version one |
| `bench` | everything | the harness; never linked into the library |

`assertion_options` is a module `build/modules.zig` generates. It holds one switch, whether decision
8's class A assertions are compiled, and it is true in every graph but the benchmark that measures
them. Camilo approved the edge on 2026-09-24. build.zig offers no option for it.

A backend is chosen at comptime by the consumer's build, the way stompy's build hands `sim` to
`obi` as its `io` import. The three backends carry the same surface, and a comptime check in
each compares its declarations against `core`'s list.

### The public module, 2026-09-22

`src/rotor/rotor.zig` is the one module a dependent package can name, and since 2026-09-22 its `Loop`,
`Registry` and `Remote` are types of that file that wrap the host's backend and carry exactly the
surface `core/surface.zig` lists, plus their error sets; a test holds each to that count. Camilo's
ruling: rotor supports its public API and no internal one. A backend's other public
functions serve its own files, the benchmarks and the conformance suite, and stay inside the tree.

On Linux the host's backend is chosen per process since the same day: io_uring where the kernel
gives a ring, epoll where it refuses one, and `backend()` reports which (decision 20, open question
5). The module moved to `src/rotor/` then, being two files.

**Added on 2026-10-12 by decision 23:** the surface gained one name, `wait_descriptor`, which a
program that sleeps in a wait of its own holds in that wait, and the module gained one call,
`require_backend`, by which a process names its backend before anything else asks.

**Added on 2026-11-06 by decision 4's second amendment of that day:** the surface gained one
name, `dropped_wakes`. It counts the wakes an io_uring loop's `deinit` dropped, and it is 0 on
kqueue and epoll.

**Added on 2026-11-06 by decision 4's third amendment of that day:** the `Remote` surface gained
the same name, `dropped_wakes`. It counts the wakes a `Remote` dropped since `init`, on every
backend.

**Changed on 2026-11-06 by decision 4's fourth amendment of that day:** a loop's
`dropped_wakes` counts every wake the loop dropped since `init`, on every backend, and returns a
`u64`, as a `Remote`'s does.

### Amendment of 2026-11-07: the names of the public API

Colibri's audit of the public APIs of the Zig projects found nine names in rotor that did not follow
the Zig idioms the projects share. Camilo accepted all nine on 2026-11-07, for v0.10.0, before
decision 30 is built. Each change goes through `core/surface.zig`, the public module and every
backend.

| # | Old | New |
| --- | --- | --- |
| 1 | `Operation.accept(user_data, listener, multishot: bool)` | `Operation.accept(user_data, listener)` and `Operation.accept_multishot(user_data, listener)` |
| 2 | `Operation.Code`, `Work.Code`, `Operation.code()` | `Operation.Tag`, `Work.Tag`, `Operation.tag()`. `rotor.Code` stays the failure code |
| 3 | `Registry.close_wakes` | `Registry.deinit` |
| 4 | `Registry.loops()` | `Registry.loop_count()` |
| 5 | `rotor.offload.Offload`, `rotor.statistics.Statistics`, `rotor.offload_memory_bytes(workers)` | `rotor.Offload`, `rotor.Statistics`, `Offload.memory_bytes(workers)` |
| 6 | `Loop.heartbeat()` returns the heartbeat the loop writes. `Handle.next_generation` is public | `Loop.heartbeat()` returns a `Heartbeat` view that declares only `watch`, as `SharedLoop` does. `next_generation` is a function of `core/handle.zig` |
| 7 | The field `Work.run`, called as `work.run(work, worker)` | The field `Work.function`, and the method `work.run(worker)` |
| 8 | `Loop.memory_bytes(options: Options)`, `Loop.init(loop, memory, options: Options)` | Both take `*const Options`. A caller writes `&.{...}` or `&options` |
| 9 | `rotor.AddPollerError`, `rotor.ScheduleError` | `Loop.AddPollerError`, `Loop.ScheduleError`, beside the other error sets of `Loop` |

The records written before this date keep the old names where they describe what was built then.
`zig build test-compile-fail` holds four of the changes: a multishot flag passed to `accept`, a
writer call on the `Heartbeat` view, `Handle.next_generation`, and options passed by value.

## Alternatives it beat

**Implement the std.Io table directly.** Cost: 109 functions to write and keep current against
a std that is still changing, 79 of them with no gain available; fibers and their stacks in the
core; and none of the registered or multishot mechanisms reachable. Benefit: every Zig program
written against `std.Io` runs on rotor unchanged. The adapter keeps that benefit for the code
that wants it and does not make the core pay for it.

**Core only, no adapter ever.** Cheaper, and enough for stompy. It loses the one fair way to
compare rotor with `std.Io.Uring` on a program written once, and it shuts out consumers that
already speak `std.Io`. The adapter is deferred, not refused.

**Callbacks as the primary shape, as stompy and libxev have.** A callback per completion is an
indirect call per completion (C5) into code the loop cannot batch, and it puts a function
pointer and a context pointer, 16 bytes, in every in-flight record. The event batch lets the
caller process 32 completions in one loop over one contiguous array of 512 bytes, which is 8
cache lines of 64 bytes read in order. The callback helper remains for callers that prefer it.

## Costs

- The slot table adds one indexed load per completion to map `user_data` to the operation's
  record. When the table is hot that is C1 or C2, 0.5 to 3 ns with the priors. stompy avoids it
  by using the completion's address as `user_data`, and pays 8 bytes of pointer for it.
- A caller that wants per-operation context keeps its own array indexed by the slot index. That
  is the caller's load, and it is the same load a callback's context pointer would cause.

## How it is checked

- The adapter's cost is a harness number: the echo workload written once against `std.Io`, run
  on the adapter and on `std.Io.Uring`, beside the same workload written against the core.
- `zig build test` compiles the three backends' surfaces against `core`'s list on every host.

## Open questions for review

1. Is a loop-owned slot table acceptable for stompy's journal, which today embeds its
   completions in its own structures?
   **Answered on 2026-09-27: acceptable, as the record proposes.** The whole surface is built on the
   slot table: `Handle`, and decision 5's rule for a stale handle. The journal keeps its own state
   per operation in an array indexed by the slot's index.
2. Should the adapter be promised at all before the harness shows what a fiber switch costs?
   **Closed on 2026-09-27.** Decision 22, question 1, asks it again, with a gate to decide by.
