const std = @import("std");
const toml = @import("toml");
const iohelp = @import("io_helper.zig");
const workspace_slide = @import("workspace_slide.zig");

const log = std.log.scoped(.config);

/// Workspace-slide override. `auto` mirrors whatever animation is
/// detected from Hyprland; the rest force an axis or disable sliding.
pub const WorkspaceSlideOverride = enum { auto, horizontal, vertical, none };

/// Generic key-value params for effects to read from their config section.
/// Avoids coupling effects to the Config struct.
pub const EffectParams = struct {
    table: ?toml.Table,

    pub fn getFloat(self: EffectParams, key: []const u8, default: f32) f32 {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .float => @floatCast(val.float),
                    .integer => @floatFromInt(val.integer),
                    else => default,
                };
            }
        }
        return default;
    }

    pub fn getInt(self: EffectParams, key: []const u8, default: i64) i64 {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .integer => val.integer,
                    else => default,
                };
            }
        }
        return default;
    }

    /// Returns a string value from the section, or `default` if missing.
    ///
    /// LIFETIME: the returned slice points into `Config.raw_arena` (the
    /// arena owned by the parent Config). It is invalidated by the next
    /// `reloadConfig` in the main loop. **Consume immediately** — pass it
    /// to a function that copies it (e.g. `Texture.loadFromFile`,
    /// `bufPrint`). Do NOT store it on a Context struct that survives
    /// across frames; that's a use-after-free waiting to happen.
    pub fn getString(self: EffectParams, key: []const u8, default: ?[]const u8) ?[]const u8 {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .string => val.string,
                    else => default,
                };
            }
        }
        return default;
    }

    pub fn getBool(self: EffectParams, key: []const u8, default: bool) bool {
        if (self.table) |t| {
            if (t.get(key)) |val| {
                return switch (val) {
                    .boolean => val.boolean,
                    else => default,
                };
            }
        }
        return default;
    }

    pub const empty = EffectParams{ .table = null };
};

pub const Config = struct {
    effect: []const u8,
    shader: []const u8,
    theme: ?[]const u8,
    /// `output` — name of the monitor to render on, as reported by
    /// `hyprctl monitors`. null = the focused monitor at startup. Bound when
    /// the layer surface is created, so a change needs a restart.
    output: ?[]const u8,
    /// `output_wait` — seconds to wait for the output to come back after it
    /// is removed (a monitor power cycle, a mode change) before giving up
    /// and exiting non-zero. 0 = wait forever. Default 60 when `output` is
    /// set (a pinned instance has a supervisor that restarts it), 0
    /// otherwise (an unpinned one usually does not).
    output_wait: f32,
    /// Whether `output_wait` was written in the file. The default depends
    /// on `output`, which `--output` can set after parsing.
    output_wait_set: bool,
    transition_duration: f32,
    /// `[transition] fade_in` — seconds to fade in from the theme
    /// background on launch and whenever the surface is rebuilt (a
    /// reconnect, a lost context, the output coming back). 0 disables.
    fade_in: f32,
    cursor_smoothing: f32,
    /// `[cursor] sensitivity` — scales the pointer's offset from the screen
    /// centre before it reaches effects and iMouse. 1 = untouched.
    cursor_sensitivity: f32,
    /// `[cursor] ignore_in_window` — hold the last position from outside the
    /// focused window while the pointer is inside it.
    cursor_ignore_in_window: bool,
    geometry_smoothing: f32,
    /// `[transition] workspace_slide` — axis override, default auto.
    workspace_slide: WorkspaceSlideOverride,
    /// `[transition] workspace_duration` — seconds; 0 = auto (detected
    /// from Hyprland's animation speed). Bezier easing only.
    workspace_duration: f32,
    /// `[transition] workspace_spring = "mass,stiffness,dampening"` —
    /// mirrors a custom `hl.curve` spring (Hyprland does not expose
    /// spring parameters over IPC). null = hyprutils defaults.
    workspace_spring: ?workspace_slide.Spring,
    /// `[transition] window_spring = "mass,stiffness,dampening"` — the
    /// same mirror for the spring on Hyprland's window move animation.
    window_spring: ?workspace_slide.Spring,
    config_path: []const u8,

    /// Arena that owns every string slice inside `raw_table` (and hence
    /// every slice returned by `EffectParams.getString`). Freed in
    /// `Config.deinit`, which means a `reloadConfig` swap invalidates all
    /// outstanding string slices borrowed from this Config.
    raw_arena: ?std.heap.ArenaAllocator = null,
    /// Top-level TOML table. Effect params are read out of it lazily via
    /// `effectParams(cfg, "<section>")`. Slices into nested string values
    /// live in `raw_arena` — see the lifetime warning on
    /// `EffectParams.getString`.
    raw_table: ?toml.Table = null,
    /// Resolved override table for the active output (from `[output.<name>]`
    /// or `[outputs.<name>]`), if any. Effect params are read from it first.
    output_override: ?toml.Table = null,
};

pub fn load(allocator: std.mem.Allocator, path: []const u8) !Config {
    const expanded = try expandHome(allocator, path);
    defer allocator.free(expanded);

    const data = iohelp.readFileAlloc(allocator, expanded, 1024 * 1024) catch |err| {
        log.err("failed to read config '{s}': {}", .{ expanded, err });
        return err;
    };
    defer allocator.free(data);

    return parse(allocator, data, path);
}

pub fn parse(allocator: std.mem.Allocator, data: []const u8, source_path: []const u8) !Config {
    // Parse as generic Table to retain all sections
    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();

    const result = parser.parseString(data) catch |err| {
        if (parser.error_info) |info| {
            switch (info) {
                .parse => |pos| log.warn("TOML parse error at line {d} (pos {d})", .{ pos.line, pos.pos }),
                .struct_mapping => log.warn("TOML struct mapping error", .{}),
                // Only raised under Options.disallow_unknown_fields, which we
                // leave off: parsing into a generic Table has no fields to miss.
                .unknown_fields => |uf| log.warn("TOML unknown keys: {d}", .{uf.keys.len}),
            }
        }
        return err;
    };
    // Don't deinit result on success — we keep the arena alive for effect
    // params (Config.raw_arena owns it from here).
    errdefer result.deinit();

    const t = result.value;

    // Helper to read top-level string
    const effect_name = if (t.get("effect")) |v| (if (v == .string) v.string else "particles") else "particles";
    const shader_str = if (t.get("shader")) |v| (if (v == .string) v.string else "") else "";
    const theme_str = if (t.get("theme")) |v| (if (v == .string) v.string else null) else null;
    // Unlike the keys above, a wrong-typed `output` is not silently ignored:
    // falling back to "the focused monitor" would put two instances driven
    // from the same config template onto the same screen, and the adjacent
    // failure — a well-formed name that matches nothing — is already fatal.
    // Warn so the two paths do not give opposite diagnostics for one key.
    const output_str = if (t.get("output")) |v| blk: {
        if (v == .string) break :blk v.string;
        log.warn("config key 'output' must be a quoted string — ignoring it", .{});
        break :blk null;
    } else null;

    const output_wait = if (t.get("output_wait")) |v| switch (v) {
        .float => |f| @as(f32, @floatCast(f)),
        .integer => |i| @as(f32, @floatFromInt(i)),
        else => defaultOutputWait(output_str),
    } else defaultOutputWait(output_str);

    // Read core sections
    const transition_params = effectParamsFromTable(t, "transition");
    const cursor_params = effectParamsFromTable(t, "cursor");
    const geometry_params = effectParamsFromTable(t, "geometry");

    const effect_dup = try allocator.dupe(u8, effect_name);
    errdefer allocator.free(effect_dup);
    const shader_dup = try allocator.dupe(u8, shader_str);
    errdefer allocator.free(shader_dup);
    const theme_dup = if (theme_str) |ts| try allocator.dupe(u8, ts) else null;
    errdefer if (theme_dup) |td| allocator.free(td);
    const output_dup = if (output_str) |os| try allocator.dupe(u8, os) else null;
    errdefer if (output_dup) |od| allocator.free(od);

    return .{
        .effect = effect_dup,
        .shader = shader_dup,
        .theme = theme_dup,
        .output = output_dup,
        .output_wait = @max(0.0, output_wait),
        .output_wait_set = t.get("output_wait") != null,
        .transition_duration = transition_params.getFloat("duration", 0.3),
        .fade_in = @max(0.0, transition_params.getFloat("fade_in", 1.0)),
        .cursor_smoothing = cursor_params.getFloat("smoothing", 0.0),
        .cursor_sensitivity = @max(0.0, cursor_params.getFloat("sensitivity", 1.0)),
        .cursor_ignore_in_window = cursor_params.getBool("ignore_in_window", false),
        .geometry_smoothing = geometry_params.getFloat("smoothing", 0.0),
        .workspace_slide = parseSlideOverride(transition_params.getString("workspace_slide", null)),
        .workspace_duration = transition_params.getFloat("workspace_duration", 0),
        .workspace_spring = parseSpring(transition_params.getString("workspace_spring", null)),
        .window_spring = parseSpring(transition_params.getString("window_spring", null)),
        .config_path = try allocator.dupe(u8, source_path),
        .raw_arena = result.arena,
        .raw_table = t,
    };
}

