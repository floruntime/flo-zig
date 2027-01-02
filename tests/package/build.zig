//! A package that depends on the SDK the way the README says. CI builds it:
//! the SDK's own build finds its module without going through its name.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const flo = b.dependency("flo", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{ .name = "package", .root_module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    exe.root_module.addImport("flo", flo.module("flo"));
    b.installArtifact(exe);
}
