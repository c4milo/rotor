# rotor rules

rotor is an event loop and I/O layer in Zig 0.16: a completion-based core over Linux io_uring and
macOS kqueue. Its goal is to beat libuv, libxev and Zig's own `std.Io` implementations on named
workloads, and to show it in a harness anyone can re-run. Home: github.com/c4milo/rotor.

It is a standalone library. stompy is meant to become its first consumer
(`docs/decisions/0006-stompy-lineage.md`). rotor never depends on stompy and never names it in
source. colibri's library owns no I/O. Its test-only UDP endpoints run on rotor's public module
(colibri's decision 58) and take the time from `Loop.now_ns` (its decision 63, ruled 2026-09-23).

## Read before changing behaviour

- `REVIEW.md`, before you review a pull request or ask for a review: who reviews what, and what stops
  a merge.
- `docs/decisions/` holds the numbered decision records. Each one records a decision with the
  alternatives it beat and the costs it was argued from. Cite them by number in commits and
  comments ("decision 5, rule 3").
- `docs/costs.md` holds the latency table every design argument cites by row id (`C7`).
- `docs/hot-path-ledger.md` holds one row per measured use of an ugly technique (decision 7).

If you are about to do something a record rejected, say so and stop. Do not reverse it in code.
A record marked "proposed" is not yet a licence to build what it describes.

## Non-negotiables

The architecture depends on every rule in this section.

1. **TigerStyle.** rotor allocates nothing: the caller hands each loop its memory at init, and
   no file under `src/` names an allocator. Every loop and queue is bounded. Every limit is
   named in a `constants.zig` with a doc comment, never written inline. Assertions stay on in
   production, roughly two per function, covering positive and negative space; decision 8 says
   which ones live on the hot path.
2. **Determinism where rotor decides.** A loop's behaviour is a function of what the caller
   submits and what the kernel answers. Nothing in `core` reads the host clock, `std.Random`,
   uninitialised memory, or a pointer value; a property test draws from `core.random` and names
   its seed when it fails. A sampling decision is a function of the operation sequence, never of
   the clock (decision 9).
3. **No simulator; the real kernel is the test** (decision 10). One conformance suite written
   against the `Loop` surface runs on both backends. Paths the kernel will not produce on demand
   are tested with fabricated completions. The surface names no kernel type, so a consumer that
   needs deterministic replay substitutes its own twin.
4. **Shared-nothing.** A loop belongs to one thread. It holds no lock, starts no thread, and
   never moves work between cores on its own. The one call another thread may make is `post`,
   through its own loop or, for a thread that has no loop, through a `Remote` (decision 4). A
   caller may hand a loop threads the loop itself never starts: decision 18 allows a
   caller-supplied pool for the operations a backend cannot do without blocking.
5. **Every operation ends with exactly one final event**, and its buffer belongs to the loop
   until then (decision 5). A provided buffer is the exception: it becomes the caller's at the
   event that names it, and the loop's again at `give_back_buffer` (decision 5's amendment, ruled
   2026-09-24).
6. **Invariants are code.** A violated invariant halts, and a property test that finds one
   prints the seed that replays it.

## Performance discipline

