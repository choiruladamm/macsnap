# Zoom dataset

Ten full-screen MacSnap recordings (2940×1912, 2026-12-11) used to measure and tune the zoom planner (#121). Only the `.events.json` logs live here; the MP4 masters stay in the local capture folder.

Input was driven by `driver/drive.swift`: minimum-jerk cursor moves along slightly curved paths, overshoot and correction on long moves, small hand drift while idle, and per-character typing with irregular gaps. Each recording was started with `macsnap://record-screen` and stopped with `macsnap://stop-recording` through `driver/run.sh`. The steps for each recording are in `driver/NN*.steps`.

| File | Style at record | Purpose | Duration | Notes |
|---|---|---|---|---|
| 01-follow-settings-tour | Follow | System Settings: open 5 panes from the sidebar, scroll pane content | 38 s | |
| 02-follow-finder-organize | Follow | Finder: drag files into folders, double-click a folder, Back | 33 s | Third drag missed its folder |
| 03-follow-web-read-scroll | Follow | Read a long Wikipedia article with scroll bursts, click a link | 49 s | Link click did not navigate |
| 04-follow-cross-screen-jumps | Follow | Dock, menu bar menus, screen corners, Finder items | 44 s | |
| 05-follow-small-control-drags | Follow | Sliders and checkboxes on a settings page (`driver/controls.html`) | 34 s | |
| 06-clicks-notes-typing | Clicks only | TextEdit: click, type paragraphs with pauses, click to insert | 84 s | |
| 07-clicks-context-menus | Clicks only | Right-click context menus and menu bar menus in Finder | 40 s | |
| 08-clicks-narration-pauses | Clicks only | Cursor parked 7–9 s between single actions | 38 s | Link click did not navigate |
| 09-clicks-keyboard-only | Clicks only | Address bar, find in page, Space to page down, Back, all by keyboard | 47 s | No mouse events at all |
| 10-clicks-form-fill | Clicks only | Fill a form (`driver/form.html`), choose from a pop-up, submit | 56 s | |

**Key timing is missing in every log** (`keyTimingEnabled: false`): Input Monitoring was not granted to the Debug build. Typing shows up only as clicks plus a parked cursor. Re-record 06, 09 and 10 once it is granted.

The zoom style at record time does not change the log; `scripts/zoom-metrics.swift` plans every log under both styles.

## Metrics (zoom 1.8×, medium)

`scripts/zoom-metrics.swift` prints, per log and style: zoomed share of the recording, camera moves per minute (every zoom-in, pan and zoom-out counts), cursor off frame while zoomed (60 Hz ticks where the cursor sits outside the camera rect), clicks outside the camera rect at the moment of the click, mean hold from the last action to each zoom-out, and pumps (full-frame stretches under 1 s between two zoomed stretches).

Before is main at 8116d9d; after is #127 (planner logic: motion never opens a Follow zoom, ~1.2 s hold, smaller bridges, anti-pump pass, double-click and right-click framing, Clicks only keeps the cursor).

| File | Follow zoomed | Clicks zoomed | Follow cursor off frame | Clicks cursor off frame | Follow moves/min | Clicks moves/min | Follow mean hold | Clicks mean hold | Clicks outside frame (F/C) |
|---|---|---|---|---|---|---|---|---|---|
| 01 | 92% → 59% | 57% → 48% | 8% → 0% | 8% → 1% | 3.1 → 15.6 | 15.6 → 17.2 | 6.40s → 1.87s | 1.40s → 0.98s | 0/0 → 0/0 |
| 02 | 91% → 59% | 52% → 53% | 9% → 0% | 0% → 2% | 3.6 → 3.6 | 7.3 → 9.1 | 6.73s → 1.13s | 1.08s → 0.88s | 0/0 → 0/0 |
| 03 | 94% → 48% | 51% → 47% | 0% → 0% | 0% → 0% | 2.5 → 14.8 | 14.8 → 14.8 | 5.01s → 1.19s | 1.56s → 1.19s | 0/0 → 0/0 |
| 04 | 93% → 48% | 47% → 48% | 0% → 0% | 5% → 4% | 15.1 → 12.3 | 16.5 → 13.7 | 10.53s → 1.12s | 1.28s → 1.12s | 0/0 → 0/0 |
| 05 | 92% → 72% | 73% → 61% | 7% → 0% | 0% → 0% | 3.5 → 3.5 | 3.5 → 10.6 | 4.68s → 1.13s | 1.73s → 0.87s | 0/0 → 0/0 |
| 06 | 18% → 9% | 11% → 9% | 0% → 0% | 0% → 0% | 4.3 → 4.3 | 4.3 → 4.3 | 1.91s → 1.11s | 1.58s → 1.11s | 0/0 → 0/0 |
| 07 | 93% → 60% | 61% → 61% | 0% → 0% | 0% → 3% | 7.6 → 10.6 | 13.6 → 12.1 | 4.35s → 1.40s | 1.59s → 1.51s | 0/0 → 0/0 |
| 08 | 46% → 18% | 17% → 13% | 0% → 0% | 0% → 0% | 12.5 → 6.2 | 6.2 → 6.2 | 2.89s → 1.89s | 1.75s → 1.15s | 0/0 → 0/0 |
| 09 | 0% → 0% | 0% → 0% | – → – | – → – | 0.0 → 0.0 | 0.0 → 0.0 | – → – | – → – | 0/0 → 0/0 |
| 10 | 44% → 22% | 33% → 22% | 0% → 0% | 0% → 0% | 7.5 → 10.7 | 6.4 → 10.7 | 3.09s → 1.10s | 1.71s → 1.08s | 0/0 → 0/0 |

Follow median zoomed: 91.5% → 53.5%. Clicks only keeps the cursor in frame for ≥ 96% of zoomed time on every log. No pumps (under 1 s of full frame) in either style. Moves per minute rise on some logs because one long Follow zoom now becomes several short ones (each adds a zoom-in and a zoom-out).
