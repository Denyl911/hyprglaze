const std = @import("std");
const iohelp = @import("io_helper.zig");
const jsonout = @import("jsonout.zig");

const log = std.log.scoped(.palette);

const embedded_themes_json = @embedFile("../data/themes.json");

pub const max_palette_colors = 16;

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,

    pub fn fromHex(hex: []const u8) !Color {
        // Accept "#RRGGBB" or "RRGGBB"
        const s = if (hex.len > 0 and hex[0] == '#') hex[1..] else hex;
        if (s.len != 6) return error.InvalidHexColor;

        const r = std.fmt.parseUnsigned(u8, s[0..2], 16) catch return error.InvalidHexColor;
        const g = std.fmt.parseUnsigned(u8, s[2..4], 16) catch return error.InvalidHexColor;
        const b = std.fmt.parseUnsigned(u8, s[4..6], 16) catch return error.InvalidHexColor;

        return .{
            .r = @as(f32, @floatFromInt(r)) / 255.0,
            .g = @as(f32, @floatFromInt(g)) / 255.0,
            .b = @as(f32, @floatFromInt(b)) / 255.0,
        };
    }
};

pub const Palette = struct {
    name: [128]u8 = undefined,
    name_len: u8 = 0,
    colors: [max_palette_colors]Color = undefined,
    color_count: u8 = 0,
    background: Color = .{ .r = 0, .g = 0, .b = 0 },
    foreground: Color = .{ .r = 1, .g = 1, .b = 1 },

    pub fn themeName(self: *const Palette) []const u8 {
        return self.name[0..self.name_len];
    }
};

const color_keys = [16][]const u8{
    "color_01", "color_02", "color_03", "color_04",
    "color_05", "color_06", "color_07", "color_08",
    "color_09", "color_10", "color_11", "color_12",
    "color_13", "color_14", "color_15", "color_16",
};

const ThemesData = struct {
    data: []const u8,
    owned: bool,
};

/// Returns the themes.json payload. Prefers a user override at
/// `$XDG_CONFIG_HOME/hyprglaze/themes.json` (or `~/.config/hyprglaze/themes.json`);
/// otherwise falls back to the embedded Gogh snapshot baked in at build time.
fn readThemesData(allocator: std.mem.Allocator) !ThemesData {
    var path_buf: [512]u8 = undefined;
    const override_path = blk: {
        if (std.c.getenv("XDG_CONFIG_HOME")) |config_home_z| {
            const config_home = std.mem.span(config_home_z);
            break :blk std.fmt.bufPrint(&path_buf, "{s}/hyprglaze/themes.json", .{config_home}) catch null;
        }
        if (std.c.getenv("HOME")) |home_z| {
            const home = std.mem.span(home_z);
            break :blk std.fmt.bufPrint(&path_buf, "{s}/.config/hyprglaze/themes.json", .{home}) catch null;
        }
        break :blk null;
    };

    if (override_path) |p| {
        if (iohelp.readFileAlloc(allocator, p, 64 * 1024 * 1024)) |data| {
            defer allocator.free(data);
            // MERGE, not replace: the override file is where tooling drops
            // generated themes (e.g. a live palette), and replacing the whole
            // list would make every bundled theme vanish. Override entries
            // come first so a user's version wins over the bundled one.
            if (mergeThemes(allocator, embedded_themes_json, data)) |merged| {
                log.info("using theme override: {s}", .{p});
                return .{ .data = merged, .owned = true };
            } else |err| {
                log.warn("theme override '{s}' is unusable ({}); using bundled themes", .{ p, err });
            }
        } else |_| {}
    }

    return .{ .data = embedded_themes_json, .owned = false };
}