pub fn applyOutputOverride(cfg: *Config, allocator: std.mem.Allocator, output_name: ?[]const u8) void {
    const root_table = cfg.raw_table orelse return;
    const overrides_val = blk: {
        if (root_table.get("outputs")) |v| break :blk v;
        if (root_table.get("output")) |v| {
            if (v == .table) break :blk v;
        }
        break :blk null;
    } orelse return;
    if (overrides_val != .table) return;
    const name = output_name orelse return;
    const ov_val = overrides_val.table.*.get(name) orelse return;
    if (ov_val != .table) return;
    const t = ov_val.table.*;
    cfg.output_override = t;

    if (t.get("effect")) |v| {
        if (v == .string) {
            allocator.free(cfg.effect);
            cfg.effect = allocator.dupe(u8, v.string) catch cfg.effect;
        }
    }
    if (t.get("shader")) |v| {
        if (v == .string) {
            const expanded = expandHome(allocator, v.string) catch v.string;
            allocator.free(cfg.shader);
            cfg.shader = expanded;
        }
    }
    if (t.get("theme")) |v| {
        if (v == .string) {
            if (cfg.theme) |old| allocator.free(old);
            cfg.theme = allocator.dupe(u8, v.string) catch cfg.theme;
        }
    }

    if (t.get("transition")) |v| {
        if (v == .table) {
            const tp = EffectParams{ .table = v.table.* };
            cfg.transition_duration = tp.getFloat("duration", cfg.transition_duration);
            cfg.fade_in = @max(0.0, tp.getFloat("fade_in", cfg.fade_in));
            if (tp.getString("workspace_slide", null)) |s| cfg.workspace_slide = parseSlideOverride(s);
            const wd = tp.getFloat("workspace_duration", cfg.workspace_duration);
            cfg.workspace_duration = wd;
            if (tp.getString("workspace_spring", null)) |s| cfg.workspace_spring = parseSpring(s);
            if (tp.getString("window_spring", null)) |s| cfg.window_spring = parseSpring(s);
        }
    }
    if (t.get("cursor")) |v| {
        if (v == .table) {
            const cp = EffectParams{ .table = v.table.* };
            cfg.cursor_smoothing = cp.getFloat("smoothing", cfg.cursor_smoothing);
            cfg.cursor_sensitivity = @max(0.0, cp.getFloat("sensitivity", cfg.cursor_sensitivity));
            cfg.cursor_ignore_in_window = cp.getBool("ignore_in_window", cfg.cursor_ignore_in_window);
        }
    }
    if (t.get("geometry")) |v| {
        if (v == .table) {
            const gp = EffectParams{ .table = v.table.* };
            cfg.geometry_smoothing = gp.getFloat("smoothing", cfg.geometry_smoothing);
        }
    }
}

pub fn defaultOutputWait(output: ?[]const u8) f32 {
    return if (output != null) 60.0 else 0.0;
}

fn parseSlideOverride(value: ?[]const u8) WorkspaceSlideOverride {
    const s = value orelse return .auto;
    return std.meta.stringToEnum(WorkspaceSlideOverride, s) orelse {
        log.warn("unknown workspace_slide '{s}' — using auto", .{s});
        return .auto;
    };
}

/// "mass,stiffness,dampening" → Spring; anything malformed → null.
fn parseSpring(value: ?[]const u8) ?workspace_slide.Spring {
    const s = std.mem.trim(u8, value orelse return null, " \t");
    if (s.len == 0) return null;
    var it = std.mem.splitScalar(u8, s, ',');
    const mass = parseSpringField(it.next()) orelse return warnSpring(s);
    const stiffness = parseSpringField(it.next()) orelse return warnSpring(s);
    const damping = parseSpringField(it.next()) orelse return warnSpring(s);
    if (it.next() != null) return warnSpring(s);
    return .{ .mass = mass, .stiffness = stiffness, .damping = damping };
}

fn parseSpringField(field: ?[]const u8) ?f32 {
    const f = std.mem.trim(u8, field orelse return null, " \t");
    const v = std.fmt.parseFloat(f32, f) catch return null;
    if (!std.math.isFinite(v) or v <= 0) return null;
    return v;
}

fn warnSpring(s: []const u8) ?workspace_slide.Spring {
    log.warn("invalid spring '{s}' (want \"mass,stiffness,dampening\") — using defaults", .{s});
    return null;
}

/// Get effect-specific params from a TOML section by name
pub fn effectParams(cfg: *const Config, section: []const u8) EffectParams {
    if (cfg.output_override) |ov| {
        if (ov.get(section)) |val| {
            if (val == .table) return EffectParams{ .table = val.table.* };
        }
    }
    return effectParamsFromTable(cfg.raw_table, section);
}

fn effectParamsFromTable(table: ?toml.Table, section: []const u8) EffectParams {
    if (table) |t| {
        if (t.get(section)) |val| {
            return switch (val) {
                .table => EffectParams{ .table = val.table.* },
                else => EffectParams.empty,
            };
        }
    }
    return EffectParams.empty;
}

pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
    allocator.free(self.effect);
    if (self.shader.len > 0) allocator.free(self.shader);
    if (self.theme) |t2| allocator.free(t2);
    if (self.output) |o| allocator.free(o);
    allocator.free(self.config_path);
    if (self.raw_arena) |*arena| arena.deinit();
}

