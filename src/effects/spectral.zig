//! Shared spectral front-end for audio-reactive effects.
//!
//! AudioCapture ships TIME-DOMAIN samples (512/channel, box-averaged from
//! a 1/60s window; legacy effects read a 2×128 view via
//! `audio.legacyWaveform`). The older 6-band split (bands.zig) slices that
//! window by TIME, so its "bands" are correlated loudness envelopes, not
//! frequencies. This module does the real thing: Hann window + 512-point
//! FFT + log-spaced bands with per-band auto-gain. Grown in whorl,
//! extracted for reuse.

const std = @import("std");
const audio_mod = @import("audio.zig");
const config_mod = @import("../core/config.zig");

pub const fft_n = 512;
pub const n_bins = fft_n / 2 + 1;

pub const hann: [fft_n]f32 = blk: {
    @setEvalBranchQuota(10000);
    var w: [fft_n]f32 = undefined;
    for (0..fft_n) |i| {
        const x = @as(f32, i) / @as(f32, fft_n - 1);
        w[i] = 0.5 - 0.5 * @cos(2.0 * std.math.pi * x);
    }
    break :blk w;
};

/// Log-spaced band edges in FFT bins (~60Hz each): sub, bass, low-mid,
/// mid, high-mid, treble. The capture's box-averaging shaves real treble;
/// the per-band AGC in `Bands` compensates for the level differences.
pub const band_edges = [7]usize{ 1, 3, 6, 12, 24, 48, 128 };

/// In-place radix-2 FFT.
pub fn fftInPlace(re: *[fft_n]f32, im: *[fft_n]f32) void {
    var j: usize = 0;
    for (1..fft_n) |i| {
        var bit: usize = fft_n >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j |= bit;
        if (i < j) {
            std.mem.swap(f32, &re[i], &re[j]);
            std.mem.swap(f32, &im[i], &im[j]);
        }
    }
    var len: usize = 2;
    while (len <= fft_n) : (len <<= 1) {
        const ang = -2.0 * std.math.pi / @as(f32, @floatFromInt(len));
        const wr = @cos(ang);
        const wi = @sin(ang);
        var i: usize = 0;
        while (i < fft_n) : (i += len) {
            var cr: f32 = 1.0;
            var ci: f32 = 0.0;
            for (0..len / 2) |k| {
                const ur = re[i + k];
                const ui = im[i + k];
                const vr = re[i + k + len / 2] * cr - im[i + k + len / 2] * ci;
                const vi = re[i + k + len / 2] * ci + im[i + k + len / 2] * cr;
                re[i + k] = ur + vr;
                im[i + k] = ui + vi;
                re[i + k + len / 2] = ur - vr;
                im[i + k + len / 2] = ui - vi;
                const nr = cr * wr - ci * wi;
                ci = cr * wi + ci * wr;
                cr = nr;
            }
        }
    }
}

/// Mono-mix, Hann-window, FFT, magnitude spectrum — one capture frame in,
/// 257 bin magnitudes out (bin width ~86Hz).
pub fn magnitudes(wave: *const [audio_mod.waveform_len]f32) [n_bins]f32 {
    return magnitudesImpl(wave).mags;
}

/// Capture frame rate in Hz: one published waveform per `AudioCapture`
/// read (see audio.zig's `frames_per_read`, a sixtyeth of a second).
const capture_fps: f32 = 60.0;

fn magnitudesImpl(wave: *const [audio_mod.waveform_len]f32) struct { mags: [n_bins]f32, bin_width_hz: f32 } {
    var re: [fft_n]f32 = undefined;
    var im: [fft_n]f32 = @splat(0);
    for (0..fft_n) |i| re[i] = (wave[i] + wave[fft_n + i]) * 0.5 * hann[i];
    fftInPlace(&re, &im);
    var mags: [n_bins]f32 = undefined;
    for (0..n_bins) |k| mags[k] = @sqrt(re[k] * re[k] + im[k] * im[k]);
    // The 512 samples span the capture's averaged 1/60s window (~86Hz/bin
    // at 44.1kHz), but they are box-averaged (each output sample averages
    // ~1.4 raw frames), so the effective rate is ~30kHz and the top of the
    // spectrum is attenuated. Band AGC compensates per band.
    return .{ .mags = mags, .bin_width_hz = audio_mod.sample_rate_hz / @as(f32, fft_n) };
}

