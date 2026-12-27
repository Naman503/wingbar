# Changelog

## Unreleased

## 0.5.0: 2026-12-28

### Added
- **A shelf under the notch** (off by default; Settings › Shelf). Each new screenshot is saved at once, copied, and shown under the notch for a few seconds. Rest the pointer on the notch to see the recent ones: drag one anywhere, click to copy, or mark it up or move it to the Trash. While it's on, the notch opens screenshots instead of the hidden icons. The shelf grows out of the notch and folds back into it, and keeps still when Reduce Motion is on.
  - Screen recordings sit beside the screenshots. Pick several to drag or copy them together, and rest the pointer on one to see it large.
  - **Copy the text in a picture**, and **hide private details**: phone and card numbers, codes, email addresses and keys are found and covered for you, in a new picture. Both work on this Mac only.
  - **Downloads**: the latest files, ready to drag. **Text**: what you copied in the last 7 days, encrypted on this Mac so it survives a restart, without what password managers mark as secret. **Parked**: drag files to the notch and take them out later.
  - **Mac**: what fills the memory, app by app, with a line where it runs out; quit an app right there. Also storage, processor, battery, and servers left running, with a way to stop forgotten ones and clear build caches, always asking first. Says so when memory runs out.

### Changed
- **Much less work in the background.** In a full-screen app Wingbar no longer asks every app for its icons, follows the pointer, or reads the front app's menus while the menu bar is hidden; elsewhere it looks less often, as macOS says when something changes. Icons that didn't change aren't drawn again, and logs are written in the background.
- **Reveals do less before showing.** In full screen the Left Wing is switched on first; measuring the bar and writing the log come after it. The log now says how far behind macOS's own signal it was (1–28 ms in 12 test reveals), or that the backup check found the bar.
- **A smoother shelf.** It moves at up to 120 frames a second, opens with its pictures already there, and goes on from where it is when opened while folding away. Lists stay where they were scrolled to when something is added, and a mouse wheel glides.

### Fixed
- **Empty Left Wing after starting in a full-screen app.** Until the menu bar was first shown, Wingbar kept asking every app for its icons every few seconds and threw the answers away. It now reads them once, judging by position, and the first reveal has them.

## 0.4.4: 2026-12-22

### Fixed
- **The Left Wing appeared for up to a second during swipes in full screen**: between two full-screen apps, and on a swipe that bounces back at the end of the row. macOS shows no menu bar icons then. Wingbar was seeing the Dock's animation copies of its own Left Wing and taking them for the menu bar. In full screen it now shows only when the real menu bar is in its place, and a swipe never brings it up.
- The Space test made the same mistake, so 0.3.0 to 0.4.3 passed it wrongly. It no longer counts those copies, and it can now make a swipe that bounces back (`BR` / `BL`).

## 0.4.3: 2026-12-22

### Fixed
- **The Left Wing flashed for a frame or two when going from a desktop into a full-screen app.** Four causes, each found with the Space test (now flagging anything over 12 ms):
  - Arriving in a full-screen app, macOS draws its bar for a frame before hiding it, and says so; that no longer counts as the bar showing unless the pointer is up at the top.
  - Wingbar's regular check could notice the new Space before its notification and switch to full-screen mode with the desktop's bar state, showing the Left Wing left on that Space from last time; it now handles the Space change fully right then.
  - The same check counted the Dock's leftover swipe copies as the bar.
  - A brand-new window is drawn for a frame before its transparency applies; new Left Wing windows are now put on screen out of sight first.
  Measured: no showing without the bar on any arrival in a full-screen app (7 arrivals, 12 ms threshold).

## 0.4.2: 2026-12-22

### Fixed
- **The Left Wing still flashed for a few frames after switching between full-screen apps.** The full-screen Left Wing was set to appear on every Space, so at the end of a swipe it showed up on the new Space until Wingbar hid it (30–94 ms). Each full-screen Left Wing now belongs only to its own full-screen Space (Wingbar already makes a fresh one per Space), so it stays behind when you leave: no race left to lose. Measured: no linger on any of 10 full-screen arrivals.

## 0.4.1: 2026-12-22

