import AVFoundation
import AVKit
import Dependencies
import UIKit

/// The camera of an iPhone or iPad connected to this Apple TV.
@MainActor
protocol PhotoCamera: AnyObject {
    var preview: UIView { get }
    /// Runs when the connected device leaves or its camera stops.
    var onDisconnect: (() -> Void)? { get set }
    /// True while the system has temporarily suspended capture.
    var onInterruptionChanged: ((Bool) -> Void)? { get set }
    /// Starts the preview, first letting the person connect a device if needed. Returns false if they decline.
    func start(presenting presenter: UIViewController) async throws -> Bool
    func capture() async throws -> Data
    func stop()
}

nonisolated enum PhotoCameraError: LocalizedError {
    case denied, disconnected, interrupted, unavailable, captureFailed
    var errorDescription: String? {
        switch self {
        case .denied: "Holodeck isn’t allowed to use the camera. Allow it in the Apple TV’s Settings."
        case .disconnected: "The camera disconnected."
        case .interrupted: "Camera paused. Waiting for it to resume…"
        case .unavailable: "Couldn’t start the camera."
        case .captureFailed: "Couldn’t take the photo."
        }
    }
}

extension DependencyValues {
    /// Makes a camera, or returns nil when this Apple TV can't use one.
    nonisolated var photoCamera: @MainActor @Sendable () -> (any PhotoCamera)? {
        get { self[PhotoCameraKey.self] }
        set { self[PhotoCameraKey.self] = newValue }
    }
}

nonisolated private enum PhotoCameraKey: DependencyKey {
    static let liveValue: @MainActor @Sendable () -> (any PhotoCamera)? = {
        AVContinuityDevicePickerViewController.isSupported ? ContinuityCamera() : nil
    }
    static let testValue: @MainActor @Sendable () -> (any PhotoCamera)? = { nil }
}

final class ContinuityCamera: NSObject, PhotoCamera, AVContinuityDevicePickerViewControllerDelegate {
    var onDisconnect: (() -> Void)?
    var onInterruptionChanged: ((Bool) -> Void)?
    // Replacement sessions must wait for the previous session to release the device.
    private let sessionQueue = DispatchQueue(label: "me.haroldmartin.Holodeck.photo-camera")
    private var runner: CaptureSessionRunner?
    private lazy var previewView: CameraPreviewView = {
        let view = CameraPreviewView()
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }()
    var preview: UIView { previewView }
    private var device: AVCaptureDevice?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var receiver: PhotoReceiver?
    /// Waits for the device picker to close.
    private var pickerClosed: CheckedContinuation<Void, Never>?
    private var pickedDevice: AVContinuityDevice?

    func start(presenting presenter: UIViewController) async throws -> Bool {
        // The person can leave before this runs, and nothing would close a picker opened after that.
        try Task.checkCancellation()
        if let runner, let device, device.isConnected {
            return try await startConfiguredSession(runner, for: device)
        }
        // A disconnected device can still send session notifications over the picker.
        let previousCamera = device
        retireSession()
        // Without permission, connecting a device would lead nowhere.
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        guard authorization != .denied, authorization != .restricted else { throw PhotoCameraError.denied }
        var camera = previousCamera?.isConnected == true ? previousCamera : AVCaptureDevice.systemPreferredCamera
        if camera?.isConnected != true {
            await pickDevice(presenting: presenter)
            try Task.checkCancellation()
            camera = pickedDevice?.videoDevices.first ?? AVCaptureDevice.systemPreferredCamera
        }
        guard let camera, camera.isConnected else { return false }
        guard await AVCaptureDevice.requestAccess(for: .video) else { throw PhotoCameraError.denied }
        try Task.checkCancellation()
        let runner = prepareSession()
        try await runner.use(camera.uniqueID)
        try Task.checkCancellation()
        guard runner === self.runner else { throw PhotoCameraError.unavailable }
        previewView.previewLayer.session = runner.session
        device = camera
        observe(camera, session: runner.session)
        return try await startConfiguredSession(runner, for: camera)
    }

