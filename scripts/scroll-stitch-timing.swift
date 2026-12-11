import Foundation

// Optimized (-O) timing run for the scroll stitcher (#95): 30 frames of 2880×1800 must stitch in
// under 1 s on Apple silicon, with the expected delta (as the UI passes it) and, for the dense page,
// without it (the full-search fallback). Built and run by scripts/run-recording-core-tests.sh.

@main
struct ScrollStitchTimingRunner {
    static func main() {
        var failed = false
        for (sparse, hinted) in [(false, true), (true, true), (false, false)] {
            let timing = measureScrollStitch30Frames(sparse: sparse, hinted: hinted)
            let label = (sparse ? "sparse" : "dense") + (hinted ? "" : " no hint")
            let ok = timing.appendedAll && timing.stitchedHeight == timing.expectedHeight && timing.seconds < 1.0
            print("  #95 -O \(label): 30 frames 2880x1800 -> \(timing.stitchedHeight) px in \(String(format: "%.3f", timing.seconds)) s \(ok ? "ok" : "FAIL")")
            failed = failed || !ok
        }
        exit(failed ? 1 : 0)
    }
}
