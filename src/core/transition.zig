const std = @import("std");
const hypr = @import("hypr.zig");

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn hasArea(self: Rect) bool {
        return self.w > 0 and self.h > 0;
    }
};

/// Debounce window for committing a focus change (seconds). Filters the
/// brief focus flicks Hyprland reports when the cursor passes over other
/// windows during a drag, so the wallpaper's focus state stays on the
/// window the user is actually interacting with.
const focus_debounce_secs: f64 = 0.12;

pub const TransitionState = struct {
    // Smoothed outputs
    current_win: Rect = .{},
    current_cursor: [2]f32 = .{ 0, 0 },

    // Previously focused window's address — effects look it up against the
    // visible-windows array to drive a fade-out on the prior focus.
    prev_focused_address: u64 = 0,

    // Focus tracking (by window address, not geometry)
    focused_address: u64 = 0,

    // Pending focus change — only commits after it's stable for focus_debounce_secs.
    pending_address: u64 = 0,
    pending_start: f64 = 0,

    // Focus transition timing
    transition_start: f64 = 0,
    transition_duration: f64 = 0.3,
    transition_progress: f32 = 1.0, // 0 = just changed, 1 = settled

    // Per-visible-window history for the Shadertoy host's KDE uniforms:
    // previous frame's rect and smoothed velocity (px/s, Y up), keyed by
    // window address so a window keeps its slot while it moves.
    prev_rects: [hypr.max_visible_windows]Rect = @splat(.{}),
    prev_addrs: [hypr.max_visible_windows]u64 = @splat(0),
    velocities: [hypr.max_visible_windows][2]f32 = @splat(.{ 0, 0 }),

    // Smoothing factors (0 = instant, 1 = frozen)
    cursor_smoothing: f32 = 0.0,
    geometry_smoothing: f32 = 0.0,

    // Timing for frame-rate independent smoothing
    last_time: f64 = 0,

    pub fn init() TransitionState {
        return .{};
    }

    /// Roll the per-window history one frame: current rects become prev,
    /// velocities update as smoothed Δrect/dt (px/s). `rects` are the
    /// smoothed rects this frame (GL coords, Y up); `dt` seconds.
    pub fn rollWindowHistory(self: *TransitionState, rects: []const Rect, addrs: []const u64, dt: f32) void {
        const n = @min(rects.len, addrs.len);
        var used: [hypr.max_visible_windows]bool = @splat(false);
        for (0..n) |i| {
            const addr = addrs[i];
            if (addr == 0) continue;
            var slot: ?usize = null;
            for (0..hypr.max_visible_windows) |s| {
                if (self.prev_addrs[s] == addr) {
                    slot = s;
                    break;
                }
            }
            if (slot == null) {
                for (0..hypr.max_visible_windows) |s| {
                    if (!used[s] and self.prev_addrs[s] == 0) {
                        slot = s;
                        break;
                    }
                }
            }
            const s = slot orelse continue;
            used[s] = true;
            const prev = self.prev_rects[s];
            const cur = rects[i];
            if (dt > 0 and prev.hasArea()) {
                const vx = (cur.x - prev.x) / dt;
                const vy = (cur.y - prev.y) / dt;
                const k: f32 = 0.35;
                self.velocities[s][0] += (vx - self.velocities[s][0]) * k;
                self.velocities[s][1] += (vy - self.velocities[s][1]) * k;
            } else {
                self.velocities[s] = .{ 0, 0 };
            }
            self.prev_rects[s] = cur;
            self.prev_addrs[s] = addr;
        }
        // Windows that vanished this frame: clear their slot.
        for (0..hypr.max_visible_windows) |s| {
            if (!used[s]) {
                self.prev_addrs[s] = 0;
                self.velocities[s] = .{ 0, 0 };
            }
        }
    }

    /// Previous rect + velocity for the window at `index` in the current
    /// frame's list, or zeros. Index-aligned with the caller's list.
    pub fn prevAndVelocity(self: *const TransitionState, addr: u64) struct { prev: Rect, vel: [2]f32 } {
        for (0..hypr.max_visible_windows) |s| {
            if (self.prev_addrs[s] == addr and addr != 0) {
                return .{ .prev = self.prev_rects[s], .vel = self.velocities[s] };
            }
        }
        return .{ .prev = .{}, .vel = .{ 0, 0 } };
    }

    pub fn update(self: *TransitionState, time: f64, raw_win: Rect, raw_cursor: [2]f32, win_address: u64) void {
        // Frame-rate independent dt
        const dt: f32 = if (self.last_time > 0)
            @floatCast(@min(time - self.last_time, 0.1))
        else
            1.0 / 30.0;
        self.last_time = time;

        // --- Focus change detection, debounced ---
        if (win_address != 0 and win_address != self.focused_address) {
            if (win_address != self.pending_address) {
                // New candidate — start the debounce timer.
                self.pending_address = win_address;
                self.pending_start = time;
            } else if (time - self.pending_start >= focus_debounce_secs) {
                // Candidate has been stable long enough — commit.
                if (self.focused_address != 0 and self.current_win.hasArea()) {
                    self.prev_focused_address = self.focused_address;
                }
                self.focused_address = win_address;
                self.transition_start = time;
                self.transition_progress = 0;
                if (raw_win.hasArea()) self.current_win = raw_win;
                self.pending_address = 0;
            }
        } else if (win_address == self.focused_address) {
            // Reverted back to the currently-focused window — cancel pending.
            self.pending_address = 0;
        }

        // Advance transition timer
        if (self.transition_progress < 1.0) {
            const elapsed = time - self.transition_start;
            const t: f32 = @floatCast(@min(elapsed / self.transition_duration, 1.0));
            self.transition_progress = t;
        }

        // --- Frame-rate independent exponential smoothing ---
        // Only smooth geometry when raw_win actually represents the focused
        // window. Skipping during a pending (non-committed) focus flicker
        // keeps current_win on the window the user is actively engaged with.
        if (raw_win.hasArea() and win_address == self.focused_address) {
            const ag = smoothAlpha(self.geometry_smoothing, dt);
            self.current_win.x += (raw_win.x - self.current_win.x) * ag;
            self.current_win.y += (raw_win.y - self.current_win.y) * ag;
            self.current_win.w += (raw_win.w - self.current_win.w) * ag;
            self.current_win.h += (raw_win.h - self.current_win.h) * ag;
        }

        const ac = smoothAlpha(self.cursor_smoothing, dt);
        self.current_cursor[0] += (raw_cursor[0] - self.current_cursor[0]) * ac;
        self.current_cursor[1] += (raw_cursor[1] - self.current_cursor[1]) * ac;
    }

    pub fn seed(self: *TransitionState, win: Rect, cursor: [2]f32, address: u64) void {
        self.current_win = win;
        self.current_cursor = cursor;
        self.focused_address = address;
    }
};

