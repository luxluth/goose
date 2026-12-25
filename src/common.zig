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
    path: [:0]const u8,
    intro_xml: []const u8,
};
