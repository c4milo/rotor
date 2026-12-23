//! `Operation`, what the caller hands `submit` (decisions 1 and 2). `Kind` is a closed union: an
//! operation outside version one's scope does not compile, and a backend that does not handle a
//! kind fails its exhaustive switch.
//!
//! Every buffer and every `Address` an operation names belongs to the loop from `submit` until
//! the operation's final event is reaped (decision 5, rule 3). A buffer of a provided-buffer group
//! is the exception: it becomes the caller's at the event that names it, and the loop's again at
//! `give_back_buffer` (decision 5's amendment to rule 3).
const std = @import("std");
const assert = std.debug.assert;
const assert_class_a = @import("assertion_class.zig").assert_class_a;
const constants = @import("constants.zig");
const datagram = @import("datagram.zig");
const BufferGroup = @import("buffer_group.zig").BufferGroup;
const UnixAddress = @import("unix_address.zig").UnixAddress;

/// An open file, socket or listener. An integer, so a consumer's deterministic twin of the
/// surface can hand out indices.
pub const Descriptor = i32;

/// One loop or remote of this process, below `constants.loops_max` (decision 4).
pub const LoopId = u16;

/// What one loop posts to another: 16 bytes. Anything larger travels as an index or a pointer in
/// `payload`, into memory the two sides agreed on. `tag` is at most `constants.message_tag_max`,
/// or `constants.message_tag_wake` for `wake`. The two tags above the wake belong to the calls of
/// decision 32, and only rotor pushes them.
pub const Message = extern struct {
    payload: u64,
    tag: u32,
    reserved: u32 = 0,

    /// Wakes the loop it is posted to, and reaches no one (decision 29). The loop drops it, hands
    /// no event for it, and does not block before its pollers run again.
    pub const wake: Message = .{ .payload = 0, .tag = constants.message_tag_wake };

    /// True for a tag that a post may carry: a caller's tag, or the wake's (decision 32). Each post
    /// halts on any other tag, so a program cannot forge a call. The tags of a call are above the
    /// wake, so this is one compare.
    pub fn postable(tag: u32) bool {
        return tag <= constants.message_tag_wake;
    }
};

/// An IPv4 or IPv6 endpoint. rotor's own type, because no kernel type is part of the surface.
pub const Address = extern struct {
    family: Family,
    reserved: u8 = 0,
    /// Host byte order.
    port: u16,
    /// IPv6 only.
    scope_id: u32 = 0,
    /// The address in network byte order. IPv4 uses the first `ipv4_bytes`.
    bytes: [ipv6_bytes]u8,

    pub const Family = enum(u8) { ipv4 = 4, ipv6 = 6 };
    pub const ipv4_bytes = 4;
    pub const ipv6_bytes = 16;

    pub fn ipv4(octets: [ipv4_bytes]u8, port: u16) Address {
        var address: Address = .{ .family = .ipv4, .port = port, .bytes = @splat(0) };
        address.bytes[0..ipv4_bytes].* = octets;
        return address;
    }

    pub fn ipv6(octets: [ipv6_bytes]u8, port: u16, scope_id: u32) Address {
        return .{ .family = .ipv6, .port = port, .scope_id = scope_id, .bytes = octets };
    }
};

