// jig-pi v0.1 — Zig 0.13 Ecosystem Bridge (compiled via `jig build --link-zig`)
// Demonstrates reusing Zig's std.http.Client (native TLS/SSE), std.process.Child (bash),
// std.json (RFC 8259 JSONL encoding & SSE delta extraction), and std.fs from a
// formally verified Jig core across both `c11` and `qbe` backends.

const std = @import("std");

pub const JigConstSliceU8 = extern struct {
    ptr: [*]const u8,
    len: usize,
};

pub const JigSliceU8 = extern struct {
    ptr: [*]u8,
    len: usize,
};

const HistoryMsg = struct {
    role: []const u8,
    content: []u8,
};

var last_bash_exit_code: i64 = 0;
var history_init: bool = false;
var history_list: std.ArrayList(HistoryMsg) = undefined;

fn ensureHistory() *std.ArrayList(HistoryMsg) {
    if (!history_init) {
        history_list = std.ArrayList(HistoryMsg).init(std.heap.c_allocator);
        history_init = true;
    }
    return &history_list;
}

fn pushHistory(role: []const u8, content: []const u8) void {
    const gpa = std.heap.c_allocator;
    const h = ensureHistory();
    const dup = gpa.dupe(u8, content) catch return;
    h.append(.{ .role = role, .content = dup }) catch {
        gpa.free(dup);
    };
}

export fn pi_zig_last_exit_code() i64 {
    return last_bash_exit_code;
}

/// Runs `/bin/sh -c <cmd>` via Zig std.process.Child, captures stdout+stderr into `out_sl`,
/// stores exit code in `last_bash_exit_code`, and returns captured byte length (or -1 on error).
export fn pi_zig_bash_exec(cmd_sl: *const JigConstSliceU8, out_sl: *const JigSliceU8) i64 {
    const gpa = std.heap.c_allocator;
    const cmd = cmd_sl.ptr[0..cmd_sl.len];
    last_bash_exit_code = -1;

    var child = std.process.Child.init(&[_][]const u8{ "/bin/sh", "-c", cmd }, gpa);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;

    child.spawn() catch return -1;

    var stdout_buf = std.ArrayList(u8).init(gpa);
    defer stdout_buf.deinit();
    var stderr_buf = std.ArrayList(u8).init(gpa);
    defer stderr_buf.deinit();

    // Cap raw read at 256 KiB so Jig's verified trunc_core.compute_bounded_truncation
    // sees the full overflow beyond 50 KiB / 2,000 lines and enforces bounded truncation.
    const max_cap: usize = 262144;
    child.collectOutput(&stdout_buf, &stderr_buf, max_cap) catch {};
    const term = child.wait() catch return -1;

    last_bash_exit_code = switch (term) {
        .Exited => |c| @intCast(c),
        .Signal => |s| -@as(i64, @intCast(s)),
        else => -1,
    };

    var written: usize = 0;
    const n1 = @min(stdout_buf.items.len, out_sl.len);
    if (n1 > 0) {
        @memcpy(out_sl.ptr[0..n1], stdout_buf.items[0..n1]);
        written += n1;
    }
    if (stderr_buf.items.len > 0 and written < out_sl.len) {
        const rem = out_sl.len - written;
        const n2 = @min(stderr_buf.items.len, rem);
        if (n2 > 0) {
            @memcpy(out_sl.ptr[written .. written + n2], stderr_buf.items[0..n2]);
            written += n2;
        }
    }
    return @intCast(written);
}