    func prepareSession() -> CaptureSessionRunner {
        if let runner { return runner }
        let runner = CaptureSessionRunner(queue: sessionQueue)
        self.runner = runner
        NotificationCenter.default.addObserver(self, selector: #selector(cameraStopped),
                                               name: AVCaptureSession.runtimeErrorNotification, object: runner.session)
        return runner
    }

    private func startConfiguredSession(_ runner: CaptureSessionRunner, for camera: AVCaptureDevice) async throws -> Bool {
        guard !runner.session.isInterrupted else { throw PhotoCameraError.interrupted }
        if !runner.session.isRunning { await runner.start() }
        try Task.checkCancellation()
        // The device can leave before its notifications are observed.
        guard camera.isConnected else { throw PhotoCameraError.disconnected }
        guard !runner.session.isInterrupted else { throw PhotoCameraError.interrupted }
        guard runner === self.runner else { throw PhotoCameraError.unavailable }
        guard runner.session.isRunning else {
            retireSession(keeping: camera)
            throw PhotoCameraError.unavailable
        }
        return true
    }

    func capture() async throws -> Data {
        guard let runner, receiver == nil else { throw PhotoCameraError.captureFailed }
        // Capturing without an active connection raises an exception.
        guard !runner.session.isInterrupted else { throw PhotoCameraError.interrupted }
        guard runner.session.isRunning, let connection = runner.output.connection(with: .video), connection.isEnabled, connection.isActive else {
            throw device?.isConnected == true ? PhotoCameraError.captureFailed : .disconnected
        }
        if let angle = rotation?.videoRotationAngleForHorizonLevelCapture, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        let receiver = PhotoReceiver()
        self.receiver = receiver
        defer { if self.receiver === receiver { self.receiver = nil } }
        runner.output.capturePhoto(with: AVCapturePhotoSettings(), delegate: receiver)
        var picture: Data?
        do {
            for try await data in receiver.pictures { picture = data }
        } catch {
            // The output can fail before the interruption notification reaches the main actor.
            if runner.session.isInterrupted { throw PhotoCameraError.interrupted }
            throw error
        }
        try Task.checkCancellation()
        guard let picture else { throw PhotoCameraError.captureFailed }
        return picture
    }

    func stop() {
        pickerDidClose()
        pickedDevice = nil
        retireSession()
    }

