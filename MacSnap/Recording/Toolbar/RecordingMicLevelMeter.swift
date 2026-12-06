import AVFoundation
import CoreMedia
import Foundation
import Observation
import Synchronization

/// Monitors live microphone input amplitude for the recording toolbar.
///
/// Only starts when microphone access is already `.authorized`, so opening the toolbar never
/// triggers a system permission prompt.
@Observable
final class RecordingMicLevelMeter {
    private(set) var level = 0.0

    @ObservationIgnored private var captureSession: AVCaptureSession?
    @ObservationIgnored private var activeDeviceID: String?
    @ObservationIgnored private var bridge: MicLevelCaptureBridge?
    @ObservationIgnored private var pollingTask: Task<Void, Never>?

    func update(isEnabled: Bool, deviceID: String?, isAuthorized: Bool) {
        guard isEnabled, isAuthorized else {
            stop()
            return
        }
        if captureSession != nil, activeDeviceID == deviceID {
            return
        }
        start(deviceID: deviceID)
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        captureSession?.stopRunning()
        captureSession = nil
        bridge = nil
        activeDeviceID = nil
        level = 0.0
    }

    private func start(deviceID: String?) {
        stop()
        guard MicrophonePermission.isAuthorized else { return }

        let device: AVCaptureDevice? = if let deviceID, !deviceID.isEmpty {
            AVCaptureDevice(uniqueID: deviceID) ?? AVCaptureDevice.default(for: .audio)
        } else {
            AVCaptureDevice.default(for: .audio)
        }
        guard let device, let input = try? AVCaptureDeviceInput(device: device) else {
            return
        }

        let session = AVCaptureSession()
        guard session.canAddInput(input) else { return }
        session.addInput(input)

        let output = AVCaptureAudioDataOutput()
        guard session.canAddOutput(output) else { return }

        let levelBridge = MicLevelCaptureBridge()
        let queue = DispatchQueue(label: "com.choiruladamm.macsnap.mic-level-meter", qos: .utility)
        output.setSampleBufferDelegate(levelBridge, queue: queue)
        session.addOutput(output)
        session.startRunning()

        captureSession = session
        bridge = levelBridge
        activeDeviceID = deviceID

        pollingTask = Task { [weak self, levelBridge] in
            while !Task.isCancelled {
                let sample = levelBridge.consumeLevel()
                if let self {
                    // Smooth decay so bars glide gently instead of jittering.
                    let smoothed = sample > self.level
                        ? self.level * 0.35 + sample * 0.65
                        : self.level * 0.72 + sample * 0.28
                    self.level = smoothed < 0.01 ? 0.0 : min(1.0, smoothed)
                }
                do {
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    break
                }
            }
        }
    }
}

private nonisolated final class MicLevelCaptureBridge: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, Sendable {
    private let latestLevel = Mutex<Double>(0.0)

    func consumeLevel() -> Double {
        latestLevel.withLock { current in
            let value = current
            current *= 0.8
            return value
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let averagePowerDB: Double = if let channel = connection.audioChannels.first {
            Double(channel.averagePowerLevel)
        } else {
            -60.0
        }
        // Map -52 dB ... -6 dB into 0 ... 1.
        let normalized = min(max((averagePowerDB + 52.0) / 46.0, 0.0), 1.0)
        latestLevel.withLock { $0 = max($0 * 0.5, normalized) }
    }
}