pub fn expandHome(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    // Only expand `~/...` or a lone `~` — a `~user/...` path would
    // otherwise silently become `$HOMEuser/...`.
    if (std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/")) {
        const home_z = std.c.getenv("HOME") orelse return error.NoHomeDir;
        const home = std.mem.span(home_z);
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ home, path[1..] });
    }
    return allocator.dupe(u8, path);
}

/// Surgically replace (or insert) the top-level `theme = "..."` line in the
/// config file, preserving everything else verbatim. If the config doesn't
/// exist, it's created with just the theme line. Written atomically via
/// temp-file + rename so a running daemon either sees the old or new content.
fn appendTomlBasicString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| switch (c) {
        '\\' => try out.appendSlice(allocator, "\\u005C"),
        '"' => try out.appendSlice(allocator, "\\u0022"),
        '\n' => try out.appendSlice(allocator, "\\u000A"),
        '\r' => try out.appendSlice(allocator, "\\u000D"),
        '\t' => try out.appendSlice(allocator, "\\u0009"),
        else => {
            if (c < 0x20 or c == 0x7f) {
                var buf: [8]u8 = undefined;
                const hex = try std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c});
                try out.appendSlice(allocator, hex);
            } else {
                try out.append(allocator, c);
            }
        },
    };
    try out.append(allocator, '"');
}

pub fn setTheme(allocator: std.mem.Allocator, config_path: []const u8, new_theme: []const u8) !void {
    const contents: []u8 = iohelp.readFileAlloc(allocator, config_path, 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => try allocator.alloc(u8, 0),
        else => return err,
    };
    defer allocator.free(contents);

    // Locate existing top-level `theme = ...` (skip lines inside [section]s).
    var theme_start: ?usize = null;
    var theme_end: usize = 0;
    {
        var pos: usize = 0;
        var in_section = false;
        while (pos <= contents.len) {
            const end = std.mem.indexOfScalarPos(u8, contents, pos, '\n') orelse contents.len;
            const trimmed = std.mem.trim(u8, contents[pos..end], " \t\r");
            if (trimmed.len > 0 and trimmed[0] == '[') in_section = true;
            if (!in_section and isThemeLine(trimmed)) {
                theme_start = pos;
                theme_end = end;
                break;
            }
            if (end == contents.len) break;
            pos = end + 1;
        }
    }

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(allocator);
    try line_buf.appendSlice(allocator, "theme = ");
    try appendTomlBasicString(&line_buf, allocator, new_theme);
    const line = try line_buf.toOwnedSlice(allocator);
    defer allocator.free(line);

    const out = if (theme_start) |s| blk: {
        const total = s + line.len + (contents.len - theme_end);
        const buf = try allocator.alloc(u8, total);
        @memcpy(buf[0..s], contents[0..s]);
        @memcpy(buf[s .. s + line.len], line);
        @memcpy(buf[s + line.len ..], contents[theme_end..]);
        break :blk buf;
    } else blk: {
        const total = line.len + 1 + contents.len;
        const buf = try allocator.alloc(u8, total);
        @memcpy(buf[0..line.len], line);
        buf[line.len] = '\n';
        @memcpy(buf[line.len + 1 ..], contents);
        break :blk buf;
    };
    defer allocator.free(out);

    if (std.fs.path.dirname(config_path)) |dir| try iohelp.makePath(dir);
    try writeConfigAtomic(allocator, config_path, out);
}

fn isThemeLine(trimmed: []const u8) bool {
    if (trimmed.len < 6 or !std.mem.startsWith(u8, trimmed, "theme")) return false;
    const rest = std.mem.trimStart(u8, trimmed[5..], " \t");
    return rest.len > 0 and rest[0] == '=';
}

test "isThemeLine matches theme assignments only" {
    try std.testing.expect(isThemeLine("theme = \"Nord\""));
    try std.testing.expect(isThemeLine("theme=\"Nord\""));
    try std.testing.expect(isThemeLine("theme \t= x"));
    try std.testing.expect(!isThemeLine("theme"));
    try std.testing.expect(!isThemeLine("themes = 3"));
    try std.testing.expect(!isThemeLine("# theme = \"Nord\""));
    try std.testing.expect(!isThemeLine("effect = \"fire\""));
}

pub fn resolveConfigPath(allocator: std.mem.Allocator) ![]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |config_home_z| {
        const config_home = std.mem.span(config_home_z);
        const path = try std.fmt.allocPrint(allocator, "{s}/hypr/hyprglaze.toml", .{config_home});
        if (iohelp.exists(path)) return path;
        allocator.free(path);
    }
    if (std.c.getenv("HOME")) |home_z| {
        const home = std.mem.span(home_z);
        const path = try std.fmt.allocPrint(allocator, "{s}/.config/hypr/hyprglaze.toml", .{home});
        if (iohelp.exists(path)) return path;
        allocator.free(path);
    }
    return error.ConfigNotFound;
}

test "parse minimal config" {
    const src =
        \\effect = "particles"
        \\shader = "shaders/particles.frag"
        \\theme = "rose-pine"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("particles", cfg.effect);
    try std.testing.expectEqualStrings("shaders/particles.frag", cfg.shader);
    try std.testing.expect(cfg.theme != null);
    try std.testing.expectEqualStrings("rose-pine", cfg.theme.?);
    try std.testing.expectEqualStrings("/tmp/test.toml", cfg.config_path);
}

test "parse config with no theme uses null" {
    const src = "effect = \"windowglow\"\n";
    var cfg = try parse(std.testing.allocator, src, "/tmp/x.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("windowglow", cfg.effect);
    try std.testing.expect(cfg.theme == null);
    try std.testing.expectEqualStrings("", cfg.shader);
}

test "parse config defaults when fields missing" {
    const src = "";
    var cfg = try parse(std.testing.allocator, src, "/tmp/empty.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("particles", cfg.effect);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), cfg.transition_duration, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.fade_in, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), cfg.cursor_smoothing, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.cursor_sensitivity, 0.001);
    try std.testing.expect(!cfg.cursor_ignore_in_window);
    try std.testing.expectEqual(WorkspaceSlideOverride.auto, cfg.workspace_slide);
    try std.testing.expectEqual(@as(f32, 0), cfg.workspace_duration);
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), cfg.workspace_spring);
    // Unpinned: wait for the output forever.
    try std.testing.expectEqual(@as(f32, 0), cfg.output_wait);
}

test "output_wait defaults to 60 for a pinned instance and parses either number form" {
    var pinned = try parse(std.testing.allocator, "output = \"DP-1\"\n", "/tmp/p.toml");
    defer deinit(&pinned, std.testing.allocator);
    try std.testing.expectEqual(@as(f32, 60), pinned.output_wait);

    var explicit = try parse(std.testing.allocator, "output = \"DP-1\"\noutput_wait = 7.5\n", "/tmp/e.toml");
    defer deinit(&explicit, std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f32, 7.5), explicit.output_wait, 0.001);

    var whole = try parse(std.testing.allocator, "output_wait = 30\n", "/tmp/w.toml");
    defer deinit(&whole, std.testing.allocator);
    try std.testing.expectEqual(@as(f32, 30), whole.output_wait);
}

