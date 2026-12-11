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
/// Works identically for both offline export (`AVAssetExportSession`) and F8c live preview
/// (`AVPlayerItem.videoComposition`). Uses `cacheIntermediates: false` + per-frame `autoreleasepool`
/// to keep RSS flat across long 1080p60 exports.
nonisolated class RecordingVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    // Safety invariant for `@unchecked Sendable`:
    // - `ciContext`, `colorSpace`, `frameRenderer`, and `renderQueue` are immutable thread-safe components.
    // - `activeCancelCount` is guarded by `Synchronization.Mutex`.
    // - `renderContext` is accessed exclusively on `renderQueue`.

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
    static let sourcePixelBufferFormat: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    let sourcePixelBufferAttributes: [String: any Sendable]? = RecordingVideoCompositor.sourcePixelBufferFormat

    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    private let renderQueue = DispatchQueue(
        label: "com.choiruladamm.macsnap.recording.compositor",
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

                let sourceImage = CIImage(cvPixelBuffer: sourceBuffer)
                let outputImage = self.frameRenderer.renderFrame(
                    sourceImage: sourceImage,
                    at: timeSeconds,
                    plan: instruction.renderPlan
                )

                let outputBounds = CGRect(origin: .zero, size: instruction.renderPlan.outputSize)
                self.ciContext.render(
                    outputImage,
                    to: outputBuffer,
                    bounds: outputBounds,
                    colorSpace: self.colorSpace
                )

                asyncVideoCompositionRequest.finish(withComposedVideoFrame: outputBuffer)
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        activeCancelCount.withLock { $0 += 1 }
        // Drain any already-enqueued blocks on renderQueue before allowing future requests.
        renderQueue.sync {
            activeCancelCount.withLock { $0 = max(0, $0 - 1) }
        }
    }
}