    private func observe(_ camera: AVCaptureDevice, session: AVCaptureSession) {
        let rotation = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: previewView.previewLayer)
        self.rotation = rotation
        rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { @Sendable [weak self] _, _ in
            Task { @MainActor [weak self] in self?.levelPreview() }
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(cameraStopped), name: AVCaptureDevice.wasDisconnectedNotification, object: camera)
        center.addObserver(self, selector: #selector(interruptionChanged), name: AVCaptureSession.wasInterruptedNotification, object: session)
        center.addObserver(self, selector: #selector(interruptionChanged), name: AVCaptureSession.interruptionEndedNotification, object: session)
    }

    private func retireSession(keeping camera: AVCaptureDevice? = nil) {
        NotificationCenter.default.removeObserver(self)
        rotationObservation = nil
        rotation = nil
        receiver?.finish(CancellationError())
        receiver = nil
        device = camera
        if let runner {
            runner.stop { [weak self] in
                guard let self, self.previewView.previewLayer.session === runner.session else { return }
                self.previewView.previewLayer.session = nil
            }
            self.runner = nil
        }
    }

    private func levelPreview() {
        guard let angle = rotation?.videoRotationAngleForHorizonLevelPreview, let connection = previewView.previewLayer.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    /// Notifications can arrive on any thread.
    @objc nonisolated private func interruptionChanged(_ notification: Notification) {
        guard let session = notification.object as? AVCaptureSession else { return }
        let identifier = ObjectIdentifier(session)
        let began = notification.name == AVCaptureSession.wasInterruptedNotification
        Task { @MainActor in
            guard let runner = self.runner, ObjectIdentifier(runner.session) == identifier else { return }
            // Even if both notifications queued while suspended, cancel the old countdown.
            if began { self.onInterruptionChanged?(true) }
            if !runner.session.isInterrupted { self.onInterruptionChanged?(false) }
        }
    }

    @objc nonisolated private func cameraStopped(_ notification: Notification) {
        guard let object = notification.object else { return }
        let identifier = ObjectIdentifier(object as AnyObject)
        Task { @MainActor in
            guard let runner = self.runner else { return }
            let camera = self.device
            guard ObjectIdentifier(runner.session) == identifier ||
                    (camera.map(ObjectIdentifier.init) == identifier && camera?.isConnected == false) else { return }
            // A runtime error invalidates the session, but the phone may still be paired.
            self.retireSession(keeping: camera)
            self.onDisconnect?()
        }
    }

    private func pickDevice(presenting presenter: UIViewController) async {
        let picker = AVContinuityDevicePickerViewController()
        picker.delegate = self
        pickedDevice = nil
        await withCheckedContinuation { continuation in
            pickerClosed = continuation
            presenter.present(picker, animated: true)
        }
    }

    /// Apple doesn't document whether the picker dismisses itself, so this covers both.
    private func close(_ picker: AVContinuityDevicePickerViewController) {
        if picker.isBeingDismissed, let transition = picker.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { [weak self] _ in self?.pickerDidClose() }
        } else if picker.presentingViewController != nil {
            picker.dismiss(animated: true) { [weak self] in self?.pickerDidClose() }
        } else {
            pickerDidClose()
        }
    }

    private func pickerDidClose() {
        pickerClosed?.resume()
        pickerClosed = nil
    }

    func continuityDevicePicker(_ picker: AVContinuityDevicePickerViewController, didConnect device: AVContinuityDevice) {
        pickedDevice = device
        close(picker)
    }
    func continuityDevicePickerDidCancel(_ picker: AVContinuityDevicePickerViewController) { close(picker) }
    func continuityDevicePickerDidEndPresenting(_ picker: AVContinuityDevicePickerViewController) { close(picker) }
}

/// Changes the capture session in order on a background queue. These calls block their caller, and starting
/// or stopping the session while it is being configured raises an exception.
nonisolated final class CaptureSessionRunner: @unchecked Sendable {
    let session = AVCaptureSession()
    let output = AVCapturePhotoOutput()
    private let queue: DispatchQueue

    init(queue: DispatchQueue) { self.queue = queue }

    func use(_ uniqueID: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard let camera = AVCaptureDevice(uniqueID: uniqueID), camera.isConnected else { throw PhotoCameraError.disconnected }
                    try configure(for: camera)
                })
            }
        }
    }
    private func configure(for camera: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        for input in session.inputs { session.removeInput(input) }
        if session.outputs.isEmpty {
            guard session.canAddOutput(output) else { throw PhotoCameraError.unavailable }
            session.addOutput(output)
        }
        guard let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { throw PhotoCameraError.unavailable }
        session.addInput(input)
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
    }
    func start() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if !session.isRunning, !session.isInterrupted { session.startRunning() }
                continuation.resume()
            }
        }
    }
    func stop(completion: @escaping @MainActor @Sendable () -> Void) {
        queue.async { [self] in
            session.stopRunning()
            DispatchQueue.main.async(execute: completion)
        }
    }
}

/// Receives one picture on the photo output's own queue.
nonisolated private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    let pictures: AsyncThrowingStream<Data, any Error>
    private let continuation: AsyncThrowingStream<Data, any Error>.Continuation

    override init() {
        (pictures, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        super.init()
    }
    func finish(_ error: (any Error)?) { continuation.finish(throwing: error) }

    func photoOutput(_: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        if error == nil, let picture = photo.fileDataRepresentation() { continuation.yield(picture) }
    }
    /// The last message about this picture.
    func photoOutput(_: AVCapturePhotoOutput, didFinishCaptureFor _: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
        finish(error.map { _ in PhotoCameraError.captureFailed })
    }
}

private final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
