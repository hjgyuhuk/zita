---
name: context
description: Static facts of this project — goal, global invariants, and environment boundaries valid for months. Update only when a durable fact changes. Never add tasks, progress, temporary rules, or file/line locations here.
---

# Goal
- Build **Zita**, a minimal, single-process, low-memory native Linux Wayland Chinese input method in Zig (`0.17+`) backed by `librime`, `fcft`, `pixman-1`, and `libsystemd` (`sd-bus`).
- Deliver zero-IPC, single-threaded `poll()` event-loop operation with traditional `preedit` + floating candidate popup and SNI tray status indicator, completely independent of Fcitx5, IBus, Cairo, Pango, and GTK.

# Invariants
- **Single-process & single-threaded**: All Wayland events, key repeat timers, popup hint timers, OS signals, and SNI D-Bus messages are multiplexed in one `poll()` loop; no background daemon, IPC layer, or worker threads.
- **No Cairo / Pango / GTK runtime dependencies**: Popup rendering and tray icons use `fcft` + `pixman-1` (plus pure-Zig SDF geometry for vector glyphs) directly onto `wl_shm` or ARGB32 buffers.
- **Pure logic separated from C/Wayland side effects**: Input mode state machine (`state.zig`) and config parsing (`config.zig`) have zero C imports and must remain testable via `zig build test` without a Wayland compositor or Rime runtime.
- **Password fields always hard-bypass**: When `zwp_input_method_v2.content_type` reports `password` or `pin`, all key events pass straight through to `zwp_virtual_keyboard_v1` without touching Rime or changing input state.
- **Two-level toggle semantics**: `Ctrl+Space` is the master IME on/off switch (`ime_enabled`); when toggled off (`OFF`), lone `Shift` must never switch modes until `Ctrl+Space` re-enables the IME. When enabled, lone `Shift` toggles Chinese (`中`) and English (`EN`) without triggering on `Shift+<key>` combos.
- **Protocol-compliant preedit clearing**: When committing text or clearing preedit via `zwp_input_method_v2`, omit `set_preedit_string` before `commit(serial)` rather than sending `set_preedit_string("", 0, 0)`.
- **Zero external project dependency**: Zita manages its own XDG config (`$XDG_CONFIG_HOME/zita/zita.conf`) and data (`$XDG_DATA_HOME/zita/`) directories and never references other IME projects' paths.

# Environment & Boundaries
- **Platform**: Linux Wayland compositors supporting `zwp_input_method_v2`, `zwp_virtual_keyboard_v1`, `wl_compositor`, `wl_shm`, and `wl_seat` (optionally `wp_viewporter` and `wp_fractional_scale_v1` for crisp HiDPI scaling). X11 and XWayland-only apps are out of scope.
- **Toolchain**: Zig `0.17+` (uses `b.addTranslateC` instead of removed `@cImport`) and `wayland-scanner` at build time.
- **System libraries**: `wayland-client`, `wayland-protocols`, `xkbcommon`, `rime` (`librime`), `fcft`, `pixman-1`, `libsystemd`, `libc`.
- **Runtime tools (optional auto-fetch)**: `curl` and `bsdtar` for automatic first-run download of `rime-ice` (without Wanxiang grammar model) into `$XDG_DATA_HOME/zita/rime-ice/`; falls back cleanly to system `/usr/share/rime-data` when offline.
- **Exclusive seat binding**: Wayland `zwp_input_method_v2` allows only one active IME per seat; competing IMEs must be stopped before running `zita`.
