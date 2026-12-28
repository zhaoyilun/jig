const std = @import("std");

pub const Span = struct {
    file: []const u8 = "",
    start_line: usize = 1,
    start_col: usize = 1,
    end_line: usize = 1,
    end_col: usize = 1,
    byte_start: usize = 0,
    byte_end: usize = 0,
};

pub const ConflictNode = struct {
    decl_id: []const u8,
    reason: []const u8,
    span: Span,
};

pub const DependencyInfo = struct {
    decl_id: []const u8,
    kind: []const u8,
    caps: []const []const u8,
    signature: []const u8,
};

pub const ContextSlice = struct {
    target_decl_id: []const u8,
    spec_hash: ?[]const u8 = null,
    dependencies: []const DependencyInfo = &.{},
    source_excerpt: []const u8 = "",
};

pub const Severity = enum {
    @"error",
    warning,
    note,

    pub fn asStr(self: Severity) []const u8 {
        return switch (self) {
            .@"error" => "error",
            .warning => "warning",
            .note => "note",
        };
    }
};

pub const TriageInfo = struct {
    verdict: []const u8,
    action_hint: []const u8,
    bmc_depth: usize = 3,
    bmc_status: []const u8 = "unknown",
    unconstrained_modifies: []const []const u8 = &.{},
    blamed_clause_span: Span = .{},
};

pub const Diagnostic = struct {
    decl_id: []const u8,
    error_code: []const u8,
    severity: Severity = .@"error",
    span: Span,
    message: []const u8,
    conflict_chain: []const ConflictNode = &.{},
    counterexample: ?[]const u8 = null, // placeholder null for M1 (real Z3 in M2)
    triage: ?TriageInfo = null,
    context_slice: ContextSlice,
};

pub const Stats = struct {
    files_checked: usize = 1,
    decls_analyzed: usize = 0,
    smt_obligations: usize = 0,
    smt_proved: usize = 0,
    smt_refuted: usize = 0,
    proven_bounds: usize = 0,
    elapsed_ms: f64 = 0.0,
    solver_version: ?[]const u8 = null,
    elided_bounds_checks: usize = 0,
    elided_overflow_checks: usize = 0,
    elided_div_checks: usize = 0,
    retained_checks: usize = 0,
    proved_restrict_params: usize = 0,
    total_units: usize = 0,
    recompiled_units: usize = 0,
    cache_hits: usize = 0,
    link_ms: f64 = 0.0,
};

