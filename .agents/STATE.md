---
name: state
description: Current work state — focus, verified progress, blockers/unverified hypotheses, temporary guardrails for the active task, and next steps. Written as a handoff for the next session. Keep under ~100 lines: promote durable lessons to DECISIONS.md, delete superseded progress and expired guardrails.
---

# Now
- Focus: MVP complete and running on Wayland; Arch Linux packaging and systemd user service added, ready for `makepkg -si` install verification.
- Key entrypoints: `build.zig`, `src/main.zig`, `src/wayland.zig`, `src/state.zig`, `src/rime.zig`, `src/popup.zig`, `src/tray.zig`, `src/sni_vtable.c`, `packaging/arch/PKGBUILD`.

# Progress
- [Done] Core Wayland IME (`zwp_input_method_v2` + `keyboard_grab_v2` + `virtual_keyboard_v1` + `timerfd` key repeat) — verified by `zig build` and live typing in Ghostty.
- [Done] `fcft + pixman-1` candidate popup with `wp_fractional_scale_v1` + `wp_viewporter` HiDPI scaling and double-buffered `wl_shm` (`src/shm.zig`, `src/popup.zig`) — verified by `zig build` and `ldd` (zero Cairo/Pango/GObject).
- [Done] Pure-Zig config parser and two-level input state machine (`Ctrl+Space` master switch + lone `Shift` ZH/EN toggle + password bypass) — verified by `zig build test` (7/7 tests passing).
- [Done] Fixed Ghostty (GTK4 `text-input-v3`) post-commit Backspace stall and repeat-key release swallow — verified live in Ghostty.
- [Done] Native SNI system tray (`src/sni_vtable.c` + `src/tray.zig`) via `libsystemd` `sd-bus` in main `poll()` loop with transparent outlined `中` / `EN` / SDF prohibited (`🚫`) icons and `NameOwnerChanged` auto-reconnect — verified live in Waybar.
- [Done] Standalone first-run `rime-ice` auto-download via `curl` + `bsdtar` (GitHub + mirror fallback, no Wanxiang grammar) with system `/usr/share/rime-data` fallback — verified live on clean `$XDG_DATA_HOME/zita/`.
- [Done] Memory tuning: `RimeTraits.modules` restricted to built-in modules (`core`, `dict`, `gears`, `levers`, skipping `librime-lua`), `malloc_trim(0)` after maintenance and on `OFF` suspend, SHM buffer release on suspend — verified via `/proc/<pid>/smaps` (private heap ~`7.1 MB`, slim dict `rime_ice_slim.table.bin` ~`22.3 MB`).
- [In progress / unverified] Arch Linux packaging (`packaging/arch/PKGBUILD`, `packaging/arch/zita.install`, `packaging/systemd/zita.service`) — written, awaiting local `makepkg -si` and `systemctl --user enable --now zita.service` verification.

# Active Guardrails
- `zig build` uses `b.addTranslateC` on `src/c_deps.h` (never re-introduce `@cImport`, which is removed in Zig `0.17+`).
- `fcft` is linked with `.use_pkg_config = .no` in `build.zig` to avoid `tllist.pc` pkg-config failure when `tllist` dev files are absent.
- Zig `0.17.1` `zig build` reads global cache path from `ZIG_GLOBAL_CACHE_DIR` env var (no `--global-cache-dir` CLI flag).

# Next
- Run `cd packaging/arch && makepkg -si` and verify `zita.service` autostart.
- Optional: add `-Dstrip=true` / `ReleaseSmall` preset in `build.zig` for minimal binary size.
- Optional: add runtime config reload (`SIGHUP`) and tray context menu (e.g., Quit / Redeploy Rime).
