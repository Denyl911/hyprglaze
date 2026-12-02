# Noctalia integration plan

Goal: make hyprglaze a first-class wallpaper backend inside Noctalia, driven by
a Noctalia plugin (effect / theme / shader picker per output, plus health and
lifecycle), without a control socket and without the plugin ever rewriting the
user's TOML.

This document is the working contract: the CLI additions below are what the
plugin is built against, so both sides can be implemented and tested
independently.

Status: M1-M3 implemented in this tree (`--set`, `--dump -j`, JSON
inventories, reload debounce, per-instance status file, `--check-shader`);
M4+ (the plugin) pending.

---

## 1. Scope

In scope

- hyprglaze CLI: a generic, batch, comment-preserving config setter
  (`--set`), a machine-readable effective config dump (`--dump -j`),
  machine-readable inventories (`--list-effects -j`, `--list-themes -j`),
  and a small status file per instance.
- A Noctalia plugin (`panel`, `widget`, `shortcut`, `service`) that selects
  effect / theme / shadertoy shader and channels per output and applies them
  through those CLI verbs.
- Coexistence with Noctalia's own wallpaper surface and with the existing
  autostart (`exec_cmd`) instances.
- Tests, docs, packaging (fork) and submission to `community-plugins`.

Out of scope

- A hyprglaze IPC socket. Hot reload of the config file already covers live
  changes; a socket adds a protocol and an attack surface for nothing.
- Rendering shader previews. `ui.image` takes files only; generating previews
  would need an offscreen GL pipeline. Deferred (documented as a non-goal).
