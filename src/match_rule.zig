const std = @import("std");
const core = @import("core.zig");

/// A D-Bus match rule. Unset fields match anything.
///
/// The same rule can be sent to the bus (`comptimeString`, `allocString`) and
/// checked against a received message (`matches`).
pub const MatchRule = struct {
    type: ?core.MessageType = null,
    /// A unique name (":1.42") or a well-known name. See `matches` for how well-known names are handled locally.
    sender: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    path: ?Path = null,
    /// The unique name the message is addressed to.
    destination: ?[]const u8 = null,
    /// Conditions on the message's arguments. Each index can only be used once.
    args: []const Arg = &.{},
    /// Matches when the first argument is this bus or interface name, or one below it.
    /// Can't be combined with a condition on argument 0 in `args`.
    arg0_namespace: ?[]const u8 = null,

    pub const Path = union(enum) {
        /// Exactly this object path.
        exact: []const u8,
        /// This object path and everything below it.
        namespace: []const u8,
    };

    pub const Arg = struct {
        /// From 0 to `max_arg_index`.
        index: u8,
        match: Match,

        pub const Match = union(enum) {
            /// The argument is a string equal to this one (`argN`).
            string: []const u8,
            /// The argument is a string or object path equal to this one, or either of
            /// them ends with '/' and is a prefix of the other (`argNpath`).
            path: []const u8,
        };
    };

    pub const max_arg_index = 63;

    pub const ValidateError = error{
        InvalidMessageType,
        ArgIndexOutOfRange,
        DuplicateArgIndex,
    };

    /// Checks the constraints that the types can't express. Names and paths are left for the bus to check.
    pub fn validate(self: MatchRule) ValidateError!void {
        if (self.type) |t| if (t == .Invalid) return error.InvalidMessageType;

        for (self.args, 0..) |arg, i| {
            if (arg.index > max_arg_index) return error.ArgIndexOutOfRange;
            if (arg.index == 0 and self.arg0_namespace != null) return error.DuplicateArgIndex;
            for (self.args[0..i]) |other| {
                if (other.index == arg.index) return error.DuplicateArgIndex;
            }
        }
    }

    /// Returns the rule's string representation, built at compile time.
    /// An invalid rule is a compile error.
    pub fn comptimeString(comptime self: MatchRule) [:0]const u8 {
        comptime {
            @setEvalBranchQuota(100_000);
            self.validate() catch |err| @compileError("invalid match rule: " ++ @errorName(err));
            return std.fmt.comptimePrint("{f}", .{self});
        }
    }

    /// Returns the rule's string representation. The caller owns the memory.
    pub fn allocString(self: MatchRule, allocator: std.mem.Allocator) (ValidateError || std.mem.Allocator.Error)![:0]u8 {
        try self.validate();
        return std.fmt.allocPrintSentinel(allocator, "{f}", .{self}, 0);
    }

    /// Writes the rule's string representation, without validating it. Used by `{f}`.
    pub fn format(self: MatchRule, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        if (self.type) |t| try writePair(w, &first, "type", switch (t) {
            .MethodCall => "method_call",
            .MethodReturn => "method_return",
            .Error => "error",
            .Signal => "signal",
            .Invalid => "invalid",
        });
        if (self.sender) |s| try writePair(w, &first, "sender", s);
        if (self.interface) |s| try writePair(w, &first, "interface", s);
        if (self.member) |s| try writePair(w, &first, "member", s);
        if (self.path) |path| switch (path) {
            .exact => |s| try writePair(w, &first, "path", s),
            .namespace => |s| try writePair(w, &first, "path_namespace", s),
        };
        if (self.destination) |s| try writePair(w, &first, "destination", s);
        for (self.args) |arg| {
            try writeSeparator(w, &first);
            switch (arg.match) {
                .string => |s| {
                    try w.print("arg{d}=", .{arg.index});
                    try writeQuoted(w, s);
                },
                .path => |s| {
                    try w.print("arg{d}path=", .{arg.index});
                    try writeQuoted(w, s);
                },
            }
        }
        if (self.arg0_namespace) |s| try writePair(w, &first, "arg0namespace", s);
    }

    fn writeSeparator(w: *std.Io.Writer, first: *bool) std.Io.Writer.Error!void {
        if (!first.*) try w.writeByte(',');
        first.* = false;
    }

    fn writePair(w: *std.Io.Writer, first: *bool, key: []const u8, value: []const u8) std.Io.Writer.Error!void {
        try writeSeparator(w, first);
        try w.writeAll(key);
        try w.writeByte('=');
        try writeQuoted(w, value);
    }

    /// Nothing can be escaped inside quotes, so an apostrophe closes them, is
    /// written as \' and reopens them.
    fn writeQuoted(w: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
        try w.writeByte('\'');
        for (value) |c| {
            if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
        }
        try w.writeByte('\'');
    }

    /// Checks a received message against the rule.
    ///
    /// Messages carry the unique name of their sender, so a well-known name in `sender`
    /// can't be checked here: it is ignored, and only the bus filters on it. The exception
    /// is "org.freedesktop.DBus", which the bus uses as is for its own messages.
    pub fn matches(self: MatchRule, msg: core.Message) bool {
        const header = msg.header;
        if (self.type) |t| if (header.message_type != t) return false;
        if (self.sender) |s| {
            const checkable = std.mem.startsWith(u8, s, ":") or std.mem.eql(u8, s, "org.freedesktop.DBus");
            if (checkable and !eqlOptional(header.getSender(), s)) return false;
        }
        if (self.interface) |s| if (!eqlOptional(header.getInterface(), s)) return false;
        if (self.member) |s| if (!eqlOptional(header.getMember(), s)) return false;
        if (self.path) |path| {
            const actual = header.getPath() orelse return false;
            switch (path) {
                .exact => |s| if (!std.mem.eql(u8, actual, s)) return false,
                .namespace => |s| if (!inNamespace(actual, s, '/')) return false,
            }
        }
        if (self.destination) |s| if (!eqlOptional(getDestination(header), s)) return false;

        for (self.args) |arg| {
            const actual = getArg(msg, arg.index) orelse return false;
            switch (arg.match) {
                .string => |s| if (actual.is_path or !std.mem.eql(u8, actual.value, s)) return false,
                .path => |s| if (!pathArgMatches(actual.value, s)) return false,
            }
        }
        if (self.arg0_namespace) |s| {
            const actual = getArg(msg, 0) orelse return false;
            if (actual.is_path or !inNamespace(actual.value, s, '.')) return false;
        }
        return true;
    }

    /// Copies the rule and everything it points to into `arena`.
    pub fn dupe(self: MatchRule, arena: std.mem.Allocator) std.mem.Allocator.Error!MatchRule {
        const args = try arena.dupe(Arg, self.args);
        for (args) |*arg| arg.match = switch (arg.match) {
            .string => |s| .{ .string = try arena.dupe(u8, s) },
            .path => |s| .{ .path = try arena.dupe(u8, s) },
        };
        return .{
            .type = self.type,
            .sender = try dupeOptional(arena, self.sender),
            .interface = try dupeOptional(arena, self.interface),
            .member = try dupeOptional(arena, self.member),
            .path = if (self.path) |path| switch (path) {
                .exact => |s| .{ .exact = try arena.dupe(u8, s) },
                .namespace => |s| .{ .namespace = try arena.dupe(u8, s) },
            } else null,
            .destination = try dupeOptional(arena, self.destination),
            .args = args,
            .arg0_namespace = try dupeOptional(arena, self.arg0_namespace),
        };
    }
};

