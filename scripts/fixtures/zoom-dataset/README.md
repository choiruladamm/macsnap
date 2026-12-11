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

## Baseline (main at 8116d9d, zoom 1.8×, medium)

| File | Follow zoomed | Clicks zoomed | Follow cursor off frame | Clicks cursor off frame | Follow moves/min | Clicks moves/min |
|---|---|---|---|---|---|---|
| 01 | 92% | 57% | 8% | 8% | 3.1 | 15.6 |
| 02 | 91% | 52% | 9% | 0% | 3.6 | 7.3 |
| 03 | 94% | 51% | 0% | 0% | 2.5 | 14.8 |
| 04 | 93% | 47% | 0% | 5% | 15.1 | 16.5 |
| 05 | 92% | 73% | 7% | 0% | 3.5 | 3.5 |
| 06 | 18% | 11% | 0% | 0% | 4.3 | 4.3 |
| 07 | 93% | 61% | 0% | 0% | 7.6 | 13.6 |
| 08 | 46% | 17% | 0% | 0% | 12.5 | 6.2 |
| 09 | 0% | 0% | – | – | 0 | 0 |
| 10 | 44% | 33% | 0% | 0% | 7.5 | 6.4 |

"Cursor off frame" counts 60 Hz ticks while zoomed in where the cursor sits outside the camera rect.