- A Noctalia host-level `noctalia.hyprglaze.action()` bridge (like Umbriel's).
  It is a Noctalia core feature, not something this repo can add; the plugin
  works through `runAsync` + files.
- Supporting compositors other than Hyprland (the watcher requires Hyprland's
  Lua config manager).

---

## 2. Current state (verified in this tree)

hyprglaze

- CLI (`src/cli.zig`): `--output`, `--config`, `--effect`, `--shader`,
  `--theme`, `--set-theme`, `--list-themes`, `--list-effects`, `--fps`,
  `--help`. Parser supports `--key value` and `--key=value`.
- `--set-theme` (`src/core/config.zig: setTheme`) replaces one top-level line,
  preserves everything else verbatim, writes `config.toml.tmp` and renames.
- Hot reload (`src/core/watcher.zig: FileWatcher`) watches the **directory**
  with `IN_CLOSE_WRITE | IN_MOVED_TO | IN_CREATE`, so an atomic rename is seen;
  `reloadConfig` (`src/main.zig`) re-reads the file, re-applies per-output
  overrides and swaps only on success (a bad edit keeps the old config and
  logs a warning).
- Live-reloadable: effect, shader, theme, `[transition]`, `[cursor]`,
  `[geometry]` — including `[outputs."<name>"]` overrides. Not live: `output`
  (layer surface is bound at creation) and CLI flags (a reload does not
  re-apply `--effect/--theme/--shader`).
- Per-output **effect params already work**: `applyOutputOverride` stores the
  whole override table in `Config.output_override` and `effectParams()`
  consults it before the global section, so `[outputs."DP-1".shadertoy]` is
  read by effects. This is undocumented and untested — see G6.
- Inventories: `--list-effects` prints names, `--list-themes` prints names
  from the embedded `data/themes.json` (each theme has `name`, `variant`,
  `background`, `foreground`, `cursor`, `color_01..16`).
- No machine-readable state, no status file, no setter other than `theme`.

Noctalia v5.6.0 plugin model

- Manifest + Luau entries: `widget`, `shortcut`, `launcher_provider`,
  `desktop_widget`, `panel`, `layer`, `service`.
- Runtime APIs used by this plan: `runAsync` (argv form, `plugin_api >= 24`),
  `processMatches`, `commandExists`, `readFile`/`writeFile`/`listDir`/
  `fileExists`, `expandPath`, `json`, `state` (cross-entry), `outputs()`,
  `compositor.subscribe` (Hyprland socket2, `plugin_api >= 54`),
  `setWallpaperEnabled` (runtime-only), `openSettings`, `notify*`,
  notifications with buttons.
- Typed settings: `string`, `string_list`, `string_map`, `bool`, `int`,
  `double`, `select`, `file`, `folder`, `glyph`, `color`. A plugin can read
  but **not write** its own settings.
- UI: declarative `ui.*` (`select`, `input`, `toggle`, `slider`, `scroll`,
  `button`, `label`, `image`, `markdown`, `progress`, `ring`, …); panels get
  keyboard focus and are opened by full entry id.
- Precedents: `mpvpaper` (per-output daemon control, precise `pkill`
  patterns, `setWallpaperEnabled(name, false)` while a video wallpaper runs),
  `umbriel-shaders` (panel + `apply` that edits the daemon's config with a
  setup step), `wallhaven` (browsing UI; uses Noctalia's own wallpaper
  surface, so not applicable to a foreign daemon).
- Publishing: source repo with `catalog.toml` + one directory per plugin;
  store submission is a PR to `noctalia-dev/community-plugins`
  (`official-plugins` is core-team only). Local dev: drop the plugin under
  `$XDG_DATA_HOME/noctalia/plugins/<plugin>/`, `noctalia msg ...` drives
  entries, `.luau` edits hot-reload.

---

## 3. Gap analysis

| # | Gap | Side | Severity | Resolution |
|---|-----|------|----------|------------|
| G1 | No generic setter (`--set effect=…`, per-output, batched) | hyprglaze | blocker | New `--set` verb reusing the line editor, extended to sections |
| G2 | No machine-readable effective config | hyprglaze | blocker | `--dump -j` (schema v1, §4.2) |
| G3 | Inventories are for humans (`--list-*`) | hyprglaze | high | `--list-effects -j`, `--list-themes -j` with palettes |
| G4 | No apply-failure feedback for a supervisor | hyprglaze | high | Optional per-instance status file (§4.5) |
| G5 | Multiple writes per "Apply" would reload N times | hyprglaze | medium | Batch `--set` = one atomic write = one reload |
| G6 | Per-output effect params undocumented/untested | hyprglaze | medium | Tests + docs + `--dump` coverage (no code change) |
| G7 | No plugin exists | plugin | blocker | New plugin (§5) |
| G8 | Noctalia's wallpaper surface may sit over hyprglaze | plugin | high | `setWallpaperEnabled(connector, false)`, re-applied on load/outputs |
| G9 | Daemon lifecycle unknown to the shell | plugin | medium | `pgrep -af` detection + exact-pattern kill/start |
| G10 | Documentation / packaging / store entry | both | medium | §7, §8 |

---

## 4. hyprglaze work

### 4.1 `--set` — generic, batched, comment-preserving

Surface

```
hyprglaze --set KEY=VALUE [--set KEY=VALUE ...] [--output NAME] [--config PATH]
```

- `--set` is repeatable and never starts the daemon; all sets in one
  invocation are applied in memory and written with **one** atomic rename.
- `--output NAME` scopes **every** `--set` in that invocation to
  `[outputs."NAME"]` (mirrors the daemon's own flag name); one output per
  invocation, batch the keys for it. Without it, sets are top-level.
- `--config PATH` selects the file, else the daemon's resolution order
  (`config_mod.resolveConfigPath`, falling back to
  `$XDG_CONFIG_HOME/hypr/hyprglaze.toml` / `~/.config/hypr/hyprglaze.toml`).
- Exit codes: `0` written, `2` usage/validation error, `1` I/O error. All
  diagnostics on stderr (plugin captures both).

Key paths

- Dotted path, one segment per table: `effect`, `theme`, `shader`,
  `transition.duration`, `shadertoy.channel0`, `shadertoy.audio`.
- With `--output DP-1`: `effect` → `[outputs."DP-1"]`, `shadertoy.channel0`
  → `[outputs."DP-1".shadertoy]`.
- Values are **TOML value literals** (`--set 'theme="Rosé Pine"'`,
  `--set shadertoy.audio=true`, `--set transition.duration=0.25`). They are
  validated by parsing `KEY = VALUE` with zig-toml before anything is written,
  so malformed input is rejected with the parse error, not written verbatim.
- Known top-level keys are type-checked: `effect` ∈ registry
  (`effects.Effect` / `effect_names_csv`), `theme` ∈ themes list
  (case-insensitive, like `loadTheme`), `shader` a string (existence checked
  with a warning, not an error: shaders may be created later). Unknown keys
  are allowed (effect params evolve) but must still parse as TOML.
- A file that does not parse, or that uses a construct the editor cannot
  rewrite safely, is refused (`error.UnsupportedToml`) and left untouched: a
  supervisor cannot use `--set` to repair a broken config, it reports the
  error while the daemon keeps running the old one.
- `--force` skips the registry/theme checks (scripted migrations).

Editor algorithm (extends `setTheme`)

1. Read the file (≤1 MiB). Missing file = empty buffer.
2. Tokenize lines enough to track section spans: a header is
   `[a.b."c"]` with bare keys `[A-Za-z0-9_-]+` or quoted `"…"`/`'…'`.
   Note headers inside multiline strings are out of scope (documented).
3. Reject inline forms (`outputs = { … }`, `[outputs."X"].shadertoy = { … }`)
   with a clear message: rewrite as section tables. Rationale: a line editor
   cannot safely merge inline tables, and silently appending a duplicate
   `outputs` key would make the TOML invalid.
4. For each set: find the target section span (creating headers at EOF when
   absent, outermost first). Inside the span, replace an existing
   `key = …` line (respecting comments before/after); otherwise insert the
   new line after the last non-blank line before the next header.
5. Join, write `FILE.tmp`, `rename` (atomic; the directory watcher sees
   `IN_MOVED_TO`). `makePath` the parent as `setTheme` does.
6. One `log.info("set {d} key(s) in {s}")`.

Tests (in `src/core/config.zig` + `src/tests.zig`)

- replace top-level string; insert missing key; comments and ordering around
  the edited line preserved byte-for-byte elsewhere;
- create `[outputs."DP-1"]` from nothing; append into an existing one;
  create `[outputs."DP-1".shadertoy]`; replace `channel0` there;
- accept `[outputs.DP-1]` and `[outputs.'DP-1']` as the same section;
- reject inline tables and unknown TOML values;
- reject unknown effect/theme without `--force`;
- two sets in one call → one write (count renames via a test hook or assert
  file content once).

### 4.2 `--dump -j` — effective config, schema v1

`hyprglaze --dump -j [--output NAME] [--config PATH]`. Output is one JSON
object on stdout; pretty vs compact is not part of the contract (plugins
parse JSON). `--output` resolves that output's overrides only; without it,
every output in the file is included plus the base values.

```json
{
  "version": 1,
  "config_path": "/home/u/.config/hypr/hyprglaze.toml",
  "output": null,
  "effect": "particles",
  "shader": "",
  "shader_resolved": "/usr/share/hyprglaze/shaders/particles.frag",
  "theme": "Rosé Pine",
  "output_wait": 60.0,
  "transition": {"duration": 0.25, "fade_in": 1.0,
                 "workspace_slide": "auto", "workspace_duration": 0.0,
                 "workspace_spring": null, "window_spring": null},
  "cursor": {"smoothing": 0.0},
  "geometry": {"smoothing": 0.0},
  "params": {"particles": {"count": 60}},
  "outputs": {
    "DP-1": {
      "effect": "shadertoy",
      "shader": "/home/u/sh/Auroras.frag",
      "shader_resolved": "/home/u/sh/Auroras.frag",
      "theme": "nord",
      "params": {"shadertoy": {"channel0": "/home/u/img/noise.png", "audio": true}}
    }
  }
}
```

Rules

- `params` contains every global table that is not a known structural key
  (`effect`, `shader`, `theme`, `output`, `output_wait`, `transition`,
  `cursor`, `geometry`, `outputs`), preserving TOML types (string, int,
  float, bool, arrays).
- `shader_resolved` = `shader` when set, else
  `effects.Effect.defaultShaderFor(effect)` (as the daemon resolves it).
- `outputs.*.params` = the output section's non-structural tables, i.e.
  exactly what `effectParams()` will see after `applyOutputOverride`.
- Exit `1` when the file does not parse; leave stdout empty then.
- Implementation: `std.json` stringify; `toml.Table` → `std.json.Value`
  converter with a unit test over a fixture covering every TOML type.

### 4.3 Inventories as JSON

- `--list-effects -j` → `[{"name":"fire","default_shader":"…/shaders/fire.frag"}, …]`
  (order = registry order; `default_shader` as `defaultShaderFor` returns it).
- `--list-themes -j` → one object per theme with `name`, `variant`,
  `background`, `foreground`, `cursor`, `colors[16]` (all `#rrggbb`, in
  `color_01..16` order) so a panel can draw swatches without parsing TOML.
- Both keep their human-readable output unchanged when `-j` is absent.
- Optional (only if the panel needs the bundled shadertoy demo path):
  `--list-shaders -j` listing `shaders/shadertoy/*.frag` as
  `[{"name":"default","path":"…"}]`.

### 4.4 Reload behavior: batch + debounce

- Batch write (§4.1) keeps one reload per Apply.
- Add a debounce in the main loop: after the first matching event, drain
  events for 100 ms before reloading (a plugin that writes twice in quick
  succession must not rebuild the effect twice; the current loop reloads per
  poll).
- Keep the "parse error → old config stays" behavior; log the TOML line/pos
  (zig-toml reports it) at `warn` so the status file can carry it (§4.5).

### 4.5 Status file per instance (recommended, default-on)

Path: `$XDG_RUNTIME_DIR/hyprglaze/<output-or-"default">.json`, overridable
with `--status-file PATH` (empty string disables). Written atomically on
start, on each successful reload and on each failed apply, e.g.:

```json
{"version":1,"pid":1234,"output":"DP-1","effect":"shadertoy",
 "shader":"/home/u/sh/Auroras.frag","theme":"Rosé Pine",
 "reload_seq":7,"ok":true,"last_error":null,"ts_ms":1794900000000}
```

Why: a config write that parses but fails later (shader compile, palette
missing) is invisible to the plugin otherwise — the daemon logs it and keeps
running with the old effect. The plugin reads the status file for health and
shows `error` in the panel. Cost is one small file per instance; no new
socket. Delete on clean exit.

### 4.6 Per-output effect params: prove and document

No code change expected (see §2). Add:

- unit test: `[outputs."DP-1".shadertoy] channel0 = "x"` + `applyOutputOverride`
  → `effectParams(cfg, "shadertoy").getString("channel0") == "x"`;
- unit test: an output without the section falls back to the global
  `[shadertoy]`;
- `docs/configuration.md#per-output-configuration`: document nested param
  tables and that `output` itself is never overridable;
- `--dump` coverage (§4.2).

### 4.7 CLI precedence, documented

A reload re-reads the file without re-applying `--effect/--theme/--shader`.
Document in `README` ("Start without overrides when a tool manages the
config") and in the plugin README: the plugin only ever writes the file, and
warns (not errors) when a detected instance was launched with those flags,
because the first reload silently drops them.

### 4.8 Optional: `--check-shader PATH`

Runs the shadertoy wrapper on `PATH` and, when `glslangValidator` is on
`PATH`, validates the wrapped source. Used by the plugin before applying a
shadertoy shader so a typo does not produce a black wallpaper. `--emit`
prints the wrapped source instead (today only `zig build shadertoy-wrap`
can, which requires a source checkout). Low priority; ship after M5.

---

## 5. Plugin design (Noctalia)

Repository: `Denyl911/noctalia-hyprglaze` (source repo layout, one plugin
directory `hyprglaze/`), submitted later to `community-plugins`.

```
plugin.toml
catalog.toml
hyprglaze/
  plugin.toml
  panel.luau
  widget.luau
  shortcut.luau
  service.luau
  lib/{dump.luau, apply.luau, instances.luau, effects.luau, files.luau, fmt.luau}
  translations/{en.json, es.json}
  README.md
  thumbnail.webp
```

### 5.1 Manifest

```toml
id = "Denyl911/hyprglaze"
name = "Hyprglaze Wallpaper"
version = "0.1.0"
plugin_api = 59
author = "Denyl911"
license = "MIT"
icon = "sparkles"
description = "Effect, theme and Shadertoy wallpaper control for hyprglaze."
tags = ["wallpaper", "hyprland", "shaders"]
dependencies = ["hyprglaze"]

[[panel]]
id = "picker"
entry = "panel.luau"
width = 960
height = 720
placement = "floating"

[[widget]]
id = "status"
entry = "widget.luau"

[[shortcut]]
id = "open"
entry = "shortcut.luau"

[[service]]
id = "state"
entry = "service.luau"
```

Plugin-level settings (`[[setting]]`):

| key | type | default | meaning |
|-----|------|---------|---------|
| `config_path` | string | `""` | hyprglaze config; empty = resolve `$XDG_CONFIG_HOME/hypr/hyprglaze.toml` |
| `shader_dirs` | string_list | `[]` | extra directories scanned for `.frag` files |
| `hide_noctalia_wallpaper` | bool | `true` | `setWallpaperEnabled(connector, false)` while hyprglaze runs |
| `auto_start_missing` | bool | `false` | start an instance for a connected output that has none |
| `poll_ms` | int (500–10000, step 500) | `2000` | service refresh cadence |
| `notify_on_apply` | bool | `true` | toast after Apply |

`plugin_api` is set to what the used calls require (≥54 for
`compositor.subscribe`; argv `runAsync` needs ≥24). Target the newest level the
store accepts at implementation time (wallhaven currently ships 59; the docs
page lists 56 — verify against the host's `plugin-api` reference and bump only
when adopting newer calls).

### 5.2 Data contracts

- Config resolution in the plugin mirrors the daemon:
  `--config` if set, else `$XDG_CONFIG_HOME/hypr/hyprglaze.toml`, else
  `~/.config/hypr/hyprglaze.toml`. Every `hyprglaze` call passes
  `--config <path>` explicitly so both sides agree.
- State: one `hyprglaze --dump -j --config PATH` per tick (covers all
  outputs) + one `pgrep -af hyprglaze` per tick. No per-output calls.
- Apply: a single argv call,
  `{"hyprglaze","--config",cfg,"--set",k..,"="..v, ..., "--output",out}`
  built as argv (never a shell string; paths/themes contain spaces and
  non-ASCII). If several keys change at once they go in the same call.
- Instances: parse `pgrep -af` lines as `… hyprglaze … --output <name>`;
  an instance without `--output` is reported as "unpinned" and never killed
  by the plugin. Kill pattern is anchored on the exact output argument
  (`--output DP-1( |$)`) — same discipline as `mpvpaper` (`DP-1` must not
  match `DP-10`).
- Health: read `$XDG_RUNTIME_DIR/hyprglaze/<output>.json` when present;
  `ok=false` or a missing file with a running pid = "starting/unknown".

### 5.3 Service (`service.luau`)

`noctalia.setUpdateInterval(poll_ms)`; every tick:

1. `runAsync({"hyprglaze","--dump","-j","--config",cfg}, cb)` → parse JSON,
   compute per-output effective {effect, theme, shader, params}.
2. `runAsync("pgrep -af hyprglaze", cb)` → map output → {pid, flags}.
3. Read status files for running outputs → health.
4. `noctalia.state.set("hyprglaze", snapshot)` (plain table) for the panel,
   widget and shortcut; on `onOutputsChanged`, refresh immediately and
   re-assert `setWallpaperEnabled` when `hide_noctalia_wallpaper`.
5. If `auto_start_missing`, start `hyprglaze --output <name> --config <cfg>`
   for each connected output with no instance (detached, `runAsync`), and
   publish the change on the next tick.

The service never writes the config and never stops instances because of a
missing status file (a daemon that crashed still has its autostart).

### 5.4 Panel (`panel.luau`)

Layout

- Header: output chips (`noctalia.outputs()`, connector + resolution), a
  search box, and a "reload" affordance (re-dump).
- Left column: effects (from `--list-effects -j`), each row keyed by name with
  an icon glyph and a description from translations; selected state = the
  output's current (or pending) effect.
- Right column, tabs: **Effect**, **Theme**, **Shadertoy**, **Instance**.
  - Effect: grid/list from the inventory; a hint row shows the default shader.
  - Theme: searchable list with 16-color swatches (`--list-themes -j`) and the
    theme's `variant`.
  - Shadertoy: shader file list (bundled demo + `shader_dirs` scan, filter
    `.frag`), plus `channel0..3` path inputs and an `audio` toggle, read from
    the output's `params.shadertoy` in the dump. All applied per output
    (`[outputs."<name>".shadertoy]`), so two monitors can run different
    shaders with different channels.
  - Instance: pid, launch flags, status (`ok`/`error`), start/stop buttons
    (stop only for plugin-started or autostart instances; confirm dialog via
    `panel.openContextMenu` or a two-click button).
- Dirty state: changes are staged per output; Apply (or ⌘/Ctrl+Enter) writes
  them in one `--set` batch; the panel re-dumps and reports success or the
  CLI's stderr. Busy state disables Apply and shows a spinner label.
- Design rules: no `ui.image` thumbnails for shaders (deferred); use glyphs,
  labels and palette colors; texts via `noctalia.tr`; error surface uses
  `noctalia.notifyError` plus an inline message with the failing verb.

Discoverability

- The widget (focused output's effect name + glyph) and shortcut toggle the
  panel; the panel footer has a "plugin settings" button
  (`noctalia.openSettings()`), since plugin settings cannot be written by the
  plugin.

### 5.5 Safety

- argv form for every `runAsync` with dynamic values; no shell concatenation.
- `--set` values are TOML literals built by a `lib/fmt.luau` helper that
  quotes strings (escape `\` and `"`), so themes like `Rosé Pine` and paths
  with spaces are safe.
- Never `kill` an unpinned instance; never start a second instance for an
  output that already has one (warn via toast instead).
- The plugin never writes the config file itself, only through `--set`
  (single writer, atomic, comments preserved). If `--set` is unavailable
  (older hyprglaze), the panel degrades to read-only with a clear message.

---

## 6. Compatibility & coexistence

| Situation | Behavior |
|---|---|
| Noctalia wallpaper surface on the same output | Plugin disables it per output (`setWallpaperEnabled(name,false)`) on load, on `onOutputsChanged`, and on every Apply; runtime-only, so it is re-asserted after Noctalia restarts. A setting turns this off. |
| Instances started by `exec_cmd` in `hyprland.lua` | Detected via `pgrep -af`; the plugin only reads/applies config. `auto_start_missing` covers outputs with none. |
| Instance launched with `--effect/--theme/--shader` | First Apply/reload silently switches that instance to file state (documented in §4.7); the panel flags it in the Instance tab. |
| hyprglaze missing | `commandExists("hyprglaze")` false → panel shows install guidance; no crashes. |
| Not Hyprland | `compositor.name() ~= "hyprland"` → panel explains and stays read-only. |
| hyprglaze older than the CLI contract | Detect by running `hyprglaze --dump -j`; on failure show "update hyprglaze" instead of guessing the file format. |
| Multi-monitor | One instance per output; every UI action is scoped with `--output`. |
| Special workspaces / scratchpads | Untouched by this plan; watcher already keys specials by monitor+name (`0.57` fix). |
| Noctalia without a bar | The panel is opened from the shortcut/control center; the widget is optional. |

---

## 7. Testing strategy

hyprglaze

- Unit (`zig build test`): `--set` editor matrix (§4.1), `--dump` JSON
  fixture (all TOML types, overrides, shader resolution), inventories JSON,
  per-output param resolution, debounce behavior (fake clock).
- `zig build ipc-test` unchanged.
- Nested harness (`scripts/hypr-harness.sh`, two outputs):
  1. start a pinned instance, `--set effect=fire`, assert log
     `effect: fire` and `--dump` reflects it, no restart;
  2. two instances, distinct `[outputs.*]` effect/shader/theme, assert each
     logs its own and `--dump` resolves per output;
  3. `[outputs."X".shadertoy] channel0=…` → effect logs the channel path
     (or a dedicated debug line) and the status file `ok=true`;
  4. invalid TOML on a manual write → daemon keeps the old effect and the
     status file reports `ok=false` with the parse position;
  5. batch apply (3 keys) → exactly one reload (`reload_seq` +1).

Plugin

- Type-check with the published `noctalia.d.luau` during development.
- Local dev loop: drop the plugin in `$XDG_DATA_HOME/noctalia/plugins/`,
  `noctalia msg panel-toggle Denyl911/hyprglaze:picker`, `noctalia msg plugin
  Denyl911/hyprglaze:state all refresh`.
- `lib/` functions testable by calling the apply builder with a stub
  `hyprglaze` script earlier in `PATH` (records argv, exits 0/1) — no
  compositor or real daemon needed; assert argv shape, quoting, batching.
- Manual acceptance matrix (host session): effect/theme change live on two
  outputs; shadertoy shader + channels per output; Noctalia wallpaper hidden
  and restored; apply with daemon stopped (writes config, applies on start);
  bad shader path → visible error; Noctalia restart → wallpaper suppression
  re-applied.

Acceptance criteria per milestone are listed in §8.

---

## 8. Milestones

| M | Deliverable | Acceptance | Est. |
|---|---|---|---|
| M0 | Freeze CLI contract (this doc §4) | Reviewed against plugin needs; no open questions in §10 blockers | 0.5 d |
| M1 | `--set` (batch, scoped, validated, atomic) + tests | Unit matrix green; `hyprglaze --set effect=fire` edits one line; comments preserved | 2 d |
| M2 | `--dump -j`, `--list-effects -j`, `--list-themes -j` (+palettes) | JSON schema v1 fixtures; `--list-*` human output unchanged | 2 d |
| M3 | Debounce, status file, per-output param tests, docs (§4.4–4.7) | Harness cases 1–5 green; docs updated | 1.5 d |
| M4 | Plugin skeleton: manifest, settings, service (dump+pgrep+state), wallpaper suppression | State visible via `noctalia.state`; suppression survives Noctalia restart; stub-binary tests green | 2.5 d |
| M5 | Panel MVP: output chips, effect/theme pickers, Apply, errors/busy | Effect and theme change live per output from the panel on the host | 3 d |
| M6 | Shadertoy tab: shader browser + channels/audio per output | Two monitors, different shaders and channels, applied from the panel | 2.5 d |
| M7 | Widget, shortcut, instance tab (health/start/stop), i18n es/en | Widget shows focused output's effect; stop/kill patterns correct for `DP-1` vs `DP-10` | 1.5 d |
| M8 | E2E script, README, thumbnail, catalog, submission PR | Full acceptance matrix green; PR to `community-plugins` opened | 2.5 d |
|  | **Total** |  | **~18 focused days** |

Sequencing: M1 → M2 → M3 land in this repo (candidates for an upstream PR,
kept merge-friendly: `src/cli.zig`, `src/core/config.zig`,
`src/core/palette.zig`, `src/effects.zig`, `src/main.zig`, tests, docs).
M4–M8 live in the plugin repo and only consume the contract.

---

## 9. Risks & mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Concurrent user edits vs `--set` | Lost edit | Single writer, atomic rename; editor rewrites only the targeted line; `--dump` read-back after Apply; optional `<config>.bak` kept for one generation |
| Crash between multiple key writes | Half-applied config | Batch `--set` writes once |
| Shader compiles but is visually wrong | User sees it immediately | Out of scope (previews deferred); status file reports compile errors only |
| Noctalia API drift (59 vs docs 56) | Plugin stops loading | Pin `plugin_api` to used calls; CI against the checked `noctalia.d.luau`; release rows in `catalog.toml` for older hosts |
| Plugin writes config while user edits it by hand | Conflict | Plugin never rewrites the file; all edits are single-line `--set` writes |
| Killing the wrong instance | Wallpaper loss | Exact `--output <name>( |$)` pattern; unpinned instances never killed |
| `--dump` schema growth | Plugin breakage | `version` field; additive changes only within v1 |
| Fork diverges from upstream | Merge pain | Keep CLI additions in separate, upstreamable commits; propose them upstream early (M2) |

---

## 10. Decisions (closed)

1. **Status file location:** `$XDG_RUNTIME_DIR/hyprglaze/<output>.json`, deleted
   on clean exit. Per-boot and cleaned automatically; a rebooted machine
   cannot show stale "running" state. `--status-file PATH` overrides, an empty
   value disables.
2. **Status file default:** on. One small file per instance buys error
   visibility for supervisors; the plugin treats a missing file with a live
   pid as "starting/unknown" rather than an error.
3. **Plugin ownership:** the plugin lives in its own repo
   (`Denyl911/noctalia-hyprglaze`) and is submitted to
   `noctalia-dev/community-plugins` (official-plugins is core-team only). The
   CLI contract (`--set`, `--dump -j`, `--list-* -j`) is generic and proposed
   upstream separately, so the plugin outlives this fork.
4. **Shadertoy tab visibility:** shown only when the selected output's effect
   is `shadertoy`; the Instance/Effect tabs cover everything else.
5. **`--check-shader`:** lands with M3 (diagnostics), before the plugin needs
   it in M6. Wrap-only when `glslangValidator` is absent; never required for a
   normal apply.

No open questions remain; M0 is closed by these decisions.

---

## References

- Noctalia plugin docs (v5.6.0): development, manifest & settings, runtime
  API, declarative UI, workflow & publishing — `docs.noctalia.dev/noctalia/v5.6.0/plugins/development/`
- Precedents: `noctalia-dev/official-plugins` → `mpvpaper/`,
  `umbriel-shaders/`, `wallhaven/`
- This tree: `src/cli.zig`, `src/main.zig` (`reloadConfig`),
  `src/core/config.zig` (`setTheme`, `applyOutputOverride`, `effectParams`),
  `src/core/watcher.zig` (`FileWatcher`), `src/core/palette.zig`
  (`listThemes`), `src/effects.zig` (`defaultShaderFor`, registry),
  `docs/configuration.md`, `scripts/hypr-harness.sh`.