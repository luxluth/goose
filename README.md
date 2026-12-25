<div align="center">
  <img src="https://raw.github.com/luxluth/goose/master/assets/goosev2.png" alt="Goose Logo" width="200"/>
  <h1>Goose</h1>
  <p><strong>A pure Zig D-Bus implementation.</strong></p>
</div>

Goose is a library written in Zig that provides a native implementation of the D-Bus protocol. It allows you to connect to the D-Bus system or session bus, send and receive messages, handle signals, and introspect D-Bus objects.

## Features

- **Pure Zig:** No C dependencies.
- **Bus Connection:** Support for Session, System, and Accessibility buses.
- **Method Calls:** Call methods on remote objects easily using Proxies.
- **Signals:** Subscribe to and handle D-Bus signals with zero-boilerplate and type-safe callbacks.
- **Object Export:** Export local Zig objects to the bus with minimal boilerplate.
- **Introspection:** Parse and generate D-Bus introspection XML.
- **Code Generation:** Includes a tool to generate Zig proxy code from introspection XML.

## Architecture

Goose is designed to be a lightweight, pure-Zig alternative to `libdbus` or `GDBus`.
It handles the entire D-Bus stack, from socket communication to type marshaling.

### Bus Connection

The `Connection` struct manages the Unix Domain Socket and implements the SASL[^1] `EXTERNAL`
authentication handshake. It supports two concurrency backends:

- **`.threaded` (default)**: Spawns background worker and dispatch threads to handle incoming messages and signals concurrently.
- **`.poll`**: Single-threaded mode with zero background threads, exposing the socket file descriptor for integration into external event loops.

### Type System

Goose uses compile-time reflection to map Zig types to D-Bus signatures.
Integers, structs, strings, and variants are automatically marshaled into the
D-Bus wire format with correct alignment and endianness. Wrappers like
`GStr` and `GPath` ensure strict type safety for D-Bus specific concepts.

### Method Dispatcher

Standard Zig structs can be exported as D-Bus objects. The library analyzes public
methods and fields to set up automatic routing for method calls. It also generates
introspection XML and exposes `Property` fields via the standard
`org.freedesktop.DBus.Properties` interface.

### Client Proxies

The `Proxy` abstraction simplifies client-side interactions by handling the
construction of method call messages and parsing of replies, hiding the
low-level details of the protocol.

## Installation

You can add `goose` to your project using `zig fetch`:

```bash
zig fetch --save git+https://github.com/luxluth/goose.git#master
```

## Usage

More examples of client and server usage can be found in the `src/tests/` directory.

### Connecting to the Bus

```zig
const std = @import("std");
const goose = @import("goose");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    // Connect to the session bus (default threaded backend)
    var conn = try goose.Connection.init(allocator, .Session, io, init.environ_map);
    defer conn.close();

    // ... use the connection
}
```

### Event Loop / Polling Integration (.poll Backend)

For single-threaded architectures that require zero background threads:

```zig
// Connect with the poll backend (guarantees 0 background threads)
var conn = try goose.Connection.initWithBackend(allocator, .Session, io, init.environ_map, .poll);
defer conn.close();

// Retrieve the socket file descriptor for your event loop
const fd = conn.getFd();

// In your event loop, whenever readability (POLLIN) is detected on fd:
while (try conn.dispatch()) {}
```

### Calling a Method

You can use the `Proxy` to interact with remote objects.

```zig
const proxy = goose.proxy;
const GStr = goose.core.value.GStr;

// Initialize a proxy for a specific object and interface
const p = proxy.Proxy.init(&conn, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus");

// Call a method (e.g., ListNames)
var result = try p.call("ListNames", .{});
defer result.deinit();

// Parse the result
const names = try result.expect([]const GStr);
```

### Handling Signals

Subscribing to D-Bus signals is simple with a proxy:

```zig
const GStr = goose.core.value.GStr;

// Step 1 :: Define a strongly-typed callback function
fn onSignal(ctx: *u32, args: @Tuple(&[_]type{GStr})) void {
    ctx.* += 1;
    std.debug.print("Received signal with arg: '{s}' (count={d})\n", .{ args[0].s, ctx.* });
}

// Step 2 :: Subscribe via your proxy inside main
var count: u32 = 0;
try p.connectSignal(@Tuple(&[_]type{GStr}), "MySignal", &count, onSignal);
```

Only signals emitted from the proxy's object path are delivered. To listen on any path, or to filter on anything else a D-Bus match rule supports, use `conn.subscribeTyped` with a `goose.MatchRule`:

```zig
const Args = @Tuple(&[_]type{ GStr, GStr, GStr });

fn onOwnerChanged(ctx: *u32, args: anyerror!Args) void {
    const name, const old_owner, const new_owner = args catch return;
    ...
}

const subscription = try conn.subscribeTyped(.{
    .interface = "org.freedesktop.DBus",
    .member = "NameOwnerChanged",
    .arg0_namespace = "org.example",
}, Args, &count, onOwnerChanged);
defer conn.unsubscribe(subscription);
```

The callback receives an error if the signal's arguments don't have the expected types. To get the raw message instead, use `conn.subscribe`.

Once `conn.unsubscribe` returns, the callback won't be called again. It can also be called from inside a callback.

A rule can also be turned into its string form with `rule.comptimeString()` or `rule.allocString(allocator)`.

_Generated proxy code creates `connect<signalName>` function automatically with the right type for you._

### Exporting an Object

Define a struct to represent your D-Bus interface and register it on the connection.

```zig
const std = @import("std");
const goose = @import("goose");

// Define the Interface
const MyInterface = struct {
    conn: *goose.Connection,

    // Properties (exposed via org.freedesktop.DBus.Properties)
    Count: goose.Property(i32, .ReadWrite) = goose.property(i32, .ReadWrite, 0),

    // Signals
    Tick: goose.Signal(i32) = goose.signal("Tick", i32),

    pub fn init(conn: *goose.Connection, _: void) @This() {
        return .{ .conn = conn };
    }

    // Methods are automatically exported
    pub fn Increment(self: *MyInterface) !i32 {
        self.Count.value += 1;
        // Trigger signal
        try self.Tick.trigger(self.conn, self.Count.value);
        return self.Count.value;
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var conn = try goose.Connection.init(allocator, .Session, io, init.environ_map);
    defer conn.close();

    // Register Object: (Interface Type, Bus Name, Object Path)
    try conn.registerObject(
        MyInterface,
        "com.example.MyService",
        "/com/example/MyObject",
        {}, // user data passed into the object init call
    );

    // Serve requests
    try conn.serve();
}
```

## Tools

Goose includes helper tools for introspection and code generation.
To use these tools in your own project, you must explicitly install them as
artifacts in your `build.zig`:

```zig
const goose_dep = b.dependency("goose", .{
    .target = target,
    .optimize = optimize,
});

b.installArtifact(goose_dep.artifact("goose-introspection"));
b.installArtifact(goose_dep.artifact("goose-generate"));
```

### Introspector

A tool to introspect a D-Bus object and output its XML definition.

```bash
./zig-out/bin/goose-introspection <destination> <path> <bus_type>
```

### Proxy Generator

Generate type-safe Zig bindings from D-Bus introspection XML.

```bash
./zig-out/bin/goose-generate <destination> <path> <bus_type>
```

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

[^1]: SASL (Simple Authentication and Security Layer) is used here to implement the `EXTERNAL` mechanism, which leverages Unix domain socket credentials for authentication.
