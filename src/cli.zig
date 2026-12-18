//! Command-line parsing.
//!
//! The string fields borrow from argv, which lives for the whole process, so
//! nothing here is allocated and there is nothing to free.

const std = @import("std");

/// Upper bound on `--set` per invocation. A Noctalia panel applies one
/// output at a time (a handful of keys); the cap keeps CliArgs allocation-free.
pub const max_sets = 32;

pub const CliArgs = struct {
    output: ?[]const u8 = null,
    shader_path: ?[]const u8 = null,
    theme_name: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    effect_name: ?[]const u8 = null,
    set_theme: ?[]const u8 = null,
    /// Override for the per-instance status file; "" disables it.
    status_file: ?[]const u8 = null,
    /// Validate a Shadertoy shader (wrap + glslangValidator) and exit.
    check_shader: ?[]const u8 = null,
    /// Render one effect/shader to a PNG headlessly and exit.
    preview_path: ?[]const u8 = null,
    /// WxH for --preview (default 640x360).
    preview_size: ?[]const u8 = null,
    /// Simulated frames for --preview (default 240).
    preview_frames: ?[]const u8 = null,
    /// Raw `KEY=VALUE` arguments, in order. Written as ONE atomic edit.
    set: [max_sets]?[]const u8 = @splat(null),
    set_count: u8 = 0,
    /// `--set`: skip the effect/theme existence checks.
    force: bool = false,
    /// Print the effective config as JSON and exit.
    dump: bool = false,
    /// Machine-readable `--list-*` / `--dump` output.
    json: bool = false,
    list_themes: bool = false,
    list_effects: bool = false,
    fps: bool = false,
};

