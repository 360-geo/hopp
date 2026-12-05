import AVFoundation
import UIKit

/// The camera in a call: frames for the engine, upright (portrait), from
/// the front or the back camera. iOS stops it while the app is in the
/// background and starts it again when it's back.
final class CameraCapture: NSObject, @unchecked Sendable {
    /// Each frame, as it comes (on the capture queue), with when it was
    /// captured, in microseconds.
    var onFrame: (@Sendable (CVPixelBuffer, Int64) -> Void)?

    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "nl.360geo.hopp.camera")
    private var input: AVCaptureDeviceInput?
    private(set) var position: AVCaptureDevice.Position = .front

    override init() {
        super.init()
        // The call's audio session is CallKit's; the camera leaves it alone.
        session.automaticallyConfiguresApplicationAudioSession = false
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
    }

    static func allowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    /// Starts the camera on `position`; false when there's no such camera.
    func start(_ position: AVCaptureDevice.Position) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                let ok = self.configure(position)
                if ok, !self.session.isRunning { self.session.startRunning() }
                continuation.resume(returning: ok)
            }
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    /// Front to back, or back to front.
    func flip() async -> Bool {
        await start(position == .front ? .back : .front)
    }

    /// On the capture queue.
    private func configure(_ position: AVCaptureDevice.Position) -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device)
        else { return false }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if let old = self.input { session.removeInput(old) }
        guard session.canAddInput(input) else {
            if let old = self.input { session.addInput(old) }
            return false
        }
        session.addInput(input)
        self.input = input
        self.position = position
        if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
        if !session.outputs.contains(output), session.canAddOutput(output) { session.addOutput(output) }
        if let connection = output.connection(with: .video) {
            // Upright: the desktop app shows frames as they come.
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            // The others see us as we are, not mirrored.
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        return true
    }
}

extension CameraCapture: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let captured = CMTimeConvertScale(
            CMSampleBufferGetPresentationTimeStamp(sampleBuffer), timescale: 1_000_000, method: .default)
        onFrame?(pixelBuffer, captured.value)
    }
}
