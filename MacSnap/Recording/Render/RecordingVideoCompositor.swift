import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
import Synchronization

/// Custom `AVVideoCompositing` rendering auto-zoom camera transforms, vector cursor overlays,
/// click ripples, and optional frame presentation off the main actor.
///
/// Works identically for both offline export and F8c live preview (`AVPlayerItem.videoComposition`).
/// Uses `cacheIntermediates: false` + per-frame `autoreleasepool` to keep RSS flat across long exports.
///
/// Decodes source frames as BGRA (the decoder's color handling, kept identical for preview, GIF and MP4)
/// and queues each frame's GPU render without blocking on it, so CPU frame setup, GPU compositing and the
/// reader/encoder overlap. This class outputs BGRA (preview, GIF); `RecordingVideoCompositorYUV` outputs
/// encoder-native 4:2:0 for MP4 export so the encoder skips a BGRA→YUV pass (#106).
///
/// Decoding 4:2:0 and letting Core Image convert shifted saturated Display P3 colors, so decode stays BGRA.
/// Frames are read and written in the source's tagged color space (compositing itself runs in the sRGB
/// working space), so video pixels keep their values (#116).
nonisolated class RecordingVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    // Safety invariant for `@unchecked Sendable`:
    // - `ciContext`, `colorSpace`, `frameRenderer`, and `renderQueue` are immutable thread-safe components.
    // - `activeCancelCount` is guarded by `Synchronization.Mutex`.
    // - `renderContext` is accessed exclusively on `renderQueue`.
    // - `completionQueue` only waits on immutable `CIRenderTask`s and finishes their requests.

    private enum CompositorError: LocalizedError {
        case invalidInstruction
        case missingSourceFrame
        case pixelBufferAllocationFailed

        var errorDescription: String? {
            switch self {
            case .invalidInstruction: "Invalid video composition instruction."
            case .missingSourceFrame: "Could not read source video frame."
            case .pixelBufferAllocationFailed: "Could not allocate output pixel buffer."
            }
        }
    }

    /// Pixel format the compositor asks the decoder for.
    class var sourcePixelFormat: OSType { kCVPixelFormatType_32BGRA }

    /// Pixel format of composed output frames.
    class var outputPixelFormat: OSType { kCVPixelFormatType_32BGRA }

    /// Metal-compatible pixel buffer attributes for `format`.
    static func pixelBufferAttributes(_ format: OSType) -> [String: any Sendable] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: Int(format),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        Self.pixelBufferAttributes(Self.sourcePixelFormat)
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        Self.pixelBufferAttributes(Self.outputPixelFormat)
    }

    /// A started GPU render and its destination buffer.
    /// Safety invariant for `@unchecked Sendable`: built on `renderQueue`, then handed to
    /// `completionQueue` exactly once; `renderQueue` never touches the task or buffer again.
    private struct PendingFrame: @unchecked Sendable {
        let task: CIRenderTask
        let buffer: CVPixelBuffer
    }

    private let renderQueue = DispatchQueue(
        label: "com.choiruladamm.macsnap.recording.compositor",
        qos: .userInitiated
    )
    private let completionQueue = DispatchQueue(
        label: "com.choiruladamm.macsnap.recording.compositor-complete",
        qos: .userInitiated
    )
    private let ciContext: CIContext
    private let colorSpace: CGColorSpace
    private let frameRenderer = RecordingFrameRenderer()
    private let activeCancelCount = Mutex<Int>(0)
    private var renderContext: AVVideoCompositionRenderContext?

    override init() {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.colorSpace = sRGB

        let options: [CIContextOption: Any] = [
            .cacheIntermediates: false,
            .workingColorSpace: sRGB,
            .outputColorSpace: sRGB,
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
        super.init()
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        renderQueue.sync {
            self.renderContext = newRenderContext
        }
    }

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        renderQueue.async { [weak self] in
            autoreleasepool {
                guard let self else {
                    asyncVideoCompositionRequest.finishCancelledRequest()
                    return
                }
                if self.activeCancelCount.withLock({ $0 > 0 }) {
                    asyncVideoCompositionRequest.finishCancelledRequest()
                    return
                }

                guard let instruction = asyncVideoCompositionRequest.videoCompositionInstruction
                        as? RecordingVideoCompositionInstruction else {
                    asyncVideoCompositionRequest.finish(with: CompositorError.invalidInstruction)
                    return
                }

                guard let sourceBuffer = asyncVideoCompositionRequest.sourceFrame(byTrackID: instruction.sourceTrackID) else {
                    asyncVideoCompositionRequest.finish(with: CompositorError.missingSourceFrame)
                    return
                }

                let activeContext = self.renderContext ?? asyncVideoCompositionRequest.renderContext
                guard let outputBuffer = activeContext.newPixelBuffer() else {
                    asyncVideoCompositionRequest.finish(with: CompositorError.pixelBufferAllocationFailed)
                    return
                }

                let compositionTime = asyncVideoCompositionRequest.compositionTime
                let timeSeconds = (compositionTime.isValid && compositionTime.seconds.isFinite)
                    ? max(0.0, compositionTime.seconds)
                    : 0.0

                // Read the source in its own color space and write the output in it too, tagged the same
                // (Core Image composites in its sRGB working space in between).
                // Preview and GIF then show video pixels unchanged, and the MP4 writer converts from these tags
                // to its BT.709 file tags. Writing sRGB-encoded values under BT.709 tags brightened midtones (#116).
                let sourceImage = CIImage(cvPixelBuffer: sourceBuffer)
                let frameSpace = sourceImage.colorSpace ?? self.colorSpace
                let outputImage = self.frameRenderer.renderFrame(
                    sourceImage: sourceImage,
                    at: timeSeconds,
                    plan: instruction.renderPlan
                )

                let outputBounds = CGRect(origin: .zero, size: instruction.renderPlan.outputSize)
                // Only color tags, not the source's size-specific aperture/aspect tags. Frames of untagged files
                // usually still carry VideoToolbox's guessed tags, so the sRGB/709 fallbacks only apply when
                // Core Image can't derive a color space at all.
                let hasSpace = sourceImage.colorSpace != nil
                for (key, fallback) in [
                    (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                    (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB),
                    (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
                ] {
                    let value = hasSpace ? CVBufferCopyAttachment(sourceBuffer, key, nil) ?? fallback : fallback
                    CVBufferSetAttachment(outputBuffer, key, value, .shouldPropagate)
                }
                let destination = CIRenderDestination(pixelBuffer: outputBuffer)
                destination.colorSpace = frameSpace
                let task: CIRenderTask
                do {
                    task = try self.ciContext.startTask(
                        toRender: outputImage,
                        from: outputBounds,
                        to: destination,
                        at: .zero
                    )
                } catch {
                    asyncVideoCompositionRequest.finish(with: error)
                    return
                }

                // Wait for the GPU off `renderQueue` so the next frame's setup overlaps this render.
                let pending = PendingFrame(task: task, buffer: outputBuffer)
                self.completionQueue.async {
                    do {
                        _ = try pending.task.waitUntilCompleted()
                        asyncVideoCompositionRequest.finish(withComposedVideoFrame: pending.buffer)
                    } catch {
                        asyncVideoCompositionRequest.finish(with: error)
                    }
                }
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        activeCancelCount.withLock { $0 += 1 }
        // Drain any already-enqueued blocks on renderQueue before allowing future requests.
        renderQueue.sync {
            activeCancelCount.withLock { $0 = max(0, $0 - 1) }
        }
        // Renders already started on the GPU finish here, so none completes after cancel returns.
        completionQueue.sync {}
    }
}

/// MP4 export compositor: composes straight into encoder-native 4:2:0 video-range YCbCr (#106).
nonisolated final class RecordingVideoCompositorYUV: RecordingVideoCompositor, @unchecked Sendable {
    override class var outputPixelFormat: OSType { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
}