### Fixed
- **The Left Wing and the icon after the notch stayed visible for up to ~0.85 s after arriving in a full-screen app** (entering full screen, or switching between full-screen apps). Three causes, found with the automated Space test (now flagging anything over 30 ms):
  - The Dock's copies of the old bar linger for a moment at the end of a swipe and were taken for the bar; the checks made when the bar goes and on arrival now ignore them.
  - At the end of a swipe the Left Wing faded out (0.2 s) while the native bar vanishes at once; it now vanishes with it (it still fades when the bar slides up after a reveal).
  - Asking the front app where its menus end could block Wingbar for ~300 ms with a slow app, delaying everything else; that's now read in the background.
  Measured after: 0–94 ms across 6 arrivals (was 500–850 ms).

## 0.4.0: 2026-12-20

### Added
- **Show when it changes.** Watch any icon (⌥ + right-click › Show When It Changes, or its bell in Arrange). When it changes it gets a small orange dot in the Left Wing until you click it, and if it's set to Don't show or sits in the overflow, it appears at the front of the Left Wing for 10 seconds. Changes in an icon's text (a count, a percentage, Wi-Fi bars) are read from accessibility with every scan, no Screen Recording needed; changes only in its picture (a badge) are caught every 5 s when Screen Recording is on. Settings › Left Wing › Watched icons turns the dot off.

## 0.3.2: 2026-12-20

### Fixed
- **Two icons on top of each other right of the notch** with Screen Recording off (or before a picture exists): the gap filler drew the app's icon over the real one. It now draws over the real icon only with a true picture of it, otherwise only where macOS leaves the slot blank. It also follows "show on hover".
- **Full-screen apps with the menu bar set to always show** were treated as desktops (the Left Wing was missing there). Wingbar now asks the window server which kind of Space is showing.
- **The Left Wing could stay hidden in full screen** after the pointer moved down while the bar stayed (a popover open, a tall toolbar): it comes back after a second again. If macOS refuses the bar-window watch, the pointer checks are used instead.
- Two quick Space switches in a row: the second was taken for a duplicate of the first.
- A ⌘-drag during a Space switch could leave the new full-screen Left Wing unshown.
- Tailscale could still slip into the Left Wing: the icon scanner paired icons with the Dock's Space-switch copies of windows. It now skips those.

### Changed
- Lighter: the window server's "bar about to show" signal, which also fires on every app or tab switch on a desktop, no longer runs a full check there; app switches scan icons at most every 2 s; bursts of 20+ bar events run one check.

## 0.3.1: 2026-12-19

