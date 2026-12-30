//! Host for Shadertoy-style shaders: the effect that runs anything written
//! against the `mainImage` convention, including the shader library in
//! kde-shader-wallpaper.
//!
//! `src/core/shadertoy.zig` does the source work (injects `#version 300 es`,
//! the Shadertoy uniform block and the `main()` that calls `mainImage`) and
//! is applied by `renderer.loadShader` whenever this effect is the active
//! one. This file supplies the uniforms the shared `ShaderProgram` does not
//! already set, and the `iChannel0..3` samplers.
//!
//! What comes for free from `ShaderProgram.draw`: `iResolution`, `iTime`,
//! `iMouse` (xy from the pointer; z/w are always -1 — hyprglaze does not
//! track mouse buttons, so shaders that gate interaction on `iMouse.z`
//! render as if the button were released) and the theme
//! palette, which is why the wrapper also declares `iPalette*`.
//!
//! Usage: `hyprglaze --effect shadertoy --shader /path/to/thing.frag`, or
//! `effect = "shadertoy"` plus `shader = "..."` in the config. With no
//! `shader` set it runs the bundled demo, `shaders/shadertoy/default.frag`.

const std = @import("std");

const log = std.log.scoped(.shadertoy);

const shader_mod = @import("../core/shader.zig");
const texture_mod = @import("../core/texture.zig");
const audio_mod = @import("audio.zig");
const spectral_mod = @import("spectral.zig");
const core_shadertoy = @import("../core/shadertoy.zig");
const iohelp = @import("../core/io_helper.zig");
const effects = @import("../effects.zig");
const Uniforms = @import("uniforms.zig").Uniforms;
const config_mod = @import("../core/config.zig");

const c = @import("c");

/// Channels the wrapper declares.
const n_channels = 4;

/// What effects/audio.zig captures at; Shadertoy's iSampleRate.
const sample_rate: f32 = 44100.0;

