const std = @import("std");
const core = @import("core.zig");
const message = @import("message_utils.zig");
const Connection = @import("connection.zig").Connection;

/// A reply that an exported method sends later, e.g. once the user has answered.
///
/// A method that has a parameter of this type must return `void`: its caller waits until `reply`
/// or `fail` is called, from any thread, while the connection goes on with other messages.
/// `T` is what the method would return otherwise.
///
/// Exactly one of `reply` and `fail` must be called, once, before the connection is closed.
/// Either one releases this, even if it returns an error.
///
/// NOTE: The method's other arguments are only valid until it returns; copy what must outlive it.
pub fn Deferred(comptime T: type) type {
    return struct {
        conn: *Connection,
        serial: u32,
        flags: u8,
        sender: ?[:0]const u8,

        // Marker to identify this struct
        pub const __is_goose_deferred = true;
        pub const ReplyType = T;

        pub fn init(conn: *Connection, msg: core.Message) !@This() {
            const sender = msg.header.getSender();
            return .{
                .conn = conn,
                .serial = msg.header.serial,
                .flags = msg.header.flags,
                .sender = if (sender) |s| try conn.__allocator.dupeSentinel(u8, s, 0) else null,
            };
        }

        pub fn reply(self: @This(), value: T) !void {
            defer self.release();
            var encoder = try message.BodyEncoder.encode(self.conn.__allocator, value);
            defer encoder.deinit();
            var fields: [1]core.HeaderField = undefined;
            try self.conn.sendReply(self.call(&fields), encoder);
        }

        pub fn fail(self: @This(), error_name: [:0]const u8, error_msg: [:0]const u8) !void {
            defer self.release();
            var fields: [1]core.HeaderField = undefined;
            try self.conn.sendError(self.call(&fields), error_name, error_msg);
        }

        /// As much of the method call as a reply needs.
        fn call(self: @This(), fields: *[1]core.HeaderField) core.Message {
            var count: usize = 0;
            if (self.sender) |s| {
                fields[0] = .{ .code = .Sender, .value = .{ .Sender = s } };
                count = 1;
            }
            return .new(.{
                .message_type = .MethodCall,
                .flags = self.flags,
                .proto_version = 1,
                .body_length = 0,
                .serial = self.serial,
                .header_fields = fields[0..count],
            }, &.{});
        }

        fn release(self: @This()) void {
            if (self.sender) |s| self.conn.__allocator.free(s);
        }
    };
}

pub fn isDeferred(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "__is_goose_deferred");
}
