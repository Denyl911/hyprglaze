//! Headless preview renderer: draw one effect (or Shadertoy shader) into an
//! FBO on a surfaceless GLES context and write a PNG. Used by the Noctalia
//! plugin to build effect/shader thumbnails, and by anyone debugging an effect
//! without touching a compositor.

const std = @import("std");
const c = @import("c");

const renderer_mod = @import("renderer.zig");
const effects = @import("effects.zig");
const shader_mod = @import("core/shader.zig");
const transition = @import("core/transition.zig");
const config_mod = @import("core/config.zig");
const palette_mod = @import("core/palette.zig");
const hypr = @import("core/hypr.zig");
const iohelp = @import("core/io_helper.zig");

const log = std.log.scoped(.preview);

pub const Options = struct {
    width: u32 = 640,
    height: u32 = 360,
    /// Simulated frames at 1/60 s. Effects with state (particles, flock,
    /// reaction-diffusion) need some time to settle into something worth
    /// showing.
    frames: u32 = 240,
};

fn setInfo(info: *effects.WindowInfo, class: []const u8, title: []const u8) void {
    const cl = @min(class.len, info.class.len);
    @memcpy(info.class[0..cl], class[0..cl]);
    info.class_len = @intCast(cl);
    const tl = @min(title.len, info.title.len);
    @memcpy(info.title[0..tl], title[0..tl]);
    info.title_len = @intCast(tl);
}

