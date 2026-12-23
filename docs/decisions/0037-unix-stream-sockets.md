# 37. Unix stream sockets

Status: **accepted and built** on 2026-12-23. Camilo asked for Unix sockets that day, and accepted
the choices under "Rulings" when he asked for the merge.

## Why this extends decision 2

Decision 2 left Unix sockets out because nothing had asked for them. Now a consumer does. A
PostgreSQL client that does its I/O through rotor must connect to a server of the same host by its
path, such as `/var/run/postgresql/.s.PGSQL.5432`, as other PostgreSQL clients do.

The client needs a connect. A server, and the client's own tests, need a listener. After the
connect, a Unix stream socket behaves as a TCP socket, and `accept`, `receive`, `send`, `shutdown`
and `close` already take any stream socket.

## The decision

One kind of `Operation`, one address type, two calls of `sync` and two result codes:

```zig
pub const ConnectUnix = struct { socket: Descriptor, address: *const UnixAddress };

pub const UnixAddress = struct {
    pub fn init(socket_path: []const u8) InitError!UnixAddress;
    pub fn path(address: *const UnixAddress) [:0]const u8;
};

pub fn open_unix_socket() SocketError!Descriptor;
pub fn listen_unix(address: *const UnixAddress, options: UnixListenOptions) UnixListenError!Descriptor;
```

1. **`UnixAddress` is not a family of `Address`.** `Address` is 24 bytes, and the metadata of each
   datagram holds two. A path takes 108 bytes on Linux. A larger `Address` would make every datagram
   pay for a path that no datagram uses.
2. **A path is copied, and checked where it enters.** `init` refuses a path that is empty, too long
   or holds a zero byte, with an error, because a path often comes from a configuration file.
3. **A connect never waits.** The kernel ends it at once with an answer. The one case where it could
   wait is a listener whose queue of connections is full, and "A full queue" says what happens then.
4. **Two codes join `Code`, at its end**: `file_not_found` (ENOENT) and `access_denied` (EACCES). A
   client tells its user which of three things went wrong: no server ran at the path, a server
   ended and left its file, or the user may not connect. Only `connect_unix` gives the two codes.
5. **rotor removes no file.** A bind creates the socket's file, and `AddressInUse` answers any file
   already there. To remove the file of a dead server, a program must first know that the server is
   dead. rotor cannot know it, so the program removes the file.

## A full queue

What each kernel does with a connect to a listener whose queue is full, on a socket that does not
block:

| kernel | what a connect gets | source |
|---|---|---|
| Linux, `connect(2)` | EAGAIN, and no connect is in progress | read off a run, 6.18.44, 2026-12-23 |
| Linux, io_uring | EAGAIN at once | the same run |
| macOS | ECONNREFUSED | recalled; the conformance suite holds it on the macOS runner |

On a socket that blocks, io_uring did not end the connect until the listener accepted (the same
run). Recalled: an io-wq worker thread sleeps in the connect for that time, a hidden thread for each
connect.

epoll cannot wait for room. Linux reports a Unix socket that is not connected as writable
(recalled), so a wait for readiness ends at once each time.

So `open_unix_socket` opens a socket that does not block, on io_uring too, and a full queue is
`would_block` on both Linux backends. The caller connects again when it chooses, with a `timer` for
example. io_uring's receive and send wait on such a socket as they do on one that blocks: a
receive with no bytes to take waited in the run above, and the conformance suite sends 4 MiB each
way. The io_uring reap does not retry this EAGAIN, because 16 retries in a row find the same queue.

## What it costs

- **A loop's `Tables` grows by 136 bytes**, from 2,576 to 2,712: `Statistics` keeps a sampled count
  and its latency buckets for each kind.
- **No slot and no event grows.** The slot holds the address of the `UnixAddress`, as a `connect`'s
  holds the address of its `Address`.
- **`Loop.memory_bytes` does not change.** The kernel's form of the address is 110 bytes on Linux,
  and io_uring reads it while `io_uring_enter` runs. It uses the submission entry's datagram
  scratch, which is larger. One entry is one operation, so no datagram needs that scratch.
- **The tick counts what it did.** The io_uring flush gained the conversion of a second address, and
  the compiler then stopped inlining the tick's enter: about 60 instructions a tick. Both
  conversions are now in a `noinline` function, and each row of the instruction gate is within its
  tolerance again (`docs/hot-path-ledger.md`, row H10).

## Alternatives

1. **A third family of `Address`.** One `connect` would serve every socket. `Address` would grow from
   24 bytes to at least 112, and each datagram's two with it.
2. **An `Address` that points at the path.** It stays small. But `Address` is a value that a program
   copies and keeps, and a pointer inside it would need the path to live as long as every copy.
3. **A union in `Connect`**: `address: union { ip: *const Address, unix: *const UnixAddress }`. It
   needs no new kind and no 136 bytes. It changes each `connect` that a program writes out today,
   and a backend would branch on it inside one kind.
4. **A synchronous `sync.connect_unix(path)`.** It needs no new kind. It blocks the thread when the
   queue is full, and it gives a program a second way to connect, with no deadline and no event.

## What stays out

- Unix datagram and sequenced-packet sockets. No consumer asks.
- Linux's abstract names, whose first byte is zero. macOS has none.
- Descriptors and credentials in control messages.
- **Who the peer is**: `SO_PEERCRED` on Linux and `getpeereid` on macOS. A client could check the
  user of the server it reached. The PostgreSQL client said that it is useful and not urgent.

## Rulings, 2026-12-23

Camilo accepted three choices that `CLAUDE.md` leaves to him:

1. The kind `connect_unix`, which changes every backend and every twin.
2. The 136 bytes of `Tables`.
3. The two codes. A program that switches over every `Code` with no `else` must name them.

## How it is checked

- `src/conformance/conformance_unix.zig` runs on each backend: bytes both ways and the end of the
  stream; a client that sent and closed before the accept; 4 MiB each way through full buffers; no file, a stale file and a taken path; a full queue;
  four paths in one batch; and the longest path.
- Unit tests cover the path's limits, the kernel's form of it on each system, and each errno map.
  EACCES is checked there alone, because root ignores permissions and the Linux gate runs as root.
- `tools/halt/core_scenarios_unix.zig` has a scenario for each assertion a caller can reach.