fn dupeOptional(arena: std.mem.Allocator, value: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    return if (value) |s| try arena.dupe(u8, s) else null;
}

fn eqlOptional(actual: ?[]const u8, expected: []const u8) bool {
    return std.mem.eql(u8, actual orelse return false, expected);
}

fn getDestination(header: core.MessageHeader) ?[]const u8 {
    for (header.header_fields) |field| {
        if (field.code == .Destination) return field.value.Destination;
    }
    return null;
}

/// Whether `value` is `namespace` itself or something below it.
fn inNamespace(value: []const u8, namespace: []const u8, separator: u8) bool {
    if (separator == '/' and std.mem.eql(u8, namespace, "/")) return true;
    if (!std.mem.startsWith(u8, value, namespace)) return false;
    return value.len == namespace.len or value[namespace.len] == separator;
}

fn pathArgMatches(actual: []const u8, expected: []const u8) bool {
    if (std.mem.eql(u8, actual, expected)) return true;
    if (std.mem.endsWith(u8, expected, "/") and std.mem.startsWith(u8, actual, expected)) return true;
    return std.mem.endsWith(u8, actual, "/") and std.mem.startsWith(u8, expected, actual);
}

const StringArg = struct { value: []const u8, is_path: bool };

/// Returns the message's argument at `index` if it is a string or an object path.
fn getArg(msg: core.Message, index: usize) ?StringArg {
    var signature: []const u8 = "";
    for (msg.header.header_fields) |field| {
        if (field.code == .Signature) signature = field.value.Signature;
    }

    var walker: BodyWalker = .{ .body = msg.body, .endian = msg.header.endianess };
    var sig_pos: usize = 0;
    for (0..index) |_| walker.skip(signature, &sig_pos) catch return null;

    if (sig_pos >= signature.len) return null;
    return switch (signature[sig_pos]) {
        's', 'o' => |c| .{ .value = walker.string() catch return null, .is_path = c == 'o' },
        else => null,
    };
}