test "parse workspace slide overrides" {
    // Suppress the intentional bad-value warnings on a green run.
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const src =
        \\[transition]
        \\workspace_slide = "none"
        \\workspace_duration = 0.6
        \\workspace_spring = "1, 71.26, 15.83"
        \\fade_in = 0.4
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/ws.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqual(WorkspaceSlideOverride.none, cfg.workspace_slide);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), cfg.fade_in, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), cfg.workspace_duration, 0.001);
    const sp = cfg.workspace_spring.?;
    try std.testing.expectApproxEqAbs(@as(f32, 71.26), sp.stiffness, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 15.83), sp.damping, 0.001);

    // Unknown mode and malformed springs degrade, not fail.
    try std.testing.expectEqual(WorkspaceSlideOverride.auto, parseSlideOverride("diagonal"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("1,2"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("a,b,c"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("1,-5,3"));
    try std.testing.expectEqual(@as(?workspace_slide.Spring, null), parseSpring("1,2,3,4"));
}

test "parse invalid toml returns error" {
    // The parse failure logs a warning by design; suppress it so the build
    // runner doesn't echo a misleading "failed command:" on a green run.
    std.testing.log_level = .err;
    defer std.testing.log_level = .warn;

    const src = "this is = = not valid\n";
    const result = parse(std.testing.allocator, src, "/tmp/bad.toml");
    try std.testing.expectError(error.UnexpectedToken, result);
}

test "effectParams reads section values" {
    const src =
        \\effect = "particles"
        \\[particles]
        \\count = 100
        \\speed = 0.5
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/e.toml");
    defer deinit(&cfg, std.testing.allocator);

    const params = effectParams(&cfg, "particles");
    try std.testing.expectEqual(@as(i64, 100), params.getInt("count", 0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), params.getFloat("speed", 0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.23), params.getFloat("missing", 1.23), 0.001);
}

test "expandHome leaves absolute paths alone" {
    const out = try expandHome(std.testing.allocator, "/etc/foo");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("/etc/foo", out);
}

test "parse empty config uses defaults" {
    var cfg = try parse(std.testing.allocator, "", "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("particles", cfg.effect);
}

test "applyOutputOverride merges matching output" {
    const src =
        \\effect = "particles"
        \\theme = "catppuccin"
        \\
        \\[outputs."DP-1"]
        \\effect = "shadertoy"
        \\theme = "nord"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("particles", cfg.effect);
    try std.testing.expectEqualStrings("catppuccin", cfg.theme.?);

    applyOutputOverride(&cfg, std.testing.allocator, "DP-1");
    try std.testing.expectEqualStrings("shadertoy", cfg.effect);
    try std.testing.expectEqualStrings("nord", cfg.theme.?);
}

test "applyOutputOverride ignores non-matching output" {
    const src =
        \\effect = "particles"
        \\
        \\[outputs."DP-1"]
        \\effect = "shadertoy"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);

    applyOutputOverride(&cfg, std.testing.allocator, "HDMI-A-1");
    try std.testing.expectEqualStrings("particles", cfg.effect);
    try std.testing.expect(cfg.output_override == null);
}

test "applyOutputOverride inherits unspecified fields" {
    const src =
        \\effect = "particles"
        \\[cursor]
        \\smoothing = 0.5
        \\sensitivity = 2.5
        \\ignore_in_window = true
        \\
        \\[outputs."DP-1"]
        \\effect = "starfield"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);

    applyOutputOverride(&cfg, std.testing.allocator, "DP-1");
    try std.testing.expectEqualStrings("starfield", cfg.effect);
    try std.testing.expectEqual(@as(f32, 0.5), cfg.cursor_smoothing);
    try std.testing.expectEqual(@as(f32, 2.5), cfg.cursor_sensitivity);
    try std.testing.expect(cfg.cursor_ignore_in_window);
}

// ---------------------------------------------------------------------------
// Config editing: `hyprglaze --set KEY=VALUE`
//
// A surgical editor in the spirit of setTheme: it rewrites only the lines that
// carry the edited keys and appends section headers when they are missing, so
// comments, ordering and formatting elsewhere stay byte-for-byte. Anything it
// cannot model safely is refused rather than approximated: multiline strings,
// arrays of tables, multiline arrays, and inline tables for `outputs`.

pub const Set = struct {
    /// Dotted key path, e.g. "effect", "transition.duration",
    /// "shadertoy.channel0". Segments may be quoted TOML keys.
    key: []const u8,
    /// TOML value literal, e.g. `"Nord"`, `true`, `0.25`.
    value: []const u8,
};

pub const SetOptions = struct {
    /// Scope the sets to `[outputs."<name>"]` instead of the top level.
    output: ?[]const u8 = null,
};

const Section = struct {
    key: []const u8,
    header_line: ?usize,
    start_line: usize,
    end_line: usize,
};

const Header = struct { line: usize, path: []const []const u8 };

fn isBareKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn unquoteSegment(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return error.BadKeyPath;
    return switch (raw[0]) {
        '"' => blk: {
            if (raw.len < 2 or raw[raw.len - 1] != '"') return error.BadKeyPath;
            var buf: std.ArrayList(u8) = .empty;
            var i: usize = 1;
            while (i + 1 < raw.len) : (i += 1) {
                const c = raw[i];
                if (c == '\\' and i + 2 < raw.len) {
                    i += 1;
                    try buf.append(arena, switch (raw[i]) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        else => raw[i],
                    });
                    continue;
                }
                try buf.append(arena, c);
            }
            break :blk try buf.toOwnedSlice(arena);
        },
        '\'' => blk: {
            if (raw.len < 2 or raw[raw.len - 1] != '\'') return error.BadKeyPath;
            break :blk try arena.dupe(u8, raw[1 .. raw.len - 1]);
        },
        else => blk: {
            for (raw) |c| if (!isBareKeyChar(c)) return error.BadKeyPath;
            break :blk try arena.dupe(u8, raw);
        },
    };
}

