import AVFoundation
import SwiftUI
import UIKit

/// The others' video frames, from the engine (`VideoSink`), to the views
/// that show each track. Frames come on the engine's threads.
final class VideoFrames: VideoSink, @unchecked Sendable {
    private let lock = NSLock()
    private var layers: [String: [WeakLayer]] = [:]

    private struct WeakLayer {
        weak var layer: AVSampleBufferDisplayLayer?
    }

    func show(_ trackId: String, on layer: AVSampleBufferDisplayLayer) {
        lock.lock()
        defer { lock.unlock() }
        layers[trackId, default: []].removeAll { $0.layer == nil || $0.layer === layer }
        layers[trackId, default: []].append(WeakLayer(layer: layer))
    }

    func onFrame(trackId: String, pixelBuffer: UInt64) {
        guard let pointer = UnsafeRawPointer(bitPattern: UInt(pixelBuffer)) else { return }
        // Ours now: the engine's frame is gone once this returns.
        let buffer = Unmanaged<CVPixelBuffer>.fromOpaque(pointer).takeUnretainedValue()
        lock.lock()
        let targets = layers[trackId]?.compactMap(\.layer) ?? []
        lock.unlock()
        guard !targets.isEmpty, let sample = Self.sample(buffer) else { return }
        DispatchQueue.main.async {
            for layer in targets {
                if layer.status == .failed { layer.flush() }
                layer.enqueue(sample)
            }
        }
    }

    /// A frame to show at once.
    private static func sample(_ buffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: buffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dictionary,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// A view that shows one track's frames.
final class VideoLayerView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

/// A teammate's camera or screen.
struct VideoView: UIViewRepresentable {
    let trackId: String
    let frames: VideoFrames
    /// Fill (cropped, for the square tiles), or fit (a screen, all of it).
    var fill = true

    func makeUIView(context: Context) -> VideoLayerView {
        let view = VideoLayerView()
        view.backgroundColor = .black
        view.displayLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        frames.show(trackId, on: view.displayLayer)
        return view
    }

    func updateUIView(_ view: VideoLayerView, context: Context) {}

    static func dismantleUIView(_ view: VideoLayerView, coordinator: ()) {
        view.displayLayer.flushAndRemoveImage()
    }
}

/// A screen, to look at closely: pinch to zoom, drag to move around.
struct ZoomableVideoView: UIViewRepresentable {
    let trackId: String
    let frames: VideoFrames

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.backgroundColor = .black
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.delegate = context.coordinator
        let video = VideoLayerView()
        video.displayLayer.videoGravity = .resizeAspect
        video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        video.frame = scroll.bounds
        scroll.addSubview(video)
        context.coordinator.video = video
        frames.show(trackId, on: video.displayLayer)
        // Double tap: in, or back out.
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var video: VideoLayerView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { video }

        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard let scroll = tap.view as? UIScrollView else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = tap.location(in: video)
                let size = CGSize(width: scroll.bounds.width / 3, height: scroll.bounds.height / 3)
                scroll.zoom(to: CGRect(origin: CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2), size: size), animated: true)
            }
        }
    }
}

/// Our own camera, as we see it (mirrored at the front, as a mirror would).
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}

extension RemoteVideo: Identifiable {
    public var id: String { trackId }
}
