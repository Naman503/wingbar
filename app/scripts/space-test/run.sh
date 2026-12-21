#!/bin/sh
# Automated Space-switch and full-screen-reveal test for the Left Wing.
# Takes over the keyboard and pointer for ~30 s: don't use the Mac meanwhile.
# Needs Accessibility for the terminal running it, Mission Control's
# Control+arrow shortcuts, and at least one desktop and one full-screen app.
#   scripts/space-test/run.sh L L L R R R   (L/R = switch one Space left/right,
#   BR/BL = a trackpad swipe right/left that bounces back; NOREVEAL=1 skips reveals)
# Prints, for every Space change and reveal, how long after the native bar the
# Left Wing appeared, plus any FLICKER (off/on while the bar shows) or GHOST
# (shown without the bar).
set -e
dir=$(cd "$(dirname "$0")" && pwd)
out=${TMPDIR:-/tmp}/wingbar-space-test
mkdir -p "$out" && cd "$out"
swiftc -O -o drive "$dir/drive.swift"
./drive "${@:-L R}" > /dev/null
python3 "$dir/analyze.py" run.csv
