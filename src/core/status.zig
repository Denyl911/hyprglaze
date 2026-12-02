//! Per-instance status file, read by supervisors (the Noctalia plugin).
//!
//! Location: `$XDG_RUNTIME_DIR/hyprglaze/<output>.json`, or the path given
//! with `--status-file`; an empty path disables it. Runtime dir, not state:
//! it is per-boot, and a clean exit removes the file, so a stale "running"
//! entry cannot survive a reboot. Written atomically (temp + rename) so a
//! reader never sees half a document.
//!
//! Why it exists: a config write that parses but fails later (shader compile,
//! missing palette) only reaches the daemon's log. A supervisor that wrote the
//! config cannot tell success from failure otherwise.

const std = @import("std");
const iohelp = @import("io_helper.zig");

const log = std.log.scoped(.status);

pub const Status = struct {
    version: u32 = 1,
    pid: i32,
    output: []const u8,
    effect: []const u8,
    shader: []const u8,
    theme: ?[]const u8 = null,
    reload_seq: u32 = 0,
    ok: bool = true,
    /// `error` is a Zig keyword, so the field (and its JSON key) is
    /// `last_error`; null when `ok` is true.
    last_error: ?[]const u8 = null,
    ts_ms: i64,
};

/// Resolve the status path. Returns an empty string when the feature is
/// disabled (no `XDG_RUNTIME_DIR`, or `--status-file ""`).
pub fn pathFor(allocator: std.mem.Allocator, override: ?[]const u8, output: ?[]const u8) ![]const u8 {
    if (override) |p| {
        if (p.len == 0) return allocator.dupe(u8, "");
        return allocator.dupe(u8, p);
    }
    const runtime_z = std.c.getenv("XDG_RUNTIME_DIR") orelse return allocator.dupe(u8, "");
    const runtime = std.mem.span(runtime_z);

    var name_buf: [128]u8 = undefined;
    const name = sanitize(output orelse "default", &name_buf);
    return std.fmt.allocPrint(allocator, "{s}/hyprglaze/{s}.json", .{ runtime, name });
}

fn sanitize(s: []const u8, buf: []u8) []const u8 {
    const n = @min(s.len, buf.len);
    for (s[0..n], 0..) |c, i| {
        buf[i] = if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-') c else '_';
    }
    return buf[0..n];
}

/// Best-effort write: status is diagnostic, never worth failing a frame for.
pub fn write(allocator: std.mem.Allocator, path: []const u8, status: Status) void {
    if (path.len == 0) return;
    const json = std.json.Stringify.valueAlloc(allocator, status, .{}) catch return;
    defer allocator.free(json);

    if (std.fs.path.dirname(path)) |dir| iohelp.makePath(dir) catch {};

    const tmp = std.fmt.allocPrint(allocator, "{s}.tmp", .{path}) catch return;
    defer allocator.free(tmp);

    iohelp.writeFile(tmp, json) catch |err| {
        log.debug("status write failed: {}", .{err});
        return;
    };
    iohelp.rename(tmp, path) catch |err| log.debug("status rename failed: {}", .{err});
}

pub fn remove(path: []const u8) void {
    if (path.len == 0) return;
    iohelp.deleteFile(path) catch {};
}

test "pathFor sanitizes the output name and honours the override" {
    const a = std.testing.allocator;
    const p = try pathFor(a, null, "DP-1");
    defer a.free(p);
    if (std.c.getenv("XDG_RUNTIME_DIR") != null) {
        try std.testing.expect(std.mem.endsWith(u8, p, "/hyprglaze/DP-1.json"));
    }

    const q = try pathFor(a, "HDMI/A-1", null);
    defer a.free(q);
    // Overrides are taken verbatim (the caller owns the path).
    try std.testing.expectEqualStrings("HDMI/A-1", q);

    const off = try pathFor(a, "", null);
    defer a.free(off);
    try std.testing.expectEqualStrings("", off);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("HDMI_A_1_x", sanitize("HDMI/A-1 x", &buf));
}