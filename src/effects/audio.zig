const std = @import("std");
const iohelp = @import("../core/io_helper.zig");
const config_mod = @import("../core/config.zig");

const c = @import("c");

const log = std.log.scoped(.audio);

pub const samples_per_channel = 512;
/// Legacy view size: effects written against the old 2×128 layout read the
/// first half of each channel (downsampled in `legacyWaveform`).
pub const legacy_samples_per_channel = 128;
pub const waveform_len = samples_per_channel * 2;

pub const sample_rate_hz: f32 = 44100.0;
const sample_rate = 44100;
const channels = 2;
const frames_per_read = sample_rate / 60;
const read_floats = frames_per_read * channels;

/// Heap-allocate an AudioCapture, resolve the monitor source from the
/// effect's `sink` config param, and start the capture thread. Pair with
/// `shutdown` in deinit (and errdefer during multi-step init).
pub fn spawn(allocator: std.mem.Allocator, params: config_mod.EffectParams) !*AudioCapture {
    const cap = try allocator.create(AudioCapture);
    cap.* = AudioCapture.init(params.getString("sink", null));
    cap.start();
    return cap;
}

/// Stop-join the capture thread, then free the AudioCapture.
pub fn shutdown(cap: *AudioCapture, allocator: std.mem.Allocator) void {
    cap.stop();
    allocator.destroy(cap);
}

/// Capture for an effect that honours `music` (default true): null when
/// the user turned it off, so no capture thread runs at all.
pub fn spawnIfMusic(allocator: std.mem.Allocator, params: config_mod.EffectParams) !?*AudioCapture {
    if (!params.getBool("music", true)) return null;
    return try spawn(allocator, params);
}

/// This frame's waveform, or silence without capture: every effect's
/// analysis decays to its no-music look on a zero signal.
pub fn waveformOr0(cap: ?*AudioCapture) [waveform_len]f32 {
    return if (cap) |a| a.getWaveform() else @splat(0);
}

/// View of the current waveform at the old 2×128 layout (first 128 samples
/// of each channel, box-averaged in groups of 4). Effects written against
/// it (milkdrop presets, bands, visualizer…) keep their exact behaviour;
/// the spectral front-end and the Shadertoy host use the full resolution.
pub fn legacyWaveform(cap: ?*AudioCapture) [256]f32 {
    var out: [256]f32 = @splat(0);
    const full = waveformOr0(cap);
    const dec = samples_per_channel / legacy_samples_per_channel;
    for (0..legacy_samples_per_channel) |i| {
        var l: f32 = 0;
        var r: f32 = 0;
        for (0..dec) |j| {
            l += full[i * dec + j];
            r += full[samples_per_channel + i * dec + j];
        }
        const inv = 1.0 / @as(f32, @floatFromInt(dec));
        out[i] = l * inv;
        out[128 + i] = r * inv;
    }
    return out;
}

