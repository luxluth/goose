const std = @import("std");
const core = @import("core.zig");
const MatchRule = @import("match_rule.zig").MatchRule;
// Circular dependency handled by Zig lazy evaluation of pointers/structs
const Connection = @import("connection.zig").Connection;

/// Identifies a subscription made with `Connection.subscribe` or `Connection.subscribeTyped`.
pub const Subscription = struct {
    /// Never reused by the connection.
    id: u64,
};

/// Represents a handler for a D-Bus signal.
pub const SignalHandler = struct {
    id: u64,
    /// Set when unsubscribed while signals are being dispatched; freed once that's done.
    removed: bool = false,
    /// Owns the memory `rule` points to.
    arena: std.heap.ArenaAllocator,
    rule: MatchRule,
    callback: *const fn (ctx: ?*anyopaque, msg: core.Message) void,
    ctx: ?*anyopaque,
};

pub const InterfaceWrapper = struct {
    pub const DispatchResult = enum { unhandled, dispatched };

    instance: *anyopaque,
    dispatch: *const fn (wrapper: *const InterfaceWrapper, conn: *Connection, msg: core.Message) anyerror!DispatchResult,
    destroy: *const fn (wrapper: *const InterfaceWrapper, allocator: std.mem.Allocator) void,
    interface_name: [:0]const u8,
    /// Owned, like `intro_xml`.
    path: [:0]const u8,
    intro_xml: []const u8,
    /// How many of its methods are running. The connection's `objects_mutex` guards this and `removed`.
    running: u32 = 0,
    removed: Removed = .no,

    pub const Removed = enum {
        no,
        /// The last method to finish frees it.
        free_when_idle,
        /// A thread is waiting for its methods to finish, and then frees it.
        awaited,
    };
};
