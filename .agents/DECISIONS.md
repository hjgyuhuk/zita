---
name: decisions
description: Distilled engineering knowledge — generalized anti-patterns, confirmed patterns, and architectural trade-offs. Raw logs never land here. When a new decision reverses an old one, replace or remove the obsolete entry (rely on git history for archaeology).
---

# Anti-patterns
- ❌ **Sending `zwp_input_method_v2_set_preedit_string(im, "", 0, 0)` when committing text or clearing preedit** — GTK4 (`GtkIMContextWayland` / Ghostty) can treat an explicit empty string as an active zero-length preedit session, causing subsequent `virtual_keyboard` `Backspace` presses to be ignored until another key resets state — **Detect**: commit Chinese text via number key in Ghostty, immediately press `Backspace` without pressing `Space`.
- ❌ **Not clearing `consumed_keys` when a repeating key transitions from Rime-consumed to forwarded** — holding `Backspace` past the start of preedit forwards `PRESSED` to the client while swallowing `RELEASE`, leaving the client thinking the key is stuck — **Detect**: hold `Backspace` to clear preedit and continue deleting committed text.
- ❌ **Leaving `RimeTraits.modules = null` and omitting `malloc_trim(0)` after `join_maintenance_thread()`** — `librime` auto-loads optional plugins (e.g. `librime-lua`) and glibc retains hundreds of MB of non-main arena pages from dictionary compilation — **Detect**: inspect `[anon]` 64/128 MB aligned blocks and `librime-lua.so` in `/proc/<pid>/smaps` after cold deploy.
- ❌ **Using `fcft` to render Unicode emoji (e.g. `🚫`) for monochrome/outlined tray icons** — font fallback selects color emoji bitmaps (`is_color_glyph = true`) that ignore solid foreground/outline tinting — **Detect**: tray icon renders as a red emoji bitmap instead of outlined monochrome stroke.
- ❌ **Linking `fcft` via default `pkg-config` in `build.zig`** — upstream `fcft.pc` declares `Requires.private: tllist`, failing builds when `tllist.pc` is not installed even though `libfcft.so` links cleanly — **Detect**: `Package 'tllist', required by 'fcft', not found` during `zig build`.
- ❌ **Adding `use_preset_vocabulary: true` when creating a slim Rime dictionary wrapper** — pulls in default `essay` weights that override `rime-ice` frequency rankings — **Detect**: common phrases rank worse after switching dictionary.

# Confirmed Patterns
- ✅ **Single `src/c_deps.h` + `b.addTranslateC` module (`c_deps`)** — Zig `0.17+` removed `@cImport`; one shared translated module guarantees identical C opaque pointer types (`wl_surface`, `pixman_image_t`, `fcft_font`) across all `.zig` files.
- ✅ **Thin C vtable shim (`src/sni_vtable.c`) + `libsystemd` `sd-bus` fd in main `poll()` loop** — avoids complex C macro translation for `SD_BUS_PROPERTY` / `SD_BUS_VTABLE_*`, adds zero threads or GLib dependencies, and auto-re-registers on `NameOwnerChanged` when Waybar restarts.
- ✅ **Pre-rendered 32×32 ARGB32 (big-endian) tray icons with 8-neighbor 1px dark outline + SDF vector `🚫`** — zero per-toggle allocation, sharp contrast on both light and dark bars, and zero emoji font dependency.
- ✅ **Non-invasive slim Rime dictionary in `$XDG_DATA_HOME/zita/rime-user/`** — defining `rime_ice_slim.dict.yaml` (omitting `cn_dicts/tencent`) and overriding `translator/dictionary` in `rime_ice.custom.yaml` cuts `table.bin` mmap from ~53 MB to ~22 MB while keeping upstream `rime-ice` updates untouched.
- ✅ **`fork` + `execvp` invoking `curl` and `bsdtar --strip-components=1`** — zero HTTP/ZIP library bloat, inherits system CA certificates and proxy environment variables, and falls back gracefully when offline.

# Decisions & Trade-offs
- **Traditional `preedit` + popup over `stream_replace`**: Chosen for zero-jitter compatibility across all Wayland clients (terminals, browsers, editors) without synthetic `Backspace` timing hacks; trades away English-first auto-conversion in favor of explicit `Shift` / `Ctrl+Space` switching.
- **`fcft + pixman-1` over Cairo/Pango**: Chosen to eliminate Cairo/Pango/GObject dependencies and keep private heap under ~8 MB; trades away built-in rounded corners, drop shadows, and complex vector paths in favor of crisp flat 1px-bordered surfaces.
- **`librime` C ABI over custom Zig pinyin engine**: Chosen for mature segmentation, user frequency learning, and fuzzy pinyin (`speller/algebra`) out of the box; accepts `librime` + `table.bin` read-only mmap footprint (~22 MB with slim dict).
- **Direct `libsystemd` `sd-bus` over D-Bus crates/libraries**: Chosen because `libsystemd` is already present on systemd Linux desktops and exposes a pollable fd; Linux/systemd-oriented (gracefully degrades if user D-Bus is unavailable).