pub const Context = struct {
    /// Allocator for owned channel paths.
    allocator: std.mem.Allocator,
    /// iFrame: frames since the effect started. Starts at -1 so the first
    /// update — which runs before the first draw — reports 0, like Shadertoy.
    /// Wrapping add: a shader that multiplies iFrame would overflow an i32
    /// after ~2 years at 60fps.
    frame: i32 = -1,
    /// Last frame's dt, and a smoothed rate, for iTimeDelta / iFrameRate.
    dt: f32 = 1.0 / 60.0,
    dt_ema: f32 = 1.0 / 60.0,
    /// iTime, for iChannelTime. Channels are static black for now, but the
    /// KDE host gives them iTime too, and zero makes some shaders take a
    /// "no video input" branch.
    time: f32 = 0.0,
    /// One 1x1 black texture, bound to every channel. Sampling an unbound
    /// texture unit is driver-defined; sampling a black texel is not, and it
    /// is the honest answer for a shader asking for a channel it has not
    /// been given. Replaced by real sources when channels are wired.
    blank_tex: c.GLuint = 0,

    /// Paths configured per channel (owned). Empty means "blank".
    channel_paths: [n_channels][]const u8 = .{ "", "", "", "" },

    /// Owned copy of the loaded shader's path (via FrameState), for
    /// directive resolution. null until the first update with one.
    shader_path: ?[]const u8 = null,
    /// @channels/@texture routing applied (once, lazily).
    directives_applied: bool = false,
    /// Per-channel routing from the shader header (KDE directives).
    channels: [n_channels]?core_shadertoy.ChannelSource = .{ null, null, null, null },
    /// Per-output config audio on/off (from init params).
    cfg_audio: bool = false,
    /// Per-channel source after directives: which unit carries audio.
    audio_channel: ?usize = null,

    /// Optional PulseAudio capture for an audio-reactive channel. When set,
    /// the routed audio channel is fed a 512x2 texture instead of an image.
    audio: ?*audio_mod.AudioCapture = null,
    audio_tex: c.GLuint = 0,

    /// Loaded textures (lazy). null until first upload attempt.
    channel_tex: [n_channels]?texture_mod.Texture = .{ null, null, null, null },
    /// Spectrum smoothing + row building (see spectral.ShadertoyAudio).
    audio_rows: spectral_mod.ShadertoyAudio = .{},
    /// Whether this context's audio texture is half-float (probed once).
    audio_half: ?bool = null,

    /// Multi-pass state (phase 4): sibling buffer programs + FBOs.
    /// `passes_ready` null = not probed yet; false = single-pass only.
    passes_ready: ?bool = null,
    passes: [4]?shader_mod.ShaderProgram = .{ null, null, null, null },
    pass_dirs: [4]?core_shadertoy.ChannelDirectives = .{ null, null, null, null },
    /// Ping-pong textures per buffer (2 each); front = latest output.
    buf_tex: [4][2]c.GLuint = @splat(.{ 0, 0 }),
    buf_fbo: c.GLuint = 0,
    buf_front: [4]bool = .{ false, false, false, false },
    buf_half: bool = false,
    buf_w: u32 = 0,
    buf_h: u32 = 0,
    /// Last pass window rects/velocities for buffer-pass draws.
    last_windows: [shader_mod.max_windows]shader_mod.ShaderProgram.WindowRect = undefined,
    last_window_count: u8 = 0,
    last_prev: [shader_mod.max_windows][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    last_vel: [shader_mod.max_windows][2]f32 = @splat(.{ 0, 0 }),
    /// Viewport the image draw will use (buffer passes render at buf size).
    img_w: f32 = 0,
    img_h: f32 = 0,

    /// Whether a load was attempted for this channel.
    channel_loaded: [n_channels]bool = .{ false, false, false, false },
    /// Whether loading failed (so we don't retry every frame).
    channel_failed: [n_channels]bool = .{ false, false, false, false },
    /// Frame of the last failure per channel; retry after 30 frames.
    channel_failed_at: [n_channels]i32 = @splat(0),

    u: Uniforms(.{
        .frame = "iFrame",
        .date = "iDate",
        .time_delta = "iTimeDelta",
        .frame_rate = "iFrameRate",
        .sample_rate = "iSampleRate",
        .channel0 = "iChannel0",
        .channel1 = "iChannel1",
        .channel2 = "iChannel2",
        .channel3 = "iChannel3",
        .channel_resolution = "iChannelResolution[0]",
        .channel_time = "iChannelTime[0]",
    }) = .{},

    pub fn init(allocator: std.mem.Allocator, params: config_mod.EffectParams) Context {
        var ctx = Context{ .allocator = allocator };
        // Read channelN from the [shadertoy] section. Paths are duped into
        // the effect allocator because params strings live in the config arena.
        var i: usize = 0;
        while (i < n_channels) : (i += 1) {
            var key_buf: [16]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "channel{d}", .{i}) catch continue;
            if (params.getString(key, null)) |p| {
                ctx.channel_paths[i] = allocator.dupe(u8, p) catch "";
            }
        }
        ctx.cfg_audio = params.getBool("audio", false);
        if (ctx.cfg_audio) {
            ctx.audio = audio_mod.spawn(allocator, params) catch |err| blk: {
                log.warn("shadertoy audio capture failed: {}", .{err});
                break :blk null;
            };
        }
        return ctx;
    }

    pub fn update(self: *Context, state: effects.FrameState) void {
        self.frame +%= 1;
        self.dt = std.math.clamp(state.dt, 0.0, 0.25);
        self.time = state.time;
        if (state.width > 0 and state.height > 0) {
            self.img_w = state.width;
            self.img_h = state.height;
        }
        self.last_window_count = @intCast(state.windows.len);
        for (state.windows, 0..) |w, i| self.last_windows[i] = w;
        for (0..self.last_window_count) |i| {
            if (i < state.windows_prev.len) self.last_prev[i] = state.windows_prev[i];
            if (i < state.windows_vel.len) self.last_vel[i] = state.windows_vel[i];
        }
        // ~20 frame time constant, so iFrameRate is steady enough to drive
        // something with rather than twitching every frame.
        self.dt_ema += (self.dt - self.dt_ema) * 0.05;
        if (state.shader_path.len > 0 and !self.directives_applied) {
            if (self.shader_path == null) {
                self.shader_path = self.allocator.dupe(u8, state.shader_path) catch null;
            }
        }
    }

    /// Parse the loaded shader's KDE header directives once: `@channels`
    /// routing and `@textureN` paths, resolved against the shader's
    /// `contents/ui` base when it lives under one. Config `channelN`
    /// paths win over directive textures. Buffer channels stay blank
    /// (single-pass host); audio routes to its declared channel when
    /// capture is on, else the warning below fires once.
    fn applyDirectivesOnce(self: *Context) void {
        if (self.directives_applied) return;
        self.directives_applied = true;
        const path = self.shader_path orelse return;
        const raw = iohelp.readFileAlloc(self.allocator, path, 8 << 20) catch return;
        defer self.allocator.free(raw);
        const dirs = core_shadertoy.parseChannelDirectives(self.allocator, raw, 'A') catch return;
        self.channels = dirs.channels;
        for (0..n_channels) |i| {
            if (self.channel_paths[i].len != 0) continue; // config wins
            const tex_path = dirs.textures[i] orelse continue;
            const resolved = resolveDirectivePath(path, tex_path) orelse tex_path;
            self.channel_paths[i] = self.allocator.dupe(u8, resolved) catch continue;
        }
        if (self.audio_channel == null) {
            for (dirs.channels, 0..) |ch, i| {
                if (ch) |src| if (src == .audio) {
                    self.audio_channel = i;
                };
            }
        }
        if (self.audio_channel == null and self.cfg_audio) self.audio_channel = 0;
        // KDE/Shadertoy default when no directive is declared: channel 0
        // is Buffer A. Only meaningful once passes exist (ensurePasses
        // runs right after this in upload); applied here so the image
        // pass binds it from the first frame buffers are ready.
        if (self.channels[0] == null) self.channels[0] = .{ .buffer = 'A' };
        if (self.audio_channel != null and self.audio == null) {
            log.warn("shader declares @channels audio but [shadertoy] audio=false; set audio=true to feed it", .{});
        }
    }

    /// Detect `_bufferA..D` siblings (once), compile their programs with
    /// the shared `_common` body when present, and (re)create their
    /// ping-pong FBOs at the output size. Any failure leaves the host
    /// single-pass (the image pass still draws).
    fn ensurePasses(self: *Context, prog: *const shader_mod.ShaderProgram) void {
        if (self.passes_ready != null) return;
        self.passes_ready = false;
        const path = self.shader_path orelse return;
        var files = core_shadertoy.findPassFiles(self.allocator, path) catch return;
        defer files.deinit(self.allocator);
        const has_any = files.common != null or blk: {
            for (files.buffers) |b| if (b != null) break :blk true;
            break :blk false;
        };
        if (!has_any) return;
        const common_src: ?[]const u8 = if (files.common) |cp| blk: {
            break :blk iohelp.readFileAlloc(self.allocator, cp, 8 << 20) catch null;
        } else null;
        defer if (common_src) |cs| self.allocator.free(cs);
        const letters = [_]u8{ 'A', 'B', 'C', 'D' };
        var any_ok = false;
        for (files.buffers, 0..) |bp, i| {
            const p = bp orelse continue;
            const raw = iohelp.readFileAlloc(self.allocator, p, 8 << 20) catch continue;
            defer self.allocator.free(raw);
            const wrapped = core_shadertoy.wrapWithCommon(self.allocator, raw, common_src) catch {
                log.warn("buffer {c} failed to wrap; running single-pass", .{letters[i]});
                continue;
            };
            defer self.allocator.free(wrapped);
            const program = shader_mod.ShaderProgram.init(wrapped) catch {
                log.warn("buffer {c} failed to compile; running single-pass", .{letters[i]});
                continue;
            };
            self.passes[i] = program;
            self.pass_dirs[i] = core_shadertoy.parseChannelDirectives(self.allocator, raw, letters[i]) catch null;
            any_ok = true;
        }
        if (!any_ok) return;
        // FBOs at the image program's viewport: probed from prog's own
        // resolution uniform is not available; use the last draw size
        // (0 until the first draw — created lazily in renderPasses).
        _ = prog;
        self.passes_ready = true;
    }

    fn ensureBufferFbos(self: *Context, w: u32, h: u32) bool {
        if (w == 0 or h == 0) return false;
        if (self.buf_w == w and self.buf_h == h and self.buf_tex[0][0] != 0) return true;
        self.freeBufferFbos();
        self.buf_half = probeHalfFloatTarget();
        c.glGenFramebuffers(1, &self.buf_fbo);
        if (self.buf_fbo == 0) return false;
        const fmt: c.GLenum = if (self.buf_half) c.GL_RGBA16F else c.GL_RGBA8;
        const ty: c.GLenum = if (self.buf_half) c.GL_HALF_FLOAT else c.GL_UNSIGNED_BYTE;
        for (0..4) |b| {
            if (self.passes[b] == null) continue;
            c.glGenTextures(2, &self.buf_tex[b]);
            for (self.buf_tex[b]) |t| {
                c.glBindTexture(c.GL_TEXTURE_2D, t);
                c.glTexImage2D(c.GL_TEXTURE_2D, 0, @bitCast(fmt), @intCast(w), @intCast(h), 0, c.GL_RGBA, ty, null);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
            }
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.buf_fbo);
            for (self.buf_tex[b]) |t| {
                c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, t, 0);
                c.glClearColor(0, 0, 0, 0);
                c.glClear(c.GL_COLOR_BUFFER_BIT);
            }
        }
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
        self.buf_w = w;
        self.buf_h = h;
        return true;
    }

    fn freeBufferFbos(self: *Context) void {
        for (self.buf_tex) |pair| {
            if (pair[0] != 0) c.glDeleteTextures(2, @ptrCast(&pair));
        }
        self.buf_tex = @splat(.{ 0, 0 });
        if (self.buf_fbo != 0) {
            c.glDeleteFramebuffers(1, &self.buf_fbo);
            self.buf_fbo = 0;
        }
        self.buf_w = 0;
        self.buf_h = 0;
    }

    /// Channel texture for `unit` of pass `pass_idx` (-1 = image pass):
    /// audio texture, previous-frame buffer output, or loaded image.
    fn bindPassChannel(self: *Context, pass_idx: i32, unit: usize, dirs: ?core_shadertoy.ChannelDirectives) void {
        c.glActiveTexture(@as(c.GLenum, c.GL_TEXTURE0) + @as(c.GLuint, @intCast(unit)));
        if (self.audio != null) if (self.audio_channel) |ac| if (ac == unit) {
            c.glBindTexture(c.GL_TEXTURE_2D, self.audio_tex);
            return;
        };
        if (dirs) |d| if (d.channels[unit]) |src| {
            switch (src) {
                .buffer => |letter| {
                    const bi: usize = letter - 'A';
                    if (bi < 4 and self.buf_tex[bi][0] != 0) {
                        const front: usize = if (self.buf_front[bi]) 1 else 0;
                        c.glBindTexture(c.GL_TEXTURE_2D, self.buf_tex[bi][front]);
                        return;
                    }
                },
                .audio => {},
                .image => {},
                .blank => {},
            }
        };
        if (pass_idx >= 0) {
            self.bindImageChannel(unit);
            return;
        }
        self.bindImageChannel(unit);
    }

    fn bindImageChannel(self: *Context, unit: usize) void {
        if (self.channel_tex[unit]) |tex| {
            c.glBindTexture(c.GL_TEXTURE_2D, tex.id);
        } else {
            c.glBindTexture(c.GL_TEXTURE_2D, self.blank_tex);
        }
    }

    /// Render buffers A→D into their ping-pong targets (previous frame's
    /// output is the read side). No-op when single-pass or unready.
    fn renderPasses(self: *Context, img_w: f32, img_h: f32) void {
        if (self.passes_ready != true) return;
        const w: u32 = @intFromFloat(img_w);
        const h: u32 = @intFromFloat(img_h);
        if (!self.ensureBufferFbos(w, h)) return;
        var fu: shader_mod.ShaderProgram.FrameUniforms = .{
            .width = img_w,
            .height = img_h,
            .time = self.time,
            .mouse_x = 0,
            .mouse_y = 0,
        };
        fu.window_count = self.last_window_count;
        for (0..self.last_window_count) |i| {
            fu.windows[i] = self.last_windows[i];
            fu.windows_prev[i] = self.last_prev[i];
            fu.windows_vel[i] = self.last_vel[i];
        }
        const letters = [_]u8{ 'A', 'B', 'C', 'D' };
        for (self.passes, 0..) |maybe, i| {
            const program = maybe orelse continue;
            const back: usize = if (self.buf_front[i]) 0 else 1;
            const front_tex = self.buf_tex[i][back];
            c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.buf_fbo);
            c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, front_tex, 0);
            c.glViewport(0, 0, @intCast(w), @intCast(h));
            c.glUseProgram(program.program);
            const dirs = self.pass_dirs[i];
            for (0..n_channels) |unit| self.bindPassChannel(@intCast(i), unit, dirs);
            _ = letters[i];
            program.draw(fu);
            self.buf_front[i] = !self.buf_front[i];
        }
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    }

    pub fn upload(self: *Context, prog: *const shader_mod.ShaderProgram) void {
        c.glUseProgram(prog.program);
        self.applyDirectivesOnce();
        self.ensurePasses(prog);

        if (self.blank_tex == 0) self.blank_tex = makeBlankTexture();

        // Lazy-load configured channels the first time we upload, while the
        // GL context is current. A missing file is common (the user is
        // still generating it, or a symlink is not there yet), so a
        // failure does not stick: retry every 30 frames until it appears.
        for (0..n_channels) |i| {
            if (self.audio != null) if (self.audio_channel) |ac| if (ac == i) continue;
            if (self.channel_loaded[i]) continue;
            if (self.channel_paths[i].len == 0) {
                self.channel_loaded[i] = true;
                continue;
            }
            if (self.channel_failed[i] and self.frame - self.channel_failed_at[i] < 30) continue;
            const t = texture_mod.Texture.loadFromFile(self.channel_paths[i]) catch |err| {
                log.warn("shadertoy channel {d} failed to load '{s}': {} (retrying)", .{ i, self.channel_paths[i], err });
                self.channel_failed[i] = true;
                self.channel_failed_at[i] = self.frame;
                continue;
            };
            self.channel_loaded[i] = true;
            self.channel_failed[i] = false;
            self.channel_tex[i] = t;
        }

        // Audio texture for its routed channel, Shadertoy/KDE layout (512x2):
        // row 0 (y≈0.25) is the FFT spectrum, row 1 (y≈0.75) the waveform.
        // Capture is 512 samples/channel (see spectral.zig); spectrum
        // bins run to 257, texels past that hold the edge value.
        // Uploaded half-float when the driver accepts it, RGBA8 otherwise.
        if (self.audio) |cap| {
            if (self.audio_tex == 0) {
                c.glGenTextures(1, &self.audio_tex);
                c.glBindTexture(c.GL_TEXTURE_2D, self.audio_tex);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
                c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
                self.audio_half = probeHalfFloatTarget();
            }
            const wave = cap.getWaveform();
            const r = self.audio_rows.rows(&wave, self.dt);
            c.glBindTexture(c.GL_TEXTURE_2D, self.audio_tex);
            uploadAudio(&r, self.audio_half.? );
        }

        // Buffer passes first (they feed the image pass's channels).
        if (self.img_w > 0) self.renderPasses(self.img_w, self.img_h);

        var resolution: [n_channels][3]f32 = undefined;
        for (0..n_channels) |unit| {
            self.bindPassChannel(-1, unit, .{
                .channels = self.channels,
                .textures = .{ null, null, null, null },
                .audio = self.channels[unit] != null and self.channels[unit].? == .audio,
            });
            if (self.audio != null) if (self.audio_channel) |ac| if (ac == unit) {
                resolution[unit] = .{ 512.0, 2.0, 1.0 };
                continue;
            };
            if (self.channel_tex[unit]) |tex| {
                resolution[unit] = .{ @floatFromInt(tex.width), @floatFromInt(tex.height), 1.0 };
            } else {
                resolution[unit] = .{ 1.0, 1.0, 1.0 };
            }
        }

        self.u.use(prog.program);
        self.u.int(.channel0, 0);
        self.u.int(.channel1, 1);
        self.u.int(.channel2, 2);
        self.u.int(.channel3, 3);
        self.u.int(.frame, self.frame);
        self.u.f1(.time_delta, self.dt);
        self.u.f1(.frame_rate, 1.0 / self.dt_ema);
        self.u.f1(.sample_rate, sample_rate);
        const d = wallDate();
        self.u.f4(.date, d[0], d[1], d[2], d[3]);

        const times = [_]f32{ self.time, self.time, self.time, self.time };
        self.u.f3v(.channel_resolution, n_channels, &resolution);
        self.u.f1v(.channel_time, n_channels, &times);
    }

    pub fn deinit(self: *Context) void {
        for (&self.passes) |*maybe| {
            if (maybe.*) |*p| p.deinit();
        }
        self.passes = .{ null, null, null, null };
        self.freeBufferFbos();
        if (self.shader_path) |sp| self.allocator.free(sp);
        self.shader_path = null;
        for (0..n_channels) |i| {
            if (self.channel_tex[i]) |*t| t.deinit();
            self.channel_tex[i] = null;
            if (self.channel_paths[i].len > 0) self.allocator.free(self.channel_paths[i]);
            self.channel_paths[i] = "";
        }
        if (self.audio_tex != 0) {
            c.glDeleteTextures(1, &self.audio_tex);
            self.audio_tex = 0;
        }
        if (self.audio) |cap| audio_mod.shutdown(cap, self.allocator);
        self.audio = null;
        if (self.blank_tex != 0) {
            c.glDeleteTextures(1, &self.blank_tex);
            self.blank_tex = 0;
        }
    }
};

