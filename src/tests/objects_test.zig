const std = @import("std");
const goose = @import("goose");
const Connection = goose.Connection;
const GStr = goose.core.value.GStr;
const GPath = goose.core.value.GPath;
const GVariant = goose.core.value.GVariant;
const Flag = std.atomic.Value(bool);
const Options = std.StringHashMap(GVariant);

const manager_path = "/dev/goose/test/Manager";
const session_path = "/dev/goose/test/session/1";

fn sleepMs(ms: isize) void {
    var req = std.os.linux.timespec{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = std.os.linux.nanosleep(&req, null);
}

fn waitFor(flag: *Flag) !void {
    for (0..2000) |_| {
        if (flag.load(.acquire)) return;
        sleepMs(1);
    }
    return error.Timeout;
}

/// What the objects of a service share.
const Service = struct {
    const Answer = struct { code: u32, text: GStr };
    const Later = goose.Deferred(@Tuple(&[_]type{ u32, GStr }));

    later: ?Later = null,
    is_slow_running: Flag = .init(false),
    is_slow_done: Flag = .init(false),
    may_end: Flag = .init(false),
};

const Manager = struct {
    conn: *Connection,
    service: *Service,

    pub const INTERFACE_NAME = "dev.goose.test.Manager";

    pub fn init(conn: *Connection, service: *Service) @This() {
        return .{ .conn = conn, .service = service };
    }

    /// Answered by `Answer`.
    pub fn Ask(self: *Manager, later: Service.Later, _: GPath, _: Options) void {
        self.service.later = later;
    }

    pub fn Answer(self: *Manager, code: u32) !void {
        const later = self.service.later orelse return error.NothingAsked;
        self.service.later = null;
        if (code == 0) {
            try later.fail("dev.goose.test.Cancelled", "No answer");
        } else {
            try later.reply(.{ code, GStr.new("answered") });
        }
    }

    pub fn Open(self: *Manager, path: GPath) !void {
        try self.conn.exportObject(Session, path.s, self.service);
        try self.conn.exportObject(SessionInfo, path.s, {});
    }
};

const Session = struct {
    conn: *Connection,
    service: *Service,
    version: goose.Property(u32, .Read) = .init(7),

    pub const INTERFACE_NAME = "dev.goose.test.Session";

    pub fn init(conn: *Connection, service: *Service) @This() {
        return .{ .conn = conn, .service = service };
    }

    /// Takes itself away, and still answers.
    pub fn Close(self: *Session) u32 {
        self.conn.unregisterObject(session_path);
        return self.version.value;
    }

    pub fn Slow(self: *Session) void {
        self.service.is_slow_running.store(true, .release);
        waitFor(&self.service.may_end) catch {};
        self.service.is_slow_done.store(true, .release);
    }
};

const SessionInfo = struct {
    conn: *Connection,
    pub const INTERFACE_NAME = "dev.goose.test.SessionInfo";

    pub fn init(conn: *Connection, _: void) @This() {
        return .{ .conn = conn };
    }

    pub fn Name(_: *SessionInfo) GStr {
        return GStr.new("a session");
    }
};

const Client = struct {
    conn: *Connection,
    dest: [:0]const u8,

    fn proxy(self: Client, path: [:0]const u8, interface: [:0]const u8) goose.proxy.Proxy {
        return .init(self.conn, self.dest, path, interface);
    }

    /// Without one, the call must succeed.
    fn expectError(self: Client, path: [:0]const u8, interface: [:0]const u8, method: [:0]const u8, args: anytype, name: ?[]const u8) !void {
        var encoder = try goose.message.BodyEncoder.encode(self.conn.__allocator, args);
        defer encoder.deinit();
        const signature = if (encoder.signature().len > 0) encoder.signature() else null;
        var reply = try self.conn.methodCall(self.dest, path, interface, method, signature, encoder.body());
        defer self.conn.freeMessage(&reply);
        const got = reply.getErrorName();
        const is_same = if (name) |n| got != null and std.mem.eql(u8, got.?, n) else got == null;
        if (!is_same) {
            std.debug.print("FAIL: {s}: expected {?s}, got {?s}\n", .{ method, name, got });
            return error.UnexpectedReply;
        }
    }
};

const Asker = struct {
    client: Client,
    options: Options,
    done: Flag = .init(false),
    code: u32 = 0,

    fn run(self: *Asker) void {
        defer self.done.store(true, .release);
        var result = self.client.proxy(manager_path, Manager.INTERFACE_NAME)
            .call("Ask", .{ GPath.new("/a/handle"), self.options }) catch return;
        defer result.deinit();
        self.code = result.expect(u32) catch return;
    }
};

fn testLateReplies(client: Client, allocator: std.mem.Allocator) !void {
    var options: Options = .init(allocator);
    defer options.deinit();
    for ([_]u32{ 5, 0 }) |code| {
        var asker: Asker = .{ .client = client, .options = options };
        const thread = try std.Thread.spawn(.{}, Asker.run, .{&asker});
        defer thread.join();
        sleepMs(50);
        if (asker.done.load(.acquire)) return error.AnsweredTooEarly;
        // The service still listens, and answers the other call from this one.
        try client.expectError(manager_path, Manager.INTERFACE_NAME, "Answer", code, null);
        try waitFor(&asker.done);
        if (asker.code != code) return error.WrongAnswer;
    }
    try client.expectError(manager_path, Manager.INTERFACE_NAME, "Answer", @as(u32, 1), "org.freedesktop.DBus.Error.Failed");
    // Its caller must not wait forever.
    try client.expectError(manager_path, Manager.INTERFACE_NAME, "Answer", GStr.new("one"), "org.freedesktop.DBus.Error.InvalidArgs");

    var xml = try client.proxy(manager_path, "org.freedesktop.DBus.Introspectable").call("Introspect", .{});
    defer xml.deinit();
    const text = (try xml.expect(GStr)).s;
    const ask = text[std.mem.indexOf(u8, text, "\"Ask\"").?..];
    const end = std.mem.indexOf(u8, ask, "</method>").?;
    if (std.mem.indexOf(u8, ask[0..end], "type=\"a{sv}\" direction=\"in\"") == null) return error.WrongIntrospection;
    if (std.mem.indexOf(u8, ask[0..end], "us\" direction=\"out\"") == null and std.mem.indexOf(u8, ask[0..end], "us)\" direction=\"out\"") == null) return error.WrongIntrospection;
}

fn testObjects(client: Client) !void {
    const unknown = "org.freedesktop.DBus.Error.UnknownObject";
    for (0..50) |_| {
        try client.expectError(session_path, Session.INTERFACE_NAME, "Close", .{}, unknown);
        try client.expectError(manager_path, Manager.INTERFACE_NAME, "Open", GPath.new(session_path), null);
        try client.expectError(session_path, SessionInfo.INTERFACE_NAME, "Name", .{}, null);
        const version = try client.proxy(session_path, Session.INTERFACE_NAME).getProperty(GVariant, "version");
        if (version.uint32 != 7) return error.WrongProperty;
        try client.expectError(session_path, Session.INTERFACE_NAME, "Close", .{}, null);
        // All of its interfaces are gone.
        try client.expectError(session_path, SessionInfo.INTERFACE_NAME, "Name", .{}, unknown);
    }
}

/// `unregisterObject` waits for what runs on another thread.
fn testRemovalFromAnotherThread(client: Client, conn: *Connection, service: *Service) !void {
    try client.expectError(manager_path, Manager.INTERFACE_NAME, "Open", GPath.new(session_path), null);
    const caller = try std.Thread.spawn(.{}, struct {
        fn run(c: Client) void {
            c.expectError(session_path, Session.INTERFACE_NAME, "Slow", .{}, null) catch {};
        }
    }.run, .{client});
    defer caller.join();
    try waitFor(&service.is_slow_running);

    var is_removed: Flag = .init(false);
    const remover = try std.Thread.spawn(.{}, struct {
        fn run(c: *Connection, flag: *Flag) void {
            c.unregisterObject(session_path);
            flag.store(true, .release);
        }
    }.run, .{ conn, &is_removed });
    defer remover.join();
    sleepMs(50);
    const was_early = is_removed.load(.acquire);
    // Other objects can be added meanwhile.
    try conn.exportObject(SessionInfo, "/dev/goose/test/other", {});
    service.may_end.store(true, .release);
    try waitFor(&is_removed);
    if (was_early or !service.is_slow_done.load(.acquire)) return error.RemovedWhileRunning;
}

fn poll(conn: *Connection, stop: *Flag) void {
    while (!stop.load(.acquire)) {
        const was_busy = conn.dispatch() catch return;
        if (!was_busy) sleepMs(1);
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    for ([_]goose.Backend{ .threaded, .poll }) |backend| {
        std.debug.print("=== {t} backend ===\n", .{backend});
        var service: Service = .{};
        var conn = try Connection.initWithBackend(allocator, .Session, init.io, init.environ_map, backend);
        defer conn.close();
        try conn.exportObject(Manager, manager_path, &service);

        var stop: Flag = .init(false);
        var poller: ?std.Thread = null;
        defer if (poller) |t| {
            stop.store(true, .release);
            t.join();
        };
        if (backend == .poll) {
            poller = try std.Thread.spawn(.{}, poll, .{ &conn, &stop });
        } else {
            try conn.ensureWorkersStarted();
        }

        var client_conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
        defer client_conn.close();
        const client: Client = .{ .conn = &client_conn, .dest = conn.unique_name };

        try testLateReplies(client, allocator);
        std.debug.print("PASS: Replies came later, while other calls were answered.\n", .{});
        try testObjects(client);
        std.debug.print("PASS: Objects came and went from within methods.\n", .{});
        try testRemovalFromAnotherThread(client, &conn, &service);
        std.debug.print("PASS: Removing an object waited for its method.\n", .{});
    }
    std.debug.print("\nAll object tests passed!\n", .{});
}