/// IEEE 754 binary16, for `GL_RGBA16F` texture uploads. Zig 0.17 has no
/// `@floatToHalf`; this is round-to-nearest-even with flush of subnormals
/// below the smallest normal, saturating infinities and NaNs to max.
pub fn floatToHalfBits(v: f32) u16 {
    if (std.math.isNan(v)) return 0x7e00;
    if (std.math.isInf(v)) return if (v > 0) 0x7c00 else 0xfc00;
    const sign: u16 = if (std.math.signbit(v)) 0x8000 else 0;
    const mag = @abs(v);
    if (mag == 0) return sign;
    if (mag < 6.104e-5) return sign; // below smallest normal: flush to zero
    if (mag >= 65520.0) return sign | 0x7c00;

    var bits: u32 = @bitCast(mag);
    const exp32: i32 = @intCast((bits >> 23) & 0xff);
    var exp: i32 = exp32 - 127 + 15;
    bits &= 0x7fffff;
    // Round to nearest even on the discarded 13 bits.
    const rem = bits & 0x1fff;
    var mant: u32 = bits >> 13;
    if (rem > 0x1000 or (rem == 0x1000 and (mant & 1) == 1)) {
        mant += 1;
        if (mant == 0x400) {
            mant = 0;
            exp += 1;
        }
    }
    if (exp >= 31) return sign | 0x7c00;
    return sign | (@as(u16, @intCast(exp)) << 10) | @as(u16, @intCast(mant));
}

/// Shadertoy audio texture rows, as shaders (and the KDE host) read them:
/// row 0 at `y≈0.25` is the magnitude spectrum, `x` = bin index, values
/// WebAudio-style in [0,1]; row 1 at `y≈0.75` is the waveform mapped from
/// [-1,1] to [0,1] (raw PCM can exceed ±1 on loud passages and is clamped
/// first — the conversion must never panic in safe builds). State lives
/// here so the smoothing is frame-rate dependent like WebAudio's.
pub const ShadertoyAudio = struct {
    /// Temporal smoothing for the spectrum row (WebAudio analogue): the
    /// factor kept from the previous frame each update.
    smoothing: f32 = 0.8,
    /// Frame-rate the smoothing constant was tuned for.
    fps: f32 = capture_fps,
    spec: [n_bins]f32 = @splat(0),

    const Step = f32;

    /// WebAudio `getByteFrequencyData` normalization: amplitude → dB →
    /// [0,1] over [-100, -30] dB, clamped. A full-scale bin reads 1.0.
    pub fn normalize(amp: f32) f32 {
        const db = 20.0 * @log10(@max(amp, 1e-6));
        return std.math.clamp((db + 100.0) / 70.0, 0.0, 1.0);
    }

    /// One capture frame in, the two texture rows out. `dt` keeps the
    /// smoothing matched to ~60 Hz regardless of display refresh.
    pub const Rows = struct { spec: [n_bins]f32, wave: [audio_mod.samples_per_channel]f32 };

    pub fn rows(self: *ShadertoyAudio, wave: *const [audio_mod.waveform_len]f32, dt: f32) Rows {
        const impl = magnitudesImpl(wave);
        // Hann coherent gain 0.5, single-sided ×2: a full-scale sine
        // reads amplitude ~1.0 with 4/n, exactly like KDE's host.
        const amp_norm: f32 = 4.0 / @as(f32, fft_n);
        var spec: [n_bins]f32 = undefined;
        const dt_s = @max(dt, 1e-4);
        const keep = std.math.pow(f32, self.smoothing, dt_s * self.fps);
        for (0..n_bins) |k| {
            const target = normalize(impl.mags[k] * amp_norm);
            self.spec[k] = keep * self.spec[k] + (1.0 - keep) * target;
            spec[k] = self.spec[k];
        }
        var wav: [audio_mod.samples_per_channel]f32 = undefined;
        for (0..audio_mod.samples_per_channel) |i| {
            const s = std.math.clamp(wave[i], -1.0, 1.0);
            wav[i] = (s + 1.0) * 0.5;
        }
        return .{ .spec = spec, .wave = wav };
    }
};