/// Shadertoy's iDate: `(year, month, day, seconds since midnight)`, with the
/// same field ranges as JavaScript's Date: month 0-based, day of month 1-based.
/// Local time, like the browser's clock (and the KDE host). Zeros if the clock
/// is unreadable, which no shader should depend on.
fn wallDate() [4]f32 {
    const secs = iohelp.wallSeconds();
    if (secs <= 0) return .{ 0, 0, 0, 0 };

    var t: c.time_t = @intCast(secs);
    var tm: c.tm = undefined;
    if (c.localtime_r(&t, &tm) == null) return .{ 0, 0, 0, 0 };

    return .{
        @floatFromInt(tm.tm_year + 1900),
        @floatFromInt(tm.tm_mon), // 0-11
        @floatFromInt(tm.tm_mday), // 1-31
        @floatFromInt(tm.tm_hour * 3600 + tm.tm_min * 60 + tm.tm_sec),
    };
}

const audio_tex_w = 512;
const Rows = spectral_mod.ShadertoyAudio.Rows;

/// Whether a 1×1 RGBA16F texture takes storage here (some drivers report
/// the format but keep it incomplete). Probed once per context.
fn probeHalfFloatTarget() bool {
    var tex: c.GLuint = 0;
    c.glGenTextures(1, &tex);
    defer c.glDeleteTextures(1, &tex);
    var fbo: c.GLuint = 0;
    c.glGenFramebuffers(1, &fbo);
    defer c.glDeleteFramebuffers(1, &fbo);
    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA16F, 1, 1, 0, c.GL_RGBA, c.GL_HALF_FLOAT, null);
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
    c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex, 0);
    const ok = c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) == c.GL_FRAMEBUFFER_COMPLETE;
    c.glBindFramebuffer(c.GL_FRAMEBUFFER, 0);
    return ok;
}

