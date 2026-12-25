const std = @import("std");
const goose = @import("goose");
const Connection = goose.Connection;
const message = goose.message;
const GStr = goose.core.value.GStr;

fn concurrentCaller(conn: *Connection, allocator: std.mem.Allocator, expected_id: []const u8, err_flag: *std.atomic.Value(bool)) void {
    for (0..20) |_| {
        var reply = conn.methodCall(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "GetId",
            null,
            &.{},
        ) catch {
            err_flag.store(true, .release);
            return;
        };
        defer conn.freeMessage(&reply);

        var decoder = message.BodyDecoder.fromMessage(allocator, reply);
        const id = decoder.decode(GStr) catch {
            err_flag.store(true, .release);
            return;
        };
        if (!std.mem.eql(u8, id.s, expected_id)) {
            err_flag.store(true, .release);
            return;
        }
    }
}

const UnsubscribeTest = struct {
    const iface = "dev.goose.test.Unsubscribe";
    const Counter = std.atomic.Value(u32);
    const Args = @Tuple(&[_]type{u32});

    fn count(counter: *Counter, _: anyerror!Args) void {
        _ = counter.fetchAdd(1, .release);
    }

    fn countRaw(ctx: ?*anyopaque, _: goose.core.Message) void {
        const counter: *Counter = @ptrCast(@alignCast(ctx.?));
        _ = counter.fetchAdd(1, .release);
    }

    /// Ends its own subscription and another one, and starts a new one, from its callback.
    const OneShot = struct {
        conn: *Connection,
        own: goose.Subscription = undefined,
        other: goose.Subscription = undefined,
        calls: Counter = .init(0),
        other_calls: Counter = .init(0),
        added_calls: Counter = .init(0),
        failed: bool = false,

        fn callback(self: *OneShot, _: anyerror!Args) void {
            _ = self.calls.fetchAdd(1, .release);
            self.conn.unsubscribe(self.own);
            self.conn.unsubscribe(self.other);
            _ = self.conn.subscribeTyped(.{ .interface = iface, .member = "Once" }, Args, &self.added_calls, count) catch {
                self.failed = true;
            };
        }
    };

    fn emit(conn: *Connection, member: [:0]const u8) !void {
        var sig = goose.signal(member, u32);
        sig.interface = iface;
        sig.path = "/dev/goose/test/Unsubscribe";
        try sig.trigger(conn, 1);
    }

    /// Emits "Done" and waits for it, so that everything emitted before has been dispatched.
    fn flush(conn: *Connection, done: *Counter) !void {
        const target = done.load(.acquire) + 1;
        try emit(conn, "Done");
        for (0..200) |_| {
            if (conn.backend == .poll) while (try conn.dispatch()) {};
            if (done.load(.acquire) >= target) return;
            var req = std.os.linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&req, null);
        }
        return error.Timeout;
    }

    fn expect(what: []const u8, counter: *Counter, expected: u32) !void {
        const actual = counter.load(.acquire);
        if (actual == expected) return;
        std.debug.print("FAIL: {s}: expected {d} calls, got {d}\n", .{ what, expected, actual });
        return error.UnsubscribeFailed;
    }

    fn run(conn: *Connection) !void {
        var done: Counter = .init(0);
        _ = try conn.subscribeTyped(.{ .interface = iface, .member = "Done" }, Args, &done, count);

        // Two identical rules: ending one subscription must not affect the other.
        const rule: goose.MatchRule = .{ .interface = iface, .member = "Twice" };
        var first: Counter = .init(0);
        var second: Counter = .init(0);
        // Has no rule of its own, so it shows what the bus still sends.
        var received: Counter = .init(0);
        const first_sub = try conn.subscribeTyped(rule, Args, &first, count);
        const second_sub = try conn.subscribeTyped(rule, Args, &second, count);
        try conn.registerSignalHandler(iface, "Twice", countRaw, &received);

        try emit(conn, "Twice");
        try flush(conn, &done);
        conn.unsubscribe(first_sub);
        try emit(conn, "Twice");
        try flush(conn, &done);
        conn.unsubscribe(second_sub);
        conn.unsubscribe(second_sub); // does nothing
        try emit(conn, "Twice");
        try flush(conn, &done);

        try expect("first subscription", &first, 1);
        try expect("second subscription", &second, 2);
        try expect("signals sent by the bus", &received, 2);

        var one_shot: OneShot = .{ .conn = conn };
        const once: goose.MatchRule = .{ .interface = iface, .member = "Once" };
        one_shot.own = try conn.subscribeTyped(once, Args, &one_shot, OneShot.callback);
        one_shot.other = try conn.subscribeTyped(once, Args, &one_shot.other_calls, count);
        const handlers = conn.signal_handlers.items.len;

        try emit(conn, "Once");
        try flush(conn, &done);
        try emit(conn, "Once");
        try flush(conn, &done);

        if (one_shot.failed) return error.SubscribeFromCallbackFailed;
        try expect("one-shot subscription", &one_shot.calls, 1);
        try expect("subscription ended by another callback", &one_shot.other_calls, 0);
        try expect("subscription added by a callback", &one_shot.added_calls, 1);
        // Two ended, one added.
        if (conn.signal_handlers.items.len != handlers - 1) return error.HandlersNotFreed;

        // The second signal can arrive while the callback is still ending its subscription.
        var burst: OneShot = .{ .conn = conn };
        burst.own = try conn.subscribeTyped(.{ .interface = iface, .member = "Burst" }, Args, &burst, OneShot.callback);
        burst.other = burst.own;
        try emit(conn, "Burst");
        try emit(conn, "Burst");
        try flush(conn, &done);
        try expect("one-shot subscription in a burst", &burst.calls, 1);
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    std.debug.print("=== Test 1: Concurrent Method Calls ===\n", .{});
    {
        var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
        defer conn.close();

        // First get reference ID
        var ref_reply = try conn.methodCall(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "GetId",
            null,
            &.{},
        );
        defer conn.freeMessage(&ref_reply);
        var ref_dec = message.BodyDecoder.fromMessage(allocator, ref_reply);
        const ref_id = try ref_dec.decode(GStr);
        std.debug.print("Reference Bus ID: {s}\n", .{ref_id.s});

        const thread_count = 6;
        var threads: [thread_count]std.Thread = undefined;
        var err_flag = std.atomic.Value(bool).init(false);

        for (0..thread_count) |i| {
            threads[i] = try std.Thread.spawn(.{}, concurrentCaller, .{ &conn, allocator, ref_id.s, &err_flag });
        }

        for (0..thread_count) |i| {
            threads[i].join();
        }

        if (err_flag.load(.acquire)) {
            std.debug.print("FAIL: Concurrent calls encountered an error or mismatch!\n", .{});
            return error.TestFailed;
        }
        std.debug.print("PASS: Concurrent calls executed successfully without corruption.\n", .{});
    }

    std.debug.print("\n=== Test 2: Orderly serve() Shutdown ===\n", .{});
    {
        var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);

        const ServerRunner = struct {
            fn run(c: *Connection) void {
                c.serve() catch {};
            }
        };

        const server_thread = try std.Thread.spawn(.{}, ServerRunner.run, .{&conn});

        // Let the server thread enter serve()
        var req = std.os.linux.timespec{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
        _ = std.os.linux.nanosleep(&req, null);

        // Close from another thread
        std.debug.print("Closing connection from main thread...\n", .{});
        conn.close();

        // Server thread should wake up and terminate promptly
        server_thread.join();
        std.debug.print("PASS: serve() terminated cleanly on connection close.\n", .{});
    }

    std.debug.print("\n=== Test 3: In-Order Signal Dispatch ===\n", .{});
    {
        var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
        defer conn.close();

        const SignalTracker = struct {
            last_seq: u32 = 0,
            in_order: bool = true,
            /// Updated last, so the other fields can be read once it has reached the expected value.
            count: std.atomic.Value(u32) = .init(0),

            fn callback(ctx_ptr: ?*anyopaque, msg: goose.core.Message) void {
                const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
                var dec = message.BodyDecoder.fromMessage(std.heap.page_allocator, msg);
                const seq = dec.decode(u32) catch return;
                if (seq != self.last_seq + 1) {
                    self.in_order = false;
                }
                self.last_seq = seq;
                _ = self.count.fetchAdd(1, .release);
            }
        };

        var tracker = SignalTracker{};
        try conn.addMatch("type='signal',interface='dev.goose.test.Signals'");
        try conn.registerSignalHandler("dev.goose.test.Signals", "SeqSignal", SignalTracker.callback, &tracker);

        const total_signals: u32 = 25;
        for (1..total_signals + 1) |seq| {
            var encoder = try message.BodyEncoder.encode(allocator, @as(u32, @intCast(seq)));
            defer encoder.deinit();

            const serial = conn.nextSerial();
            const header = goose.core.MessageHeader{
                .message_type = .Signal,
                .flags = 0,
                .proto_version = 1,
                .body_length = @intCast(encoder.body().len),
                .serial = serial,
                .header_fields = @constCast(&[_]goose.core.HeaderField{
                    .{ .code = .Path, .value = .{ .Path = "/dev/goose/test/Signals" } },
                    .{ .code = .Interface, .value = .{ .Interface = "dev.goose.test.Signals" } },
                    .{ .code = .Member, .value = .{ .Member = "SeqSignal" } },
                    .{ .code = .Signature, .value = .{ .Signature = encoder.signature() } },
                }),
            };
            try conn.sendMessage(goose.core.Message.new(header, encoder.body()));
        }

        // Wait up to 1 second for all signals to be processed by dispatchLoop
        var attempts: usize = 0;
        while (tracker.count.load(.acquire) < total_signals and attempts < 100) : (attempts += 1) {
            var req = std.os.linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&req, null);
        }

        const count = tracker.count.load(.acquire);
        if (count != total_signals) {
            std.debug.print("FAIL: Expected {d} signals, got {d}\n", .{ total_signals, count });
            return error.SignalCountMismatch;
        }
        if (!tracker.in_order) {
            std.debug.print("FAIL: Signals were received out of order!\n", .{});
            return error.SignalsOutOfOrder;
        }
        std.debug.print("PASS: Received {d}/{d} signals strictly in sequence.\n", .{ count, total_signals });
    }

    std.debug.print("\n=== Test 4: Single-Threaded Poll Backend ===\n", .{});
    {
        var conn = try Connection.initWithBackend(allocator, .Session, init.io, init.environ_map, .poll);
        defer conn.close();

        if (conn.backend != .poll) return error.BackendMismatch;
        const fd = conn.getFd();
        if (fd < 0) return error.InvalidFd;

        if (conn.worker_thread != null or conn.dispatch_thread != null) {
            return error.ThreadSpawnedUnexpectedly;
        }

        if (conn.serve()) |_| {
            return error.ServeShouldFailInPollBackend;
        } else |err| {
            if (err != error.InvalidBackend) return err;
        }

        var reply = try conn.methodCall(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "GetId",
            null,
            &.{},
        );
        defer conn.freeMessage(&reply);

        var dec = message.BodyDecoder.fromMessage(allocator, reply);
        const bus_id = try dec.decode(GStr);
        std.debug.print("Poll Backend Bus ID: {s}\n", .{bus_id.s});

        if (conn.worker_thread != null or conn.dispatch_thread != null) {
            return error.ThreadSpawnedUnexpectedly;
        }

        const PollSignalTracker = struct {
            count: u32 = 0,
            last_seq: u32 = 0,

            fn callback(ctx_ptr: ?*anyopaque, msg: goose.core.Message) void {
                const self: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
                var d = message.BodyDecoder.fromMessage(std.heap.page_allocator, msg);
                const seq = d.decode(u32) catch return;
                self.count += 1;
                self.last_seq = seq;
            }
        };

        var tracker = PollSignalTracker{};
        try conn.addMatch("type='signal',interface='dev.goose.test.PollSignals'");
        try conn.registerSignalHandler("dev.goose.test.PollSignals", "TestSig", PollSignalTracker.callback, &tracker);

        const test_val: u32 = 42;
        var encoder = try message.BodyEncoder.encode(allocator, test_val);
        defer encoder.deinit();

        const serial = conn.nextSerial();
        const header = goose.core.MessageHeader{
            .message_type = .Signal,
            .flags = 0,
            .proto_version = 1,
            .body_length = @intCast(encoder.body().len),
            .serial = serial,
            .header_fields = @constCast(&[_]goose.core.HeaderField{
                .{ .code = .Path, .value = .{ .Path = "/dev/goose/test/PollSignals" } },
                .{ .code = .Interface, .value = .{ .Interface = "dev.goose.test.PollSignals" } },
                .{ .code = .Member, .value = .{ .Member = "TestSig" } },
                .{ .code = .Signature, .value = .{ .Signature = encoder.signature() } },
            }),
        };
        try conn.sendMessage(goose.core.Message.new(header, encoder.body()));

        var pfd = [1]std.posix.pollfd{.{
            .fd = conn.getFd(),
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        var polled = false;
        var retries: usize = 0;
        while (retries < 100) : (retries += 1) {
            _ = try std.posix.poll(&pfd, 10);
            if (pfd[0].revents & std.posix.POLL.IN != 0 or conn.hasDataToRead()) {
                while (try conn.dispatch()) {}
                if (tracker.count > 0) {
                    polled = true;
                    break;
                }
            }
        }

        if (!polled or tracker.count != 1 or tracker.last_seq != test_val) {
            std.debug.print("FAIL: Expected 1 signal with val {d}, got count={d}, val={d}\n", .{ test_val, tracker.count, tracker.last_seq });
            return error.PollDispatchFailed;
        }

        const has_more = try conn.dispatch();
        if (has_more) {
            return error.UnexpectedData;
        }

        std.debug.print("PASS: Single-threaded poll backend dispatched signal without threads.\n", .{});
    }

    std.debug.print("\n=== Test 5: Signal Path Filtering ===\n", .{});
    {
        var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
        defer conn.close();

        const Counter = std.atomic.Value(u32);
        const callbacks = struct {
            fn typed(count: *Counter, _: @Tuple(&[_]type{u32})) void {
                _ = count.fetchAdd(1, .release);
            }
            fn raw(ctx: ?*anyopaque, _: goose.core.Message) void {
                const count: *Counter = @ptrCast(@alignCast(ctx.?));
                _ = count.fetchAdd(1, .release);
            }
        };

        const iface = "dev.goose.test.PathSignals";
        var count_a: Counter = .init(0);
        var count_b: Counter = .init(0);
        var count_any: Counter = .init(0);

        // The path only has to live until connectSignal returns.
        const path_a = try allocator.dupeSentinel(u8, "/dev/goose/test/A", 0);
        {
            defer allocator.free(path_a);
            const proxy_a: goose.proxy.Proxy = .init(&conn, "dev.goose.test", path_a, iface);
            try proxy_a.connectSignal(@Tuple(&[_]type{u32}), "PathSig", &count_a, callbacks.typed);
        }
        const proxy_b: goose.proxy.Proxy = .init(&conn, "dev.goose.test", "/dev/goose/test/B", iface);
        try proxy_b.connectSignal(@Tuple(&[_]type{u32}), "PathSig", &count_b, callbacks.typed);

        // Registered last, so once it has seen every signal the other handlers are done too.
        try conn.addMatch("type='signal',interface='dev.goose.test.PathSignals'");
        try conn.registerSignalHandler(iface, "PathSig", callbacks.raw, &count_any);

        const paths = [_][:0]const u8{ "/dev/goose/test/A", "/dev/goose/test/B", "/dev/goose/test/A", "/dev/goose/test/C" };
        for (paths) |path| {
            var sig = goose.signal("PathSig", u32);
            sig.interface = iface;
            sig.path = path;
            try sig.trigger(&conn, 1);
        }

        var attempts: usize = 0;
        while (count_any.load(.acquire) < paths.len and attempts < 100) : (attempts += 1) {
            var req = std.os.linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&req, null);
        }

        const a = count_a.load(.acquire);
        const b = count_b.load(.acquire);
        const any = count_any.load(.acquire);
        if (a != 2 or b != 1 or any != paths.len) {
            std.debug.print("FAIL: Expected A=2 B=1 any=4, got A={d} B={d} any={d}\n", .{ a, b, any });
            return error.PathFilterFailed;
        }
        std.debug.print("PASS: Each proxy only received signals from its own path.\n", .{});
    }

    std.debug.print("\n=== Test 6: Subscribing with a MatchRule ===\n", .{});
    {
        var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
        defer conn.close();

        const Counter = std.atomic.Value(u32);
        const onSignal = struct {
            fn f(ctx: ?*anyopaque, _: goose.core.Message) void {
                const count: *Counter = @ptrCast(@alignCast(ctx.?));
                _ = count.fetchAdd(1, .release);
            }
        }.f;

        const iface = "dev.goose.test.RuleSignals";
        // Each rule is the only one on the bus that lets its signal through, so this
        // checks the bus's reading of the rule as well as ours.
        const Case = struct { rule: goose.MatchRule, path: [:0]const u8, arg: [:0]const u8 };
        const cases = [_]Case{
            .{ .rule = .{ .interface = iface, .path = .{ .namespace = "/dev/goose/ns" } }, .path = "/dev/goose/ns/child", .arg = "" },
            .{ .rule = .{ .interface = iface, .args = &.{.{ .index = 0, .match = .{ .string = "it's, \\ ok" } }} }, .path = "/x", .arg = "it's, \\ ok" },
            .{ .rule = .{ .interface = iface, .args = &.{.{ .index = 0, .match = .{ .path = "/aa/" } }} }, .path = "/x", .arg = "/aa/bb" },
            .{ .rule = .{ .interface = iface, .arg0_namespace = "com.example" }, .path = "/x", .arg = "com.example.foo" },
            .{ .rule = .{ .interface = iface, .sender = conn.unique_name, .member = "Last" }, .path = "/x", .arg = "" },
        };
        var counts: [cases.len]Counter = @splat(.init(0));
        for (cases, &counts) |case, *count| _ = try conn.subscribe(case.rule, onSignal, count);

        const names = [_][:0]const u8{ "Sig", "Sig", "Sig", "Sig", "Last" };
        for (cases, names) |case, name| {
            var sig = goose.signal(name, GStr);
            sig.interface = iface;
            sig.path = case.path;
            try sig.trigger(&conn, GStr.new(case.arg));
        }

        var attempts: usize = 0;
        while (counts[cases.len - 1].load(.acquire) == 0 and attempts < 100) : (attempts += 1) {
            var req = std.os.linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&req, null);
        }
        for (&counts, 0..) |*count, i| {
            const n = count.load(.acquire);
            if (n != 1) {
                std.debug.print("FAIL: Rule {d} matched {d} signals instead of 1\n", .{ i, n });
                return error.MatchRuleFailed;
            }
        }

        // Neither of these can ever deliver anything, so they must not fail silently.
        if (conn.subscribe(.{ .type = .MethodCall }, onSignal, &counts[0])) |_| {
            return error.SubscribeShouldFail;
        } else |err| if (err != error.NotASignalRule) return err;
        if (conn.subscribe(.{ .path = .{ .exact = "not a path" } }, onSignal, &counts[0])) |_| {
            return error.SubscribeShouldFail;
        } else |err| if (err != error.AddMatchFailed) return err;

        std.debug.print("PASS: Every rule matched its own signal, and invalid rules were refused.\n", .{});
    }

    std.debug.print("\n=== Test 7: Typed Subscriptions ===\n", .{});
    {
        var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
        defer conn.close();

        const Args = @Tuple(&[_]type{ u32, GStr });
        const Tracker = struct {
            good: u32 = 0,
            failure: ?anyerror = null,
            calls: std.atomic.Value(u32) = .init(0),

            fn callback(self: *@This(), args: anyerror!Args) void {
                defer _ = self.calls.fetchAdd(1, .release);
                const number, const string = args catch |err| {
                    self.failure = err;
                    return;
                };
                if (number == 7 and std.mem.eql(u8, string.s, "seven")) self.good += 1;
            }
        };

        const iface = "dev.goose.test.TypedSignals";
        var tracker: Tracker = .{};
        _ = try conn.subscribeTyped(.{ .interface = iface }, Args, &tracker, Tracker.callback);

        var good = goose.signal("Good", Args);
        good.interface = iface;
        good.path = "/dev/goose/test/Typed";
        try good.trigger(&conn, .{ 7, GStr.new("seven") });

        var bad = goose.signal("Bad", GStr);
        bad.interface = iface;
        bad.path = "/dev/goose/test/Typed";
        try bad.trigger(&conn, GStr.new("not a number"));

        var attempts: usize = 0;
        while (tracker.calls.load(.acquire) < 2 and attempts < 100) : (attempts += 1) {
            var req = std.os.linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.os.linux.nanosleep(&req, null);
        }

        const calls = tracker.calls.load(.acquire);
        if (calls != 2 or tracker.good != 1 or tracker.failure == null) {
            std.debug.print("FAIL: calls={d} good={d} failure={?}\n", .{ calls, tracker.good, tracker.failure });
            return error.TypedSubscriptionFailed;
        }
        std.debug.print("PASS: Arguments were decoded, and a mismatch was reported to the callback.\n", .{});
    }

    std.debug.print("\n=== Test 8: Unsubscribing ===\n", .{});
    for ([_]goose.Backend{ .threaded, .poll }) |backend| {
        var conn = try Connection.initWithBackend(allocator, .Session, init.io, init.environ_map, backend);
        defer conn.close();
        try UnsubscribeTest.run(&conn);
        std.debug.print("PASS: Subscriptions ended cleanly with the {t} backend, including from callbacks.\n", .{backend});
    }

    std.debug.print("\n=== Test 9: Closing While a Callback Makes Calls ===\n", .{});
    {
        const Caller = struct {
            conn: *Connection,
            started: std.atomic.Value(bool) = .init(false),

            /// Makes calls until the connection is closed.
            fn callback(self: *@This(), _: anyerror!@Tuple(&[_]type{u32})) void {
                while (true) {
                    var reply = self.conn.methodCall(
                        "org.freedesktop.DBus",
                        "/org/freedesktop/DBus",
                        "org.freedesktop.DBus",
                        "GetId",
                        null,
                        &.{},
                    ) catch return;
                    self.conn.freeMessage(&reply);
                    self.started.store(true, .release);
                }
            }
        };

        const iface = "dev.goose.test.CloseInCallback";
        for (0..50) |_| {
            var conn = try Connection.init(allocator, .Session, init.io, init.environ_map);
            defer conn.close();

            var caller: Caller = .{ .conn = &conn };
            _ = try conn.subscribeTyped(.{ .interface = iface }, @Tuple(&[_]type{u32}), &caller, Caller.callback);

            var sig = goose.signal("Go", u32);
            sig.interface = iface;
            sig.path = "/dev/goose/test/CloseInCallback";
            try sig.trigger(&conn, 1);

            var attempts: usize = 0;
            while (!caller.started.load(.acquire)) : (attempts += 1) {
                if (attempts == 1000) return error.Timeout;
                var req = std.os.linux.timespec{ .sec = 0, .nsec = std.time.ns_per_ms };
                _ = std.os.linux.nanosleep(&req, null);
            }
        }
        std.debug.print("PASS: close() stopped the callback and returned.\n", .{});
    }

    std.debug.print("\nAll concurrency and lifecycle tests passed!\n", .{});
}
