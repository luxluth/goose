const std = @import("std");
const goose = @import("goose");
const GStr = goose.core.value.GStr;
const GVariant = goose.core.value.GVariant;
const GPath = goose.core.value.GPath;

const log = std.log.scoped(.chooser);

pub const OpenFileResponse = @Tuple(&[_]type{
    u32,
    std.StringHashMap(GVariant),
});

const Context = struct {
    io: std.Io,
    received: std.Io.Event = .unset,
    /// Set by the callback before `received`.
    result: anyerror!void = {},
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // Connect to the session bus (uses default .threaded backend)
    var conn: goose.Connection = try .init(gpa, .Session, io, init.environ_map);
    defer conn.close();

    // Create a client proxy for the FileChooser interface
    const file_choose_object: goose.proxy.Proxy = .init(
        &conn,
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.portal.FileChooser",
    );

    // Subscribe to the response before calling OpenFile, so that it can't be missed.
    // The portal derives the request path from our unique name and the `handle_token` option:
    // https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html
    const token = try std.fmt.allocPrintSentinel(gpa, "goose_{d}", .{conn.nextSerial()}, 0);
    defer gpa.free(token);

    const sender = try gpa.dupe(u8, std.mem.trimStart(u8, conn.unique_name, ":"));
    defer gpa.free(sender);
    std.mem.replaceScalar(u8, sender, '.', '_');

    const request_path = try std.fmt.allocPrint(
        gpa,
        "/org/freedesktop/portal/desktop/request/{s}/{s}",
        .{ sender, token },
    );
    defer gpa.free(request_path);

    var context: Context = .{ .io = io };
    // https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.Request.html#signals
    const subscription = try conn.subscribeTyped(.{
        .sender = file_choose_object.dest,
        .path = .{ .exact = request_path },
        .interface = "org.freedesktop.portal.Request",
        .member = "Response",
    }, OpenFileResponse, &context, onResponse);
    defer conn.unsubscribe(subscription);

    var options: std.StringHashMap(GVariant) = .init(gpa);
    defer options.deinit();
    try options.put("modal", .{ .boolean = true });
    try options.put("handle_token", .{ .string = GStr.new(token) });

    var result = try file_choose_object.call("OpenFile", .{
        GStr.new(""), // parent window
        GStr.new("Some title"), // Title for the file chooser dialog
        options, // options
    });
    defer result.deinit();

    // Decode the response
    const response_path = try result.expect(GPath);
    log.info("response path is: {s}", .{response_path.s});
    if (!std.mem.eql(u8, response_path.s, request_path)) {
        log.err("expected request path {s}", .{request_path});
        return error.UnexpectedRequestPath;
    }

    try context.received.wait(io);
    try context.result;
}

fn onResponse(ctx: *Context, response: anyerror!OpenFileResponse) void {
    // Always wake up main, even if the response can't be read.
    defer ctx.received.set(ctx.io);
    ctx.result = handleResponse(response);
}

fn handleResponse(response: anyerror!OpenFileResponse) !void {
    const status, const results = try response;

    switch (status) {
        0 => log.info("openFile: Success.", .{}),
        1 => return log.warn("openFile: Canceled", .{}),
        else => return log.warn("openFile: Ended without a choice (status {d})", .{status}),
    }

    const uris = results.get("uris") orelse return error.MissingUris;
    if (uris != .array) return error.UnexpectedUrisType;

    log.info("Uris: ", .{});
    for (uris.array) |uri| {
        if (uri != .string) return error.UnexpectedUrisType;
        const parsed = try std.Uri.parse(uri.string.s);
        log.info("=> {f}", .{parsed.fmt(.{ .scheme = false, .path = true })});
    }
}
