# Wingbar: notes for working on it

- **Check:** `cd app && swift build && swift test` (37 tests in WingbarCore).
- **Build, sign, install:** `cd app && SIGN_IDENTITY=EF76C3B37CC3CB35656A065E38DD12C5444E2B5F scripts/bundle.sh release`,
  then quit Wingbar, `ditto build/Wingbar.app /Applications/Wingbar.app`, `open /Applications/Wingbar.app`.
- **Left Wing show/hide timing:** `app/scripts/space-test/run.sh L L L R R R` drives Space switches and
  full-screen reveals and reports how late the Left Wing is vs the native bar, flickers and ghosts. It takes
  over the screen for ~30 s, so ask the user first. Logs: `~/Library/Logs/Wingbar/wing.log`.
- **Show/hide design (0.3.0):** one state (`autoHiding` = this Space is full screen, `menuBarVisible` = bar
  drawn), applied by `applyVisibility()`; both Left Wings always hold the icons. Bar shown/hidden comes from
  window-server events 815/816 on the menu bar's windows; Space changes from 1401 (end of a swipe). Timers
  are only a backup. See `WindowServerEvents.swift`.
