const std = @import("std");
const build_options = @import("build_options");
const mono = @import("../mono.zig");
const types = @import("../types.zig");

/// Optional LLVM-C backend (Spec 07 §4.2–4.5).
/// Linkage is strictly gated behind `-Denable-llvm` in `build.zig` so the default
/// `zig build` remains fast with zero heavy C++ dependencies.
pub const llvm_enabled: bool = build_options.enable_llvm;

pub fn compileWithLlvm(
    _: std.mem.Allocator,
    _: *const mono.MonoTirModule,
    _: *const types.TypePool,
    _: []const u8,
) !void {
    if (!llvm_enabled) return error.LlvmBackendDisabled;
    // When built with -Denable-llvm=true and system libLLVM linked, full IR emission plugs in here.
    return error.LlvmIrLoweringNotImplemented;
}

test "M20 T20.3: LLVM-C backend reports disabled by default without heavy linkage" {
    try std.testing.expect(!llvm_enabled);
}
