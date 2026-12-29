//! Machine-readable views of the daemon's state: `--dump -j` prints the
//! effective configuration (with per-output overrides resolved) as JSON,
//! schema v1. The Noctalia plugin reads it instead of parsing TOML itself.
//!
//! Contract notes:
//! - `params` holds the sections `effectParams()` would read, with the
//!   override section REPLACING the global one (not a key-by-key merge) —
//!   that is exactly the daemon's own precedence.
//! - `shader_resolved` is what the daemon would load: the explicit `shader`,
//!   else the effect's default.
//! - Additive changes only; consumers check `version`.

const std = @import("std");
const toml = @import("toml");
const config_mod = @import("config.zig");
const effects = @import("../effects.zig");
const jsonout = @import("jsonout.zig");
const workspace_slide = @import("workspace_slide.zig");

const log = std.log.scoped(.hyprglaze);

/// Top-level keys that are not effect params.
const structural = [_][]const u8{
    "effect", "shader",  "theme",      "output", "output_wait",
    "transition", "cursor", "geometry", "outputs",
};

fn isStructural(key: []const u8) bool {
    for (structural) |s| if (std.mem.eql(u8, key, s)) return true;
    return false;
}

/// The `[outputs."<name>"]` table for `name`, mirroring
/// `applyOutputOverride` (including the legacy `[output.<name>]` alias).
fn overrideTable(cfg: *const config_mod.Config, name: []const u8) ?toml.Table {
    const root = cfg.raw_table orelse return null;
    const overrides = blk: {
        if (root.get("outputs")) |v| break :blk v;
        if (root.get("output")) |v| {
            if (v == .table) break :blk v;
        }
        break :blk null;
    } orelse return null;
    if (overrides != .table) return null;
    const ov = overrides.table.*.get(name) orelse return null;
    return if (ov == .table) ov.table.* else null;
}

fn outputsTable(cfg: *const config_mod.Config) ?toml.Table {
    const root = cfg.raw_table orelse return null;
    const v = root.get("outputs") orelse return null;
    return if (v == .table) v.table.* else null;
}

const Resolved = struct {
    effect: []const u8,
    shader: []const u8,
    theme: ?[]const u8,
    output_wait: f64,
    transition_duration: f64,
    fade_in: f64,
    workspace_slide: config_mod.WorkspaceSlideOverride,
    workspace_duration: f64,
    workspace_spring: ?workspace_slide.Spring,
    window_spring: ?workspace_slide.Spring,
    cursor_smoothing: f64,
    cursor_sensitivity: f64,
    cursor_ignore_in_window: bool,
    geometry_smoothing: f64,
    ov: ?toml.Table = null,
};

fn parseSpringText(text: ?[]const u8) ?workspace_slide.Spring {
    const s = std.mem.trim(u8, text orelse return null, " \t");
    if (s.len == 0) return null;
    var it = std.mem.splitScalar(u8, s, ',');
    const mass = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const stiffness = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const damping = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    return .{ .mass = mass, .stiffness = stiffness, .damping = damping };
}

fn resolve(cfg: *const config_mod.Config, name: ?[]const u8) Resolved {
    var r = Resolved{
        .effect = cfg.effect,
        .shader = cfg.shader,
        .theme = cfg.theme,
        .output_wait = cfg.output_wait,
        .transition_duration = cfg.transition_duration,
        .fade_in = cfg.fade_in,
        .workspace_slide = cfg.workspace_slide,
        .workspace_duration = cfg.workspace_duration,
        .workspace_spring = cfg.workspace_spring,
        .window_spring = cfg.window_spring,
        .cursor_smoothing = cfg.cursor_smoothing,
        .cursor_sensitivity = cfg.cursor_sensitivity,
        .cursor_ignore_in_window = cfg.cursor_ignore_in_window,
        .geometry_smoothing = cfg.geometry_smoothing,
    };
    const ov = if (name) |n| overrideTable(cfg, n) else null;
    r.ov = ov;
    const t = ov orelse return r;
    if (t.get("effect")) |v| if (v == .string) {
        r.effect = v.string;
    };
    if (t.get("shader")) |v| if (v == .string) {
        r.shader = v.string;
    };
    if (t.get("theme")) |v| if (v == .string) {
        r.theme = v.string;
    };
    if (t.get("output_wait")) |v| switch (v) {
        .float => |f| {
            r.output_wait = f;
        },
        .integer => |i| {
            r.output_wait = @floatFromInt(i);
        },
        else => {},
    };
    if (t.get("transition")) |v| if (v == .table) {
        const tp = config_mod.EffectParams{ .table = v.table.* };
        r.transition_duration = tp.getFloat("duration", @floatCast(r.transition_duration));
        r.fade_in = tp.getFloat("fade_in", @floatCast(r.fade_in));
        if (tp.getString("workspace_slide", null)) |s| {
            r.workspace_slide = std.meta.stringToEnum(config_mod.WorkspaceSlideOverride, s) orelse r.workspace_slide;
        }
        r.workspace_duration = tp.getFloat("workspace_duration", @floatCast(r.workspace_duration));
        if (tp.getString("workspace_spring", null)) |s| {
            if (parseSpringText(s)) |sp| r.workspace_spring = sp;
        }
        if (tp.getString("window_spring", null)) |s| {
            if (parseSpringText(s)) |sp| r.window_spring = sp;
        }
    };
    if (t.get("cursor")) |v| if (v == .table) {
        const cp = config_mod.EffectParams{ .table = v.table.* };
        r.cursor_smoothing = cp.getFloat("smoothing", @floatCast(r.cursor_smoothing));
        r.cursor_sensitivity = @max(0.0, cp.getFloat("sensitivity", @floatCast(r.cursor_sensitivity)));
        r.cursor_ignore_in_window = cp.getBool("ignore_in_window", r.cursor_ignore_in_window);
    };
    if (t.get("geometry")) |v| if (v == .table) {
        const gp = config_mod.EffectParams{ .table = v.table.* };
        r.geometry_smoothing = gp.getFloat("smoothing", @floatCast(r.geometry_smoothing));
    };
    return r;
}