fn specAt(r: *const Rows, x: usize) f32 {
    return r.spec[@min(x, spectral_mod.n_bins - 1)];
}

fn waveAt(r: *const Rows, x: usize) f32 {
    return r.wave[@min(x, audio_mod.samples_per_channel - 1)];
}

fn uploadAudio(r: *const Rows, half: bool) void {
    if (half) {
        var px: [audio_tex_w * 2 * 4]u16 = undefined;
        for (0..audio_tex_w) |x| {
            const s = spectral_mod.floatToHalfBits(specAt(r, x));
            const w = spectral_mod.floatToHalfBits(waveAt(r, x));
            const one: u16 = 0x3c00;
            px[(0 * audio_tex_w + x) * 4 + 0] = s;
            px[(0 * audio_tex_w + x) * 4 + 1] = s;
            px[(0 * audio_tex_w + x) * 4 + 2] = s;
            px[(0 * audio_tex_w + x) * 4 + 3] = one;
            px[(1 * audio_tex_w + x) * 4 + 0] = w;
            px[(1 * audio_tex_w + x) * 4 + 1] = w;
            px[(1 * audio_tex_w + x) * 4 + 2] = w;
            px[(1 * audio_tex_w + x) * 4 + 3] = one;
        }
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA16F, audio_tex_w, 2, 0, c.GL_RGBA, c.GL_HALF_FLOAT, &px);
    } else {
        var px: [audio_tex_w * 2 * 4]u8 = undefined;
        for (0..audio_tex_w) |x| {
            const toByte = struct {
                fn f(v: f32) u8 {
                    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
                }
            }.f;
            const s = toByte(specAt(r, x));
            const w = toByte(waveAt(r, x));
            px[(0 * audio_tex_w + x) * 4 + 0] = s;
            px[(0 * audio_tex_w + x) * 4 + 1] = s;
            px[(0 * audio_tex_w + x) * 4 + 2] = s;
            px[(0 * audio_tex_w + x) * 4 + 3] = 255;
            px[(1 * audio_tex_w + x) * 4 + 0] = w;
            px[(1 * audio_tex_w + x) * 4 + 1] = w;
            px[(1 * audio_tex_w + x) * 4 + 2] = w;
            px[(1 * audio_tex_w + x) * 4 + 3] = 255;
        }
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, audio_tex_w, 2, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &px);
    }
}

