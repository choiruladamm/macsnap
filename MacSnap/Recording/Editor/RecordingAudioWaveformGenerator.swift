import AVFoundation
import CoreMedia
import Foundation

/// Extracts a normalized amplitude envelope (`0.0...1.0`) from all audio tracks of a recording off the main actor.
nonisolated enum RecordingAudioWaveformGenerator {
    @concurrent
    static func generate(
        for url: URL,
        bucketCount: Int = 160
    ) async -> [Float] {
        guard bucketCount > 0 else { return [] }

        let asset = AVURLAsset(url: url)
        guard let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
              !audioTracks.isEmpty else {
            return []
        }

        guard let duration = try? await asset.load(.duration),
              duration.isValid,
              !duration.isIndefinite,
              duration.seconds.isFinite,
              duration.seconds > 0 else {
            return []
        }

        guard let reader = try? AVAssetReader(asset: asset) else {
            return []
        }

        let targetSampleRate = 8_000.0
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        // Mix all audio tracks (e.g., separate system audio + microphone tracks) into one mono envelope.
        let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: outputSettings)
        output.alwaysCopiesSampleData = false

        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let estimatedTotalSamples = max(bucketCount, Int((duration.seconds * targetSampleRate).rounded()))

        var peaks = [Float](repeating: 0.0, count: bucketCount)
        var sampleScratch: [Float] = []
        var sampleIndex = 0

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return []
            }

            let finished: Bool = autoreleasepool {
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    return true
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return false
                }

                let floatCount = copyFloatSamples(from: blockBuffer, into: &sampleScratch)
                guard floatCount > 0 else {
                    return false
                }

                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let bufferStartSample: Int = if pts.isValid, !pts.isIndefinite, pts.seconds.isFinite, pts.seconds >= 0 {
                    Int((pts.seconds * targetSampleRate).rounded())
                } else {
                    sampleIndex
                }

                for i in 0..<floatCount {
                    let bucket = min(bucketCount - 1, ((bufferStartSample + i) * bucketCount) / estimatedTotalSamples)
                    let magnitude = abs(sampleScratch[i])
                    if magnitude.isFinite, magnitude > peaks[bucket] {
                        peaks[bucket] = magnitude
                    }
                }
                sampleIndex += floatCount
                return false
            }

            if finished {
                break
            }
        }

        guard !Task.isCancelled, reader.status == .completed, sampleIndex > 0 else {
            return []
        }

        let maxPeak = peaks.max() ?? 0.0
        guard maxPeak > 0.0005 else {
            return [Float](repeating: 0.04, count: bucketCount)
        }

        let normalizer = max(maxPeak, 0.05)
        return peaks.map { min(max($0 / normalizer, 0.03), 1.0) }
    }

    /// Copies Float32 PCM samples from any contiguous or non-contiguous `CMBlockBuffer` into `scratch`.
    static func copyFloatSamples(from blockBuffer: CMBlockBuffer, into scratch: inout [Float]) -> Int {
        let byteLength = CMBlockBufferGetDataLength(blockBuffer)
        let floatCount = byteLength / MemoryLayout<Float>.stride
        guard floatCount > 0 else { return 0 }

        if scratch.count < floatCount {
            scratch = [Float](repeating: 0.0, count: floatCount)
        }

        let copyByteCount = floatCount * MemoryLayout<Float>.stride
        let status = scratch.withUnsafeMutableBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kCMBlockBufferBadPointerParameterErr
            }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: copyByteCount,
                destination: baseAddress
            )
        }
        return status == kCMBlockBufferNoErr ? floatCount : 0
    }
}
