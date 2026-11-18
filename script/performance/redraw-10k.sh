#!/usr/bin/env bash
# The main-thread cost of one full redraw of the archive pane with 10,000 synthetic songs, PASS or FAIL
# against the frame budget (default 8 ms, which keeps 120 Hz; 16 ms keeps 60 Hz).
#
#   script/performance/redraw-10k.sh [--target-ms 8] [--interactions] [--background] [other archive-redraw.swift arguments]
#
# --background keeps the benchmark window inactive, so the run does not take the front from the app in use.
#
# Prepares its data once, under bakeoff-data/10k/ (gitignored), and never reads a real archive: the
# synthetic archive (script/bakeoff/generate_synthetic_archive.py) and a database seeded with workflow
# stages, notes and history (script/bakeoff/seed-history.swift), so the board's lanes fill as in a real
# archive. The measurement copies that database and scans the archive into a temporary folder.
# Run it from Terminal.app for numbers you compare: other work on the Mac changes them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
DATA="$ROOT/bakeoff-data/10k"
ARCHIVE="$DATA/CubaseArchive"
SEEDED="$DATA/redraw-seeded.sqlite"
if [[ ! -d "$ARCHIVE" ]]; then
  # The generator refuses an existing folder, and bakeoff-data/10k/ may already hold other data.
  GENERATED="$ROOT/bakeoff-data/10k-generating"
  [[ ! -e "$GENERATED" ]] || { echo "redraw-10k: $GENERATED is in the way (an interrupted run?); move it to the Trash" >&2; exit 2; }
  mkdir -p "$DATA"
  /usr/bin/python3 -I script/bakeoff/generate_synthetic_archive.py --songs 10000 --out "$GENERATED" >&2
  mv "$GENERATED/CubaseArchive" "$ARCHIVE"
  rmdir "$GENERATED"
fi
if [[ ! -f "$SEEDED" ]]; then
  swift build -c release --target NikoMusicCore >&2
  BIN_DIR="$(swift build -c release --show-bin-path)"
  # Two SwiftPM layouts: one module object, or NikoMusicCore.build/*.o.
  OBJECTS=("$BIN_DIR"/NikoMusicCore.o)
  [[ -f "${OBJECTS[0]}" ]] || OBJECTS=("$BIN_DIR"/NikoMusicCore.build/*.o)
  mkdir -p .build/performance-startup
  xcrun swiftc -O -parse-as-library -I "$BIN_DIR/Modules" -I "$BIN_DIR" \
    script/bakeoff/seed-history.swift "${OBJECTS[@]}" -lsqlite3 -o .build/performance-startup/seed-history
  .build/performance-startup/seed-history --archive "$ARCHIVE" --database "$SEEDED.partial" >&2
  # SQLite's side files move with the database.
  for suffix in -wal -shm ""; do
    if [[ -e "$SEEDED.partial$suffix" ]]; then mv "$SEEDED.partial$suffix" "$SEEDED$suffix"; fi
  done
fi
exec script/benchmark_archive_startup.sh redraw --archive "$ARCHIVE" --database "$SEEDED" "$@"