/// Concatenate two theme arrays: entries from `override` first (they win on a
/// name collision, case-insensitively), then the bundled entries they do not
/// shadow. Invalid override data is an error, never a silent wipe.
fn mergeThemes(allocator: std.mem.Allocator, embedded: []const u8, override: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try std.json.parseFromSlice(std.json.Value, arena, embedded, .{});
    const over = try std.json.parseFromSlice(std.json.Value, arena, override, .{});
    if (base.value != .array or over.value != .array) return error.InvalidThemes;

    var out = std.json.Array.init(arena);
    var seen = std.StringHashMap(void).init(arena);

    for (over.value.array.items) |item| {
        if (item != .object) continue;
        const name = item.object.get("name") orelse continue;
        if (name != .string) continue;
        const key = try arena.dupe(u8, name.string);
        try seen.put(key, {});
        try out.append(item);
    }
    for (base.value.array.items) |item| {
        if (item != .object) {
            try out.append(item);
            continue;
        }
        const name = item.object.get("name") orelse {
            try out.append(item);
            continue;
        };
        if (name != .string) {
            try out.append(item);
            continue;
        }
        var shadowed = false;
        var it = seen.keyIterator();
        while (it.next()) |key| {
            if (std.ascii.eqlIgnoreCase(key.*, name.string)) {
                shadowed = true;
                break;
            }
        }
        if (!shadowed) try out.append(item);
    }

    return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .array = out }, .{});
}

test "mergeThemes: override wins by name and keeps the bundled rest" {
    const embedded = "[{\"name\":\"A\",\"background\":\"#111111\"},{\"name\":\"B\",\"background\":\"#222222\"}]";
    const override = "[{\"name\":\"a\",\"background\":\"#999999\"},{\"name\":\"Live\",\"background\":\"#333333\"}]";
    const merged = try mergeThemes(std.testing.allocator, embedded, override);
    defer std.testing.allocator.free(merged);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, merged, .{});
    defer parsed.deinit();
    const arr = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expectEqualStrings("a", arr[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("#999999", arr[0].object.get("background").?.string);
    try std.testing.expectEqualStrings("Live", arr[1].object.get("name").?.string);
    try std.testing.expectEqualStrings("B", arr[2].object.get("name").?.string);
}

test "mergeThemes rejects a non-array override" {
    try std.testing.expectError(
        error.InvalidThemes,
        mergeThemes(std.testing.allocator, "[]", "{}"),
    );
}

pub fn loadTheme(allocator: std.mem.Allocator, theme_name: []const u8) !Palette {
    const td = try readThemesData(allocator);
    defer if (td.owned) allocator.free(td.data);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, td.data, .{}) catch |err| {
        log.err("failed to parse themes.json: {}", .{err});
        return err;
    };
    defer parsed.deinit();

    const themes = themeList(parsed.value) catch |err| {
        log.err("themes.json must be an array of theme objects", .{});
        return err;
    };

    // Case-insensitive name search
    for (themes) |theme| {
        if (theme != .object) continue;
        const name_val = theme.object.get("name") orelse continue;
        if (name_val != .string) continue;

        if (std.ascii.eqlIgnoreCase(name_val.string, theme_name)) {
            return parseTheme(theme.object, name_val.string);
        }
    }

    log.err("theme '{s}' not found", .{theme_name});
    return error.ThemeNotFound;
}

pub fn listThemes(allocator: std.mem.Allocator, json: bool) !void {
    const td = try readThemesData(allocator);
    defer if (td.owned) allocator.free(td.data);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, td.data, .{});
    defer parsed.deinit();

    if (json) {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var arr = std.json.Array.init(arena);
        for (try themeList(parsed.value)) |theme| {
            if (theme != .object) continue;
            const obj = theme.object;
            const name_val = obj.get("name") orelse continue;
            if (name_val != .string) continue;

            var o: std.json.ObjectMap = .empty;
            try o.put(arena, "name", .{ .string = try arena.dupe(u8, name_val.string) });
            try putThemeString(&o, arena, obj, "variant");
            try putThemeString(&o, arena, obj, "background");
            try putThemeString(&o, arena, obj, "foreground");
            try putThemeString(&o, arena, obj, "cursor");

            var colors = std.json.Array.init(arena);
            var i: usize = 1;
            while (i <= max_palette_colors) : (i += 1) {
                var key_buf: [16]u8 = undefined;
                const key = std.fmt.bufPrint(&key_buf, "color_{d:0>2}", .{i}) catch break;
                if (obj.get(key)) |c| {
                    if (c == .string) try colors.append(.{ .string = try arena.dupe(u8, c.string) });
                }
            }
            try o.put(arena, "colors", .{ .array = colors });
            try arr.append(.{ .object = o });
        }
        try jsonout.printJson(.{ .array = arr });
        return;
    }

    var stdout_buf: [4096]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    var count: usize = 0;
    for (try themeList(parsed.value)) |theme| {
        if (theme != .object) continue;
        if (theme.object.get("name")) |name_val| {
            if (name_val == .string) {
                try stdout.print("{s}\n", .{name_val.string});
                count += 1;
            }
        }
    }
    try stdout.print("\n{d} themes available\n", .{count});
    try stdout.flush();
}

