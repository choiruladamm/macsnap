#!/bin/bash
# usage: run.sh <name> <follow|clicks> <steps-file> [startX startY]
set -e
D=$(dirname "$0"); APP=/Users/choiruladam/Documents/development/swe/swift/macsnap/build/Build/Products/Debug/MacSnap.app
OUT=$D/out; mkdir -p $OUT
defaults write com.choiruladamm.macsnap recordingZoomStyle -string "$2"
echo "move ${4:-1250} ${5:-820} 0.6" | $D/drive
before=$(ls -t ~/Pictures/MacSnap/*.events.json | head -1)
open -a "$APP" "macsnap://record-screen"
sleep 4.5
$D/drive < "$3"
open -a "$APP" "macsnap://stop-recording"
for i in $(seq 1 30); do sleep 1; after=$(ls -t ~/Pictures/MacSnap/*.events.json | head -1); [ "$after" != "$before" ] && break; done
[ "$after" = "$before" ] && { echo "NO NEW LOG"; exit 1; }
sleep 1
cp "$after" "$OUT/$1.events.json"
echo "$1 <- $(basename "$after")"
sleep 1.5
if $D/ax MacSnap 1 | grep -q "Recording saved"; then echo "move 1200 859 0.3
click" | $D/drive; sleep 0.4; osascript -e 'tell application "System Events" to key code 53'; sleep 0.8; fi