pub const usage_text =
    \\Wayland shader wallpaper daemon for Hyprland with window-aware effects.
    \\
    \\Usage: hyprglaze [options]
    \\
    \\  --output NAME      Monitor to render on, per `hyprctl monitors`
    \\                     (default: the focused monitor at startup)
    \\  --config PATH      TOML config path (default: ~/.config/hypr/hyprglaze.toml)
    \\  --effect NAME      Effect to render (see --list-effects)
    \\  --shader PATH      Fragment shader path (overrides effect default)
    \\  --theme NAME       Gogh color scheme name
    \\  --set-theme NAME   Persist a theme to the config file and exit (hot-reloads)
    \\  --set KEY=VALUE    Write KEY (dotted path, e.g. effect, shadertoy.audio)
    \\                     into the config and exit. Repeatable; one atomic write.
    \\                     Values are TOML literals: --set 'theme="Nord"'.
    \\                     Type-checked against the existing key; dotted keys
    \\                     in the file must be rewritten as sections first.
    \\                     With --output NAME, KEY goes under [outputs."NAME"],
    \\                     or [output."NAME"] for the legacy table.
    \\                     Cannot be combined with --effect/--theme/--shader:
    \\                     those are applied from the config at startup.
    \\  --force            --set: skip effect/theme existence checks
    \\  --dump             Print the effective config as JSON and exit
    \\                     (with --output NAME: that output's resolved view)
    \\  -j, --json         Machine-readable output for --list-* and --dump
    \\  --status-file PATH Write per-instance status JSON here instead of
    \\                     $XDG_RUNTIME_DIR/hyprglaze/<output>.json; "" disables
    \\  --check-shader PATH
    \\                     Wrap a Shadertoy shader and validate it (needs
    \\                     glslangValidator for the GLSL pass) and exit
    \\  --preview PATH     Render the effect (with --effect/--shader/--theme)
    \\                     headlessly to PATH as PNG and exit
    \\  --preview-size WxH Preview size in pixels (default 640x360)
    \\  --preview-frames N Simulated frames before the preview is captured
    \\  --list-themes      List available themes and exit
    \\  --list-effects     List available effects and exit
    \\  --fps              Log frames-per-second every second
    \\  --help, -h         Show this help
    \\
;

const StrField = enum { config, effect, shader, theme, set_theme, set, output, status_file, check_shader, preview, preview_size, preview_frames };
const BoolField = enum { list_themes, list_effects, dump, json, force, fps, help };

fn strField(key: []const u8) ?StrField {
    const map = [_]struct { []const u8, StrField }{
        .{ "--config", .config },
        .{ "--effect", .effect },
        .{ "--shader", .shader },
        .{ "--theme", .theme },
        .{ "--set-theme", .set_theme },
        .{ "--set", .set },
        .{ "--output", .output },
        .{ "--status-file", .status_file },
        .{ "--check-shader", .check_shader },
        .{ "--preview", .preview },
        .{ "--preview-size", .preview_size },
        .{ "--preview-frames", .preview_frames },
    };
    for (map) |e| if (std.mem.eql(u8, key, e[0])) return e[1];
    return null;
}

fn boolField(key: []const u8) ?BoolField {
    const map = [_]struct { []const u8, BoolField }{
        .{ "--list-themes", .list_themes },
        .{ "--list-effects", .list_effects },
        .{ "--dump", .dump },
        .{ "--json", .json },
        .{ "-j", .json },
        .{ "--force", .force },
        .{ "--fps", .fps },
        .{ "--help", .help },
        .{ "-h", .help },
    };
    for (map) |e| if (std.mem.eql(u8, key, e[0])) return e[1];
    return null;
}

/// Minimal in-tree CLI parser. Supports `--key value`, `--key=value`, and
/// bool flags; an unknown argument is an error. `--help` prints the usage
/// and exits. `argv[0]` (the program path) is skipped.
pub fn parse(argv: []const [*:0]const u8) !CliArgs {
    var out = CliArgs{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        // Split "--key=value" → key, value.
        var key: []const u8 = arg;
        var value: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            key = arg[0..eq];
            value = arg[eq + 1 ..];
        }

        if (strField(key)) |sk| {
            const v = value orelse blk: {
                i += 1;
                if (i >= argv.len) {
                    std.log.err("missing value for {s}", .{key});
                    return error.MissingArgValue;
                }
                break :blk std.mem.span(argv[i]);
            };
            switch (sk) {
                .config => out.config_path = v,
                .effect => out.effect_name = v,
                .shader => out.shader_path = v,
                .theme => out.theme_name = v,
                .set_theme => out.set_theme = v,
                .output => out.output = v,
                .status_file => out.status_file = v,
                .check_shader => out.check_shader = v,
                .preview => out.preview_path = v,
                .preview_size => out.preview_size = v,
                .preview_frames => out.preview_frames = v,
                .set => {
                    if (out.set_count >= max_sets) {
                        std.log.err("too many --set arguments (max {d})", .{max_sets});
                        return error.TooManySets;
                    }
                    out.set[out.set_count] = v;
                    out.set_count += 1;
                },
            }
            continue;
        }

        const bk = boolField(key) orelse {
            std.log.err("unknown argument: {s}", .{arg});
            return error.UnknownArg;
        };
        switch (bk) {
            .list_themes => out.list_themes = true,
            .list_effects => out.list_effects = true,
            .dump => out.dump = true,
            .json => out.json = true,
            .force => out.force = true,
            .fps => out.fps = true,
            .help => {
                // Plain stdout, not the log: help is program output.
                const io = std.Io.Threaded.global_single_threaded.io();
                var stdout_buf: [1024]u8 = undefined;
                var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
                stdout_writer.interface.writeAll(usage_text) catch {};
                stdout_writer.interface.flush() catch {};
                std.process.exit(0);
            },
        }
    }
    return out;
}

/// Number of mutually exclusive verbs on the command line.
pub fn activeVerbCount(cli: CliArgs) usize {
    var n: usize = 0;
    if (cli.set_count > 0) n += 1;
    if (cli.set_theme != null) n += 1;
    if (cli.preview_path != null) n += 1;
    if (cli.check_shader != null) n += 1;
    if (cli.list_themes) n += 1;
    if (cli.list_effects) n += 1;
    if (cli.dump) n += 1;
    return n;
}

