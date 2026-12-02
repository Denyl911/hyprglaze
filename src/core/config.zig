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

    const line = try std.fmt.allocPrint(allocator, "theme = \"{s}\"", .{new_theme});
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

    // Atomic write
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{config_path});
    defer allocator.free(tmp);
    try iohelp.writeFile(tmp, out);
    try iohelp.rename(tmp, config_path);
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

fn rejectInlineOutput(contents: []const u8) !void {
    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        const key_end = std.mem.indexOfAny(u8, t, " \t=") orelse t.len;
        const key = t[0..key_end];
        if (!std.mem.eql(u8, key, "outputs") and !std.mem.eql(u8, key, "output")) continue;
        const rest = std.mem.trimStart(u8, t[key_end..], " \t");
        if (rest.len != 0 and rest[0] == '=') {
            log.warn("inline 'outputs = {{ ... }}' cannot be edited; rewrite it as [outputs.\"<name>\"] sections", .{});
            return error.UnsupportedToml;
        }
    }
}

fn validateValueText(allocator: std.mem.Allocator, text: []const u8) !void {
    const src = try std.fmt.allocPrint(allocator, "v = {s}", .{text});
    defer allocator.free(src);
    var parser = toml.Parser(toml.Table).init(allocator);
    defer parser.deinit();
    const result = parser.parseString(src) catch {
        log.warn("--set value is not a valid TOML value: {s}", .{text});
        return error.InvalidValue;
    };
    defer result.deinit();
    if (result.value.get("v") == null) return error.InvalidValue;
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
pub fn editConfig(allocator: std.mem.Allocator, contents: []const u8, sets: []const Set, opts: SetOptions) ![]u8 {
    if (std.mem.indexOf(u8, contents, "\"\"\"") != null or std.mem.indexOf(u8, contents, "'''") != null)
        return error.UnsupportedToml;
    if (sets.len == 0) return allocator.dupe(u8, contents);
    if (opts.output != null) try rejectInlineOutput(contents);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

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
        try validateValueText(allocator, value);

        const key_segs = try splitPath(arena, s.key);
        const key_name = key_segs[key_segs.len - 1];

        var sec_segs_buf: std.ArrayList([]const u8) = .empty;
        if (opts.output) |out| {
            if (out.len == 0) return error.BadKeyPath;
            try sec_segs_buf.append(arena, "outputs");
            try sec_segs_buf.append(arena, out);
        }
        for (key_segs[0 .. key_segs.len - 1]) |seg| try sec_segs_buf.append(arena, seg);
        const sec_segs = sec_segs_buf.items;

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
    return out.toOwnedSlice(allocator);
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
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{config_path});
    defer allocator.free(tmp);
    try iohelp.writeFile(tmp, out);
    try iohelp.rename(tmp, config_path);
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