/// Appends one RFC 8259 JSONL record to `path_sl` using Zig std.json.
export fn pi_zig_append_jsonl(
    path_sl: *const JigConstSliceU8,
    role_tag: u8,
    seq: usize,
    token_est: usize,
    content_sl: *const JigConstSliceU8,
) bool {
    const gpa = std.heap.c_allocator;
    const path = path_sl.ptr[0..path_sl.len];
    const content = content_sl.ptr[0..content_sl.len];
    const role_str: []const u8 = switch (role_tag) {
        1 => "user",
        2 => "assistant",
        3 => "tool",
        else => "system",
    };

    const Record = struct {
        seq: usize,
        role: []const u8,
        tokens: usize,
        content: []const u8,
    };

    var line = std.ArrayList(u8).init(gpa);
    defer line.deinit();
    std.json.stringify(Record{
        .seq = seq,
        .role = role_str,
        .tokens = token_est,
        .content = content,
    }, .{}, line.writer()) catch return false;
    line.append('\n') catch return false;

    const file = std.fs.cwd().createFile(path, .{ .truncate = false }) catch return false;
    defer file.close();
    file.seekFromEnd(0) catch return false;
    file.writeAll(line.items) catch return false;
    return true;
}

/// Emits one JSON event line to stdout for `--mode json` using Zig std.json.
export fn pi_zig_emit_json_event(
    event_sl: *const JigConstSliceU8,
    turn: usize,
    payload_sl: *const JigConstSliceU8,
) void {
    const gpa = std.heap.c_allocator;
    const Event = struct {
        event: []const u8,
        turn: usize,
        data: []const u8,
    };
    var buf = std.ArrayList(u8).init(gpa);
    defer buf.deinit();
    std.json.stringify(Event{
        .event = event_sl.ptr[0..event_sl.len],
        .turn = turn,
        .data = payload_sl.ptr[0..payload_sl.len],
    }, .{}, buf.writer()) catch return;
    buf.append('\n') catch return;
    std.io.getStdOut().writeAll(buf.items) catch {};
}