/// Kick onset detector (whorl's design, generalized): log-compressed
/// positive spectral flux over the kick bins (60-180Hz full weight,
/// 180-300Hz half), fired on a rising edge that clears both an adaptive
/// mean + 2*sigma threshold over the trailing ~1.6s and a 1.5x-mean
/// relative floor (immune to sigma collapse in steady loud passages).
/// `beat` snaps to 1 on a hit and decays ~200ms — zero in silence.
/// `k_sigma` is the sigma multiple a kick must clear (whorl exposes it).
pub const Onset = struct {
    k_sigma: f32 = 2.0,
    spec_prev: [n_bins]f32 = @splat(0),
    hist: [96]f32 = @splat(0),
    pos: usize = 0,
    flux_last: f32 = 0,
    cooldown: f32 = 0,
    beat: f32 = 0,

    /// Returns true on the frame a kick fires.
    pub fn update(self: *Onset, mags: *const [n_bins]f32, dt: f32, sub_level: f32) bool {
        var flux: f32 = 0;
        // Kick bins at ~86Hz/bin: 60-180Hz full weight (bins 1-2), 180-300Hz half (bin 3).
        for (1..4) |k| {
            const d = std.math.log1p(mags[k]) - std.math.log1p(self.spec_prev[k]);
            if (d > 0) flux += d * (if (k < 3) @as(f32, 1.0) else 0.5);
        }
        for (0..n_bins) |k| self.spec_prev[k] = mags[k];

        var mean: f32 = 0;
        for (self.hist) |v| mean += v;
        mean /= @as(f32, self.hist.len);
        var variance: f32 = 0;
        for (self.hist) |v| variance += (v - mean) * (v - mean);
        const sigma = @sqrt(variance / @as(f32, self.hist.len));
        self.hist[self.pos] = flux;
        self.pos = (self.pos + 1) % self.hist.len;

        self.cooldown -= dt;
        const rising = flux > self.flux_last;
        self.flux_last = flux;
        var hit = false;
        if (self.cooldown <= 0 and rising and
            flux > mean + self.k_sigma * sigma and
            flux > mean * 1.5 and
            flux > 0.015 and sub_level > 0.25)
        {
            self.cooldown = 0.18;
            self.beat = 1.0;
            hit = true;
        }
        self.beat *= @exp(-5.0 * dt);
        if (self.beat < 0.01) self.beat = 0;
        return hit;
    }
};