The discipline is [Abseil's Performance Hints](https://abseil.io/fast/hints.html), applied to
Zig and to this tree.

- **Read the shared method before any performance change.** `zig build guide` installs
  pepegrillo's performance method, which every project on pepegrillo follows, to
  `zig-out/docs/performance/`, from the commit `build.zig.zon` pins. `performance.md` there is the
  entry point. `docs/performance.md` is rotor's appendix to it: its instruments, admission rule,
  baselines, costs and pitfalls, and what rotor does not yet do that the method asks. The rules
  below are rotor's own.

- **Estimate before building.** A design argument cites rows of `docs/costs.md` and shows its
  arithmetic. A prior may decide what to build first. Only a measured cell may support a claim.
- **Measure, never assume.** A change that claims a gain carries a harness number, the command
  that produced it, and the machine. A change whose gain the harness cannot show does not land
  as a `perf` commit.
- **A speed claim the harness cannot reproduce does not go in a commit message or a document.**
  Report the runs where rotor loses, and the noisy ones.
- **Bulk first.** Batch submission and batch completion are the default shape. The
  one-operation call is a helper built on top.
- **Compact memory.** Order fields to cut padding, keep what one tick touches together, prefer
  a 32-bit index to a 64-bit pointer. Every hot structure says in a comment what its size and
  alignment are meant to be, with a comptime assert holding it there.
- **Avoid unnecessary work.** Fast path first, slow path in its own function. Compute expensive
  properties once at registration, not per operation. Nothing is computed inside a loop that
  could be computed outside it.
- **Statistics are sampled, never unconditional, and nothing logs on a hot path** (decision 9).
  The one exception is the stall count of decision 9, rule 7: it is exact, because a sampled count
  misses the rare stall (decision 28, accepted by Camilo on 2026-11-06).
- **Ugly code needs a ledger row.** Unrolling, raw pointers, forced inlining and disabled safety
  checks live only in the files decision 7 names, each use with a row in
  `docs/hot-path-ledger.md`. The first version of a hot file is the plain version.

## Tests are proved by mutation

A test must fail when the code it covers is broken. When you add a check, break it on purpose
and confirm a test fails. Report the result as `CAUGHT` or `NOT CAUGHT` per mutation in the
commit body. A `NOT CAUGHT` means a test is missing; write it. Measure a mutation against the
narrowest target that can catch it: `zig build test-<module>`.

An assertion is a check too. A Zig test cannot expect a panic in its own process, so an assertion
a caller's mistake can reach gets a scenario under `tools/halt/`, which `zig build halt-check`
runs in a child process that must die by a signal. So does an assertion that only rotor's own code
or the kernel's answer can break, when a scenario can reach it through the function's own
parameters: `core.file_call.result` takes its system call as one, so a scenario hands it a made-up
answer. An assertion that no parameter reaches, such as a tick's check of what the kernel returned,
gets no new parameter for it (decision 8). A mutation that deletes such an assertion is measured
against `zig build halt-check`. A scenario proves its assertion only if it returns once
the assertion is deleted. When the path after the assertion makes a Linux system call, a Mac runs
some other call in its place, so the scenario goes in a `tools/halt/*_linux_scenarios.zig` file,
and its mutation is measured against the Linux gate.

## Conventions

- Zig 0.16. One library, no binary, plus the harness under `bench/` and the programs under
  `examples/`.
- **Use the standard term.** Before you name a thing, look up its term in the kernel, an RFC,
  PostgreSQL or nginx: `idle_timeout_ns`, and not `silence_ns`. Make up a word only when no term
  exists. The lint's standard-terms rule refuses the words that it knows, and a review asks about
  each new name.
- Names spell words out: `slot_bytes`, not `slot_sz`. Kernel vocabulary stays as the
  kernel spells it (`sqe`, `cqe`, `kevent`, `msg_ring`). One-letter names only for loop indices.
  `_bytes` and `_len` count bytes; `_max` names a limit.
- Functions stay at cognitive complexity 15 or less, scored by `tools/cognitive_complexity.zig`.
  `test` blocks are scored under the same limit. Split the function; never raise the threshold.
- A hand-written source file stays at or under 500 lines, its tests included, enforced by
  `tools/lint/file_length.zig`. Split the file, and name every piece after the file it came
  from, keeping the original name as the entry point: `uring.zig`, `uring_submit.zig`,
  `uring_reap.zig`. Four or more files sharing a prefix move into a subdirectory named for it.
- Operational errors — a refused operation, a short buffer, a limit reached — return error
  values. Assertions are for programmer error only.
- **A container-level `var` of a struct type restates its alignment**:
  `var loop: Loop align(@alignOf(Loop)) = undefined;`. Zig 0.16's own x86-64 backend, which builds
  Debug on x86-64, places such a static without the alignment its type takes from an aligned field
  unless the variable declares it. LLVM places it right either way. A comptime assert cannot see
  this: the type's alignment is correct and only the address is wrong. `Layout.take` checks the
  address at run time and halts. Found on 2026-09-23, when a new static moved a conformance fixture
  off its boundary. The lint's static-alignment rule, pepegrillo's, reports a static that omits it.
- Write all prose in **simple English**, in active voice, with plain words: short sentences with
  one idea each, terms defined before use, lists for list-like content, no metaphors. Name what
  literally happens. Write it in ASD-STE100 Simplified Technical English too: descriptive sentences
  of 25 words or fewer and procedural ones of 20 or fewer, one topic in each sentence, simple
  tenses, one word for one meaning, no -ing form used as a noun or a modifier, and no noun cluster
  of more than three words.
- **No mannered prose.** Say the thing plainly and stop. No flourishes, no sentence inversions for
  effect, no dramatic fragments, no "not X, but Y", no personifying code, no calling a thing "the
  point" or "the whole reason". A comment explains what the code does and why; it is not written to
  be admired. This rule covers source comments, doc comments, `docs/`, README files and commit
  messages alike.
  One name per thing, and it is the name in the code.
- Every Markdown file is GitHub-flavored Markdown and must render on GitHub as written: real
  list markers only (no bare `3b.` lines), pipes inside a table cell escaped as `\|`, fenced
  code blocks with a language, no definition lists, no LaTeX.
- A number that was recalled and not measured or read from a source says so where it appears.

### Commits

- A commit message is a Conventional Commit: `type(scope)!: description`, with the scope and the
  `!` optional. The type is one of `feat`, `fix`, `docs`, `test`, `refactor`, `perf`, `build`,
  `ci`, `chore`. Scopes track the module graph: `core`, `linux-shared` (the module `linux_shared`,
  since a scope holds no underscore), `uring`, `kqueue`, `epoll`, `reactor`, `xdp`,
  `conformance`, `adapter`, `bench`, `tools`. A scope outside that set is a warning.
- The description is imperative, starts with a lowercase letter, and ends without a period. The
  subject line stays at or under 72 columns.
- Exactly one blank line separates the body from the subject. A body line stays at or under 100
  columns, and the body stays at or under 3 paragraphs and 100 words. The diff shows the what,
  so the body says why. Reasoning that outlives the commit belongs in `docs/`.
- Mutation results belong in the body when a commit adds or changes a check. Measured numbers
  belong in the body of a `perf` commit, with the workload's name.
- Stage by explicit path. Never `git add -A` and never `git add .`
- **A commit message carries no `Co-Authored-By` trailer.** Camilo ruled it out on 2026-09-21,
  and this rule overrides any tool or harness that asks for one. `tools/commit_lint.zig` strikes
  the key from `trailer_keys`, which makes such a paragraph count as body: that refuses a message
  whose body is already at 3 paragraphs and passes a shorter one, so the linter deters the trailer
  and does not refuse it. Refusing it needs a forbidden-trailer rule the pinned pepegrillo does
  not have. Commits up to `fd153c5` carry the trailer, and they keep it: history is not rewritten,
  and `main` is not force-pushed to remove it (ruled 2026-09-26).
- **A commit message is written as Camilo, its author.** Where it needs a person, it says "I" and
  "my". It never speaks to Camilo, never says "the owner", and uses simple English.
- **A commit message and a pull request description name no AI tool.** They carry no
  `Claude-Session` trailer and no "Generated with" line. Camilo ruled it on 2026-11-21, and this
  rule overrides any tool or harness that asks for one.
- **A comment, a review, a reply or an issue that a session posts on GitHub names no AI tool.**
  The one exception is a cloud session whose harness ends each comment with such a line: that
  session posts its comment with the line (ruled 2026-11-21).

### Parallel sessions

Several sessions work on rotor at once. Camilo approved these rules on 2026-09-22, after one
day in which two sessions shared the main checkout and main moved nine commits under a session that
was about to push.

1. Each session works in its own worktree under `.claude/worktrees/`. The main checkout,
   `/Users/camilo/Projects/c4milo/rotor`, is only for pulling. Do not edit or commit there.
2. Before you edit a file, check the other worktrees for uncommitted edits to it: run
   `git worktree list`, then `git -C <worktree> status --short` for each. If they overlap, message
   that session before you touch the file.
3. Before you push to main, run `git fetch origin && git rebase origin/main`, run `zig build test`
   again, then run `git push origin HEAD:main`. Never force-push.
4. Never edit, commit in, reset or remove another session's worktree. Remove a worktree only when
   no session uses it and it holds nothing uncommitted or unpushed. Save uncommitted work as a
   commit on its branch first.

## Layout

- `build.zig` stays short: build options and the module graph. Helpers belong in `build/`.
- `src/rotor/rotor.zig` is the public module, the only one a dependent package can name. Its `Loop`,
  `Registry` and `Remote` wrap the host's backend and carry exactly the surface of
  `src/core/surface.zig`. Its generic `Reactor(Loop)` is the reactor of decision 33.
  `Reactor(Loop)` holds a `Loop` and the reactor's state, and `src/rotor/rotor_reactor.zig` holds
  its functions. `Reactor` of any other type is a twin's, the module `reactor`'s `Reactor`. Nothing
  else of a backend is API (decision 1, "The public module").
- `src/<module>/` is one Zig module, declared in `build/modules.zig` with its imports listed. A
  module can only `@import` what the build gives it. The graph is in decision 1: `core` imports
  only `assertion_options`, the class A switch of decision 8 that `build/modules.zig` generates, an
  edge Camilo approved on 2026-09-24; `linux_shared` imports `core`; `uring` and `epoll` import `core` and `linux_shared`, an
  edge Camilo approved on 2026-09-23, and `kqueue` imports `core`; `reactor` imports `core` alone,
  and no backend imports `reactor` (decision 33, edges Camilo confirmed on 2026-11-10); the public
  module `rotor` imports `core`, `reactor` and every backend, because on Linux it falls back from
  `uring` to `epoll` (decision 20) and its `Reactor(Loop)` holds the reactor's state; `xdp`, AF_XDP
  for datagrams, imports `core` and `linux_shared`, and the public module imports it for
  `rotor.xdp` on Linux (decision 36, edges Camilo ruled on 2026-12-02); nothing imports `bench`. There is no `adapter`: decision 22 built one and removed it on 2026-11-05.
  `conformance` imports `core`, `reactor` and the backend under test, which the build hands it as
  its `backend` import, so one suite tests every backend, and the reactor over each (decision 10).
  It also imports `xdp`, for the AF_XDP scenarios, which skip off Linux (decision 36, amendment of
  2026-12-02).
  `core`, `linux_shared`, `uring`, `kqueue`, `epoll`, `reactor` and `xdp` exist today. `bench/` sits
  outside `src/` and outside the graph; `build/bench.zig` wires it, and `build/bench_work.zig` gives
  `bench/work/work.zig` the `reactor` import for the reactor's rows.
- Each module owns its `constants.zig`. A limit two modules share belongs in
  `src/core/constants.zig`. A comptime assert stays with the constant it pins.
- **A file two backends need, that names no kernel type, lives in `core`.** `kqueue` and `epoll` are
  both readiness backends, so the waiters table, the mailbox rings, the errno map and the offload's
  ring carving are `core`'s and each backend re-exports what a caller reaches. A file whose calls
  take a `*Loop`, or that names the target's own kernel types, stays in the backend: `core` would
  have to be generic over the loop to hold it. A file both Linux backends need, that names Linux's
  types and takes no `*Loop`, lives in `linux_shared`.
- Tests belong in the file they test.
- `tools/` is developer tooling, run by `zig build lint` and never linked into the library. Its
  rule implementations come from pepegrillo, a lazy package in `build.zig.zon`; `tools/` holds
  rotor's configuration of each rule.
- `proofs/` holds the Lean proofs, a Lake project outside the Zig build's module graph.
- `spec/tla/` holds the TLA+ models, one directory a model, which TLC checks through
  `tools/tla.zig`. A configuration under a model's `mutants/` breaks the model on purpose and must
  fail.
- `examples/` holds complete programs that import the public module as a dependent package does,
  and `examples/consumer/`, a project of its own whose `build.zig` holds the README's lines.
  `zig build test` runs each program, against its checker in `tools/` when it has one
  (`tools/echo_check.zig`), builds the consumer with a nested `zig build`, and requires every Zig
  block of the README and the guide to be an excerpt of one of these files
  (`tools/readme_examples.zig`). The Linux gate runs the programs with io_uring and with epoll. So
  a page cannot show code that stopped compiling, stopped working, or drifted from what runs.
  `build/examples.zig` wires them.
- `docs/` is the design set. `bench/` will hold the harness, the cost probes of
  `docs/costs.md`, the pinned versions of what rotor is measured against, and the committed
  results with the machine and kernel beside them.

## Ask before

- Changing a named limit, or the size or layout of a hot structure.
- Adding a dependency. The library has none; pepegrillo is tooling.
- Weakening an assertion or an invariant to make a test pass, or moving an assertion to a
  slower class outside the thresholds of decision 8.
- Adding a file to decision 7's list of hot files.
- Adding an edge to the module graph.
- Building anything decision 2 leaves out of version one.

## Commands

- Build: `zig build`. `-Drelease` builds ReleaseSafe; ReleaseFast and ReleaseSmall are not
  offered, because assertions stay on in production.
- Lint: `zig build lint` — cognitive complexity over `build.zig`, `build`, `src`, `tools` and the
  files `build/examples.zig` lists as `sources`, then the `tools/lint` rules: heap, determinism,
  unbounded-loop, relative-import, markdown, file-length, magic-numbers, defer-order,
  unreleased-acquire, static-alignment, global-state, undefined-fill and standard-terms. A
  canary tree in `build/lint.zig` proves every rule runs. global-state refuses a container-level `var` under `src/`
  that is not `threadlocal`, outside the tests and `src/rotor/rotor_choice.zig`, the one value a
  process shares by design (non-negotiable 4, decision 20). undefined-fill refuses a function's
  local array set to `undefined` under `src/`, which ReleaseSafe fills on every call, unless its
  length is a number of at most 8, its declaration shows it under 64 bytes, or its configuration
  names it as a cold path. It is pepegrillo's rule since 2026-09-30, and a file's tests, which it
  does not read, begin at `const testing = std.testing;`.
- Test: `zig build test` — the lint, every module's unit tests, the conformance suite (which
  skips on a host its backend cannot run on, and runs a second time with every harness loop given a
  50 µs spin budget through `ROTOR_CONFORMANCE_SPIN_NS`, decision 13), the conformance suite once
  more with each reaped batch shuffled from a seed (`-Dshuffle-seed=N`, 1 by default; decision 10,
  amendment of 2026-11-06), the halt check, the tools' own tests, the bench
  executables' compile, every example built and checked, the hook check and the format check. Every change passes it before it
  is committed. It passes on a Linux host too, where the kqueue suite and its halt scenarios are
  not built, because that backend names libc's kevent types.
  `zig build test-<module>` and `zig build test-tools` run one target alone. The conformance
  suite's seeded program of three libraries on one loop (`conformance_program.zig`) reads two
  variables: `ROTOR_CONFORMANCE_SEED` replays one seed first, and
  `ROTOR_CONFORMANCE_SOAK_SECONDS` runs seed after seed for that many seconds, a soak.
