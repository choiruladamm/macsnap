import AVFoundation
import CoreMedia
import Foundation
import Observation
import Synchronization

/// Monitors live microphone input amplitude for the recording toolbar.
///
/// Only starts when microphone access is already `.authorized`, so opening the toolbar never
/// triggers a system permission prompt. Blocking `AVCaptureSession` start/stop calls run on a
/// dedicated serial queue off the main actor.
@Observable
final class RecordingMicLevelMeter {
    private(set) var level = 0.0

    @ObservationIgnored var onLevelSample: ((Double) -> Void)?
    @ObservationIgnored private let worker = MicLevelSessionWorker()
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var activeDeviceID: String?
    @ObservationIgnored private var pollingTask: Task<Void, Never>?

    func update(isEnabled: Bool, deviceID: String?, isAuthorized: Bool) {
        guard isEnabled, isAuthorized else {
            stop()
            return
        }
        if isRunning, activeDeviceID == deviceID {
            return
        }
        start(deviceID: deviceID)
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        isRunning = false
        activeDeviceID = nil
        level = 0.0
        worker.stop()
    }

    private func start(deviceID: String?) {
        pollingTask?.cancel()
        pollingTask = nil
        guard MicrophonePermission.isAuthorized else {
            stop()
            return
        }

        isRunning = true
        activeDeviceID = deviceID
        let bridge = worker.start(deviceID: deviceID)

        pollingTask = Task { [weak self, bridge] in
            while !Task.isCancelled {
                let sample = bridge.consumeLevel()
                if let self {
                    // Smooth decay so bars glide gently instead of jittering.
                    let smoothed = sample > self.level
                        ? self.level * 0.35 + sample * 0.65
                        : self.level * 0.72 + sample * 0.28
                    self.level = smoothed < 0.01 ? 0.0 : min(1.0, smoothed)
                    self.onLevelSample?(sample)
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

/// Owns `AVCaptureSession` creation, `startRunning()`, and `stopRunning()` strictly on a dedicated
/// serial queue so blocking AVFoundation calls never stall the main actor or cooperative pool.
///
/// Safety invariant for `@unchecked Sendable`: `captureSession` is read and mutated exclusively on
/// `sessionQueue`; `generation` is synchronized via `Mutex`. Removal plan: replace with a custom
/// serial-queue actor executor once `AVCaptureSession` adopts `Sendable`.
private nonisolated final class MicLevelSessionWorker: @unchecked Sendable {
    private let sessionQueue = DispatchQueue(label: "com.choiruladamm.macsnap.mic-level-session", qos: .utility)
    private let sampleQueue = DispatchQueue(label: "com.choiruladamm.macsnap.mic-level-samples", qos: .utility)
    private let generation = Mutex<UInt64>(0)
    private var captureSession: AVCaptureSession?

    func start(deviceID: String?) -> MicLevelCaptureBridge {
        let token = generation.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        let bridge = MicLevelCaptureBridge()
        sessionQueue.async { [self] in
            self.stopSessionOnQueue()
            guard self.generation.withLock({ $0 == token }) else { return }

            let resolvedID = RecordingAudioInputDevice.resolvedCaptureDeviceID(for: deviceID)
            let device: AVCaptureDevice? = if let resolvedID {
                AVCaptureDevice(uniqueID: resolvedID) ?? AVCaptureDevice.default(for: .audio)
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
            output.setSampleBufferDelegate(bridge, queue: self.sampleQueue)
            session.addOutput(output)

            guard self.generation.withLock({ $0 == token }) else { return }
            self.captureSession = session
            session.startRunning()

            // If stop() or a newer start() arrived while startRunning() was executing, tear down immediately.
            if !self.generation.withLock({ $0 == token }) {
                self.stopSessionOnQueue()
            }
        }
        return bridge
    }

    func stop() {
        generation.withLock { $0 &+= 1 }
        sessionQueue.async { [self] in
            self.stopSessionOnQueue()
        }
    }

    private func stopSessionOnQueue() {
        if let session = captureSession {
            session.stopRunning()
            captureSession = nil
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
