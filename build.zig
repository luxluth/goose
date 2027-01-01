const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("goose", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "goose",
        .root_module = mod,
    });
    b.installArtifact(lib);

    const exe = b.addExecutable(.{
        .name = "goose-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("test-app", "Run the test app");
    run_step.dependOn(&run_cmd.step);

    const file_chooser_exe = b.addExecutable(.{
        .name = "external-file_chooser",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/file_chooser.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_file_chooser_cmd = b.addRunArtifact(file_chooser_exe);
    run_file_chooser_cmd.step.dependOn(b.getInstallStep());
    run_file_chooser_cmd.addPassthruArgs();

    const run_file_chooser_step = b.step("fc", "Run file chooser");
    run_file_chooser_step.dependOn(&run_file_chooser_cmd.step);

    const playground_exe = b.addExecutable(.{
        .name = "goose-playground",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/playground.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_plgd_cmd = b.addRunArtifact(playground_exe);
    run_plgd_cmd.step.dependOn(b.getInstallStep());
    run_plgd_cmd.addPassthruArgs();

    const run_plgd_step = b.step("playground", "Run the playground test file");
    run_plgd_step.dependOn(&run_plgd_cmd.step);

    const server_exe = b.addExecutable(.{
        .name = "goose-server-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/server_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_server = b.addRunArtifact(server_exe);
    run_server.addPassthruArgs();
    const server_step = b.step("test-server", "Run the server test app");
    server_step.dependOn(&run_server.step);

    const client_exe = b.addExecutable(.{
        .name = "goose-client-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/client_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_client = b.addRunArtifact(client_exe);
    run_client.addPassthruArgs();
    const client_step = b.step("test-client", "Run the client test app");
    client_step.dependOn(&run_client.step);

    const concurrency_exe = b.addExecutable(.{
        .name = "goose-concurrency-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/concurrency_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_concurrency = b.addRunArtifact(concurrency_exe);
    run_concurrency.addPassthruArgs();
    const concurrency_step = b.step("test-concurrency", "Run concurrency and lifecycle tests");
    concurrency_step.dependOn(&run_concurrency.step);

    const objects_exe = b.addExecutable(.{
        .name = "goose-objects-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/objects_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_objects = b.addRunArtifact(objects_exe);
    run_objects.addPassthruArgs();
    const objects_step = b.step("test-objects", "Run tests of late replies and of objects that come and go");
    objects_step.dependOn(&run_objects.step);

    const fd_exe = b.addExecutable(.{
        .name = "goose-unix-fd-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/unix_fd_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_fd = b.addRunArtifact(fd_exe);
    run_fd.addPassthruArgs();
    const fd_step = b.step("test-fd", "Run UNIX file descriptor passing tests");
    fd_step.dependOn(&run_fd.step);

    const single_threaded_exe = b.addExecutable(.{
        .name = "goose-single-threaded-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/single_threaded_test.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });

    const run_st = b.addRunArtifact(single_threaded_exe);
    run_st.addPassthruArgs();
    const st_step = b.step("test-st", "Run single threaded compilation test");
    st_step.dependOn(&run_st.step);

    const intro_exe = b.addExecutable(.{
        .name = "goose-introspection",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/introspector.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });
    b.installArtifact(intro_exe);
    const run_intro = b.addRunArtifact(intro_exe);
    run_intro.addPassthruArgs();
    const intro_step = b.step("introspection", "Run the introspection demo");
    intro_step.dependOn(&run_intro.step);

    const gen_exe = b.addExecutable(.{
        .name = "goose-generate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/generate_proxy.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "goose", .module = mod },
            },
        }),
    });
    b.installArtifact(gen_exe);

    const run_gen = b.addRunArtifact(gen_exe);
    run_gen.addPassthruArgs();
    const gen_step = b.step("generate", "Generate Zig proxy from D-Bus introspection");
    gen_step.dependOn(&run_gen.step);

    const mod_tests = b.addTest(.{
        .root_module = mod,
        .name = "goose",
    });

    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);

    const docs_step = b.step("docs", "Generate HTML documentation");
    const docs_install = b.addInstallDirectory(.{
        .source_dir = mod_tests.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });

    docs_step.dependOn(&docs_install.step);
}
