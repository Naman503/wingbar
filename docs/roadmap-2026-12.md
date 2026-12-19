# Wingbar roadmap: smoothness, efficiency, features (19 Dec 2026)

Where Wingbar stands on macOS 26.6: about 0.5% CPU and 14 MB of memory. Most of the remaining "glitchy" feel comes from **polling**: a 1 s tick, a 2.5–5 s full scan and short 30–120 Hz bursts after Space changes, all reading the full window list. Wingbar learns about changes late, then corrects itself, and that correction is the visible jump.

## The big risk: macOS 27

macOS 27 draws the whole menu bar as **one window**, with no per-icon windows. Wingbar's icon detection (layer-25 status windows) stops working there. Bartender 7 is a macOS-27-only rewrite, Thaw 3.x added a separate path, and SaneBar shut down over this change.
- [folivora thread](https://community.folivora.ai/t/macos-27-golden-gate-menu-bar-management-broken-solutions-ice-thaw-bartender-barbee-etc/47232)
- [macos-tahoe.com roundup](https://macos-tahoe.com/blog/macos-27-menu-bar-apps-broken-bartender-ice-icons-hidden-behind-notch-fix-2026/)

So any rework should go **Accessibility-first**: use the `AXExtrasMenuBar` items for positions and pressing, and treat windows as optional extra detail.

## Phase 1: smoothness, no new features (recommended next)

1. **React to changes as they happen instead of checking on timers.** Register the window server's notification callback, loaded at runtime with `dlsym` so a missing symbol can't stop launch:
   - Space changes: 1401, 1329; Spaces added or removed: 1327/1328, 818/828/1322.
   - Windows created or destroyed: 1325/1326.
   - Windows hidden or shown: 815/816.

   On each event, compare the list of icon window IDs and do a full scan only if it changed, the way Ice does. The 1 s tick and the post-switch bursts go away, and the slow timer stays only as a fallback.
2. **Know when the bar is revealed in full screen by asking whether the menu bar window is on screen**, as Thaw does (`CGSGetProcessMenuBarWindowList`, on-screen option), instead of guessing from the pointer and timing. This targets the late and missing Left Wing in full screen.
3. **Draw icons as `CALayer.contents` with animations turned off** (`CATransaction.setDisableActions(true)`, correct `contentsScale`) instead of rebuilding views. This stops half-drawn frames when switching Spaces.
4. **Compare positions with about 1 pt of tolerance**, rounded to pixels, so an icon that shifts half a point isn't reclassified. Last week's Tailscale bug was this.
5. **Keep Wingbar's own panels out of screen captures** with `sharingType = .none`.

Rules for this work: Wingbar is MIT and Thaw is GPL-3.0, so write our own declarations from the documented behaviour and don't copy Thaw's code. The event IDs are private and can change between macOS versions; fall back to the timer if registration fails.

## Phase 2: memory and Screen Recording

- ScreenCaptureKit leaks a little memory on every capture (Thaw works around it with an XPC helper that restarts itself), and on 26/27 it refuses icons parked off the bar. Wingbar's Capture once mode already keeps captures rare. Next steps:
  - Capture only when an icon's width or presence changes, never on a timer, including for the live icons.
  - Optionally move capture into a small helper process that quits after use, so any leak dies with it.

## Phase 3: features worth adding

Ranked by value for you:
1. **Search all icons** with a hotkey: type "tail" to open Tailscale's menu, including hidden icons.
2. **Show an icon when it changes**, for example when Docker shows a warning badge, then hide it again.
3. **Triggers**: show an icon while a chosen app runs, on battery, or on a chosen Wi-Fi.
4. **Profiles** per display (built-in screen vs external monitor).
5. **Icon spacing** (tighter icons fit more beside the notch); macOS supports this through `NSStatusItemSpacing`.
6. **Zen mode**: hide everything, automatically while screen sharing.
7. **Shortcuts actions / URL scheme** (`wingbar://show`, `wingbar://search?q=`).
8. Menu bar tint or rounded shape (cosmetic, low priority).

## Libraries (maintained in 2026)

- [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) 3.1: user-recordable hotkeys, for search and Zen mode.
- [Sparkle](https://github.com/sparkle-project/Sparkle) 2.11: in-app updates from GitHub Releases.
- [AXorcist](https://github.com/openclaw/AXorcist): a modern Accessibility wrapper, an option for the AX-first rework.
- `SMAppService` directly for launch at login (no library needed).

## Similar projects to learn from

- **Thaw**: Ice fork, macOS 26–27, very active. Its "Thaw Bar" shows notch-hidden icons in a bar below the menu bar.
- **Ice**: no macOS 27 release; issues on Tahoe.
- **Pliss** (formerly Pelmet): GPL, notch panel, Screen Recording optional.
- **SketchyBar**: a full replacement bar, and the best reference for window server events.
- **Bartender 7**: commercial, macOS 27 only.

## Language

Rust or another language wouldn't help. Swift is already compiled to native code, and Wingbar's time is spent waiting on macOS (window server and Accessibility calls), which any language would have to make in the same way.