/// True when `--set`/`--set-theme` is combined with a startup override
/// (`--effect/--theme/--shader`). Those overrides would be applied once at
/// startup and then dropped by the hot reload after the atomic write, so the
/// daemon would not match what the user just asked for.
pub fn cliSetConflict(cli: CliArgs) bool {
    if (cli.set_count == 0 and cli.set_theme == null) return false;
    if (cli.set_count == 0) {
        // --set-theme alone is its verb; a startup override alongside it is a conflict.
        return cli.effect_name != null or cli.theme_name != null or cli.shader_path != null;
    }
    return cli.effect_name != null or cli.theme_name != null or cli.shader_path != null or cli.set_theme != null;
}

test "parse reads --key value, --key=value and flags without copying" {
    const argv = [_][*:0]const u8{ "hyprglaze", "--effect", "fire", "--output=DP-1", "--fps" };
    const a = try parse(&argv);
    try std.testing.expectEqualStrings("fire", a.effect_name.?);
    try std.testing.expectEqualStrings("DP-1", a.output.?);
    try std.testing.expect(a.fps);
    try std.testing.expect(a.theme_name == null);
    // Borrowed straight from argv.
    try std.testing.expectEqual(@intFromPtr(argv[2]), @intFromPtr(a.effect_name.?.ptr));
}

test "parse collects repeated --set and machine-readable flags" {
    const argv = [_][*:0]const u8{
        "hyprglaze", "--set", "effect=\"fire\"", "--set=theme=\"Nord\"",
        "--output",  "DP-1",  "--force",           "--dump",
        "-j",
    };
    const a = try parse(&argv);
    try std.testing.expectEqual(@as(u8, 2), a.set_count);
    try std.testing.expectEqualStrings("effect=\"fire\"", a.set[0].?);
    try std.testing.expectEqualStrings("theme=\"Nord\"", a.set[1].?);
    try std.testing.expectEqualStrings("DP-1", a.output.?);
    try std.testing.expect(a.force);
    try std.testing.expect(a.dump);
    try std.testing.expect(a.json);
    try std.testing.expect(!a.list_effects);
}

test "activeVerbCount and cliSetConflict reject ambiguous invocations" {
    try std.testing.expectEqual(@as(usize, 0), activeVerbCount(.{}));
    try std.testing.expectEqual(@as(usize, 1), activeVerbCount(.{ .dump = true }));
    try std.testing.expectEqual(@as(usize, 2), activeVerbCount(.{ .dump = true, .list_effects = true }));

    // --set alone (even with --output) is fine.
    var set_only = CliArgs{ .set_count = 1 };
    set_only.set[0] = "effect=\"fire\"";
    try std.testing.expect(!cliSetConflict(set_only));
    // --set with a startup override is a conflict: it would be dropped on reload.
    var with_effect = CliArgs{ .effect_name = "fire", .set_count = 1 };
    with_effect.set[0] = "effect=\"fire\"";
    try std.testing.expect(cliSetConflict(with_effect));
    var with_theme = CliArgs{ .theme_name = "Nord", .set_count = 1 };
    with_theme.set[0] = "effect=\"fire\"";
    try std.testing.expect(cliSetConflict(with_theme));
    var with_shader = CliArgs{ .shader_path = "/tmp/a.frag", .set_count = 1 };
    with_shader.set[0] = "effect=\"fire\"";
    try std.testing.expect(cliSetConflict(with_shader));
    try std.testing.expect(cliSetConflict(.{ .set_count = 1, .set_theme = "Nord" }));

    // --set-theme alone is the verb, not a conflict.
    try std.testing.expect(!cliSetConflict(.{ .set_theme = "Nord" }));
    // --set with no overrides is the normal case.
    try std.testing.expect(!cliSetConflict(.{ .set_count = 1 }));
}

test "parse collects preview verbs" {
    const argv = [_][*:0]const u8{
        "hyprglaze", "--preview", "/tmp/p.png", "--effect", "fire",
        "--theme", "Nord", "--preview-size", "480x270", "--preview-frames", "300",
    };
    const a = try parse(&argv);
    try std.testing.expectEqualStrings("/tmp/p.png", a.preview_path.?);
    try std.testing.expectEqualStrings("fire", a.effect_name.?);
    try std.testing.expectEqualStrings("480x270", a.preview_size.?);
    try std.testing.expectEqualStrings("300", a.preview_frames.?);
}