pub const DiagList = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Diagnostic),

    pub fn init(allocator: std.mem.Allocator) DiagList {
        return .{
            .allocator = allocator,
            .items = std.ArrayList(Diagnostic).init(allocator),
        };
    }

    pub fn add(
        self: *DiagList,
        decl_id: []const u8,
        error_code: []const u8,
        span: Span,
        message: []const u8,
        conflict_chain: []const ConflictNode,
        source_excerpt: []const u8,
    ) !void {
        try self.items.append(.{
            .decl_id = decl_id,
            .error_code = error_code,
            .severity = .@"error",
            .span = span,
            .message = message,
            .conflict_chain = conflict_chain,
            .counterexample = null,
            .context_slice = .{
                .target_decl_id = decl_id,
                .spec_hash = null,
                .dependencies = &.{},
                .source_excerpt = source_excerpt,
            },
        });
    }

    pub fn addWithCounterexample(
        self: *DiagList,
        decl_id: []const u8,
        error_code: []const u8,
        span: Span,
        message: []const u8,
        conflict_chain: []const ConflictNode,
        source_excerpt: []const u8,
        counterexample_json: []const u8,
    ) !void {
        try self.items.append(.{
            .decl_id = decl_id,
            .error_code = error_code,
            .severity = .@"error",
            .span = span,
            .message = message,
            .conflict_chain = conflict_chain,
            .counterexample = counterexample_json,
            .context_slice = .{
                .target_decl_id = decl_id,
                .spec_hash = null,
                .dependencies = &.{},
                .source_excerpt = source_excerpt,
            },
        });
    }

    pub fn hasErrors(self: *const DiagList) bool {
        for (self.items.items) |d| {
            if (d.severity == .@"error") return true;
        }
        return false;
    }

    pub fn writeJson(self: *const DiagList, writer: anytype, command: []const u8, stats: Stats) !void {
        const ok = !self.hasErrors();
        try writer.writeAll("{\"protocol_version\":\"0.1.0\",\"command\":");
        try writeJsonString(writer, command);
        try writer.print(",\"ok\":{s},\"solver_version\":", .{if (ok) "true" else "false"});
        if (stats.solver_version) |sv| {
            try writeJsonString(writer, sv);
        } else {
            try writer.writeAll("null");
        }
        try writer.writeAll(",\"diagnostics\":[");
        for (self.items.items, 0..) |d, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"decl_id\":");
            try writeJsonString(writer, d.decl_id);
            try writer.writeAll(",\"error_code\":");
            try writeJsonString(writer, d.error_code);
            try writer.writeAll(",\"severity\":");
            try writeJsonString(writer, d.severity.asStr());
            try writer.writeAll(",\"span\":");
            try writeSpanJson(writer, d.span);
            try writer.writeAll(",\"message\":");
            try writeJsonString(writer, d.message);
            try writer.writeAll(",\"conflict_chain\":[");
            for (d.conflict_chain, 0..) |c, ci| {
                if (ci > 0) try writer.writeByte(',');
                try writer.writeAll("{\"decl_id\":");
                try writeJsonString(writer, c.decl_id);
                try writer.writeAll(",\"reason\":");
                try writeJsonString(writer, c.reason);
                try writer.writeAll(",\"span\":");
                try writeSpanJson(writer, c.span);
                try writer.writeByte('}');
            }
            try writer.writeAll("],\"counterexample\":");
            if (d.counterexample) |ce| {
                try writer.writeAll(ce);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"context_slice\":{\"target_decl_id\":");
            try writeJsonString(writer, d.context_slice.target_decl_id);
            try writer.writeAll(",\"spec_hash\":");
            if (d.context_slice.spec_hash) |sh| {
                try writeJsonString(writer, sh);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"dependencies\":[");
            for (d.context_slice.dependencies, 0..) |dep, di| {
                if (di > 0) try writer.writeByte(',');
                try writer.writeAll("{\"decl_id\":");
                try writeJsonString(writer, dep.decl_id);
                try writer.writeAll(",\"kind\":");
                try writeJsonString(writer, dep.kind);
                try writer.writeAll(",\"caps\":[");
                for (dep.caps, 0..) |cp, cpi| {
                    if (cpi > 0) try writer.writeByte(',');
                    try writeJsonString(writer, cp);
                }
                try writer.writeAll("],\"signature\":");
                try writeJsonString(writer, dep.signature);
                try writer.writeByte('}');
            }
            try writer.writeAll("],\"source_excerpt\":");
            try writeJsonString(writer, d.context_slice.source_excerpt);
            try writer.writeByte('}');
            if (d.triage) |tr| {
                try writer.writeAll(",\"triage\":{\"verdict\":");
                try writeJsonString(writer, tr.verdict);
                try writer.writeAll(",\"action_hint\":");
                try writeJsonString(writer, tr.action_hint);
                try writer.print(",\"bmc_depth\":{d},\"bmc_status\":", .{tr.bmc_depth});
                try writeJsonString(writer, tr.bmc_status);
                try writer.writeAll(",\"unconstrained_modifies\":[");
                for (tr.unconstrained_modifies, 0..) |um, ui| {
                    if (ui > 0) try writer.writeByte(',');
                    try writeJsonString(writer, um);
                }
                try writer.writeAll("],\"blamed_clause_span\":");
                try writeSpanJson(writer, tr.blamed_clause_span);
                try writer.writeByte('}');
            }
            try writer.writeByte('}');
        }
        try writer.print(
            "],\"stats\":{{\"files_checked\":{d},\"decls_analyzed\":{d},\"smt_obligations\":{d},\"smt_proved\":{d},\"smt_refuted\":{d},\"proven_bounds\":{d},\"elided_bounds_checks\":{d},\"elided_overflow_checks\":{d},\"elided_div_checks\":{d},\"retained_checks\":{d},\"proved_restrict_params\":{d},\"total_units\":{d},\"recompiled_units\":{d},\"cache_hits\":{d},\"link_ms\":{d:.2},\"elapsed_ms\":{d:.2}}}}}\n",
            .{
                stats.files_checked,
                stats.decls_analyzed,
                stats.smt_obligations,
                stats.smt_proved,
                stats.smt_refuted,
                stats.proven_bounds,
                stats.elided_bounds_checks,
                stats.elided_overflow_checks,
                stats.elided_div_checks,
                stats.retained_checks,
                stats.proved_restrict_params,
                stats.total_units,
                stats.recompiled_units,
                stats.cache_hits,
                stats.link_ms,
                stats.elapsed_ms,
            },
        );
    }

    pub fn writeHuman(self: *const DiagList, writer: anytype) !void {
        for (self.items.items) |d| {
            try writer.print("{s}:{d}:{d}: {s} [{s}] ({s}): {s}\n", .{
                d.span.file,
                d.span.start_line,
                d.span.start_col,
                d.severity.asStr(),
                d.error_code,
                d.decl_id,
                d.message,
            });
            for (d.conflict_chain) |c| {
                try writer.print("  note: {s} — {s} ({s}:{d}:{d})\n", .{
                    c.decl_id,
                    c.reason,
                    c.span.file,
                    c.span.start_line,
                    c.span.start_col,
                });
            }
            if (d.counterexample) |ce| {
                try writer.print("  counterexample: {s}\n", .{ce});
            }
        }
    }
};

fn writeSpanJson(writer: anytype, s: Span) !void {
    try writer.writeAll("{\"file\":");
    try writeJsonString(writer, s.file);
    try writer.print(",\"start_line\":{d},\"start_col\":{d},\"end_line\":{d},\"end_col\":{d},\"byte_start\":{d},\"byte_end\":{d}}}", .{
        s.start_line,
        s.start_col,
        s.end_line,
        s.end_col,
        s.byte_start,
        s.byte_end,
    });
}

pub fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try writer.print("\\u{x:0>4}", .{ch});
                } else {
                    try writer.writeByte(ch);
                }
            },
        }
    }
    try writer.writeByte('"');
}

pub fn extractLine(source: []const u8, line_no: usize) []const u8 {
    var cur: usize = 1;
    var start: usize = 0;
    for (source, 0..) |ch, i| {
        if (cur == line_no) {
            start = i;
            var end = i;
            while (end < source.len and source[end] != '\n') : (end += 1) {}
            return source[start..end];
        }
        if (ch == '\n') cur += 1;
    }
    return "";
}