pub const Operation = struct {
    /// Copied into every event of this operation. rotor never reads it.
    user_data: u64,
    /// The operation's deadline, in nanoseconds from the tick that submits it, or 0 for none.
    /// When it passes first the loop cancels the operation (decision 5, rule 4). A `timer` and a
    /// `post` carry none.
    timeout_ns: u64 = 0,
    /// True when the descriptor the kind names is an index into the descriptors the loop
    /// registered (`register_descriptors`), and not a descriptor of the process: the kernel then
    /// skips its descriptor lookup and the reference count that goes with it (decision 3,
    /// source 1). A `close` names a descriptor of the process, always: a registered descriptor
    /// lives as long as the loop.
    descriptor_registered: bool = false,
    /// True when `user_data` is the address of a reactor's `Completion`, which the reactor calls for
    /// each event of this operation (decision 26). The reactor's `Completion.mark` sets it. The
    /// core copies the bit into the slot and each event, and never reads it (decision 33, open
    /// question 5). A plain loop hands each event to the caller of `tick`, with the bit as it is.
    dispatched: bool = false,
    kind: Kind,

    /// The tag of `Kind`, 8 bits, which is what a `Slot` stores.
    pub const Tag = enum(u8) {
        accept,
        connect,
        receive,
        send,
        shutdown,
        close,
        read,
        write,
        fdatasync,
        timer,
        post,
        nop,
        receive_from,
        send_to,
        /// Appended last, so that every tag before it keeps its value.
        fsync,
        /// Appended after `fsync`, as it was, with `transmit` (decision 36).
        readable,
        transmit,
        /// Appended after `transmit`, as it was (decision 37).
        connect_unix,
    };

    pub const Kind = union(Tag) {
        accept: Accept,
        connect: Connect,
        receive: Receive,
        send: Send,
        shutdown: Shutdown,
        close: Close,
        read: Read,
        write: Write,
        fdatasync: Fdatasync,
        timer: Timer,
        post: Post,
        nop: void,
        receive_from: ReceiveFrom,
        send_to: SendTo,
        fsync: Fsync,
        readable: Readable,
        transmit: Transmit,
        connect_unix: ConnectUnix,
    };

    /// Result: the accepted socket. With `multishot`, one event flagged `more` per connection
    /// until the operation is cancelled or fails.
    pub const Accept = struct { listener: Descriptor, multishot: bool = false };

    /// Result: 0. `address` stays the loop's until the final event.
    pub const Connect = struct { socket: Descriptor, address: *const Address };

    /// Result: bytes received, and 0 when the peer closed its side. Two receives in flight on one
    /// socket may complete in either order: io_uring wakes them in an order of its own. A caller
    /// that needs the bytes in order keeps one receive in flight per socket, which a multishot
    /// receive does by itself.
    ///
    /// A multishot receive ends at the end of the stream: its event of 0 is its final one, as
    /// io_uring's kernel ends it (decision 5). An event of 0 names no buffer, and the group keeps
    /// the buffer the receive would have used.
    pub const Receive = struct { socket: Descriptor, target: Target, multishot: bool = false };

    /// Where received bytes land: a buffer the caller names, or a buffer the kernel picks from
    /// the provided-buffer group, which the event then names in `buffer_id`. A multishot receive
    /// takes a group, which `reserve_buffer_group` gave (decision 29).
    pub const Target = union(enum) { buffer: Buffer, group: BufferGroup };

    /// Result: bytes sent, which may be fewer than the buffer holds. Two sends in flight on one
    /// socket may reach the peer in either order, and a short one leaves a gap the other fills:
    /// a caller keeps one send in flight per socket.
    pub const Send = struct { socket: Descriptor, buffer: ConstBuffer };

    /// Result: 0.
    pub const Shutdown = struct { socket: Descriptor, how: How };
    pub const How = enum(u8) { receive, send, both };

    /// Result: 0, after every operation in flight for `descriptor` has had its final event
    /// (decision 5, rule 6).
    pub const Close = struct { descriptor: Descriptor };

    /// Result: bytes read, which may be fewer than the buffer holds.
    pub const Read = struct { file: Descriptor, buffer: Buffer, offset: u64 };

    /// Result: bytes written, which may be fewer than the buffer holds.
    pub const Write = struct { file: Descriptor, buffer: ConstBuffer, offset: u64 };

    /// Result: 0. Every completed write of `file` is durable when the event arrives, with the
    /// metadata a later read needs, such as the file's size. Other metadata, such as its times, may
    /// not be. On macOS it is `F_FULLFSYNC`, which writes all of it (decision 12, point 5).
    pub const Fdatasync = struct { file: Descriptor };

    /// Result: 0. Every completed write of `file` is durable when the event arrives, and so is all
    /// of the file's metadata: its size, its times and its permissions. `fdatasync` promises less
    /// and may cost less on Linux; on macOS both are `F_FULLFSYNC`.
    pub const Fsync = struct { file: Descriptor };

    /// Result: 0, once `after_ns` nanoseconds have passed since the tick that submitted it.
    ///
    /// With `repeat_ns` above 0 it fires again every `repeat_ns` after that, and every event but
    /// the last is flagged `more`, as a multishot accept's are (decision 14). Each fire is
    /// scheduled from the deadline of the one before and never from the clock, so a loop that
    /// was late does not make the period late. A deadline already past fires at the next tick
    /// and is not skipped, so a loop held off for ten periods hands over ten events.
    pub const Timer = struct { after_ns: u64, repeat_ns: u64 = 0 };

    // `nop`: result 0. The kernel does nothing, so its cost is the loop's own and the ring's: what
    // the cost probes and the assertion experiment of decision 8 submit.

    /// Result: 0 once the message is in the target's mailbox, or `mailbox_full`.
    pub const Post = struct { target: LoopId, message: Message };

    /// One datagram, into a buffer whose front holds what it carried (decision 15). Result: the
    /// datagram's own bytes, and 0 for a datagram that carries none. A datagram socket does not
    /// close, so 0 here is not the end of a stream as it is for `receive`.
    ///
    /// One event per datagram, each naming its own buffer of the group, until the operation is
    /// cancelled or fails. `loop.datagram` is the only supported reader of the buffer: the bytes
    /// do not start at its front.
    ///
    /// It names a group and no other target, and it is always multishot, so neither is a field.
    /// io_uring writes rotor's layout only for a multishot receive from a group: a single-shot
    /// one puts the datagram at the front of the buffer and answers the address through the
    /// submission instead (`tools/uring_probe_datagram.zig`, 2026-09-20). One accessor cannot
    /// read two layouts, and an illegal state the type cannot express beats one an assertion
    /// refuses.
    pub const ReceiveFrom = struct { socket: Descriptor, group: BufferGroup };

    /// One datagram out. Result: the bytes sent, which is every byte of `buffer` or none — a
    /// datagram send is not short. `to` says where it goes, what address to send it from, what
    /// codepoint to mark it with, and whether to cut it into segments; it belongs to the loop
    /// until the final event (decision 5, rule 3), as `Connect.address` does.
    pub const SendTo = struct {
        socket: Descriptor,
        buffer: ConstBuffer,
        to: *const datagram.Outbound,
    };

    /// Result: 0, once `descriptor` is readable, and at once when it already is. An error or a
    /// hang-up that a read would report counts as readable. One event, which is the final one: a
    /// caller that wants the next readiness submits another (decision 36, amendment of 2026-12-02).
    ///
    /// The descriptor is one that every backend can wait on: a socket, a pipe, an eventfd or an
    /// AF_XDP socket. epoll refuses a regular file, and io_uring reports one readable at once.
    pub const Readable = struct { descriptor: Descriptor };

    /// A send of no bytes, which never waits (decision 36). On an AF_XDP socket it starts the
    /// kernel on the socket's TX ring. Result: 0 when the kernel took every frame the ring held, or
    /// `would_block` when it took some and stopped, which copy mode does after 32 frames: the rest
    /// stay on the ring, and the caller submits another `transmit`. Unlike every other operation,
    /// EAGAIN reaches the caller, because the ring the frames wait on is the caller's.
    ///
    /// On a stream socket it sends nothing, and on a datagram socket it sends an empty datagram.
    /// The kqueue backend refuses it with `unsupported`: macOS has no AF_XDP.
    pub const Transmit = struct { socket: Descriptor };

    /// A connect to the Unix stream socket at a path (decision 37). Result: 0. `address` stays the
    /// loop's until the final event. The socket is one of `sync.open_unix_socket`.
    ///
    /// It never waits for the listener. `file_not_found`: no file at the path. `connection_refused`:
    /// a file, and no socket that listens. `access_denied`: this process may not write to the socket
    /// or search a directory of the path. A listener whose queue of connections is full refuses with
    /// `would_block` on Linux and with `connection_refused` on macOS, and the caller tries again.
    pub const ConnectUnix = struct { socket: Descriptor, address: *const UnixAddress };

    /// Bytes the kernel writes. `registered` names the registered buffer that contains `bytes`.
    pub const Buffer = struct { bytes: []u8, registered: ?u16 = null };

    /// Bytes the kernel reads.
    pub const ConstBuffer = struct { bytes: []const u8, registered: ?u16 = null };

    // Each builds the common shape of one kind in a call, with no deadline and no registered
    // descriptor: set `timeout_ns` or `descriptor_registered` on the result when either is wanted.
    // A receive into a registered buffer, or a group receive that is not multishot, is written out.
    /// One accept: its one event is its final one.
    pub fn accept(user_data: u64, listener: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .accept = .{ .listener = listener } } };
    }
    /// A multishot accept: one event flagged `more` per connection.
    pub fn accept_multishot(user_data: u64, listener: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .accept = .{ .listener = listener, .multishot = true } } };
    }
    pub fn connect(user_data: u64, socket: Descriptor, address: *const Address) Operation {
        return .{ .user_data = user_data, .kind = .{ .connect = .{ .socket = socket, .address = address } } };
    }
    pub fn connect_unix(user_data: u64, socket: Descriptor, address: *const UnixAddress) Operation {
        return .{ .user_data = user_data, .kind = .{ .connect_unix = .{ .socket = socket, .address = address } } };
    }
    /// One receive into `bytes`.
    pub fn receive(user_data: u64, socket: Descriptor, bytes: []u8) Operation {
        return .{ .user_data = user_data, .kind = .{ .receive = .{ .socket = socket, .target = .{ .buffer = .{ .bytes = bytes } } } } };
    }
    /// A multishot receive from provided-buffer group `group`.
    pub fn receive_group(user_data: u64, socket: Descriptor, group: BufferGroup) Operation {
        return .{ .user_data = user_data, .kind = .{ .receive = .{ .socket = socket, .target = .{ .group = group }, .multishot = true } } };
    }
    pub fn send(user_data: u64, socket: Descriptor, bytes: []const u8) Operation {
        return .{ .user_data = user_data, .kind = .{ .send = .{ .socket = socket, .buffer = .{ .bytes = bytes } } } };
    }
    pub fn shutdown(user_data: u64, socket: Descriptor, how: How) Operation {
        return .{ .user_data = user_data, .kind = .{ .shutdown = .{ .socket = socket, .how = how } } };
    }
    pub fn close(user_data: u64, closing: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .close = .{ .descriptor = closing } } };
    }
    pub fn read(user_data: u64, file: Descriptor, bytes: []u8, offset: u64) Operation {
        return .{ .user_data = user_data, .kind = .{ .read = .{ .file = file, .buffer = .{ .bytes = bytes }, .offset = offset } } };
    }
    pub fn write(user_data: u64, file: Descriptor, bytes: []const u8, offset: u64) Operation {
        return .{ .user_data = user_data, .kind = .{ .write = .{ .file = file, .buffer = .{ .bytes = bytes }, .offset = offset } } };
    }
    pub fn fdatasync(user_data: u64, file: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .fdatasync = .{ .file = file } } };
    }
    pub fn fsync(user_data: u64, file: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .fsync = .{ .file = file } } };
    }
    pub fn timer(user_data: u64, after_ns: u64, repeat_ns: u64) Operation {
        return .{ .user_data = user_data, .kind = .{ .timer = .{ .after_ns = after_ns, .repeat_ns = repeat_ns } } };
    }
    pub fn post(user_data: u64, target: LoopId, message: Message) Operation {
        return .{ .user_data = user_data, .kind = .{ .post = .{ .target = target, .message = message } } };
    }
    pub fn receive_from(user_data: u64, socket: Descriptor, group: BufferGroup) Operation {
        return .{ .user_data = user_data, .kind = .{ .receive_from = .{ .socket = socket, .group = group } } };
    }
    pub fn send_to(user_data: u64, socket: Descriptor, bytes: []const u8, to: *const datagram.Outbound) Operation {
        return .{ .user_data = user_data, .kind = .{ .send_to = .{ .socket = socket, .buffer = .{ .bytes = bytes }, .to = to } } };
    }
    pub fn readable(user_data: u64, descriptor_waited: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .readable = .{ .descriptor = descriptor_waited } } };
    }
    pub fn transmit(user_data: u64, socket: Descriptor) Operation {
        return .{ .user_data = user_data, .kind = .{ .transmit = .{ .socket = socket } } };
    }

    pub fn tag(operation: *const Operation) Tag {
        return std.meta.activeTag(operation.kind);
    }

    /// The descriptor the kind names, or null for a kind that names none.
    pub fn descriptor(operation: *const Operation) ?Descriptor {
        return switch (operation.kind) {
            .accept => |kind| kind.listener,
            .connect => |kind| kind.socket,
            .receive => |kind| kind.socket,
            .send => |kind| kind.socket,
            .shutdown => |kind| kind.socket,
            .close => |kind| kind.descriptor,
            .read => |kind| kind.file,
            .write => |kind| kind.file,
            .fdatasync => |kind| kind.file,
            .fsync => |kind| kind.file,
            .receive_from => |kind| kind.socket,
            .send_to => |kind| kind.socket,
            .readable => |kind| kind.descriptor,
            .transmit => |kind| kind.socket,
            .connect_unix => |kind| kind.socket,
            .timer, .post, .nop => null,
        };
    }

    /// Halts on an operation the caller built wrong. Runs once per operation in `submit`; every
    /// value it reads is in the operation it was handed (decision 8, class A).
    pub fn assert_valid(operation: *const Operation) void {
        assert_class_a(operation.timeout_ns <= constants.timeout_ns_max);
        if (operation.descriptor_registered) {
            assert(operation.tag() != .close);
            // Halts on a kind that names no descriptor.
            assert(operation.descriptor().? < constants.registered_descriptors_max);
        }
        switch (operation.kind) {
            .accept => |kind| assert(kind.listener >= 0),
            .connect => |kind| assert(kind.socket >= 0),
            .receive => |kind| assert_receive(kind),
            .send => |kind| {
                assert_transfer(kind.socket, kind.buffer.bytes.len);
                assert_socket_buffer(kind.buffer.registered);
            },
            .shutdown => |kind| assert(kind.socket >= 0),
            .close => |kind| assert(kind.descriptor >= 0),
            .read => |kind| {
                assert_transfer(kind.file, kind.buffer.bytes.len);
                assert_file_buffer(kind.buffer.registered);
            },
            .write => |kind| {
                assert_transfer(kind.file, kind.buffer.bytes.len);
                assert_file_buffer(kind.buffer.registered);
            },
            .fdatasync => |kind| assert(kind.file >= 0),
            .fsync => |kind| assert(kind.file >= 0),
            .timer => |kind| {
                // A timer is a deadline, so it carries none: `Slot.timeout_ns` holds its period
                // instead (decision 14).
                assert(operation.timeout_ns == 0);
                assert(kind.after_ns <= constants.timeout_ns_max);
                assert(kind.repeat_ns <= constants.timeout_ns_max);
            },
            .nop => assert_class_a(operation.timeout_ns == 0),
            .post => |kind| {
                assert(operation.timeout_ns == 0);
                assert(kind.target < constants.loops_max);
                assert(Message.postable(kind.message.tag));
            },
            .receive_from => |kind| assert_receive_from(kind),
            .send_to => |kind| assert_send_to(kind),
            .readable => |kind| assert(kind.descriptor >= 0),
            .transmit => |kind| assert(kind.socket >= 0),
            .connect_unix => |kind| assert(kind.socket >= 0),
        }
    }

    fn assert_receive(kind: Receive) void {
        assert_class_a(kind.socket >= 0);
        switch (kind.target) {
            .buffer => |buffer| {
                assert_class_a(!kind.multishot);
                assert_transfer(kind.socket, buffer.bytes.len);
                assert_socket_buffer(buffer.registered);
            },
            .group => |group| assert_class_a(@intFromEnum(group) < constants.buffer_groups_max),
        }
    }

    /// A registered buffer on a socket transfer is refused, not ignored. A backend sends and
    /// receives with the plain opcodes, which take no registered buffer: only the zero-copy send
    /// does, and decision 3 puts that outside version one. Before this assertion the index was
    /// accepted, recorded in the slot, and then read by nobody, so a caller that registered its
    /// buffers and named one got an ordinary transfer against an unregistered pointer and no
    /// word of it. A caller that wants a registered buffer wants it on a file.
    fn assert_socket_buffer(registered: ?u16) void {
        assert_class_a(registered == null);
    }

    /// A datagram receive names an open socket and a buffer group below `buffer_groups_max`.
    fn assert_receive_from(kind: ReceiveFrom) void {
        assert(kind.socket >= 0);
        assert(@intFromEnum(kind.group) < constants.buffer_groups_max);
    }

    /// A datagram send names where it goes. A segment size, when it names one, is smaller than
    /// the buffer: cutting a buffer into one piece is what 0 already means.
    fn assert_send_to(kind: SendTo) void {
        assert_transfer(kind.socket, kind.buffer.bytes.len);
        assert_socket_buffer(kind.buffer.registered);
        assert(kind.to.flags.peer or kind.to.flags.local);
        if (kind.to.segment_bytes != 0) {
            assert(kind.to.segment_bytes < kind.buffer.bytes.len);
            assert(kind.buffer.bytes.len / kind.to.segment_bytes <= constants.segments_max);
        }
    }

    /// A registered buffer on a file transfer names one the loop registered.
    fn assert_file_buffer(registered: ?u16) void {
        if (registered) |index| assert(index < constants.registered_buffers_max);
    }

    fn assert_transfer(file_or_socket: Descriptor, len: usize) void {
        assert_class_a(file_or_socket >= 0);
        assert_class_a(len >= 1);
        assert_class_a(len <= constants.transfer_bytes_max);
    }
};

comptime {
    assert(@sizeOf(Message) == constants.event_bytes);
    const tags = @typeInfo(Operation.Tag).@"enum".fields.len;
    assert(tags == @typeInfo(Operation.Kind).@"union".fields.len);
}
