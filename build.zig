const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const enable_llvm = b.option(bool, "enable-llvm", "Link optional LLVM-C backend (default false)") orelse false;

    const opts = b.addOptions();
    opts.addOption(bool, "enable_llvm", enable_llvm);
    const jig_os_c = b.build_root.handle.readFileAlloc(b.allocator, "runtime/jig_os.c", 1024 * 1024) catch "";
    opts.addOption([]const u8, "jig_os_c", jig_os_c);

    const exe = b.addExecutable(.{
        .name = "jig",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addOptions("build_options", opts);

    if (enable_llvm) {
        // Attempt to link system LLVM-C when explicitly enabled.
        exe.linkLibC();
        exe.linkSystemLibrary("LLVM");
    }

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the jig compiler");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    unit_tests.root_module.addOptions("build_options", opts);
    if (enable_llvm) {
        unit_tests.linkLibC();
        unit_tests.linkSystemLibrary("LLVM");
    }
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const stdlib_tests = b.addTest(.{
        .root_source_file = b.path("stdlib/arena.zig"),
        .target = target,
        .optimize = optimize,
    });
    const run_stdlib_tests = b.addRunArtifact(stdlib_tests);
    test_step.dependOn(&run_stdlib_tests.step);
}
