const std = @import("std");
const mono = @import("../mono.zig");
const types = @import("../types.zig");

/// Optional LLVM-C backend stub/interface (Spec 07 §4.2–4.5).
/// Linkage is strictly gated behind `-Denable-llvm` in `build.zig` so the default
/// `zig build` remains ultra-fast with zero heavy C++ dependencies.
pub const llvm_enabled: bool = false;

pub fn compileWithLlvm(
    _: std.mem.Allocator,
    _: *const mono.MonoTirModule,
    _: *const types.TypePool,
    _: []const u8,
) !void {
    return error.LlvmBackendDisabled;
}

test "M20 T20.3: LLVM-C backend reports disabled by default without heavy linkage" {
    try std.testing.expect(!llvm_enabled);
}
