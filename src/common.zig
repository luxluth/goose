const std = @import("std");
const core = @import("core.zig");
const MatchRule = @import("match_rule.zig").MatchRule;
// Circular dependency handled by Zig lazy evaluation of pointers/structs
const Connection = @import("connection.zig").Connection;

/// Represents a handler for a D-Bus signal.
pub const SignalHandler = struct {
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
