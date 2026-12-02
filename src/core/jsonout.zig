//! JSON emission shared by the machine-readable CLI verbs
//! (`--dump -j`, `--list-effects -j`, `--list-themes -j`).

const std = @import("std");
const toml = @import("toml");

/// Print one JSON value to stdout, newline-terminated, and flush.
pub fn printJson(value: std.json.Value) !void {
    var buf: [8192]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    var w = std.Io.File.stdout().writer(io, &buf);
    var s = std.json.Stringify{ .writer = &w.interface };
    try s.write(value);
    try w.interface.writeAll("\n");
    try w.interface.flush();
}

/// Convert a parsed TOML value into the dynamic JSON tree. `arena` owns every
/// string and container, so callers free the whole conversion in one go.
pub fn fromToml(arena: std.mem.Allocator, v: toml.Value) std.mem.Allocator.Error!std.json.Value {
    return switch (v) {
        .string => |s| .{ .string = try arena.dupe(u8, s) },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .bool = b },
        .array => |arr| blk: {
            var out = std.json.Array.init(arena);
            for (arr.items) |item| try out.append(try fromToml(arena, item));
            break :blk .{ .array = out };
        },
        .table => |t| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = t.iterator();
            while (it.next()) |entry| {
                try out.put(arena, try arena.dupe(u8, entry.key_ptr.*), try fromToml(arena, entry.value_ptr.*));
            }
            break :blk .{ .object = out };
        },
        // Dates never appear in hyprglaze's schema; keep the dump total
        // instead of failing on a hand-written config.
        .date, .time, .datetime => .{ .string = @tagName(v) },
    };
}