/// Launch fade: 0 = pure background, 1 = the effect at full strength.
/// Smoothstepped so it neither pops at the start nor lands with a step.
/// A non-positive duration disables it (always 1).
pub fn fadeIn(elapsed: f64, duration: f32) f32 {
    if (duration <= 0) return 1.0;
    const u: f32 = @floatCast(std.math.clamp(elapsed / @as(f64, duration), 0.0, 1.0));
    return u * u * (3.0 - 2.0 * u);
}

test "window history tracks prev rect and velocity by address" {
    var st = TransitionState.init();
    const a: u64 = 42;
    const dt: f32 = 1.0 / 60.0;
    // Frame 1: seed (no velocity yet — nothing to diff against).
    st.rollWindowHistory(&.{.{ .x = 0, .y = 0, .w = 100, .h = 100 }}, &.{a}, dt);
    var r = st.prevAndVelocity(a);
    try std.testing.expectEqual(@as(f32, 0), r.vel[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0), r.prev.x, 0.001);
    // Frame 2: moved +10px in x at 60fps → smoothed velocity ≈ 0.35*600.
    st.rollWindowHistory(&.{.{ .x = 10, .y = 0, .w = 100, .h = 100 }}, &.{a}, dt);
    r = st.prevAndVelocity(a);
    try std.testing.expectApproxEqAbs(@as(f32, 10), r.prev.x, 0.001);
    try std.testing.expect(r.vel[0] > 100 and r.vel[0] < 400);
    // A different window gets its own slot; the vanished one is cleared.
    st.rollWindowHistory(&.{.{ .x = 5, .y = 5, .w = 50, .h = 50 }}, &.{99}, dt);
    try std.testing.expectEqual(@as(u64, 0), st.prevAndVelocity(a).vel[0] + @as(u64, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 0), st.prevAndVelocity(a).prev.w, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 5), st.prevAndVelocity(99).prev.x, 0.001);
}