/// Resolve a directive texture path against the shader file: absolute
/// paths pass through; `Resources/…` and `Shaders/…` are relative to the
/// KDE package's `contents/ui` (two levels above the shader's dir in
/// `…/contents/ui/Shaders/…`); anything else joins the shader's dir.
/// Returns null when there is no usable base (caller uses the raw path).
fn resolveDirectivePath(shader_path: []const u8, tex_path: []const u8) ?[]const u8 {
    if (tex_path.len == 0 or tex_path[0] == '/') return tex_path;
    const dir_end = std.mem.lastIndexOfScalar(u8, shader_path, '/') orelse return null;
    const dir = shader_path[0..dir_end];
    const is_package_rel = std.mem.startsWith(u8, tex_path, "Resources/") or
        std.mem.startsWith(u8, tex_path, "Shaders/");
    if (is_package_rel) {
        // `<pkg>/contents/ui/Shaders/X.frag` → base `<pkg>/contents/ui`.
        if (std.mem.endsWith(u8, dir, "/Shaders")) {
            const base_end = dir.len - "/Shaders".len;
            return std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dir[0..base_end], tex_path }) catch null;
        }
        if (std.mem.endsWith(u8, dir, "/ui")) return std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dir, tex_path }) catch null;
    }
    return std.fmt.allocPrint(std.heap.page_allocator, "{s}/{s}", .{ dir, tex_path }) catch null;
}

test "resolveDirectivePath anchors package-relative textures at contents/ui" {
    const a = std.testing.allocator;
    const p = "/pkg/package/contents/ui/Shaders/Foo.frag";
    const r1 = resolveDirectivePath(p, "Resources/Noise.png").?;
    defer a.free(r1);
    try std.testing.expectEqualStrings("/pkg/package/contents/ui/Resources/Noise.png", r1);
    const r2 = resolveDirectivePath(p, "Shaders/Bar.png").?;
    defer a.free(r2);
    try std.testing.expectEqualStrings("/pkg/package/contents/ui/Shaders/Bar.png", r2);
    const r3 = resolveDirectivePath("/home/u/shaders/x.frag", "noise.png").?;
    defer a.free(r3);
    try std.testing.expectEqualStrings("/home/u/shaders/noise.png", r3);
}

fn makeBlankTexture() c.GLuint {
    var tex: c.GLuint = 0;
    c.glGenTextures(1, &tex);
    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    const black = [_]u8{ 0, 0, 0, 0 };
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA, 1, 1, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &black);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_NEAREST);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    return tex;
}