pub const AudioCapture = struct {
    thread: ?std.Thread = null,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Triple buffer: the three slots are always partitioned between the
    // writer (being filled), `ready` (latest complete frame), and the
    // reader (being copied). Publishing and taking are both single atomic
    // exchanges on `ready`, so neither side can ever touch a slot the
    // other holds. The high bit on `ready` marks unread data; the reader
    // leaves it clear so it keeps re-reading its own slot until the next
    // publish.
    waveform: [3][waveform_len]f32 = @splat(@splat(0)),
    ready: std.atomic.Value(u8) = std.atomic.Value(u8).init(1),
    write_slot: u8 = 0, // owned by the capture thread
    read_slot: u8 = 2, // owned by the render thread
    /// Serializes the short copy/publish critical sections. The atomics
    /// alone do not prevent the writer from reclaiming the slot the reader
    /// is copying: `ready` equals that slot after a take, so the writer's
    /// swap can hand it back as the next write slot. A tiny spin state
    /// (free/writing/reading) makes the slots genuinely exclusive; the cost
    /// is one uncontended store per frame.
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    source: [256]u8 = undefined,
    source_len: u16 = 0,

    const fresh_bit: u8 = 0x80;

    pub fn init(sink_name: ?[]const u8) AudioCapture {
        var self = AudioCapture{};
        if (sink_name) |name| {
            const monitor = std.fmt.bufPrint(&self.source, "{s}.monitor", .{name}) catch "";
            self.source_len = @intCast(monitor.len);
        } else {
            self.source_len = iohelp.autoDetectPulseMonitor(&self.source);
        }
        // Keep one byte free so getSourceZ can always NUL-terminate.
        if (self.source_len > self.source.len - 1) self.source_len = self.source.len - 1;
        if (sink_name == null and self.source_len > 0) {
            log.info("auto-detected monitor: {s}", .{self.source[0..self.source_len]});
        }
        return self;
    }

    pub fn start(self: *AudioCapture) void {
        self.running.store(true, .release);
        self.thread = std.Thread.spawn(.{}, captureLoop, .{self}) catch |err| {
            log.err("audio thread failed: {}", .{err});
            return;
        };
    }

    pub fn stop(self: *AudioCapture) void {
        self.running.store(false, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    pub fn getWaveform(self: *AudioCapture) [waveform_len]f32 {
        self.lockReader();
        defer self.unlock();
        // Take the ready slot only when it holds unread data; hand back the
        // slot we were reading. Otherwise keep re-reading our own slot, which
        // the writer can never claim.
        if (self.ready.load(.acquire) & fresh_bit != 0) {
            const taken = self.ready.swap(self.read_slot, .acq_rel);
            self.read_slot = taken & ~fresh_bit;
        }
        return self.waveform[self.read_slot];
    }

    fn lockWriter(self: *AudioCapture) void {
        while (self.state.load(.acquire) != 0) std.Thread.yield() catch {};
        self.state.store(1, .release);
    }

    fn lockReader(self: *AudioCapture) void {
        while (self.state.load(.acquire) != 0) std.Thread.yield() catch {};
        self.state.store(2, .release);
    }

    fn unlock(self: *AudioCapture) void {
        self.state.store(0, .release);
    }

    fn getSourceZ(self: *AudioCapture) ?[*:0]const u8 {
        if (self.source_len == 0) return null;
        self.source[self.source_len] = 0;
        return @ptrCast(self.source[0..self.source_len :0]);
    }

    fn captureLoop(self: *AudioCapture) void {
        const ss = c.pa_sample_spec{
            .format = c.PA_SAMPLE_FLOAT32LE,
            .rate = sample_rate,
            .channels = channels,
        };
        const ba = c.pa_buffer_attr{
            .maxlength = @intCast(read_floats * @sizeOf(f32) * 2),
            .tlength = std.math.maxInt(u32),
            .prebuf = std.math.maxInt(u32),
            .minreq = std.math.maxInt(u32),
            .fragsize = @intCast(read_floats * @sizeOf(f32)),
        };

        const source_z = self.getSourceZ();
        const step = frames_per_read / samples_per_channel;
        var raw: [read_floats]f32 = undefined;

        outer: while (self.running.load(.acquire)) {
            var err: c_int = 0;
            const pa = c.pa_simple_new(
                null, "hyprglaze", c.PA_STREAM_RECORD,
                source_z, "visualizer", &ss, null, &ba, &err,
            ) orelse {
                log.warn("PulseAudio connect failed: {s} — retry in 2s", .{c.pa_strerror(err)});
                iohelp.sleepNs(2 * std.time.ns_per_s);
                continue :outer;
            };

            log.info("audio capture started: {s}", .{
                if (source_z) |sz| std.mem.sliceTo(sz, 0) else "default",
            });

            while (self.running.load(.acquire)) {
                if (c.pa_simple_read(pa, @ptrCast(&raw), read_floats * @sizeOf(f32), &err) < 0) {
                    log.warn("PulseAudio read failed: {s} — reconnecting", .{c.pa_strerror(err)});
                    c.pa_simple_free(pa);
                    continue :outer;
                }

                // Downsample to 128 samples per channel, averaging each step
                const wi = self.write_slot;
                // Hold the state across the fill and publish so the render
                // thread cannot be copying this slot while it is overwritten.
                self.lockWriter();
                defer self.unlock();
                for (0..samples_per_channel) |i| {
                    var left: f32 = 0;
                    var right: f32 = 0;
                    for (0..step) |j| {
                        const src = (i * step + j) * channels;
                        left += raw[src];
                        right += raw[src + 1];
                    }
                    const inv = 1.0 / @as(f32, @floatFromInt(step));
                    self.waveform[wi][i] = left * inv;
                    self.waveform[wi][samples_per_channel + i] = right * inv;
                }

                // Publish: exchange the filled slot into ready and reclaim
                // whatever was there (an old frame the reader never claimed,
                // or the slot the reader just handed back).
                const old = self.ready.swap(wi | fresh_bit, .acq_rel);
                self.write_slot = old & ~fresh_bit;
            }

            c.pa_simple_free(pa);
        }
    }
};

