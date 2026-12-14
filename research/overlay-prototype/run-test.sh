#!/bin/zsh
# Run prototype, capture external screenshots at phases, wait for self-exit.
# Usage: ./run-test.sh [tag]   (tag=${OVERLAY_LEVEL:-statusBar})
set -uo pipefail
cd "$(dirname "$0")"
TAG="${1:-${OVERLAY_LEVEL:-statusBar}}"
HERE="$(pwd)"
mkdir -p screenshots logs
LOG="$HERE/logs/run-$TAG.log"
SHOTDIR="$HERE/screenshots/$TAG"
mkdir -p "$SHOTDIR"
if [[ ! -x OverlayProto.app/Contents/MacOS/OverlayProto ]]; then ./build.sh || exit 1; fi
echo "== launch (direct exec, level=$TAG hold=11) log=$LOG shotdir=$SHOTDIR"
OVERLAY_LEVEL="$TAG" OVERLAY_HOLD=11 OVERLAY_LOG="$LOG" OVERLAY_SHOT_DIR="$SHOTDIR" \
  "$HERE/OverlayProto.app/Contents/MacOS/OverlayProto" >"$LOG.stdout" 2>&1 &
PID=$!
echo "pid=$PID"
# phase timings: glide 0-1.2, wave 1.2-2.8, say 2.8-5.5, hold >5.5 until 11
sleep 0.8;  screencapture -x "$SHOTDIR/ext-glide.png" 2>>"$LOG" || echo "screencapture glide failed $?"
sleep 1.6;  screencapture -x "$SHOTDIR/ext-wave.png" 2>>"$LOG" || echo "screencapture wave failed $?"
sleep 2.4;  screencapture -x "$SHOTDIR/ext-say.png" 2>>"$LOG" || echo "screencapture say failed $?"
sleep 2.0;  screencapture -x "$SHOTDIR/ext-hold.png" 2>>"$LOG" || echo "screencapture hold failed $?"
# wait for self exit (max ~8s more)
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
  kill -0 $PID 2>/dev/null || break
  sleep 0.5
done
if kill -0 $PID 2>/dev/null; then echo "still alive after hold, terminating $PID"; kill $PID; sleep 1; kill -9 $PID 2>/dev/null; else echo "exited on its own"; fi
wait $PID 2>/dev/null; echo "exit=$?"
echo "--- log ---"; cat "$LOG" 2>/dev/null; cat "$LOG.stdout" 2>/dev/null
echo "--- shots ---"; ls -lh "$SHOTDIR"