### Fixed
- **The Left Wing flashed in full screen when Earshot started reading aloud.** Wingbar 0.3.0 watched every window at menu bar level, and took one of them showing (another app's icon or overlay changing) as the menu bar appearing. It now watches only windows that really are part of the bar, and shows the Left Wing only once the bar is actually drawn (~12 ms after the signal).

## 0.3.0: 2026-12-19

### Changed
- **Showing and hiding the Left Wing, redesigned.** About ten separate flags (shown, dimmed, held, pointer left, two Space signals, pre-placed windows) used to decide this and could disagree, causing late, missing and flickering Left Wings. Now one state decides it (is this Space full screen, is the bar drawn), applied the same way on every signal, and both Left Wings (desktop and full screen) always hold the icons, so showing one is only a change of opacity.
- **Driven by the window server instead of timers.** Wingbar watches the menu bar's own windows and is told the moment the bar appears or goes (also at the start of a swipe between full-screen apps, which macOS otherwise only reports at the end). Timers remain as a backup.
- **Appears instantly.** The fade-in trailed the native icons by ~95 ms; the Left Wing now appears with them (measured 9–42 ms after the native bar in every case, 0 ms on desktops). It still fades out.

### Fixed
- Tailscale (the icon right of the notch) jumped into the Left Wing and back, rebuilding it each time: that slot's icon now always stays in the slot.
- Left Wing missing or late when switching between two full-screen apps.
- Ollama's menu opened at the far left: parked icons now show their menu under the Left Wing icon.
- Scans taken mid-swipe read positions in motion; they now wait for the swipe to end.

### Added
- `app/scripts/space-test/run.sh`: an automated Space-switch and full-screen-reveal test that measures the Left Wing against the native bar.

## 0.2.16: 2026-12-18

### Fixed
- **No Left Wing in a second full-screen app.** A window shown over a full-screen app stays tied to that app's Space, so over any other full-screen app the Left Wing was drawn out of sight. The full-screen copy is now a fresh window on each Space change.
- **The icon after the notch went missing** when it sat a few points further right (Tailscale at 1026.5 pt; Wingbar only looked up to 1026). It also fills the slot for any icon macOS leaves undrawn there, and restores the copy if it's marked shown but invisible.

## 0.2.15: 2026-12-18

### Changed
- **Lighter in the background.** Full scans slow from every 2.5 s to every 5 s once the bar has stayed the same for a few scans (any change, launch, quit or app switch brings them back). Everything pauses while the displays sleep, the screen is locked or you switch users. Wingbar's own window IDs are cached instead of re-read from the whole window list on every scan. Average CPU about 0.5%, memory about 14 MB.

## 0.2.14: 2026-12-18

### Fixed
- **The Left Wing (and the icon after the notch) disappeared from the desktop for good.** Revealing the bar in a full-screen app and moving the pointer away marks "pointer left the bar"; switching to the desktop before it cleared carried that over, keeping the Left Wing hidden. It now only applies in full screen and is cleared when leaving it.
- **Coming back from full screen could leave the Left Wing invisible.** It was made visible while Wingbar still considered itself in full screen. The order is fixed, and a Left Wing marked shown but invisible is now put back.

## 0.2.13: 2026-12-14

### Added
- **Screen Recording switch** (Settings › Icon pictures). Off means Wingbar never captures the screen for any reason: no icon pictures, no "Refresh Pictures Now", no live icons, no permission probe. Pictures it already saved are still shown; other icons show as app icons.

## 0.2.12: 2026-12-13

### Fixed
- **No Left Wing blink when switching to a full-screen app.** macOS reports the new front app a moment before the Space change, so the Left Wing was redrawn on the way over and showed for about a second on the full-screen Space before hiding. When the app being switched to has no window on the current Space, Wingbar now waits for the Space change first.

### Changed
- Removed an unused property; the once-a-second check lets macOS batch its wake-ups.

## 0.2.11: 2026-12-13

### Changed
- **Lighter on CPU.** Live icon pictures are re-taken every few seconds but rarely change; unchanged ones are no longer redrawn, re-encoded or written to disk. Average CPU went from about 1.8% to 0.5% on the developer's Mac; memory stays around 13–16 MB.

## 0.2.10: 2026-12-13

### Fixed
- **Left Wing icons appeared one by one, a beat after the native ones, when switching Spaces.** The Left Wing was hidden and redrawn on every switch (and moved between Spaces mid-swipe). There are now two: one that lives on every desktop but never on full-screen Spaces, so macOS carries it through swipes like the menu bar, and one only for revealing the bar in a full-screen app. Coming back from full screen, the desktop one becomes visible the moment the desktop's own icons are drawn: all at once, already drawn, no fade.
- **The icon right after the notch flickered.** It's drawn by Wingbar when macOS leaves that slot blank; as a neighbour's width changed, macOS kept switching between drawing it and not, and Wingbar's copy faded out and in each time. The copy now stays while the same icon holds the slot, moves with it instantly, and fades only together with the bar.

## 0.2.9: 2026-12-13

### Fixed
- **The Left Wing flickered when switching into a full-screen app.** It sat on every Space and stayed put during the swipe, drawn over the full-screen app sliding in, then vanished when the switch finished. It now belongs to the Space it's shown on and slides away with that Space's menu bar, like the native icons.
- **The Left Wing came back late on the desktop** (up to ~0.9 s after the bar): after a Space switch Wingbar now checks for the bar 30 times a second instead of waiting for its 1 s timer.

## 0.2.8: 2026-12-13

### Fixed
- **The Left Wing showed up late after the Mac sat idle a while.** macOS's App Nap was throttling Wingbar's pointer events and timers in the background; Wingbar now opts out (it still lets the Mac sleep). Each full-screen reveal is timed in `wing.log`.

## 0.2.7: 2026-12-13

### Fixed
- **Clicking a Left Wing icon again closes its menu or popup**, like the real icon, instead of flickering and reopening it. Panels that don't close on their own get an Escape.

## 0.2.6: 2026-12-13

### Changed
- **Clicking a Left Wing icon opens the app's real menu**, identical to the right side: custom rows (players, switches, sliders), item icons and all. Menus open at the real icon by the notch; panels and popovers still move under the Left Wing icon. A copy of the menu is only used for apps that ignore the click.
- **Right-click / two-finger tap does what it does on the real icon.** Wingbar's own options moved to ⌥ + right-click. When an app's right-click menu can't be reached (its icon is under the notch and it ignores synthetic clicks, e.g. Cloudflare WARP), the menu offers Open and **Quit <app>**, with Wingbar's options in a submenu.
- The Left Wing fades in faster (0.18 s).

### Fixed
- **Grayed-out icons.** macOS draws icons it's hiding at about 35% opacity; pictures are now restored to full strength.
- **The Left Wing blinking out and back in full screen** when the pointer lingered just below the bar: it now stays as long as macOS keeps the bar (measured: up to ~90 pt down).
- **The Left Wing emptying or icons swapping for a moment.** Icons now also need a second scan to agree before they leave, and keep their order while shown; live picture updates no longer rebuild the Left Wing.
- Copied menus keep on/off switch rows (e.g. Tailscale's "Connected").

## 0.2.5: 2026-12-13

### Added
- **⌘-drag in the Left Wing**, like real menu bar icons: reorder icons there, or drag one past the notch onto the right side. A copy of the icon follows the pointer. A drag made in full screen is carried out once you're back on a desktop (Wingbar never moves icons over a full-screen app).
- **Popups open under the Left Wing icon.** Panels and popovers that apps open from their real icon are moved to hang right below the Left Wing copy you clicked.
- **Your layout is remembered.** Arranging icons (Arrange tab, or ⌘-drag) saves which side of the line each one is on; an app that quits and reopens gets its icon put back on its side, next to its old neighbour.

### Fixed
- **A blank slot right of the notch.** macOS leaves the first slot past the notch empty when an icon there sits too close to it. Wingbar now draws that icon in its own slot.
- **Icons macOS isn't drawing couldn't be moved.** Arranging now moves the drawn icons around them instead.
- The Left Wing now ends 3 pt from the notch, the same gap macOS leaves on the right (was 8 pt).
- The menu bar counts as hidden whenever no status icon is drawn, so a scan taken then can't fill the Left Wing with every icon.
- Real icon pictures: failed captures are now logged with the reason to `~/Library/Logs/Wingbar/pictures.log`.

## 0.2.4: 2026-12-13

### Fixed
- **A flash of extra icons when the menu bar appeared.** A scan taken while the bar was still sliding in (or a Space still switching) reported nearly every icon as not drawn, and they all showed in the Left Wing for a second. Newly hidden icons now need a second scan, about 0.3 s later, to agree; icons that come back leave at once.
- **Flicker after Space changes.** In some states macOS never reports the Left Wing as on the active Space, and it was being re-shown every second. Re-joining is now tried twice per Space change.

### Changed
- **The Left Wing appears and disappears like the native icons:** an in-place fade from dim to full brightness (0.25 s in, 0.2 s out), starting together with the bar. In full screen it starts leaving as soon as the pointer leaves the slid-down area (bar plus the app's toolbar) instead of after macOS has finished hiding the bar.
- Showing and hiding reuse the existing icons instead of rebuilding them, and the bar is checked 30 times a second while the pointer is near the top.

## 0.2.3: 2026-12-12

### Fixed
- **The Left Wing vanished after switching Spaces.** Brought forward while a full-screen Space was active, the panel got attached to that Space and stayed "visible" there while missing everywhere else; Wingbar only re-showed it when it thought it was hidden. Every panel (Left Wing, notch hover, overflow, hints) now re-joins the Space you're on whenever it should show: on each layout, each Space change, and once a second. Re-attaching is logged in wing.log.
- Icon pictures that come back empty (icons that aren't drawn anywhere) are retried after a minute instead of on every scan.

## 0.2.2: 2026-12-10

The Left Wing now works in full-screen apps too, sliding down with the menu bar, and no longer misses icons on the desktop.

### Added
- **Left Wing in full-screen apps:** it slides down with the menu bar when you move the pointer to the top, and leaves with it.
- `~/Library/Logs/Wingbar/wing.log`: one line whenever the Left Wing changes, saying what's hidden, shown, in the overflow or left out, and why.

### Fixed
- **Missing Left Wing icons on the desktop.** Icons are paired with their windows by left-to-right order when every width checks out (frames lag right after the bar changes; order doesn't), otherwise by best overlap among windows of a fitting width. Icons left of the notch always count as hidden. Wingbar's own windows are found by frame.
- Busy apps no longer drop out for 30 s: only an app that truly has no icons is checked less often; on a timeout its last icons are kept, and launching or quitting apps are picked up within seconds.
- Saved icon pictures: the blank check read the blue channel instead of transparency (so dark icons on a light menu bar were never saved), pictures are re-taken when they no longer fit their icon, and capture requests queue instead of being dropped.
- The Left Wing no longer blinks out when the front app's menus are slow to read (last good width is reused); all accessibility calls time out after 0.5 s instead of ~6 s.
- Older scans finishing late no longer overwrite newer results.
- The "is the menu bar showing" check no longer counts Wingbar's own panel, and no longer treats the desktop as hidden when macOS reports icons as not drawn.
- Less work per redraw: monochrome app icons are built once per app, and "no saved picture" is remembered.

## 0.2.1: 2026-10-31

Arranging now works the way you'd expect: drag icons into the order you want, press **Apply**, and Wingbar moves the real icons in one pass, around any app that refuses to be moved. Scanning is also about 20× faster.

### Changed
- **Arrange, then Apply.** Dragging rows only edits a draft; *Apply* moves the real icons in one pass (with *Revert* to discard). The plan covers both sides of the line at once and moves as few icons as possible.
- **Icons that ignore moves** (e.g. Cloudflare WARP) are detected, tagged "Won't move", remembered, and the other icons are arranged around them. The Left Wing explains instead of trying to move them into view.

### Fixed
- **Arranging moves the real icons, always.** A move planner keeps the longest run of icons already in order and moves only the rest, each next to a neighbour whose edge is visible (so "Slack before WARP" becomes one move: WARP right of Slack). When both neighbours are under the notch, it rebuilds the rest of the order next to Wingbar's line instead of silently changing only the list.
- Both Arrange lists always show the real menu bar order; icons with no room at all are pinned at the top and can't be dragged. Each hidden row shows where it is now: in the menu bar, in the Left Wing, or no room.
- The menu bar list no longer empties while the screen is locked or a full-screen app is in front.
- Moves next to the notch are no longer reported as failed while macOS is still settling them; Apply judges by the final order.
- The menu bar counts as hidden when no icon is drawn (full-screen apps report the menu bar window anyway), so nothing moves then.
- Scanning is about 20× faster (3.5 s → 0.16 s first scan, ~13 ms after): apps are asked in parallel, and apps without menu bar icons are re-checked only every 30 s.
- Launch at login follows the app if it moves (e.g. into Applications); new `--launch-at-login` flag.

## 0.2.0: 2026-10-26

The first public release. Icons your MacBook's notch hides now appear in the free space on the other side of it, the **Left Wing**, looking and working like the real ones, and you can arrange both sides by drag and drop.

### Added
- **Left Wing:** icons macOS hides under the notch (or can't fit at all, or that sit behind Wingbar's closed line) appear in the free menu bar space left of the notch, as pictures of the real icons. It re-fits as the front app's menus change and hides over full-screen apps.
- **Opening hidden icons:** a native copy of the icon's menu under its Left Wing icon (read and pressed through Accessibility); an Accessibility press for popover apps; and a **move engine** that ⌘-drags icons which only open from their own icon into view, clicks them, and puts them back in their exact slot.
- **Arrange tab:** drag-and-drop lists of both sides that mirror the real menu bar; drop between them to show or hide an icon.
- **Customization:** icon size, spacing, position, order, gap after the app's menus, background, fallback icon style, shown always or on hover, overflow bar or list, optional notch hover, groups, per-icon rules, global shortcut, Wingbar icon style, scan frequency, and Left Wing mode.
- **Icon pictures:** capture once and reuse from disk (default), live, or off, with per-icon live pictures.
- **Spacing "Apply Now":** relaunches menu bar apps (after asking) so new spacing applies without logging out.
- App icon, main menu (⌘, ⌘Q ⌘W, copy/paste), click Wingbar's line to open or close Settings, Settings closes on a click elsewhere.

### Fixed
- Item matching survives the moment after the menu bar re-lays out, when window frames still report old positions.
- Item identities no longer include live titles such as "47%", so rules and groups stick.

## 0.1.0: 2026-10-26

### Added
- Menu bar sections with a divider: click the Wingbar icon to show or hide icons left of the line; optional always-hidden section; auto-hide.
- Right-click menu listing every icon not currently drawn, opened through Accessibility.
- Permission onboarding; Settings with General, Items, Spacing, Permissions and About.
- Phase 0 spike proving discovery, capture and activation on macOS 26 (`spike/`).