/// Six auto-gained bands plus common aggregates. Silence-safe: with no
/// signal every value decays to zero, so effects gating their music
/// response on these fall back to their exact no-music look.
pub const Bands = struct {
    bands: [6]f32 = @splat(0),
    smooth: [6]f32 = @splat(0),
    peak: [6]f32 = @splat(0),
    energy_ema: f32 = 0,

    pub fn update(self: *Bands, mags: *const [n_bins]f32, dt: f32) void {
        for (0..6) |b| {
            var p: f32 = 0;
            for (band_edges[b]..band_edges[b + 1]) |k| p += mags[k];
            p /= @as(f32, @floatFromInt(band_edges[b + 1] - band_edges[b]));
            self.peak[b] = @max(self.peak[b] * @exp(-dt / 4.0), p);
            const raw = if (self.peak[b] > 0.003) p / self.peak[b] else 0.0;
            const attack = @min(1.0, 25.0 * dt);
            const decay = @min(1.0, 5.0 * dt);
            self.bands[b] += (raw - self.bands[b]) * (if (raw > self.bands[b]) attack else decay);
            self.smooth[b] += (self.bands[b] - self.smooth[b]) * @min(1.0, 8.0 * dt);
            // Each of these only ever gets nearer nothing, never there.
            // Left to it they become numbers too small to matter and
            // many times slower to reckon with, and so does everything an
            // effect works out from them: once inaudible, they are
            // nothing.
            if (raw == 0 and self.bands[b] < silent) self.bands[b] = 0;
            if (self.bands[b] == 0 and self.smooth[b] < silent) self.smooth[b] = 0;
            if (self.peak[b] < silent * silent) self.peak[b] = 0;
        }
        const energy = (self.bands[0] + self.bands[1] + self.bands[2] +
            self.bands[3] + self.bands[4] + self.bands[5]) / 6.0;
        self.energy_ema += (energy - self.energy_ema) * @min(1.0, 2.0 * dt);
        if (energy == 0 and self.energy_ema < silent) self.energy_ema = 0;
    }

    /// Below this a level is taken for silence.
    const silent = 1e-5;
};

/// The front-end most audio effects share: optional capture (the effect's
/// `music` setting, default on), the six bands and the kick detector.
/// Without capture nothing updates and every value stays zero, which each
/// effect treats as its no-music look.
pub const Analyzer = struct {
    audio: ?*audio_mod.AudioCapture = null,
    bands: Bands = .{},
    onset: Onset = .{},

    pub fn init(allocator: std.mem.Allocator, params: config_mod.EffectParams) !Analyzer {
        return .{ .audio = try audio_mod.spawnIfMusic(allocator, params) };
    }

    /// Analyse this frame's capture. Returns true on the frame a kick fires.
    pub fn update(self: *Analyzer, dt: f32) bool {
        const audio = self.audio orelse return false;
        const wave = audio.getWaveform();
        const mags = magnitudes(&wave);
        self.bands.update(&mags, dt);
        return self.onset.update(&mags, dt, self.bands.bands[0]);
    }

    pub fn deinit(self: *Analyzer, allocator: std.mem.Allocator) void {
        if (self.audio) |audio| audio_mod.shutdown(audio, allocator);
        self.audio = null;
    }

    /// Smoothed low end (sub + bass bands).
    pub fn bass(self: *const Analyzer) f32 {
        return (self.bands.smooth[0] + self.bands.smooth[1]) * 0.5;
    }

    /// Smoothed top end (high-mid + treble bands).
    pub fn treble(self: *const Analyzer) f32 {
        return (self.bands.smooth[4] + self.bands.smooth[5]) * 0.5;
    }

    pub fn beat(self: *const Analyzer) f32 {
        return self.onset.beat;
    }
};

test "in silence every level comes to exactly nothing, and stays a number worth reckoning with on the way" {
    var bands = Bands{};
    var mags: [n_bins]f32 = @splat(0);
    // Loud, then nothing for two minutes.
    for (&mags) |*m| m.* = 0.4;
    for (0..240) |_| bands.update(&mags, 1.0 / 120.0);
    for (bands.bands) |b| try std.testing.expect(b > 0.5);
    mags = @splat(0);
    const smallest = std.math.floatMin(f32);
    for (0..120 * 120) |_| {
        bands.update(&mags, 1.0 / 120.0);
        for (bands.bands, bands.smooth, bands.peak) |b, s, p| {
            try std.testing.expect(b == 0 or b >= smallest);
            try std.testing.expect(s == 0 or s >= smallest);
            try std.testing.expect(p == 0 or p >= smallest);
        }
        try std.testing.expect(bands.energy_ema == 0 or bands.energy_ema >= smallest);
    }
    for (bands.bands, bands.smooth) |b, s| {
        try std.testing.expectEqual(@as(f32, 0), b);
        try std.testing.expectEqual(@as(f32, 0), s);
    }
    try std.testing.expectEqual(@as(f32, 0), bands.energy_ema);
}