- Docker limit: the Linux, race and stress gates below fail at the time limit of
  `tools/docker_limit.sh`, and name the executable that hung.
- Linux gate: `zig build test-linux && bash tools/linux_test.sh`. The build step compiles every
  module's test executable that runs under Linux, and the io_uring probe `tools/uring_probe.zig`,
  for Linux on the host's CPU architecture into `zig-out/linux/`, and runs none of them. The
  script runs them in Docker with `seccomp=unconfined`, the probe first, and stops at the first
  failure. The two epoll executables, `epoll` and `conformance-epoll`, run under Docker's default
  seccomp profile instead, which refuses io_uring: that is the environment decision 20 exists for.
  `rotor`, the public module's tests, runs both ways, because the module chooses io_uring or epoll
  by what the kernel allows, and each run takes the other branch. The run with io_uring is also the
  only one that shows a process that requires epoll running epoll where the kernel gives a ring
  (decision 23). `conformance-uring` and
  `conformance-epoll` run a second time with a spin budget, as `zig build test` runs the host's,
  and a third time shuffled, as `conformance-uring-shuffle-seed-N` and
  `conformance-epoll-shuffle-seed-N`. `conformance-uring-xdp` and `conformance-epoll-xdp` hold the
  two suites' AF_XDP scenarios alone (decision 36, step 3), and they alone get `NET_ADMIN`, `BPF`
  and `SYS_ADMIN`. There a scenario that may not make a namespace fails, and does not skip. The
  epoll one keeps the default seccomp profile.
  Each example then runs both ways too, against its checker when it has one. It prints the kernel release the container sees, because decision 2 sets the floor at
  Linux 6.17, and the probe exits non-zero naming the first feature of that record's table that
  the kernel lacks. Last, the script runs the halt check, built for Linux, on the scenarios a Mac
  cannot prove (`tools/halt/*_linux_scenarios.zig`) and on the canary: uring's with
  `seccomp=unconfined`, epoll's under the default profile. `zig build test` does not run it: it
  needs Docker.