pub fn render(
    allocator: std.mem.Allocator,
    cfg: *const config_mod.Config,
    pal: ?palette_mod.Palette,
    shader_path: []const u8,
    frag_source: [:0]const u8,
    opts: Options,
    out_path: []const u8,
) !void {
    if (opts.width == 0 or opts.height == 0) return error.InvalidPreviewSize;
    const w: f32 = @floatFromInt(opts.width);
    const h: f32 = @floatFromInt(opts.height);

    var r = try renderer_mod.Renderer.initHeadless(allocator, cfg, w, h, pal, shader_path, frag_source);
    defer r.deinit();

    var fbo: c.GLuint = 0;
    var tex: c.GLuint = 0;
    c.glGenFramebuffers(1, &fbo);
    defer c.glDeleteFramebuffers(1, &fbo);
    c.glGenTextures(1, &tex);
    defer c.glDeleteTextures(1, &tex);

    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, @intCast(opts.width), @intCast(opts.height), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, null);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex, 0);
    if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE)
        return error.FramebufferIncomplete;

    // A synthetic desktop: two overlapping windows and one anchored low, so
    // window-aware effects have something to react to.
    var windows: [hypr.max_visible_windows]shader_mod.ShaderProgram.WindowRect = undefined;
    var info: [hypr.max_visible_windows]effects.WindowInfo = undefined;
    const count: u8 = 3;
    windows[0] = .{ .address = 1, .x = w * 0.10, .y = h * 0.15, .w = w * 0.46, .h = h * 0.50 };
    windows[1] = .{ .address = 2, .x = w * 0.62, .y = h * 0.10, .w = w * 0.30, .h = h * 0.38 };
    windows[2] = .{ .address = 3, .x = w * 0.22, .y = h * 0.64, .w = w * 0.58, .h = h * 0.30 };
    setInfo(&info[0], "firefox", "Preview");
    setInfo(&info[1], "foot", "Terminal");
    setInfo(&info[2], "code", "Editor");

    var trans = transition.TransitionState.init();
    trans.current_cursor = .{ w * 0.62, h * 0.35 };
    trans.current_win = .{
        .x = windows[0].x,
        .y = windows[0].y,
        .w = windows[0].w,
        .h = windows[0].h,
    };
    trans.focused_address = 1;
    trans.prev_focused_address = 2;
    trans.transition_progress = 1.0;

    const scene = renderer_mod.Scene{
        .trans = &trans,
        .windows = &windows,
        .window_count = count,
    };

    const dt: f32 = 1.0 / 60.0;
    var t: f32 = 0;
    var frame: u32 = 0;
    while (frame < opts.frames) : (frame += 1) {
        t += dt;
        r.fx().update(.{
            .dt = dt,
            .time = t,
            .shader_path = shader_path,
            .width = w,
            .height = h,
            .cursor = trans.current_cursor,
            .focused_win = trans.current_win,
            .focused_address = trans.focused_address,
            .windows = windows[0..count],
            .window_info = info[0..count],
            .focused_class = info[0].class,
            .focused_class_len = info[0].class_len,
            .focused_title = info[0].title,
            .focused_title_len = info[0].title_len,
            .palette = r.palette(),
            .workspace_slide = 1.0,
            .workspace_switches = 0,
            .closed_windows = &.{},
        });
        r.fx().upload(&r.prog);
        // Effects with their own simulation FBOs restore GL_FRAMEBUFFER=0 at
        // the end of upload; rebind ours every frame or the draw lands on the
        // (surfaceless) default framebuffer and the PNG comes out gray.
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
        r.draw(scene, t, 1.0);
    }

    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
    c.glFinish();
    const stride = @as(usize, opts.width) * 4;
    const pixels = try allocator.alloc(u8, stride * @as(usize, opts.height));
    defer allocator.free(pixels);
    c.glPixelStorei(c.GL_PACK_ALIGNMENT, 1);
    c.glReadPixels(0, 0, @intCast(opts.width), @intCast(opts.height), c.GL_RGBA, c.GL_UNSIGNED_BYTE, pixels.ptr);

    // OpenGL reads bottom-up; PNG rows are top-down.
    var y: usize = 0;
    while (y < opts.height / 2) : (y += 1) {
        const top = pixels[y * stride ..][0..stride];
        const bottom = pixels[(@as(usize, opts.height) - 1 - y) * stride ..][0..stride];
        var i: usize = 0;
        while (i < stride) : (i += 1) {
            const tmp = top[i];
            top[i] = bottom[i];
            bottom[i] = tmp;
        }
    }

    // Luminance spread: anything below ~0.01 is a flat card the picker should
    // not show as a preview (a few effects render nothing headlessly).
    var sum: f64 = 0;
    var sumsq: f64 = 0;
    var samples: usize = 0;
    var i: usize = 0;
    while (i + 3 < pixels.len) : (i += 4) {
        const rr = @as(f64, @floatFromInt(pixels[i])) / 255.0;
        const gg = @as(f64, @floatFromInt(pixels[i + 1])) / 255.0;
        const bb = @as(f64, @floatFromInt(pixels[i + 2])) / 255.0;
        const lum = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb;
        sum += lum;
        sumsq += lum * lum;
        samples += 1;
    }
    const mean = if (samples > 0) sum / @as(f64, @floatFromInt(samples)) else 0;
    const variance = if (samples > 0) @max(0, sumsq / @as(f64, @floatFromInt(samples)) - mean * mean) else 0;
    const stddev = @sqrt(variance);
    const blank = stddev < 0.01;

    const sidecar_path = try std.fmt.allocPrint(allocator, "{s}.json", .{out_path});
    defer allocator.free(sidecar_path);
    const sidecar = try std.fmt.allocPrint(allocator, "{{\"version\":1,\"width\":{d},\"height\":{d},\"frames\":{d},\"stddev\":{d:.5},\"blank\":{s}}}\n", .{
        opts.width, opts.height, opts.frames, stddev, if (blank) "true" else "false",
    });
    defer allocator.free(sidecar);
    iohelp.writeFile(sidecar_path, sidecar) catch |err| log.warn("preview sidecar write failed: {}", .{err});

    const path_z = try allocator.dupeSentinel(u8, out_path, 0);
    defer allocator.free(path_z);
    if (c.stbi_write_png(path_z.ptr, @intCast(opts.width), @intCast(opts.height), 4, pixels.ptr, @intCast(stride)) == 0)
        return error.PngWriteFailed;

    log.info("preview: {s} at {d}x{d} -> {s}", .{ cfg.effect, opts.width, opts.height, out_path });
}