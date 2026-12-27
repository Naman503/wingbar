# Wingbar: notes for working on it

- **Check:** `cd app && swift build && swift test` (58 tests in WingbarCore).
- **Build, sign, install:** `cd app && SIGN_IDENTITY=EF76C3B37CC3CB35656A065E38DD12C5444E2B5F scripts/bundle.sh release`,
  then quit Wingbar, `ditto build/Wingbar.app /Applications/Wingbar.app`, `open /Applications/Wingbar.app`.
- **Screenshot shelf check:** `Wingbar --check-shelf=<folder of copied screenshots>` (`cp -p` keeps the mark macOS
  puts on them) tries it out of sight, leaves the clipboard and settings alone, and writes pictures to
  `<folder>/check`. Real drags and the notch hover need a person.
  `--only-mac` tries just the Mac tab: it reads this Mac, but stops and clears only what it made itself.
- **"The shelf doesn't show":** look in `~/Library/Logs/Wingbar/shelf.log` first: each new screenshot, and each time a
  panel wasn't really on screen and was replaced. One kept for hours once stopped being drawn while the rest still
  worked, so the shelf uses a new panel each time it appears (`isReallyShown` asks the window server).
- **What it costs:** in full screen with the bar hidden it should be close to nothing: no icon scans (`isBarAway`), no
  pointer monitor, no questions to the front app, a look every 3 s as a backup. Measure with `proc_pid_rusage`
  (CPU, wake-ups) over 10 s windows, not with `top`. The shelf's movements go through `Motion` (120 frames a second,
  played outside Wingbar's process); don't animate frames with `animator()`, which stutters on a busy Mac.
- **Left Wing show/hide timing:** `app/scripts/space-test/run.sh L L L R R R` drives Space switches and
  full-screen reveals and reports how late the Left Wing is vs the native bar, flickers and ghosts. It takes
  over the screen for ~30 s, so ask the user first. Logs: `~/Library/Logs/Wingbar/wing.log`.
- **Show/hide design (0.3.0):** one state (`autoHiding` = this Space is full screen, `menuBarVisible` = bar
  drawn), applied by `applyVisibility()`; both Left Wings always hold the icons. Bar shown/hidden comes from
  window-server events 815/816 on the menu bar's windows; Space changes from 1401 (end of a swipe). Timers
  are only a backup. See `WindowServerEvents.swift`.
- **During Space swipes the Dock draws copies of Wingbar's own panels** at the menu bar's level (owner "Dock").
  They are not the menu bar: never count them, in the app or in the test. Between full-screen apps macOS shows
  no status icons at all. In full screen "the bar is showing" means `MenuBarState.barInPlace()`.
- After restarting Wingbar in full screen, give it ~10 s before testing: it reads the icons once by position
  (`rescan`'s `early`), and properly at the first reveal.
- The shelf keeps an invisible window exactly over the notch, always on screen at full opacity: not the Left Wing.
