# Shadertoy roadmap

Status of the `shadertoy` effect: what shipped, what is next, and the
constraints that shaped it. The wrapper lives in `src/core/shadertoy.zig`; the
effect (uniforms, frame state, channels) in `src/effects/shadertoy.zig`.

## Phase 1 — run Shadertoy shaders (done, `c6a680c`)

- Wrap `void mainImage(out vec4, in vec2)` files into a GLES 3.0 fragment
  shader: inject the version, precision qualifiers, uniform block and `main()`.
- Support the globals shaders assume: `iResolution`, `iTime`, `iTimeDelta`,
  `iFrameRate`, `iFrame`, `iMouse`, `iDate`, `iSampleRate`, `fragCoord`,
  `iChannelResolution`, `iChannelTime`, plus the hyprglaze palette uniforms.
- Blank a shader's own `#version`, `precision` and `main()`, preserving line
  numbers.
- Bundle `shaders/shadertoy/default.frag`; make `--shader` / `shader =` point
  at any file.
- Verified against kde-shader-wallpaper's library: 245 of 247 root `.frag`
  files compile. The two failures are upstream bugs (`N64_Logo.frag`,
  `Ocean_Sky.frag`), not wrapper gaps.

The KDE clone is a local test corpus only. It is not committed or vendored
(licenses); committed tests use synthetic fixtures under `tools/fixtures/`.

## Phase 2 — robustness and validation (this change)

- Hoist top-level `#extension` directives above declarations, and blank them
  in place so line numbers survive. Extensions inside `#if` stay conditional.
- Define `texture2D` and `textureCube` as `texture` for GLSL ES 2 style
  shaders.
- Accept a parameterless `void mainImage()` (the KDE host convention) with a
  matching footer; strip it when the canonical two-argument entry point also
  exists.
- Bracket the body with `#line 1 0` / `#line 1 1`, so compiler errors name the
  line in the user's file instead of the wrapper's.
- Add `src/shadertoy_wrap.zig` (`zig build shadertoy-wrap -- file.frag`) and
  synthetic fixtures; CI wraps and `glslangValidator`s all of them.
- Reset `iTime` to 0 when the shader/effect is (re)loaded, matching Shadertoy,
  instead of continuing on the daemon's clock.

## Phase 3 — inputs

- Wire `iChannel0..3` to real sources: still images, video frames, and audio
  textures (waveform/FFT), with per-channel config.
- Upload real `iChannelResolution` and `iChannelTime` values for the bound
  sources; today they describe a 1×1 black fallback.
- Feed `iMouse` from the pointer and clicks; decide whether the wallpaper
  should see motion when no window has focus.
- Add keyboard state (`iKeyboard`) if a cheap, compositor-safe source exists.
- Keep the current warning when a shader samples an unbound channel.

## Phase 4 — multi-pass shaders (done, `a62fd94`..`c26f28a` follow-ups)

Corpus facts (2026-12-29, `kde-shader-wallpaper` on branch `master`): 24
multi-pass families — 7 at the root (`Hive_Spectrum`, `Ring_Spectrum`,
`Ysin_Ember{,_Wave,_Mix,_Big_Beat,_Harmony_Beat}`), all `audio + bufferA`;
17 under `WindowReactive/`, most with `bufferA/B/C` plus a `_common.frag`
shared header. KDE's host runs buffers in fixed A→B→C→D order, substepped
to ~240 steps/s, with a per-frame opt-out (`// @substeps 1` /
`m_bufferPerFrame`), ping-pong FBOs at the output size, and per-pass
`@channels` mappings (20 = audio).

Shipped (v1, one step per frame — Shadertoy parity):

- **Detection**: sibling files by name — `Foo_bufferA..D.frag` next to
  `Foo.frag`, plus optional `Foo_common.frag` prepended (with `#line`
  bracketing, source 2 for the common body) to every pass including the
  image (`core/shadertoy.zig:findPassFiles`, `wrapWithCommon`). Missing
  siblings mean single-pass, never an error.
- **Pipeline**: one FBO pair (ping-pong) per buffer, half-float with the
  RGBA8 fallback probe; both surfaces cleared on (re)allocation. Buffers
  run A→D before the image pass — the corpus needs no topological sort.
- **Channels per pass**: the `@channels` tokens parsed in phase 3;
  `self`/buffer letters bind that buffer's *previous-frame* output,
  `audio` binds the shared audio texture, `texN` the directive/config
  image. No read/write aliasing. Without a directive, channel 0 defaults
  to Buffer A (KDE/Shadertoy default).
- **Uniforms**: every pass gets the full Shadertoy block (time base and
  `iFrame` shared with the image pass), `iResolution` = the full output
  size, plus `iWindowCount/Rects/Prev/Velocities` from the window
  snapshot (fed index-aligned via `FrameState`).
- **Fallback (ground rule)**: a pass that fails to wrap/compile is
  skipped with a warning; the image pass still draws — never black.

Deferred: substepping to ~240 steps/s (`iTimeDelta` splitting +
`// @substeps 1` opt-out + `iSubstep(s)` uniforms), reduced sim size
(KDE's `m_bufferSimSize`), cubemap/volume channels (no source in
hyprglaze), video, `iKeyboard`.

## Phase 5 — KDE corpus and polish

- KDE-only window uniforms (`iWindowCount`, `iWindowRects`) and any remaining
  `WindowReactive` extras, fed from the Hyprland window snapshot.
- Compile cache keyed by wrapped source hash, so switching back to a shader is
  instant.
- Surface GLSL errors in the log with the source file and line (the `#line`
  work in phase 2 makes this accurate).
- Optional hot-reload of the current shader on file change, without a config
  reload.
- Keep a small, committed fixture per wrapper rule and one full-source smoke
  test; never commit the KDE shader corpus.

## Ground rules

- `zig build test` and the fixture validation in CI must stay green.
- Wrapper output is `#version 300 es`; host-specific escape hatches go behind
  feature checks, not into the shaders.
- A shader that fails to compile must leave the previous wallpaper running.