- Race gate: `zig build test-race && bash tools/race_test.sh`. It builds the `kqueue`,
  `conformance-uring` and `conformance-epoll` test executables with ThreadSanitizer for Linux with
  glibc into `zig-out/race/`, and the script runs them in Docker. Those are the suites that start a
  thread: the mailbox rings and the sleep flag (decision 12, point 6), two loops posting through
  the registry, an offload's worker beside a loop, and the post storm of `conformance_storm.zig`:
  a peer loop and three remotes post while the target runs pollers, records and tasks. ThreadSanitizer
  reports each race once per run, so a race that an earlier suite also reaches is reported there
  and not again by the storm. A clean run is evidence and not a proof, because a sanitizer reports the
  interleavings that ran. It has its own target and image because the sanitizer's runtime needs a
  dynamic glibc, and it cannot be built on macOS at all. `zig build test` does not run it: it
  needs Docker. It does require the compile, through `zig build test-race-compile`, because this
  is the only step that builds the `kqueue` module for Linux, and a Darwin-only socket option
  reached CI once because nothing in `zig build test` did.
- Stress gate: `zig build test-linux && bash tools/stress_test.sh [rounds] [copies] [busy]`. It
  runs the `uring` test executable in Docker, 16 copies at a time beside 16 loops that only spin,
  for 100 rounds by default, and fails when one run fails. Under load the kernel can end a wait for
  one completion before that completion is in the ring, and only such load shows it (decision 6,
  amendment of 2026-11-06). `zig build test` does not run it: it needs Docker and takes minutes.
  Added on 2026-11-06 by Camilo's ruling.