/// Offline Mock SSE or Live OpenAI/DeepSeek/Local-LLM SSE `/chat/completions` provider.
/// - If `JIG_PI_MOCK_SSE` env var is set to a fixture path, returns the `turn`-th (1-indexed)
///   `data: ...` SSE line from that file.
/// - Otherwise maintains full multi-turn conversation history and calls OpenAI/DeepSeek/Ollama
///   compatible `/chat/completions` with `stream: true` via Zig's native `std.http.Client`
///   (pure-Zig TLS 1.3, zero libcurl).
export fn pi_zig_provider_next_turn(
    turn: usize,
    prompt_sl: *const JigConstSliceU8,
    tool_obs_sl: *const JigConstSliceU8,
    out_sl: *const JigSliceU8,
) i64 {
    const gpa = std.heap.c_allocator;

    // 1. Offline Mock SSE mode (deterministic, zero network / zero API key)
    if (std.posix.getenv("JIG_PI_MOCK_SSE")) |mock_path| {
        const data = std.fs.cwd().readFileAlloc(gpa, mock_path, 1024 * 1024) catch return -1;
        defer gpa.free(data);

        var cur_turn: usize = 0;
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimRight(u8, raw_line, "\r");
            if (std.mem.startsWith(u8, line, "data: ")) {
                if (std.mem.eql(u8, line, "data: [DONE]")) continue;
                cur_turn += 1;
                if (cur_turn == turn) {
                    const n = @min(line.len, out_sl.len);
                    @memcpy(out_sl.ptr[0..n], line[0..n]);
                    return @intCast(n);
                }
            }
        }
        return -1;
    }

    // 2. Live OpenAI / DeepSeek / Local LLM SSE via Zig std.http.Client (pure-Zig TLS)
    const base_url = std.posix.getenv("OPENAI_BASE_URL") orelse "https://api.openai.com/v1/chat/completions";
    const is_local = std.mem.indexOf(u8, base_url, "127.0.0.1") != null or std.mem.indexOf(u8, base_url, "localhost") != null;
    const api_key = std.posix.getenv("OPENAI_API_KEY") orelse std.posix.getenv("DEEPSEEK_API_KEY") orelse (if (is_local) "local-no-key" else return -1);
    const model = std.posix.getenv("OPENAI_MODEL") orelse "gpt-4o-mini";

    const prompt = prompt_sl.ptr[0..prompt_sl.len];
    const obs = tool_obs_sl.ptr[0..tool_obs_sl.len];

    const h = ensureHistory();
    if (turn == 1) {
        pushHistory(
            "system",
            "You are jig-pi, a minimal coding agent. On each turn, output EXACTLY ONE single line with no markdown fences:\n" ++
                "  TOOL|read|<path>|<start_line>|<max_lines>\n" ++
                "  TOOL|write|<path>|<content>\n" ++
                "  TOOL|edit|<path>|<exact_old_text>|<new_text>\n" ++
                "  TOOL|bash|<shell_command>\n" ++
                "  FINAL|<concise_final_answer>\n" ++
                "Always verify fixes by running tests via TOOL|bash before emitting FINAL|.",
        );
        pushHistory("user", prompt);
    } else if (obs.len > 0) {
        const obs_msg = std.fmt.allocPrint(gpa, "[tool_result exit={d}]\n{s}", .{ last_bash_exit_code, obs }) catch return -1;
        defer gpa.free(obs_msg);
        pushHistory("user", obs_msg);
    }

    const WireMsg = struct { role: []const u8, content: []const u8 };
    const ReqBody = struct {
        model: []const u8,
        stream: bool,
        messages: []const WireMsg,
    };

    var wire_msgs = std.ArrayList(WireMsg).init(gpa);
    defer wire_msgs.deinit();
    for (h.items) |m| {
        wire_msgs.append(.{ .role = m.role, .content = m.content }) catch return -1;
    }

    var body_list = std.ArrayList(u8).init(gpa);
    defer body_list.deinit();
    std.json.stringify(ReqBody{
        .model = model,
        .stream = true,
        .messages = wire_msgs.items,
    }, .{}, body_list.writer()) catch return -1;

    var client = std.http.Client{ .allocator = gpa };
    defer client.deinit();

    const uri = std.Uri.parse(base_url) catch return -1;
    const auth_hdr = std.fmt.allocPrint(gpa, "Bearer {s}", .{api_key}) catch return -1;
    defer gpa.free(auth_hdr);

    var server_hdr_buf: [16384]u8 = undefined;
    var req = client.open(.POST, uri, .{
        .server_header_buffer = &server_hdr_buf,
        .extra_headers = &[_]std.http.Header{
            .{ .name = "Authorization", .value = auth_hdr },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "text/event-stream" },
        },
    }) catch return -1;
    defer req.deinit();

    req.transfer_encoding = .{ .content_length = body_list.items.len };
    req.send() catch return -1;
    req.writeAll(body_list.items) catch return -1;
    req.finish() catch return -1;
    req.wait() catch return -1;

    if (req.response.status != .ok) return -1;

    const resp_body = req.reader().readAllAlloc(gpa, 512 * 1024) catch return -1;
    defer gpa.free(resp_body);

    // Assemble SSE delta.content tokens into a normalized single-line `data: <content>`
    var content_acc = std.ArrayList(u8).init(gpa);
    defer content_acc.deinit();

    var lines = std.mem.splitScalar(u8, resp_body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (!std.mem.startsWith(u8, line, "data: ")) continue;
        const payload = line[6..];
        if (std.mem.eql(u8, payload, "[DONE]")) break;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, payload, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const choices = parsed.value.object.get("choices") orelse continue;
        if (choices != .array or choices.array.items.len == 0) continue;
        const first = choices.array.items[0];
        if (first != .object) continue;
        const delta = first.object.get("delta") orelse continue;
        if (delta != .object) continue;
        const content_val = delta.object.get("content") orelse continue;
        if (content_val == .string) {
            content_acc.appendSlice(content_val.string) catch break;
        }
    }

    const trimmed = std.mem.trim(u8, content_acc.items, " \r\n\t");
    if (trimmed.len == 0) return -1;
    pushHistory("assistant", trimmed);

    var assembled = std.ArrayList(u8).init(gpa);
    defer assembled.deinit();
    assembled.appendSlice("data: ") catch return -1;
    // Take first non-empty directive line
    const nl_pos = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    assembled.appendSlice(trimmed[0..nl_pos]) catch return -1;

    const n = @min(assembled.items.len, out_sl.len);
    @memcpy(out_sl.ptr[0..n], assembled.items[0..n]);
    return @intCast(n);
}