fn splitPath(arena: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    while (true) {
        if (i >= path.len or (quote == 0 and path[i] == '.')) {
            const raw = std.mem.trim(u8, path[start..i], " \t");
            if (raw.len == 0) return error.BadKeyPath;
            try out.append(arena, try unquoteSegment(arena, raw));
            if (i >= path.len) break;
            start = i + 1;
            i = start;
            continue;
        }
        const c = path[i];
        if (quote != 0) {
            if (quote == '"' and c == '\\') {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        }
        i += 1;
    }
    if (out.items.len == 0) return error.BadKeyPath;
    return out.toOwnedSlice(arena);
}

fn canonicalPath(arena: std.mem.Allocator, segs: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (segs, 0..) |seg, i| {
        if (i != 0) try out.append(arena, 0x1f);
        try out.appendSlice(arena, seg);
    }
    return out.toOwnedSlice(arena);
}

fn writeSegment(out: *std.ArrayList(u8), arena: std.mem.Allocator, seg: []const u8) !void {
    var bare = seg.len != 0;
    for (seg) |c| if (!isBareKeyChar(c)) {
        bare = false;
        break;
    };
    if (bare) {
        try out.appendSlice(arena, seg);
        return;
    }
    try out.append(arena, '"');
    for (seg) |c| {
        switch (c) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\t' => try out.appendSlice(arena, "\\t"),
            '\r' => try out.appendSlice(arena, "\\r"),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
}

fn formatHeader(arena: std.mem.Allocator, segs: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '[');
    for (segs, 0..) |seg, i| {
        if (i != 0) try out.append(arena, '.');
        try writeSegment(&out, arena, seg);
    }
    try out.append(arena, ']');
    return out.toOwnedSlice(arena);
}

fn formatKeyLine(arena: std.mem.Allocator, key: []const u8, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try writeSegment(&out, arena, key);
    try out.appendSlice(arena, " = ");
    try out.appendSlice(arena, value);
    return out.toOwnedSlice(arena);
}

fn parseHeaderLine(arena: std.mem.Allocator, trimmed: []const u8) ![]const []const u8 {
    if (trimmed.len < 2 or trimmed[0] != '[') return error.UnsupportedToml;
    if (trimmed[1] == '[') return error.UnsupportedToml; // [[array of tables]]
    var i: usize = 1;
    var quote: u8 = 0;
    var close: ?usize = null;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (quote != 0) {
            if (quote == '"' and c == '\\') {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == ']') {
            close = i;
            break;
        }
    }
    const end = close orelse return error.UnsupportedToml;
    const rest = std.mem.trim(u8, trimmed[end + 1 ..], " \t");
    if (rest.len != 0 and rest[0] != '#') return error.UnsupportedToml;
    return splitPath(arena, std.mem.trim(u8, trimmed[1..end], " \t"));
}

fn scanSections(arena: std.mem.Allocator, lines: []const []const u8) ![]const Section {
    var headers: std.ArrayList(Header) = .empty;
    for (lines, 0..) |line, li| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] != '[') continue;
        try headers.append(arena, .{ .line = li, .path = try parseHeaderLine(arena, t) });
    }

    var secs: std.ArrayList(Section) = .empty;
    const first = if (headers.items.len > 0) headers.items[0].line else lines.len;
    try secs.append(arena, .{ .key = "", .header_line = null, .start_line = 0, .end_line = first });
    for (headers.items, 0..) |h, hi| {
        const end = if (hi + 1 < headers.items.len) headers.items[hi + 1].line else lines.len;
        try secs.append(arena, .{
            .key = try canonicalPath(arena, h.path),
            .header_line = h.line,
            .start_line = h.line + 1,
            .end_line = end,
        });
    }
    return secs.toOwnedSlice(arena);
}

fn findKeyLine(arena: std.mem.Allocator, lines: []const []const u8, sec: Section, key: []const u8) ?usize {
    for (sec.start_line..sec.end_line) |li| {
        const trimmed = std.mem.trim(u8, lines[li], " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        var i: usize = 0;
        var quote: u8 = 0;
        var eq: ?usize = null;
        while (i < trimmed.len) : (i += 1) {
            const c = trimmed[i];
            if (quote != 0) {
                if (quote == '"' and c == '\\') {
                    i += 1;
                    continue;
                }
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '=') {
                eq = i;
                break;
            }
        }
        const e = eq orelse continue;
        const lhs = std.mem.trim(u8, trimmed[0..e], " \t");
        const segs = splitPath(arena, lhs) catch continue;
        if (segs.len == 1 and std.mem.eql(u8, segs[0], key)) return li;
    }
    return null;
}

fn insertionPoint(lines: []const []const u8, sec: Section) usize {
    var at = sec.start_line;
    var li = sec.start_line;
    while (li < sec.end_line) : (li += 1) {
        if (std.mem.trim(u8, lines[li], " \t\r").len != 0) at = li + 1;
    }
    return at;
}

fn isPathPrefix(prefix: []const u8, full: []const u8) bool {
    if (prefix.len == 0 or prefix.len >= full.len) return false;
    return std.mem.startsWith(u8, full, prefix) and full[prefix.len] == 0x1f;
}

/// Split `lhs` (a TOML key) into segments without counting dots inside
/// quoted keys. Returns null when the key is malformed.
fn splitKey(arena: std.mem.Allocator, lhs: []const u8) ?[]const []const u8 {
    return splitPath(arena, lhs) catch null;
}

fn hasDottedKey(arena: std.mem.Allocator, contents: []const u8) bool {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var i: usize = 0;
        var quote: u8 = 0;
        var eq: ?usize = null;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (quote != 0) {
                if (quote == '"' and c == '\\') {
                    i += 1;
                } else if (c == quote) {
                    quote = 0;
                }
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '=') {
                eq = i;
                break;
            }
        }
        const e = eq orelse continue;
        const lhs = std.mem.trim(u8, line[0..e], " \t");
        const segs = splitKey(arena, lhs) orelse continue;
        if (segs.len > 1) return true;
    }
    return false;
}

fn rejectInlineOutput(arena: std.mem.Allocator, contents: []const u8) !void {
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var i: usize = 0;
        var quote: u8 = 0;
        var eq: ?usize = null;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (quote != 0) {
                if (quote == '"' and c == '\\') {
                    i += 1;
                } else if (c == quote) {
                    quote = 0;
                }
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '=') {
                eq = i;
                break;
            }
        }
        const e = eq orelse continue;
        const segs = splitKey(arena, std.mem.trim(u8, line[0..e], " \t")) orelse continue;
        if (segs.len != 1) continue;
        const key = segs[0];
        if (!std.mem.eql(u8, key, "outputs") and !std.mem.eql(u8, key, "output")) continue;
        const rest = std.mem.trim(u8, line[e + 1 ..], " \t\r");
        if (rest.len != 0 and rest[0] == '{') {
            log.warn("inline 'outputs = {{ ... }}' cannot be edited; rewrite it as [outputs.\"<name>\"] sections", .{});
            return error.UnsupportedToml;
        }
    }
}

const OutputTarget = enum { new, legacy };

fn pathHasPrefix(prefix: []const []const u8, path: []const []const u8) bool {
    if (path.len < prefix.len) return false;
    for (prefix, 0..) |seg, i| {
        if (!std.mem.eql(u8, seg, path[i])) return false;
    }
    return true;
}

fn startsWithSegments(path: []const []const u8, prefix: []const []const u8) bool {
    return pathHasPrefix(prefix, path);
}

fn outputTarget(arena: std.mem.Allocator, lines: []const []const u8, output: []const u8) !OutputTarget {
    const secs = try scanSections(arena, lines);
    const outputs_segs = [_][]const u8{ "outputs", output };
    const legacy_segs = [_][]const u8{ "output", output };
    const outputs_key = try canonicalPath(arena, &outputs_segs);
    const legacy_key = try canonicalPath(arena, &legacy_segs);
    var has_outputs = false;
    var has_legacy = false;
    for (secs) |s| {
        // Section keys are canonical (0x1F separators), so compare the raw
        // keys instead of re-splitting them: splitPath treats 0x1F as part of
        // a segment and would skip every canonical section.
        if (std.mem.eql(u8, s.key, outputs_key) or
            (std.mem.startsWith(u8, s.key, outputs_key) and
            s.key.len > outputs_key.len and s.key[outputs_key.len] == 0x1f))
        {
            has_outputs = true;
        }
        if (std.mem.eql(u8, s.key, legacy_key)) has_legacy = true;
    }
    // If the new format exists anywhere, legacy is not the effective format:
    // applyOutputOverride prefers `outputs` and ignores a leftover [output.X].
    if (has_outputs) return .new;
    if (has_legacy) return .legacy;
    return .new;
}

fn parseOriginalTable(arena: std.mem.Allocator, contents: []const u8) ?toml.Table {
    var parser = toml.Parser(toml.Table).init(arena);
    const result = parser.parseString(contents) catch return null;
    // The table lives in the arena for the duration of editConfig; it is only
    // used to look up the old type of each key before writing.
    return result.value;
}