fn putThemeString(o: *std.json.ObjectMap, arena: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !void {
    if (obj.get(key)) |v| {
        if (v == .string) try o.put(arena, key, .{ .string = try arena.dupe(u8, v.string) });
    }
}

/// Whether a theme name exists in themes.json (case-insensitive, like
/// `loadTheme`). Used by `--set theme=…` to reject typos before writing.
pub fn hasTheme(allocator: std.mem.Allocator, name: []const u8) !bool {
    const td = try readThemesData(allocator);
    defer if (td.owned) allocator.free(td.data);

    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, td.data, .{});
    defer parsed.deinit();

    for (try themeList(parsed.value)) |theme| {
        if (theme != .object) continue;
        const name_val = theme.object.get("name") orelse continue;
        if (name_val != .string) continue;
        if (std.ascii.eqlIgnoreCase(name_val.string, name)) return true;
    }
    return false;
}

fn parseTheme(obj: std.json.ObjectMap, name: []const u8) Palette {
    var palette = Palette{};

    const name_len: u8 = @intCast(@min(name.len, 128));
    @memcpy(palette.name[0..name_len], name[0..name_len]);
    palette.name_len = name_len;

    // Parse 16 colors
    for (color_keys) |key| {
        if (obj.get(key)) |val| {
            if (val == .string) {
                if (Color.fromHex(val.string)) |color| {
                    palette.colors[palette.color_count] = color;
                    palette.color_count += 1;
                } else |_| {}
            }
        }
    }

    // Parse background/foreground
    if (obj.get("background")) |val| {
        if (val == .string) {
            palette.background = Color.fromHex(val.string) catch palette.background;
        }
    }
    if (obj.get("foreground")) |val| {
        if (val == .string) {
            palette.foreground = Color.fromHex(val.string) catch palette.foreground;
        }
    }

    return palette;
}

/// The top-level array of theme objects. themes.json can be a user
/// override, so its shape is checked rather than trusted.
fn themeList(root: std.json.Value) ![]const std.json.Value {
    if (root != .array) return error.InvalidThemesFile;
    return root.array.items;
}

test "Color.fromHex parses RRGGBB with and without #" {
    const c1 = try Color.fromHex("#ff8040");
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), c1.r, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), c1.g, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 64.0 / 255.0), c1.b, 0.01);

    const c2 = try Color.fromHex("000000");
    try std.testing.expectEqual(@as(f32, 0.0), c2.r);
}

test "Color.fromHex rejects invalid input" {
    try std.testing.expectError(error.InvalidHexColor, Color.fromHex("#xyz"));
    try std.testing.expectError(error.InvalidHexColor, Color.fromHex("#abcd"));
    try std.testing.expectError(error.InvalidHexColor, Color.fromHex(""));
}

test "parseTheme extracts colors and bg/fg from JSON object" {
    const allocator = std.testing.allocator;
    const json =
        \\{
        \\  "name": "test-theme",
        \\  "background": "#101010",
        \\  "foreground": "#e0e0e0",
        \\  "color_01": "#ff0000",
        \\  "color_02": "#00ff00",
        \\  "color_03": "#0000ff"
        \\}
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();

    const pal = parseTheme(parsed.value.object, "test-theme");
    try std.testing.expectEqual(@as(u8, 3), pal.color_count);
    try std.testing.expectEqualStrings("test-theme", pal.themeName());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), pal.colors[0].r, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0 / 255.0), pal.background.r, 0.01);
}

test "themeList rejects a malformed themes file instead of panicking" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"name\": \"x\"}", .{});
    defer parsed.deinit();
    try std.testing.expectError(error.InvalidThemesFile, themeList(parsed.value));

    const mixed = try std.json.parseFromSlice(std.json.Value, allocator, "[1, \"a\", {\"name\": \"ok\"}]", .{});
    defer mixed.deinit();
    try std.testing.expectEqual(@as(usize, 3), (try themeList(mixed.value)).len);
}