/// Steps over the values of a message body without decoding them.
const BodyWalker = struct {
    body: []const u8,
    endian: std.builtin.Endian,
    pos: usize = 0,

    const Error = error{Malformed};

    fn take(self: *BodyWalker, len: usize) Error![]const u8 {
        if (self.pos > self.body.len or len > self.body.len - self.pos) return error.Malformed;
        defer self.pos += len;
        return self.body[self.pos..][0..len];
    }

    fn alignTo(self: *BodyWalker, alignment: usize) void {
        self.pos = std.mem.alignForward(usize, self.pos, alignment);
    }

    fn length(self: *BodyWalker) Error!usize {
        self.alignTo(4);
        const bytes = try self.take(4);
        return std.mem.readInt(u32, bytes[0..4], self.endian);
    }

    fn string(self: *BodyWalker) Error![]const u8 {
        const bytes = try self.take(try self.length() + 1);
        return bytes[0 .. bytes.len - 1];
    }

    /// Skips one value of the complete type starting at `sig_pos`, and moves `sig_pos` past that type.
    fn skip(self: *BodyWalker, sig: []const u8, sig_pos: *usize) Error!void {
        const start = sig_pos.*;
        try skipType(sig, sig_pos);
        switch (sig[start]) {
            'y', 'n', 'q', 'b', 'i', 'u', 'h', 'x', 't', 'd' => |c| {
                const size = alignmentOf(c);
                self.alignTo(size);
                _ = try self.take(size);
            },
            's', 'o' => _ = try self.string(),
            'g' => _ = try self.signatureValue(),
            'v' => {
                const inner = try self.signatureValue();
                var inner_pos: usize = 0;
                try self.skip(inner, &inner_pos);
            },
            'a' => {
                const len = try self.length();
                self.alignTo(alignmentOf(sig[start + 1]));
                _ = try self.take(len);
            },
            '(' => {
                self.alignTo(8);
                var field_pos = start + 1;
                while (sig[field_pos] != ')') try self.skip(sig, &field_pos);
            },
            else => return error.Malformed,
        }
    }

    fn signatureValue(self: *BodyWalker) Error![]const u8 {
        const len: usize = (try self.take(1))[0];
        const bytes = try self.take(len + 1);
        return bytes[0..len];
    }

    fn alignmentOf(type_code: u8) usize {
        return switch (type_code) {
            'n', 'q' => 2,
            'b', 'i', 'u', 'h', 's', 'o', 'a' => 4,
            'x', 't', 'd', '(', '{' => 8,
            else => 1,
        };
    }

    /// Moves `pos` past one complete type.
    fn skipType(sig: []const u8, pos: *usize) Error!void {
        if (pos.* >= sig.len) return error.Malformed;
        const c = sig[pos.*];
        pos.* += 1;
        switch (c) {
            'a' => try skipType(sig, pos),
            '(', '{' => {
                const end: u8 = if (c == '(') ')' else '}';
                while (pos.* < sig.len and sig[pos.*] != end) try skipType(sig, pos);
                if (pos.* >= sig.len) return error.Malformed;
                pos.* += 1;
            },
            ')', '}' => return error.Malformed,
            else => {},
        }
    }
};

const testing = std.testing;

test "MatchRule string representation" {
    const rule: MatchRule = .{
        .type = .Signal,
        .sender = "org.example.App",
        .interface = "org.example.Iface",
        .member = "Changed",
        .path = .{ .namespace = "/org/example" },
        .destination = ":1.0",
        .args = &.{
            .{ .index = 1, .match = .{ .string = "it's" } },
            .{ .index = 12, .match = .{ .path = "/aa/bb/" } },
        },
        .arg0_namespace = "com.example",
    };
    const expected = "type='signal',sender='org.example.App',interface='org.example.Iface',member='Changed'," ++
        "path_namespace='/org/example',destination=':1.0',arg1='it'\\''s',arg12path='/aa/bb/',arg0namespace='com.example'";

    try testing.expectEqualStrings(expected, comptime rule.comptimeString());

    const runtime = try rule.allocString(testing.allocator);
    defer testing.allocator.free(runtime);
    try testing.expectEqualStrings(expected, runtime);

    try testing.expectEqualStrings("path='/a'", comptime MatchRule.comptimeString(.{ .path = .{ .exact = "/a" } }));
    try testing.expectEqualStrings("", comptime MatchRule.comptimeString(.{}));
}

test "MatchRule validation" {
    const str: MatchRule.Arg.Match = .{ .string = "a" };
    try testing.expectError(error.InvalidMessageType, (MatchRule{ .type = .Invalid }).validate());
    try testing.expectError(error.ArgIndexOutOfRange, (MatchRule{ .args = &.{.{ .index = 64, .match = str }} }).validate());
    try testing.expectError(error.DuplicateArgIndex, (MatchRule{
        .args = &.{ .{ .index = 2, .match = str }, .{ .index = 2, .match = .{ .path = "/" } } },
    }).validate());
    try testing.expectError(error.DuplicateArgIndex, (MatchRule{
        .args = &.{.{ .index = 0, .match = str }},
        .arg0_namespace = "a",
    }).allocString(testing.allocator));
    try (MatchRule{ .args = &.{.{ .index = 63, .match = str }}, .arg0_namespace = "a" }).validate();
}