fn valueAt(root: ?toml.Table, segs: []const []const u8) ?toml.Value {
    var t = root orelse return null;
    for (segs, 0..) |seg, i| {
        const v = t.get(seg) orelse return null;
        if (i + 1 < segs.len) {
            if (v != .table) return null;
            t = v.table.*;
        } else {
            return v;
        }
    }
    return null;
}

fn valueTag(v: toml.Value) []const u8 {
    return switch (v) {
        .string => "string",
        .integer => "integer",
        .float => "float",
        .boolean => "boolean",
        .date => "date",
        .time => "time",
        .datetime => "datetime",
        .array => "array",
        .table => "table",
    };
}

fn validateValueText(allocator: std.mem.Allocator, text: []const u8) !toml.Value {
    const src = try std.fmt.allocPrint(allocator, "v = {s}", .{text});
    var parser = toml.Parser(toml.Table).init(allocator);
    const result = parser.parseString(src) catch {
        log.warn("--set value is not a valid TOML value: {s}", .{text});
        return error.InvalidValue;
    };
    // The value is kept in the editConfig arena; do not deinit it here.
    const v = result.value.get("v") orelse return error.InvalidValue;
    return v;
}

/// Parse a TOML value literal and return its string payload (null when the
/// value is not a string). Used to type-check `--set effect=…`,
/// `--set theme=…` and `--set shader=…` before writing.
pub fn parseStringValue(allocator: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const src = try std.fmt.allocPrint(allocator, "v = {s}", .{text});
    defer allocator.free(src);
    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();
    const result = parser.parseString(src) catch return error.InvalidValue;
    defer result.deinit();
    const v = result.value.get("v") orelse return error.InvalidValue;
    return switch (v) {
        .string => |s| try allocator.dupe(u8, s),
        else => null,
    };
}

/// Pure text transform behind `--set`: returns the new file contents. The
/// caller owns the returned slice.
pub fn isOutputScopedKey(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "outputs.") or std.mem.startsWith(u8, key, "output.");
}

/// A dotted key that starts with `output`/`outputs` names an output section.
/// `--output` should target it explicitly; without it we would create a new
/// section instead of editing the intended monitor, and with it the key would
/// duplicate the section. Refuse both rather than guess.
fn rejectOutputScopedKey(key: []const u8, has_output: bool) !void {
    if (!isOutputScopedKey(key)) return;
    if (has_output) {
        log.warn("--set key '{s}' already includes the output section; omit it when passing --output", .{key});
    } else {
        log.warn("--set key '{s}' targets an output; pass --output NAME", .{key});
    }
    return error.InvalidArgs;
}

fn editConfig(allocator: std.mem.Allocator, contents: []const u8, sets: []const Set, opts: SetOptions) ![]u8 {
    if (std.mem.indexOf(u8, contents, "\"\"\"") != null or std.mem.indexOf(u8, contents, "'''") != null)
        return error.UnsupportedToml;
    if (sets.len == 0) return allocator.dupe(u8, contents);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (opts.output != null) try rejectInlineOutput(arena, contents);

    // `a.b = 1` is a dotted key: TOML creates `a` as a table, while the old
    // editor treated the whole line as a key. Refusing it avoids writing a
    // file the daemon will parse with a different meaning.
    if (hasDottedKey(arena, contents)) {
        log.warn("--set refuses dotted keys (e.g. 'a.b = 1'); edit that table with a section header instead", .{});
        return error.UnsupportedToml;
    }

    const original = parseOriginalTable(arena, contents);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    if (contents.len > 0) {
        var body = contents;
        if (body[body.len - 1] == '\n') body = body[0 .. body.len - 1];
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |line| try lines.append(allocator, line);
    }

    for (sets) |s| {
        const value = std.mem.trim(u8, s.value, " \t");
        if (value.len == 0) return error.InvalidValue;
        const new_value = try validateValueText(arena, value);

        const key_segs = try splitPath(arena, s.key);
        const key_name = key_segs[key_segs.len - 1];
        try rejectOutputScopedKey(s.key, opts.output != null);

        var sec_segs_buf: std.ArrayList([]const u8) = .empty;
        if (opts.output) |out| {
            if (out.len == 0) return error.BadKeyPath;
            // Keep the format the daemon actually reads for this monitor.
            // A legacy [output.NAME] is only used when there is no
            // [outputs] table at all; otherwise a stale legacy section would
            // be edited but ignored by applyOutputOverride.
            const target = try outputTarget(arena, lines.items, out);
            try sec_segs_buf.append(arena, if (target == .legacy) "output" else "outputs");
            try sec_segs_buf.append(arena, out);
        }
        for (key_segs[0 .. key_segs.len - 1]) |seg| try sec_segs_buf.append(arena, seg);
        const sec_segs = sec_segs_buf.items;

        var full_path_buf: std.ArrayList([]const u8) = .empty;
        for (sec_segs) |seg| try full_path_buf.append(arena, seg);
        try full_path_buf.append(arena, key_name);
        const full_path = full_path_buf.items;

        // Refuse a type change: `output_wait="5"` would be silently ignored
        // by the daemon's integer reader, which is worse than a refusal.
        if (original) |root| {
            if (valueAt(root, full_path)) |old| {
                if (!std.mem.eql(u8, valueTag(old), valueTag(new_value))) {
                    log.warn("--set {s} changes type from {s} to {s}; refusing", .{ s.key, valueTag(old), valueTag(new_value) });
                    return error.TypeMismatch;
                }
            }
        }

        const canonical = try canonicalPath(arena, sec_segs);
        const secs = try scanSections(arena, lines.items);
        const new_line = try formatKeyLine(arena, key_name, value);

        var found: ?Section = null;
        for (secs) |existing| {
            if (std.mem.eql(u8, existing.key, canonical)) {
                found = existing;
                break;
            }
        }
        if (found) |existing| {
            if (findKeyLine(arena, lines.items, existing, key_name)) |li| {
                lines.items[li] = new_line;
            } else {
                try lines.insert(allocator, insertionPoint(lines.items, existing), new_line);
            }
            continue;
        }

        // One header defines every implicit parent, and TOML forbids
        // redefining a table later, so a new header goes immediately before
        // the first deeper subsection that extends it.
        var at: usize = lines.items.len;
        for (secs) |existing| {
            if (existing.header_line) |hl| {
                if (isPathPrefix(canonical, existing.key)) {
                    at = hl;
                    break;
                }
            }
        }
        try lines.insert(allocator, at, try formatHeader(arena, sec_segs));
        try lines.insert(allocator, at + 1, new_line);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (lines.items, 0..) |line, i| {
        if (i != 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, line);
    }
    if (lines.items.len != 0) try out.append(allocator, '\n');

    // The edited file must be valid TOML for the daemon; this catches a
    // bad insertion (duplicate table, stray key) before it is written.
    var check = toml.Parser(toml.Table).init(arena);
    _ = check.parseString(out.items) catch {
        log.warn("refusing to write config: the edit does not produce valid TOML", .{});
        return error.UnsupportedToml;
    };
    return out.toOwnedSlice(allocator);
}

var tmp_counter: u32 = 0;

/// Write `data` to `config_path` atomically, following a symlinked config
/// to its target and restoring the target's mode. A temp file is created
/// with O_EXCL (never a predictable symlink target) and renamed over the
/// resolved path, so the symlink itself is preserved and the daemon sees one
/// complete file.
fn writeConfigAtomic(allocator: std.mem.Allocator, config_path: []const u8, data: []const u8) !void {
    var path_buf: [4096]u8 = undefined;
    const written = try std.fmt.bufPrint(&path_buf, "{s}", .{config_path});
    path_buf[written.len] = 0;
    const input_z = path_buf[0 .. written.len :0];
    var resolved_buf: [4096]u8 = undefined;
    const resolved = if (std.c.realpath(input_z.ptr, &resolved_buf)) |p| std.mem.span(p) else std.mem.span(input_z.ptr);

    const i = iohelp.io();
    const mode: std.posix.mode_t = blk: {
        const st = std.Io.Dir.cwd().statFile(i, resolved, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk 0o644,
            else => return err,
        };
        break :blk st.permissions.toMode() & 0o7777;
    };

    tmp_counter +%= 1;
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}-{d}", .{
        resolved,
        std.c.getpid(),
        tmp_counter,
    });
    defer allocator.free(tmp);

    const f = std.Io.Dir.cwd().createFile(i, tmp, .{
        .exclusive = true,
        .permissions = .fromMode(mode),
    }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.FileExists,
        else => return err,
    };
    defer f.close(i);
    defer iohelp.deleteFile(tmp) catch {};
    try f.writeStreamingAll(i, data);

    if (std.fs.path.isAbsolute(resolved)) {
        try std.Io.Dir.renameAbsolute(tmp, resolved, i);
    } else {
        try iohelp.rename(tmp, resolved);
    }
}