- Linux benchmarks: `zig build bench-linux` builds the io_uring benchmarks of `bench/uring/` for
  the Linux gate's target into `zig-out/linux-bench/`, each twice: `_safe` in ReleaseSafe, and
  `_fast` in ReleaseFast, which exists only there, for decision 8's experiment. It runs none. A
  number measured in the `orbstack` virtual machine fills that column of `docs/costs.md` and no
  other; Camilo named it a machine on 2026-09-20, and that file says what the column may and
  may not carry.
- Halt check: `zig build halt-check` — every scenario of `tools/halt/` must reach its violating
  statement and die by a signal, and the canary's scenarios must not. The Linux gate runs the
  `*_linux_scenarios.zig` files instead.
- AF_XDP (decision 36): `bash tools/xdp_probe.sh` runs the probe that record rests on, and
  `bash tools/xdp_check.sh` runs `rotor.xdp` on a veth pair through `rotor.Loop` with the public
  API alone, once on io_uring and once on epoll. Each runs as root, needs iproute2 and ethtool,
  and adds a device to the host, so no gate runs either. `zig build test` runs their unit tests,
  and the halt check runs `tools/halt/xdp_scenarios.zig`. The conformance scenarios of
  `src/conformance/conformance_xdp.zig` make a veth pair in network namespaces of their own: each
  suite runs them, and they skip without `CAP_SYS_ADMIN`, as for a user or in a gate's container
  without the capabilities. The Linux gate runs them with the capabilities.
- Format: `zig build fmt`.
- Guide: `zig build guide` — installs pepegrillo's performance method to
  `zig-out/docs/performance/` (`build/guide.zig`). It builds nothing, and
  `zig build test` does not run it.
- Proofs: `zig build proofs` — `lake build` in `proofs/`, the Lean proofs of the timer heap and the
  timer lifecycle. It needs the Lean toolchain `proofs/lean-toolchain` names, which `elan`
  installs, so it is a step of its own and not part of `zig build test`. A change to a function a
  model mirrors changes the model in the same commit; `proofs/README.md` lists the models.
- Compile-fail check: `zig build test-compile-fail` builds each program of `tools/compile_fail/`,
  and each must fail to compile with the message its record states. Decision 28's cases are a
  library that calls `tick`, `drain`, `deinit`, `cancel_all` or `discard_tasks` through a
  `SharedLoop`. Decisions 29, 30, 32 and 33 add cases of their own, such as a twin that lacks a
  name of the port. `zig build test` runs it.
- Models: `zig build tla` — TLC over every configuration under `spec/tla/`, through pepegrillo's
  `tla` tool. `spec/tla/wake/` models the sleep handshake of decision 12, point 6, and decision 18:
  its configurations must hold, and each mutant, which breaks one step of the handshake, must fail.
  `spec/tla/heartbeat/` models the order of the heartbeat's stores and loads of decision 28, and its
  three mutants must fail. It is the only proof of the watch's second load of the stamp, by
  Camilo's ruling of 2026-11-06. It needs Java 11 or newer, and fetches the TLC release `tools/tla.zig` pins, checked against its
  SHA-256, so it is a step of its own and not part of `zig build test`, which only compiles the
  tool. A change to the handshake changes the model in the same commit.