test "MatchRule matches header fields" {
    var fields = [_]core.HeaderField{
        .{ .code = .Path, .value = .{ .Path = "/com/example/foo" } },
        .{ .code = .Interface, .value = .{ .Interface = "a.b" } },
        .{ .code = .Member, .value = .{ .Member = "M" } },
        .{ .code = .Sender, .value = .{ .Sender = ":1.5" } },
    };
    const msg = core.Message.new(.{
        .message_type = .Signal,
        .flags = 0,
        .proto_version = 1,
        .body_length = 0,
        .serial = 1,
        .header_fields = &fields,
    }, "");

    const yes = [_]MatchRule{
        .{},
        .{ .type = .Signal, .interface = "a.b", .member = "M", .sender = ":1.5" },
        .{ .sender = "org.example.WellKnown" },
        .{ .path = .{ .exact = "/com/example/foo" } },
        .{ .path = .{ .namespace = "/com/example/foo" } },
        .{ .path = .{ .namespace = "/com/example" } },
        .{ .path = .{ .namespace = "/" } },
    };
    for (yes) |rule| try testing.expect(rule.matches(msg));

    const no = [_]MatchRule{
        .{ .type = .MethodCall },
        .{ .interface = "a.c" },
        .{ .member = "N" },
        .{ .sender = ":1.6" },
        .{ .sender = "org.freedesktop.DBus" },
        .{ .path = .{ .exact = "/com/example" } },
        .{ .path = .{ .namespace = "/com/example/fo" } },
        .{ .destination = ":1.1" },
        .{ .args = &.{.{ .index = 0, .match = .{ .string = "" } }} },
    };
    for (no) |rule| try testing.expect(!rule.matches(msg));
}

test "MatchRule matches arguments" {
    const message = @import("message_utils.zig");
    const value = core.value;

    var dict: std.StringHashMap(value.GVariant) = .init(testing.allocator);
    defer dict.deinit();
    try dict.put("k", .{ .int64 = 7 });

    const Inner = struct { a: u8, b: value.GStr };
    var enc = try message.BodyEncoder.encode(testing.allocator, .{
        value.GStr.new("com.example.foo"), // 0
        @as(u8, 1), // 1
        dict, // 2
        Inner{ .a = 1, .b = value.GStr.new("in") }, // 3
        value.GVariant{ .double = 1.5 }, // 4
        @as([]const u64, &.{}), // 5
        value.GPath.new("/aa/bb/cc"), // 6
        value.GStr.new("last"), // 7
    });
    defer enc.deinit();

    var fields = [_]core.HeaderField{.{ .code = .Signature, .value = .{ .Signature = enc.signature() } }};
    const msg = core.Message.new(.{
        .message_type = .Signal,
        .flags = 0,
        .proto_version = 1,
        .body_length = @intCast(enc.body().len),
        .serial = 1,
        .header_fields = &fields,
    }, enc.body());

    const yes = [_]MatchRule{
        .{ .args = &.{ .{ .index = 0, .match = .{ .string = "com.example.foo" } }, .{ .index = 7, .match = .{ .string = "last" } } } },
        .{ .args = &.{.{ .index = 6, .match = .{ .path = "/aa/bb/" } }} },
        .{ .args = &.{.{ .index = 6, .match = .{ .path = "/aa/bb/cc" } }} },
        .{ .arg0_namespace = "com.example" },
        .{ .arg0_namespace = "com.example.foo" },
    };
    for (yes) |rule| try testing.expect(rule.matches(msg));

    const no = [_]MatchRule{
        .{ .args = &.{.{ .index = 7, .match = .{ .string = "other" } }} },
        .{ .args = &.{.{ .index = 1, .match = .{ .string = "" } }} },
        .{ .args = &.{.{ .index = 8, .match = .{ .string = "" } }} },
        // argN only matches strings, not object paths
        .{ .args = &.{.{ .index = 6, .match = .{ .string = "/aa/bb/cc" } }} },
        .{ .args = &.{.{ .index = 6, .match = .{ .path = "/aa/bb" } }} },
        .{ .arg0_namespace = "com.exam" },
    };
    for (no) |rule| try testing.expect(!rule.matches(msg));

    // A truncated body never matches, and is never read past its end.
    for (0..enc.body().len) |len| {
        var short = msg;
        short.body = enc.body()[0..len];
        try testing.expect(!yes[0].matches(short));
    }
}