/// Apply `sets` to the config file: one in-memory edit, one atomic
/// temp-file + rename write, so a running daemon reloads once and sees either
/// the old or the new contents.
pub fn setValues(allocator: std.mem.Allocator, config_path: []const u8, sets: []const Set, opts: SetOptions) !void {
    const contents: []u8 = iohelp.readFileAlloc(allocator, config_path, 1024 * 1024) catch |err| switch (err) {
        error.FileNotFound => try allocator.alloc(u8, 0),
        else => return err,
    };
    defer allocator.free(contents);

    const out = try editConfig(allocator, contents, sets, opts);
    defer allocator.free(out);

    if (std.fs.path.dirname(config_path)) |dir| try iohelp.makePath(dir);
    try writeConfigAtomic(allocator, config_path, out);
}

test "appendTomlBasicString escapes quotes and control characters" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try appendTomlBasicString(&buf, std.testing.allocator, "a\"b\\c\n\r\t\x1f");
    try std.testing.expectEqualStrings("\"a\\u0022b\\u005Cc\\u000A\\u000D\\u0009\\u001f\"", buf.items);
}

test "setValues follows a symlinked config and preserves the target mode" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();

    {
        var f = try tmp.dir.createFile(io, "real.toml", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "effect = \"particles\"\noutput_wait = 60\n");
    }
    try tmp.dir.setFilePermissions(io, "real.toml", .fromMode(0o600), .{});
    try tmp.dir.symLink(io, "real.toml", "link.toml", .{});

    const link_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/link.toml", .{tmp.sub_path});
    defer allocator.free(link_path);
    const target_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/real.toml", .{tmp.sub_path});
    defer allocator.free(target_path);

    try setValues(allocator, link_path, &.{.{ .key = "effect", .value = "\"fire\"" }}, .{});

    const after = try iohelp.readFileAlloc(allocator, target_path, 1024 * 1024);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "effect = \"fire\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "output_wait = 60") != null);

    const st = try std.Io.Dir.cwd().statFile(io, target_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
}

test "setValues rewrites the config file in place" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var rel_buf: [4096]u8 = undefined;
    const written = try std.fmt.bufPrint(&rel_buf, "{s}/{s}", .{ ".zig-cache/tmp", tmp.sub_path });
    const rel_len = written.len;
    rel_buf[rel_len] = 0;
    const rel = rel_buf[0..rel_len :0];
    const resolved = std.c.realpath(rel.ptr, &rel_buf) orelse return error.NoSpaceLeft;
    const base = try allocator.dupe(u8, std.mem.span(resolved));
    defer allocator.free(base);
    const path = try std.fs.path.join(allocator, &.{ base, "hyprglaze.toml" });
    defer allocator.free(path);

    const io = std.Io.Threaded.global_single_threaded.io();
    {
        var f = try tmp.dir.createFile(io, "hyprglaze.toml", .{});
        defer f.close(io);
        try f.writeStreamingAll(io, "effect = \"particles\"\noutput_wait = 60\n");
    }

    try setValues(allocator, path, &.{.{ .key = "effect", .value = "\"fire\"" }}, .{});

    const after = try iohelp.readFileAlloc(allocator, path, 1024 * 1024);
    defer allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "effect = \"fire\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "output_wait = 60") != null);
}

test "editConfig refuses an output-scoped key without --output" {
    const src = "[outputs.DP-1]\neffect = \"particles\"\n";
    const sets = [_]Set{.{ .key = "outputs.DP-1.effect", .value = "\"fire\"" }};
    try std.testing.expectError(error.InvalidArgs, editConfig(std.testing.allocator, src, &sets, .{}));
}

test "editConfig refuses an output-scoped key with --output" {
    const src = "[outputs.DP-1]\neffect = \"particles\"\n";
    const sets = [_]Set{.{ .key = "outputs.DP-1.effect", .value = "\"fire\"" }};
    try std.testing.expectError(error.InvalidArgs, editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" }));
}

test "editConfig refuses a nested type change" {
    const src = "[particles]\ncount = 60\n";
    const sets = [_]Set{.{ .key = "particles.count", .value = "\"7\"" }};
    try std.testing.expectError(error.TypeMismatch, editConfig(std.testing.allocator, src, &sets, .{}));
}

test "editConfig refuses a quoted inline outputs table when --output is used" {
    const src = "\"outputs\" = { DP-1 = { effect = \"particles\" } }\n";
    const sets = [_]Set{.{ .key = "effect", .value = "\"fire\"" }};
    try std.testing.expectError(error.UnsupportedToml, editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" }));
}

test "editConfig refuses a type change" {
    const src = "output_wait = 60\n";
    const sets = [_]Set{.{ .key = "output_wait", .value = "\"5\"" }};
    try std.testing.expectError(error.TypeMismatch, editConfig(std.testing.allocator, src, &sets, .{}));
}

test "editConfig refuses to rewrite a dotted key" {
    const src = "a.b = 1\neffect = \"particles\"\n";
    const sets = [_]Set{.{ .key = "effect", .value = "\"fire\"" }};
    try std.testing.expectError(error.UnsupportedToml, editConfig(std.testing.allocator, src, &sets, .{}));
}

test "editConfig refuses an inline outputs table when --output is used" {
    const src = "outputs = { DP-1 = { effect = \"particles\" } }\n";
    const sets = [_]Set{.{ .key = "effect", .value = "\"fire\"" }};
    try std.testing.expectError(error.UnsupportedToml, editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" }));
}

test "editConfig edits the legacy [output.NAME] section when there is no [outputs]" {
    const src = "[output.DP-1]\neffect = \"particles\"\n";
    const sets = [_]Set{.{ .key = "effect", .value = "\"fire\"" }};
    const out = try editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "[output.DP-1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"fire\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[outputs.DP-1]") == null);
}

test "editConfig prefers [outputs.*] over a stale [output.NAME]" {
    const src = "[outputs.DP-1]\neffect = \"particles\"\n[output.DP-1]\neffect = \"fire\"\n";
    const sets = [_]Set{.{ .key = "effect", .value = "\"orb\"" }};
    const out = try editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "[outputs.DP-1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"orb\"") != null);
    // The legacy section is untouched; applyOutputOverride ignores it.
    try std.testing.expect(std.mem.indexOf(u8, out, "[output.DP-1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"fire\"") != null);
}

test "editConfig replaces a top-level key and keeps everything else" {
    const src =
        \\# keep me
        \\effect = "particles"
        \\theme = "Nord"   # untouched
        \\
        \\[particles]
        \\count = 60
        \\
    ;
    const sets = [_]Set{.{ .key = "effect", .value = "\"fire\"" }};
    const out = try editConfig(std.testing.allocator, src, &sets, .{});
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "# keep me") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "theme = \"Nord\"   # untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "count = 60") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"fire\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"particles\"") == null);
}