test "fadeIn disabled by a zero duration" {
    try std.testing.expectEqual(@as(f32, 1.0), fadeIn(0.0, 0.0));
    try std.testing.expectEqual(@as(f32, 1.0), fadeIn(0.0, -1.0));
}

test "fadeIn ramps from 0 through the midpoint to 1" {
    try std.testing.expectEqual(@as(f32, 0.0), fadeIn(0.0, 2.0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), fadeIn(1.0, 2.0), 0.0001);
    try std.testing.expectEqual(@as(f32, 1.0), fadeIn(2.0, 2.0));
    try std.testing.expectEqual(@as(f32, 1.0), fadeIn(9.0, 2.0));
}

/// Convert a per-frame smoothing factor to a frame-rate independent alpha.
/// Factor is tuned for 30fps: 0 = instant, 1 = frozen.
pub fn smoothAlpha(factor: f32, dt: f32) f32 {
    if (factor <= 0) return 1.0; // off: track the target exactly
    const f = std.math.clamp(factor, 0.001, 0.999);
    const speed = -@log(f) * 30.0;
    return 1.0 - @exp(-speed * dt);
}

test "smoothAlpha is frame-rate independent" {
    // One 33ms step must land where two 16.5ms steps do (within float noise).
    const factor: f32 = 0.15;
    const one_step = smoothAlpha(factor, 1.0 / 30.0);
    const half = smoothAlpha(factor, 1.0 / 60.0);
    const two_steps = half + (1.0 - half) * half;
    try std.testing.expectApproxEqAbs(one_step, two_steps, 0.0001);
}

test "smoothAlpha clamps degenerate factors" {
    // 0 (instant) and 1 (frozen) must not produce NaN/inf via log(0).
    try std.testing.expect(std.math.isFinite(smoothAlpha(0.0, 1.0 / 30.0)));
    try std.testing.expect(std.math.isFinite(smoothAlpha(1.0, 1.0 / 30.0)));
    try std.testing.expect(smoothAlpha(0.001, 1.0 / 30.0) > 0.9);
    try std.testing.expect(smoothAlpha(0.999, 1.0 / 30.0) < 0.1);
}

test "focus change commits only after debounce" {
    var ts = TransitionState.init();
    ts.seed(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ 0, 0 }, 0xaaa);

    const win_b = Rect{ .x = 200, .y = 0, .w = 100, .h = 100 };
    // New focus candidate appears at t=1.0 — not committed yet.
    ts.update(1.0, win_b, .{ 0, 0 }, 0xbbb);
    try std.testing.expectEqual(@as(u64, 0xaaa), ts.focused_address);
    // Still within the debounce window.
    ts.update(1.0 + focus_debounce_secs / 2.0, win_b, .{ 0, 0 }, 0xbbb);
    try std.testing.expectEqual(@as(u64, 0xaaa), ts.focused_address);
    // Past the debounce window — commit, previous focus recorded.
    ts.update(1.0 + focus_debounce_secs + 0.01, win_b, .{ 0, 0 }, 0xbbb);
    try std.testing.expectEqual(@as(u64, 0xbbb), ts.focused_address);
    try std.testing.expectEqual(@as(u64, 0xaaa), ts.prev_focused_address);
    try std.testing.expectEqual(@as(f32, 0), ts.transition_progress);
}

test "focus flicker back to current cancels pending" {
    var ts = TransitionState.init();
    ts.seed(.{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ 0, 0 }, 0xaaa);

    ts.update(1.0, .{}, .{ 0, 0 }, 0xbbb);
    try std.testing.expectEqual(@as(u64, 0xbbb), ts.pending_address);
    // Focus returns to the current window before the debounce elapses.
    ts.update(1.05, .{ .x = 0, .y = 0, .w = 100, .h = 100 }, .{ 0, 0 }, 0xaaa);
    try std.testing.expectEqual(@as(u64, 0), ts.pending_address);
    // The old candidate reappearing later must restart its debounce.
    ts.update(2.0, .{}, .{ 0, 0 }, 0xbbb);
    try std.testing.expectEqual(@as(u64, 0xaaa), ts.focused_address);
}
