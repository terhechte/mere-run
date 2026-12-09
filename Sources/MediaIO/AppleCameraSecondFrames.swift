#if os(macOS)
import AVFoundation
import CoreImage
import Foundation

/// Keeps capturing while the consumer is processing, retaining just the newest sampled frame.
package final class AppleCameraSecondFrames {
    package let frames: AsyncThrowingStream<LiveVideoFrame, Error>
    private let session: AVCaptureSession
    private let delegate: CameraFrameDelegate
    private let errorObserver: NSObjectProtocol

    package static func open(cameraIndex: Int) async throws -> AppleCameraSecondFrames {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video, position: .unspecified
        ).devices
        guard devices.indices.contains(cameraIndex) else {
            throw MediaIOError.videoOperationFailed("No video camera available at index \(cameraIndex).")
        }

        let device = devices[cameraIndex]
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        let allowed = status == .notDetermined ? await AVCaptureDevice.requestAccess(for: .video) : status == .authorized
        guard allowed else {
            throw MediaIOError.videoOperationFailed("Allow camera access for this app in System Settings → Privacy & Security.")
        }
        try Task.checkCancellation()
        return try AppleCameraSecondFrames(device: device)
    }

    private init(device: AVCaptureDevice) throws {
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        guard session.canAddInput(input) else {
            throw MediaIOError.videoOperationFailed("Cannot open the selected video camera.")
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            throw MediaIOError.videoOperationFailed("Cannot receive frames from the selected video camera.")
        }
        session.addOutput(output)
        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }

        let (frames, continuation) = AsyncThrowingStream.makeStream(
            of: LiveVideoFrame.self, throwing: Error.self, bufferingPolicy: .bufferingNewest(1)
        )
        self.frames = frames
        self.session = session
        let delegate = CameraFrameDelegate(continuation: continuation)
        self.delegate = delegate
        output.setSampleBufferDelegate(delegate, queue: DispatchQueue(label: "run.mere.camera-frames"))
        errorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { notification in
            let error = notification.userInfo?[AVCaptureSessionErrorKey] as? AVError
            continuation.finish(throwing: MediaIOError.videoOperationFailed(
                error?.localizedDescription ?? "The camera stopped delivering video."
            ))
        }
        session.startRunning()
        if !session.isRunning {
            continuation.finish(throwing: MediaIOError.videoOperationFailed("Could not start the video camera."))
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(errorObserver)
        session.stopRunning()
        delegate.continuation.finish()
    }
}

private final class CameraFrameDelegate: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let continuation: AsyncThrowingStream<LiveVideoFrame, Error>.Continuation
    private let context = CIContext()
    private var start: CMTime?
    private var lastSecond = -1

    init(continuation: AsyncThrowingStream<LiveVideoFrame, Error>.Continuation) {
        self.continuation = continuation
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isNumeric, let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let origin = start ?? timestamp
        start = origin
        let second = Int((timestamp - origin).convertScale(1, method: .roundTowardZero).value)
        guard second > lastSecond else { return }
        lastSecond = second
        let image = CIImage(cvPixelBuffer: buffer)
        guard let raster = context.createCGImage(image, from: image.extent) else {
            continuation.finish(throwing: MediaIOError.videoOperationFailed("Could not convert a camera frame."))
            return
        }
        do {
            let frame = try AppleMediaImageIO.mediaImage(from: raster)
            continuation.yield(LiveVideoFrame(second: second, image: frame))
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
#endif