- Continuous integration: `.github/workflows/ci.yml` runs on every push to `main` and every pull
  request, on two kinds of GitHub-hosted runner: Linux on x86-64 and Linux on arm64. No job runs
  on macOS: Camilo took those jobs out on 2026-12-23, because GitHub rarely has a free macOS
  runner. **So no job runs the kqueue backend.** Before you land a change that kqueue can see, run
  `zig build test` and the macOS call gate below on a Mac. Each job is the command a developer runs
  by hand: `zig build test`, the Linux gate, the race gate and the call gate on both processors;
  `zig build proofs` and
  `zig build tla` on x86-64 Linux; and `zig build lint-commits` on a pull request. The comparison
  against libuv and libxev, held to `bench/baseline/echo.txt`, runs on both only when started
  by hand: its nightly run is paused since 2026-12-26. The cost probes run only
  by hand, on x86-64. Zig is downloaded from
  ziglang.org by `.github/actions/zig`, Lean from its GitHub release and TLC from the tlaplus
  release, each checked against a pinned SHA-256; no third-party action runs. GitHub's own
  `actions/cache` keeps the Zig tarball, checked against its SHA-256 on every run whatever its
  source, and Zig's package cache, between runs; the download gives up on a stalled transfer and
  tries again (2026-10-01, after one stalled a job for its whole 15 minutes). **No number from CI enters `docs/costs.md`**: those runners are neither named nor quiet,
  and rule 1 of that file stands.
- Call gate: the kernel calls rotor's echo servers make per echo, held to
  `bench/baseline/calls.txt`. On a Linux host: `zig build bench-echo`, then three rounds of
  `sudo SECONDS_PER_RUN=1 BIN=zig-out/bin sh bench/calls/count_calls.sh > calls-N.md`, then
  `./zig-out/bin/calls_gate bench/baseline/calls.txt calls-1.md calls-2.md calls-3.md`. A count
  moves far less with load than a time, so this is the speed check CI runs on every change. Its
  ceilings come from GitHub's runners, and the baseline's header says how each was set; a count that
  moves with timing is held only against a change of about one call per echo. On macOS, with no
  root: three rounds of `SECONDS_PER_RUN=1 sh bench/calls/count_calls_macos.sh > calls-N.md`, then
  the gate with `bench/baseline/calls-macos.txt`. It counts all the Unix calls and Mach traps of the
  server's process, which `bench/calls/task_calls.zig` reads, and not which calls they are. Added on
  2026-10-31, with ceilings from six runs on GitHub's macOS runners the same day.
- Cost gates: `src/conformance/conformance_cost.zig` bounds what the loop's own work costs — a
  poll, one fire of a repeating timer, one operation of a batch submit — so a path that becomes
  slow fails `zig build test` on both backends. The 12 µs polling park of 2026-09-22 is why: every
  correctness scenario passed while it was there. Each bound is checked against the best of twenty
  attempts, because other work makes a run slower and never faster, and sits an order of magnitude
  above what was measured. A bound that proves flaky is raised deliberately with the number beside
  it, never retried until it passes.
- Instruction gate: `zig build work-gate` counts rotor's own instructions per iteration of each
  workload of `bench/work/work.zig` (a `Loop.post` round trip, a post-operation round trip, a timer,
  a batch of 32 timers, a tick that blocks) and holds them to `bench/baseline/work.txt` within 2
  percent. The loops never sleep, so the count is the same on every run whatever else the machine
  does, and a tolerance of 2 percent catches what the cost gates' factor of ten cannot. It counts
  with `/usr/bin/time -l` on macOS and Valgrind's cachegrind on Linux, and the programs are built
  for the baseline processor so every machine of an architecture counts alike. `zig build test`
  runs it and skips where there is no counter: GitHub's macOS runners reported no instructions, and a
  Linux host without Valgrind has none. CI's Linux runners install Valgrind and run it on every
  push. A count under the baseline by more than the tolerance passes and asks for a lower
  baseline, so a gain is kept. Added on 2026-09-30, after a fill of `undefined` arrays that took a
  quarter of a tick's own cycles passed every other gate.
- Commit messages: `zig build hooks` once after cloning points `core.hooksPath` at `.githooks`;
  `zig build lint-commits` checks `origin/main..HEAD`. `.githooks/pre-push` is a copy of
  pepegrillo's hook, and `zig build test` fails when the two differ.
- Tooling: the first build fetches pepegrillo. After a bump with `zig fetch --save=pepegrillo
  git+https://github.com/c4milo/pepegrillo#<commit>`, confirm `.lazy = true` is still set in
  `build.zig.zon` and copy the new hook. `zig build --fork=<pepegrillo checkout>` builds against
  a local pepegrillo.

## Milestones

Each milestone ends with a gate that runs in `zig build test`, and with a report of the
measured numbers, the losing ones included.

Camilo's order, given on 2026-09-19: finish the implementation first, and benchmark at the end.

- Milestone 1: `core`, with seeded property tests, and the `uring` backend. Gate: the
  conformance suite and the fabricated-completion tests pass under Linux
  (`bash tools/linux_test.sh`), and the halt check passes.
