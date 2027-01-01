const std = @import("std");

pub const core = @import("core.zig");
pub const message = @import("message_utils.zig");
pub const proxy = @import("proxy.zig");
pub const introspection = @import("introspection.zig");
pub const generator = @import("generator.zig");
pub const xml_generator = @import("xml_generator.zig");

// Re-export types
const dbus_types = @import("dbus_types.zig");
pub const Signal = dbus_types.Signal;
pub const signal = dbus_types.signal;
pub const Property = dbus_types.Property;
pub const property = dbus_types.property;
pub const Access = dbus_types.Access;

pub const Deferred = @import("deferred.zig").Deferred;

pub const GUFd = core.value.GUFd;
pub const ResolvedFd = core.value.ResolvedFd;

pub const Connection = @import("connection.zig").Connection;
pub const BusType = @import("connection.zig").BusType;
pub const Backend = @import("connection.zig").Backend;
pub const RequestNameFlags = @import("connection.zig").RequestNameFlags;
pub const RequestNameReply = @import("connection.zig").RequestNameReply;
pub const MatchRule = @import("match_rule.zig").MatchRule;
pub const Subscription = @import("common.zig").Subscription;
pub const SignalHandler = @import("common.zig").SignalHandler;

test {
    std.testing.refAllDecls(@This());
    _ = @import("match_rule.zig");
}
