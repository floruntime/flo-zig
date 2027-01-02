const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The module a package that depends on this one gets by name.
    const flo_module = b.addModule("flo", .{
        .root_source_file = b.path("src/flo.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Unit tests. LLVM, because the self-hosted x86_64 backend in 0.15.2
    // fails to emit two processing tests ("no encoding found for: mov r64 m128").
    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/flo.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .use_llvm = true,
    });

    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // Live tests against a running server: FLO_ENDPOINT (and FLO_BINARY for
    // the version check). They skip without it, except under CI=1.
    const live_module = b.createModule(.{
        .root_source_file = b.path("tests/live.zig"),
        .target = target,
        .optimize = optimize,
    });
    live_module.addImport("flo", flo_module);
    const live_tests = b.addTest(.{ .root_module = live_module });
    const run_live_tests = b.addRunArtifact(live_tests);
    // The server's state, not the test binary, decides the result.
    run_live_tests.has_side_effects = true;
    const live_step = b.step("test-live", "Run the live tests against FLO_ENDPOINT");
    live_step.dependOn(&run_live_tests.step);

    // Basic example executable
    const basic_example_module = b.createModule(.{
        .root_source_file = b.path("examples/basic.zig"),
        .target = target,
        .optimize = optimize,
    });
    basic_example_module.addImport("flo", flo_module);

    const basic_example = b.addExecutable(.{
        .name = "example-basic",
        .root_module = basic_example_module,
    });

    const run_basic_example = b.addRunArtifact(basic_example);
    run_basic_example.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_basic_example.addArgs(args);
    }

    const run_step = b.step("run", "Run the basic example");
    run_step.dependOn(&run_basic_example.step);

    // Worker example executable
    const worker_example_module = b.createModule(.{
        .root_source_file = b.path("examples/worker.zig"),
        .target = target,
        .optimize = optimize,
    });
    worker_example_module.addImport("flo", flo_module);

    const worker_example = b.addExecutable(.{
        .name = "example-worker",
        .root_module = worker_example_module,
    });

    const run_worker_example = b.addRunArtifact(worker_example);
    run_worker_example.step.dependOn(b.getInstallStep());

    const run_worker_step = b.step("run-worker", "Run the worker example");
    run_worker_step.dependOn(&run_worker_example.step);

    // Stream Worker example executable
    const stream_worker_example_module = b.createModule(.{
        .root_source_file = b.path("examples/stream_worker.zig"),
        .target = target,
        .optimize = optimize,
    });
    stream_worker_example_module.addImport("flo", flo_module);

    const stream_worker_example = b.addExecutable(.{
        .name = "example-stream-worker",
        .root_module = stream_worker_example_module,
    });

    const run_stream_worker_example = b.addRunArtifact(stream_worker_example);
    run_stream_worker_example.step.dependOn(b.getInstallStep());

    const run_stream_worker_step = b.step("run-stream-worker", "Run the stream worker example");
    run_stream_worker_step.dependOn(&run_stream_worker_example.step);

    // Install examples
    b.installArtifact(basic_example);
    b.installArtifact(worker_example);
    b.installArtifact(stream_worker_example);
}