- Milestone 2: the `kqueue` backend (decision 12). Gate: the same conformance suite passes on
  macOS.
- Milestone 3: measurement. The cost probes of `bench/costs/` fill `docs/costs.md` for both
  machines, and decision 8's experiment is run and reported.
- Milestone 4: the harness and the comparison. A candidate is run several times, alternating with
  the others so drift hits them equally, and a row carries the spread beside the median: one run
  of one candidate is not evidence, and `bench/alternatives/README.md` records the experiment that
  showed it. That file also records what each candidate holds per connection, because a
  comparison that does not match those is measuring the sizing.
  `zig build test-bench-echo` is the gate: the echo workload end to end against rotor's server.
  `zig build bench-echo` builds the servers and the runner; `zig build bench-alternatives` adds
  the pinned libuv and libxev; `./zig-out/bin/echo_runner` runs the comparison, and
  `--workload storm` runs the accept storm against the same servers. Echo at N connections with
  4 KiB and 64 KiB payloads, sequential and random O_DIRECT reads and writes, timer churn, accept
  storm; **on 1 core**, by Camilo's ruling of 2026-09-21; one cross-core message on its own.
  Throughput and p50, p99, p999.
  libuv, libxev, `std.Io.Uring` and `std.Io.Threaded` pinned by version
  (`bench/alternatives/README.md`), in the same harness, in the same run, the losing runs
  included.
  **The bar on macOS is parity or better**, by Camilo's ruling of 2026-09-22 with that day's
  amendment of decision 2: rotor is at least as fast as libuv and libxev on every workload here.
  Each candidate runs the cheapest mode it offers, and a row names the mode, so a win is not a
  matter of how an alternative was driven.

## Where the work stands

Camilo accepted the decision records for implementation on 2026-09-19 without ruling on their
open questions, so the implementation follows the proposed answer to each. Decision 10 dropped
the simulator.

Milestones 1 and 2 are done. `core`, `uring` and `kqueue` pass one conformance suite: `uring` under
Linux in Docker, `kqueue` natively on macOS. The halt check and the race gate pass. Registered
descriptors and provided buffers are built, and no speed claim is made for either yet.

The `epoll` backend of decision 20 is **built**, as of 2026-09-22, and passes the conformance suite
in Docker under the default seccomp profile, and the race gate. No speed claim is made for it: it
exists so rotor runs where io_uring is refused, and the comparison gains no row. **The public module
falls back to it**, by Camilo's ruling of 2026-09-22 on decision 20's open question 5: a process
asks the kernel for an io_uring ring once, runs epoll where it is refused, and `rotor.backend()`
reports which. **A process may name its backend first**, by Camilo's ruling of 2026-10-12 (decision
23): `rotor.require_backend` stores the choice before anything else asks and never falls back, and
`Loop.wait_descriptor` names what a program that sleeps in a wait of its own holds in that wait, the
loop's kqueue or epoll instance, and is null on io_uring. That record's open questions say what the
descriptor does not report. Building the epoll backend found four things outside it, which decision
20 lists: a kqueue
poll trigger left set, the second half of decision 18's teardown order, a SIGPIPE check no Zig test
could see, and halt scenarios a Mac cannot prove for a Linux backend. Building the fallback found a
fifth: the public module's `register_descriptors` and `register_buffers` did not compile for Linux,
because nothing there named them.

Every row of decision 2's scope table is built. Camilo added posts between processes to it on
2026-09-25 with decision 21, loops in several processes that post to each other through shared
memory, and it was built the same day; crossing a process measured as costing a message nothing on
`mac`, `orbstack` and `github`. Every other decision record
has code,
except five: decision 16, which Camilo declined on 2026-09-24; decision 22, the std.Io adapter,
which was built to its step 3 on 2026-11-05 and removed the same day by Camilo's choice, with its
check 1, row C26; decision 17, which is proposed and names a component this
repository does not hold; decision 31, which is accepted and not built; and decision 34, which
Camilo accepted on 2026-11-11 and which names a package outside this repository, `tejedor`. Decision 13 Camilo accepted on 2026-09-24,
after its idle case was measured, with the spin budget off by default, and it was built the same
day: `spin_budget_ns` in a loop's options, and `core/spin.zig`. The cost probes cover every
row of `docs/costs.md` that either machine can measure.

**Decision 33 split rotor into a core and an optional reactor.** Camilo accepted it on 2026-11-10,
and its steps 1 to 5 were built on 2026-11-11 and released as v0.11.0 the same day. `rotor.Loop` keeps 28 names. The module `reactor`
holds records, pollers, tasks, scheduling groups, cross-core calls and `SharedLoop`.
`rotor.Reactor(rotor.Loop)` holds a `rotor.Loop`, and a twin runs under the reactor through the
port's 8 names (`examples/twin.zig`). The work gate's `call` row rose by 16 to 63 instructions on
arm64, which Camilo accepted that day. Each other reactor row counts at or below v0.10.0.

**v0.12.0 was released on 2026-12-02.** It names the io_uring backend `.io_uring` in
`rotor.Backend`, in place of `.uring` (decision 20, amendment of 2026-12-01), and lets a datagram
socket share its port with `DatagramOptions.reuse_port` (decision 15, amendment of 2026-11-25).