test "floatToHalfBits round-trips the texture range and saturates" {
    const halfToFloat = struct {
        fn f(h: u16) f32 {
            var out: u32 = @as(u32, h & 0x8000) << 16;
            const e = (h >> 10) & 0x1f;
            if (e == 0) return 0;
            if (e == 31) return @bitCast(out | 0x7f800000);
            out |= @as(u32, @intCast(@as(i32, e) - 15 + 127)) << 23;
            out |= @as(u32, h & 0x3ff) << 13;
            return @bitCast(out);
        }
    }.f;
    for ([_]f32{ 0.0, 0.5, 1.0, 0.25, 0.1, -1.0, 65504.0 }) |v| {
        try std.testing.expectApproxEqAbs(v, halfToFloat(floatToHalfBits(v)), @abs(v) * 0.001 + 1e-4);
    }
    try std.testing.expectEqual(@as(u16, 0x3c00), floatToHalfBits(1.0));
    try std.testing.expectEqual(@as(u16, 0x7c00), floatToHalfBits(1e9));
    try std.testing.expectEqual(@as(u16, 0x7c00), floatToHalfBits(std.math.inf(f32)));
    try std.testing.expectEqual(@as(u16, 0x0000), floatToHalfBits(1e-8));
    try std.testing.expect((floatToHalfBits(std.math.nan(f32)) & 0x7fff) != 0);
}

test "shadertoy normalization follows WebAudio byte-frequency mapping" {
    // -100dB floors to 0, -30dB saturates to 1, -65dB sits in the middle.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ShadertoyAudio.normalize(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), ShadertoyAudio.normalize(1.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), ShadertoyAudio.normalize(std.math.pow(f32, 10.0, -65.0 / 20.0)), 0.01);
    // Beyond full scale clamps instead of wrapping.
    try std.testing.expectEqual(@as(f32, 1.0), ShadertoyAudio.normalize(100.0));
}

test "shadertoy rows: silence is flat, loud sines light their bin, overrange clamps" {
    var st = ShadertoyAudio{};
    const silence: [audio_mod.waveform_len]f32 = @splat(0);
    const r0 = st.rows(&silence, 1.0 / 60.0);
    for (r0.spec) |v| try std.testing.expect(v < 0.02);
    for (r0.wave) |v| try std.testing.expectApproxEqAbs(@as(f32, 0.5), v, 1e-6);

    // A sine near bin 32 of the 512-point FFT (~2.75kHz at the nominal
    // rate) must peak there and stay finite when overdriven past ±1.
    var wave: [audio_mod.waveform_len]f32 = undefined;
    for (0..audio_mod.samples_per_channel) |i| {
        const mono = @sin(2.0 * std.math.pi * 32.0 * @as(f32, @floatFromInt(i)) / 512.0) * 4.0;
        wave[i] = mono;
        wave[audio_mod.samples_per_channel + i] = mono;
    }
    var peak_bin: usize = 0;
    var peak_val: f32 = 0;
    for (0..40) |_| {
        const r = st.rows(&wave, 1.0 / 60.0);
        for (r.wave) |v| try std.testing.expect(v >= 0 and v <= 1);
        for (r.spec, 0..) |v, k| {
            try std.testing.expect(std.math.isFinite(v));
            if (v > peak_val) {
                peak_val = v;
                peak_bin = k;
            }
        }
    }
    try std.testing.expect(peak_val > 0.8);
    try std.testing.expect(peak_bin >= 28 and peak_bin <= 36);
}