fn shaderResolved(arena: std.mem.Allocator, effect: []const u8, shader: []const u8) ![]const u8 {
    if (shader.len != 0) return config_mod.expandHome(arena, shader) catch shader;
    return effects.Effect.defaultShaderFor(effect) orelse shader;
}

fn springJson(arena: std.mem.Allocator, sp: ?workspace_slide.Spring) !std.json.Value {
    const s = sp orelse return .null;
    const text = try std.fmt.allocPrint(arena, "{d},{d},{d}", .{ s.mass, s.stiffness, s.damping });
    return .{ .string = text };
}

fn paramsJson(arena: std.mem.Allocator, cfg: *const config_mod.Config, ov: ?toml.Table) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    // Global sections first, in file order.
    if (cfg.raw_table) |root| {
        var it = root.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (isStructural(key)) continue;
            const chosen = blk: {
                if (ov) |t| {
                    if (t.get(key)) |v| break :blk v;
                }
                break :blk entry.value_ptr.*;
            };
            if (chosen != .table) continue;
            try out.put(arena, try arena.dupe(u8, key), try jsonout.fromToml(arena, chosen));
        }
    }
    // Sections that only exist in the override.
    if (ov) |t| {
        var it = t.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (isStructural(key)) continue;
            if (out.get(key) != null) continue;
            if (entry.value_ptr.* != .table) continue;
            try out.put(arena, try arena.dupe(u8, key), try jsonout.fromToml(arena, entry.value_ptr.*));
        }
    }
    return .{ .object = out };
}

fn putResolved(obj: *std.json.ObjectMap, arena: std.mem.Allocator, cfg: *const config_mod.Config, r: *const Resolved) !void {
    try obj.put(arena, "effect", .{ .string = try arena.dupe(u8, r.effect) });
    try obj.put(arena, "shader", .{ .string = try arena.dupe(u8, r.shader) });
    try obj.put(arena, "shader_resolved", .{ .string = try arena.dupe(u8, try shaderResolved(arena, r.effect, r.shader)) });
    try obj.put(arena, "theme", if (r.theme) |t| .{ .string = try arena.dupe(u8, t) } else .null);
    try obj.put(arena, "output_wait", .{ .float = r.output_wait });

    var tr: std.json.ObjectMap = .empty;
    try tr.put(arena, "duration", .{ .float = r.transition_duration });
    try tr.put(arena, "fade_in", .{ .float = r.fade_in });
    try tr.put(arena, "workspace_slide", .{ .string = @tagName(r.workspace_slide) });
    try tr.put(arena, "workspace_duration", .{ .float = r.workspace_duration });
    try tr.put(arena, "workspace_spring", try springJson(arena, r.workspace_spring));
    try tr.put(arena, "window_spring", try springJson(arena, r.window_spring));
    try obj.put(arena, "transition", .{ .object = tr });

    var cu: std.json.ObjectMap = .empty;
    try cu.put(arena, "smoothing", .{ .float = r.cursor_smoothing });
    try cu.put(arena, "sensitivity", .{ .float = r.cursor_sensitivity });
    try cu.put(arena, "ignore_in_window", .{ .bool = r.cursor_ignore_in_window });
    try obj.put(arena, "cursor", .{ .object = cu });

    var ge: std.json.ObjectMap = .empty;
    try ge.put(arena, "smoothing", .{ .float = r.geometry_smoothing });
    try obj.put(arena, "geometry", .{ .object = ge });

    try obj.put(arena, "params", try paramsJson(arena, cfg, r.ov));
}

pub fn printDump(allocator: std.mem.Allocator, config_path: []const u8, want_output: ?[]const u8) !void {
    var cfg = config_mod.load(allocator, config_path) catch |err| {
        log.err("cannot read config '{s}': {}", .{ config_path, err });
        return err;
    };
    defer config_mod.deinit(&cfg, allocator);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = resolve(&cfg, null);
    const sel = if (want_output) |o| resolve(&cfg, o) else base;

    var doc: std.json.ObjectMap = .empty;
    try doc.put(arena, "version", .{ .integer = 1 });
    try doc.put(arena, "config_path", .{ .string = try arena.dupe(u8, cfg.config_path) });
    try doc.put(arena, "output", if (want_output) |o| .{ .string = try arena.dupe(u8, o) } else .null);
    try putResolved(&doc, arena, &cfg, &sel);

    var outs: std.json.ObjectMap = .empty;
    if (outputsTable(&cfg)) |t| {
        var it = t.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .table) continue;
            const r = resolve(&cfg, entry.key_ptr.*);
            var o: std.json.ObjectMap = .empty;
            try putResolved(&o, arena, &cfg, &r);
            try outs.put(arena, try arena.dupe(u8, entry.key_ptr.*), .{ .object = o });
        }
    }
    try doc.put(arena, "outputs", .{ .object = outs });

    try jsonout.printJson(.{ .object = doc });
}