Decision 18's caller-supplied offload is built, on Camilo's ruling of 2026-09-21 that brought it
ahead of measurement. On kqueue a loop's `file_policy` is `refuse` by default, so **a file operation
there now needs a policy named at init**: a caller that wants the old inline behaviour asks for
`blocking`. `Remote` was built on 2026-09-22: `post` for a thread that has no loop, one per
backend, exported from `src/rotor/rotor.zig`. Decision 4 records what it settled.

The `mac`, `orbstack` and `github` columns of `docs/costs.md` were filled on 2026-09-22;
`bench/results/` holds the runs. `github` is a GitHub-hosted x86-64 runner, added as a named
machine that day: the only x86-64 this project has measured on, filled by a CI job started by hand,
and replaced whole rather than cell by cell because the pool gives whichever processor it has. On
it decision 8's experiment is decidable, where `orbstack`'s 25 percent noise had swallowed it:
ReleaseSafe costs 9 to 10 percent against ReleaseFast, which is the upper bound over every class
and every safety check. Class A's own share was measured on 2026-09-24 with the switch that record
asks for: on the `nop` path on an EPYC 7763, 1.3 to 2.6 percent at batch 32 over five runs, median
2.1, against a threshold of 2; on the echo workload, less than the noise on three processors. Camilo
ruled the same day that the echo clause decides: the question is closed for io_uring, and no
assertion moves. On epoll class A also cost less than the echo workload's noise, which closes it
there; kqueue is not measured.
The `linux` column is the deployment target, needs a machine of the family stompy builds for, and
that machine is not named. Milestone 4's comparisons ran on `mac` on 2026-09-22
(`bench/results/`, read in `bench/alternatives/README.md`): rotor and libuv are level on echo;
decision 18's offload puts rotor level with libuv's pool on the file rows, where inline is a
quarter of both; and the cross-core row, rotor's loss by four times, was a 12 µs kernel park on
every polling `kevent`, removed the same day (decision 12, point 6): rotor posts in 2.0 µs there
against libuv's 1.5. On 2026-09-25 a polling tick with nothing to ask the kernel stopped making its
call, and on a quieter `mac` rotor's cross-core rate rose 17.9 percent, past libxev and 16 percent
behind libuv (decision 12, point 6). On 2026-09-26 a tick that blocks stopped carrying a timeout, and
on 2026-09-27 the rate rose 5.2 percent more, 10 percent behind libuv (decision 12, point 7). On
2026-09-29 a tick stopped doing about a third of its own work per message (decision 12, point 6). On
three of GitHub's macOS runners the rate rose a median 4.8 percent, and rotor went from 8 to 10
percent behind libuv there to 4 to 7; the change landed on that evidence by Camilo's ruling of that
day. The same day Camilo ruled that a loop may also post
with a call, `Loop.post`, that takes no operation and makes no event (decision 4, its amendment of
that day), and `rotor_post` sends each message with it. On `mac` on 2026-11-03, at a load of about
3, rotor's cross-core rate was 17.9 percent higher at `b2825d7` than at `7bce4d2`, the tree before
the first of them, and 1.4 percent behind libuv (`bench/results/crosscore-main-mac-2026-11-03.md`). On 2026-09-30 a timer's delay began to run
from `now_ns` as the caller saw it, as libuv's and libxev's run from the loop's cached time
(decision 14, rule 6): at 4,096 one-shot timers on `mac`, rotor went from 2.36 to 3.55 million fires
per second, past libxev's 3.03 million, and its p50 lateness from 557 to 95 µs, against libxev's
263. The load
mark of 2026-09-22 was tripped by the harness's own load, and `bench/harness/other_work.zig` replaced
it the same day with a reading of the machine's busy CPU in a pause before and after every run. The
io_uring comparison waits on the `linux` machine.

The echo comparison measures **1 core only**, and there are no skewed rows. Camilo ruled it on
2026-09-21 and decision 19 records it, amending decision 4. The reason: neither libuv nor libxev
spreads TCP load across cores on kqueue, and libuv declines the capability there on purpose
(`bench/alternatives/README.md`). `echo_runner` takes no `--cores`, `report.zig`'s `Load` has one
value, and `rotor_echo` keeps `--cpu` and `--loops` for a person running it by hand.

**The `mac` machine is busy.** An attempt on 2026-09-20 met a load average of 30 from another
project's CBMC run, and was not recorded: `orbstack` runs on this machine's cores, so its numbers
are only as quiet as this machine is. GitHub's hosted macOS runners were tried as a stand-in on
2026-09-24 and were no quieter: the cross-core comparison's rounds spread by 9 to 96 percent there.
On 2026-09-27 four echo comparisons on them disagreed on 134 of 160 rows, with other work busy on
all three processors. Four more with Spotlight's indexing turned off disagreed on 138, so the echo
baseline holds no section for them (`bench/results/echo-github-macos-2026-09-27.md`). They are not a named machine, and kqueue is
measured on `mac` when it is quiet. The one exception is the change of 2026-09-29 above, which
Camilo let land on paired before-and-after rounds there while `mac` was busy.

A number is taken on an idle machine. The first attempt on 2026-09-20 was made at a load average
of 46 and was thrown away.