test "editConfig inserts a missing top-level key before the first section" {
    const src =
        \\[transition]
        \\duration = 0.25
        \\
    ;
    const sets = [_]Set{.{ .key = "theme", .value = "\"Rosé Pine\"" }};
    const out = try editConfig(std.testing.allocator, src, &sets, .{});
    defer std.testing.allocator.free(out);

    const theme_at = std.mem.indexOf(u8, out, "theme = \"Rosé Pine\"").?;
    const section_at = std.mem.indexOf(u8, out, "[transition]").?;
    try std.testing.expect(theme_at < section_at);
    try std.testing.expect(std.mem.indexOf(u8, out, "duration = 0.25") != null);
}

test "editConfig creates outputs sections and edits nested keys" {
    const src =
        \\effect = "particles"
        \\
    ;
    const first = [_]Set{
        .{ .key = "effect", .value = "\"shadertoy\"" },
        .{ .key = "shadertoy.channel0", .value = "\"/tmp/noise.png\"" },
    };
    const one = try editConfig(std.testing.allocator, src, &first, .{ .output = "DP-1" });
    defer std.testing.allocator.free(one);

    try std.testing.expect(std.mem.indexOf(u8, one, "[outputs.DP-1]") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "[outputs.DP-1.shadertoy]") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "channel0 = \"/tmp/noise.png\"") != null);

    // Second pass replaces in place and creates no duplicate header.
    const second = [_]Set{.{ .key = "shadertoy.channel0", .value = "\"/tmp/other.png\"" }};
    const two = try editConfig(std.testing.allocator, one, &second, .{ .output = "DP-1" });
    defer std.testing.allocator.free(two);

    try std.testing.expectEqual(
        std.mem.count(u8, two, "[outputs.DP-1.shadertoy]"),
        @as(usize, 1),
    );
    try std.testing.expect(std.mem.indexOf(u8, two, "channel0 = \"/tmp/other.png\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, two, "/tmp/noise.png") == null);
}

test "editConfig accepts equivalent header spellings" {
    const src =
        \\[outputs.DP-1]
        \\effect = "fire"
        \\
    ;
    const sets = [_]Set{.{ .key = "effect", .value = "\"particles\"" }};
    const out = try editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" });
    defer std.testing.allocator.free(out);

    try std.testing.expectEqual(std.mem.count(u8, out, "[outputs.DP-1]"), @as(usize, 1));
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"particles\"") != null);
}

test "editConfig inserts a parent header before a deeper subsection" {
    const src =
        \\[outputs."DP-1".shadertoy]
        \\channel0 = "/tmp/x.png"
        \\
    ;
    const sets = [_]Set{.{ .key = "effect", .value = "\"shadertoy\"" }};
    const out = try editConfig(std.testing.allocator, src, &sets, .{ .output = "DP-1" });
    defer std.testing.allocator.free(out);

    const parent_at = std.mem.indexOf(u8, out, "[outputs.DP-1]").?;
    // The input's own header spelling is preserved verbatim.
    const child_at = std.mem.indexOf(u8, out, "[outputs.\"DP-1\".shadertoy]").?;
    try std.testing.expect(parent_at < child_at);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"shadertoy\"") != null);

    // And the result must still parse as TOML with both values.
    var cfg = try parse(std.testing.allocator, out, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);
    applyOutputOverride(&cfg, std.testing.allocator, "DP-1");
    try std.testing.expectEqualStrings("shadertoy", cfg.effect);
}

test "editConfig quotes output names with dots" {
    const sets = [_]Set{.{ .key = "effect", .value = "\"fire\"" }};
    const out = try editConfig(std.testing.allocator, "", &sets, .{ .output = "HDMI.A.1" });
    defer std.testing.allocator.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "[outputs.\"HDMI.A.1\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "effect = \"fire\"") != null);
}

test "editConfig rejects inline outputs tables and bad values" {
    const inline_cfg = "outputs = { \"DP-1\" = { effect = \"fire\" } }\n";
    const sets = [_]Set{.{ .key = "effect", .value = "\"particles\"" }};
    try std.testing.expectError(
        error.UnsupportedToml,
        editConfig(std.testing.allocator, inline_cfg, &sets, .{ .output = "DP-1" }),
    );

    const bad = [_]Set{.{ .key = "effect", .value = "fire" }};
    try std.testing.expectError(
        error.InvalidValue,
        editConfig(std.testing.allocator, "effect = \"particles\"\n", &bad, .{}),
    );
}

test "editConfig batches several sets into one output" {
    const src = "effect = \"particles\"\n";
    const sets = [_]Set{
        .{ .key = "effect", .value = "\"fire\"" },
        .{ .key = "theme", .value = "\"Nord\"" },
        .{ .key = "transition.duration", .value = "0.2" },
    };
    const out = try editConfig(std.testing.allocator, src, &sets, .{});
    defer std.testing.allocator.free(out);

    var cfg = try parse(std.testing.allocator, out, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);
    try std.testing.expectEqualStrings("fire", cfg.effect);
    try std.testing.expectEqualStrings("Nord", cfg.theme.?);
    try std.testing.expectEqual(@as(f32, 0.2), cfg.transition_duration);
}

test "output overrides feed effect params, replacing the global section" {
    const src =
        \\[shadertoy]
        \\channel0 = "/global.png"
        \\audio = true
        \\
        \\[outputs."DP-1".shadertoy]
        \\channel0 = "/dp1.png"
        \\
    ;
    var cfg = try parse(std.testing.allocator, src, "/tmp/test.toml");
    defer deinit(&cfg, std.testing.allocator);

    try std.testing.expectEqualStrings("/global.png", effectParams(&cfg, "shadertoy").getString("channel0", null).?);

    applyOutputOverride(&cfg, std.testing.allocator, "DP-1");
    const p = effectParams(&cfg, "shadertoy");
    try std.testing.expectEqualStrings("/dp1.png", p.getString("channel0", null).?);
    // Replacement, not a key-by-key merge: `audio` is not inherited from the
    // global section, matching the daemon's own precedence.
    try std.testing.expect(!p.getBool("audio", false));
}
