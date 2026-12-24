import Dependencies
import HolodeckCore
import UIKit

/// Takes one photo with a connected iPhone or iPad and returns it ready to send.
final class PhotoCaptureViewController: UIViewController {
    private enum Stage {
        case connecting, interrupted, ready, counting(Int), taking, preparing, review(Data), problem(String)
    }
    @Dependency(\.continuousClock) private var clock
    private let camera: any PhotoCamera
    /// Receives the chosen photo, or nil when the person leaves without one.
    private let onFinish: (Data?) -> Void
    private var stage = Stage.connecting { didSet { showStage() } }
    private var task: Task<Void, Never>?
    private var lastStart: Task<Void, Never>?
    private var finished = false
    private let still = UIImageView()
    private let countdown = UILabel()
    private let message = UILabel()
    private let primaryButton = UIButton(type: .system)
    private let secondaryButton = UIButton(type: .system)

    init(camera: any PhotoCamera, onFinish: @escaping (Data?) -> Void) {
        self.camera = camera
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() { view = PhotoCaptureView() }
    override var preferredFocusEnvironments: [any UIFocusEnvironment] { [primaryButton.isHidden ? view : primaryButton] }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.accessibilityIdentifier = "photo-capture"
        still.contentMode = .scaleAspectFit
        still.backgroundColor = .black
        still.isAccessibilityElement = true
        still.accessibilityLabel = "Your photo"
        still.accessibilityIdentifier = "photo-capture-still"
        countdown.font = .monospacedDigitSystemFont(ofSize: 260, weight: .bold)
        countdown.textColor = .white
        countdown.layer.shadowOpacity = 0.6
        countdown.layer.shadowRadius = 12
        countdown.accessibilityIdentifier = "photo-capture-countdown"
        message.font = .systemFont(ofSize: 31, weight: .medium)
        message.textColor = .white
        message.textAlignment = .center
        message.numberOfLines = 2
        message.accessibilityIdentifier = "photo-capture-message"
        primaryButton.accessibilityIdentifier = "photo-capture-primary"
        primaryButton.addTarget(self, action: #selector(primaryPressed), for: .primaryActionTriggered)
        secondaryButton.accessibilityIdentifier = "photo-capture-secondary"
        secondaryButton.addTarget(self, action: #selector(secondaryPressed), for: .primaryActionTriggered)

        let buttons = UIStackView(arrangedSubviews: [primaryButton, secondaryButton])
        buttons.spacing = 36
        let controls = UIStackView(arrangedSubviews: [message, buttons])
        controls.axis = .vertical
        controls.alignment = .center
        controls.spacing = 24
        let panel = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
        panel.layer.cornerRadius = 24
        panel.clipsToBounds = true
        for subview in [camera.preview, still, countdown, panel] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        controls.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(controls)
        for picture in [camera.preview, still] {
            NSLayoutConstraint.activate([
                picture.leadingAnchor.constraint(equalTo: view.leadingAnchor), picture.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                picture.topAnchor.constraint(equalTo: view.topAnchor), picture.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
        }
        NSLayoutConstraint.activate([
            countdown.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            countdown.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            panel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            panel.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor),
            panel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            controls.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 40),
            controls.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -40),
            controls.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 28),
            controls.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -28)
        ])
        let menu = UITapGestureRecognizer(target: self, action: #selector(menuPressed))
        menu.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        view.addGestureRecognizer(menu)
        camera.onInterruptionChanged = { [weak self] in self?.interruptionChanged($0) }
        camera.onDisconnect = { [weak self] in self?.cameraDisconnected() }
        showStage()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The view also appears again after the device picker closes.
        if task == nil { connect() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { finish(nil) }
    }

    private func connect() {
        // Cancellation alone cannot finish a pending device picker. Serialize starts
        // so a resume or retry never replaces its outstanding continuation.
        let previous = lastStart
        stage = .connecting
        run { [self] in
            await previous?.value
            try Task.checkCancellation()
            let connected = try await camera.start(presenting: self)
            try Task.checkCancellation()
            if connected { stage = .ready } else { finish(nil) }
        }
        lastStart = task
    }

    private func takePhoto() {
        run { [self] in
            for remaining in (1...3).reversed() {
                stage = .counting(remaining)
                try await clock.sleep(for: .seconds(1))
            }
            try Task.checkCancellation()
            stage = .taking
            let picture = try await camera.capture()
            try Task.checkCancellation()
            stage = .preparing
            let photo = try await Task.detached { try RequestPhoto.encode(picture) }.value
            try Task.checkCancellation()
            stage = .review(photo)
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        task?.cancel()
        task = Task { [weak self] in
            do { try await work() }
            catch PhotoCameraError.interrupted {
                if !Task.isCancelled { self?.stage = .interrupted }
            }
            catch { if !Task.isCancelled { self?.stage = .problem(error.localizedDescription) } }
        }
    }

    private func interruptionChanged(_ interrupted: Bool) {
        if !interrupted {
            // Recheck the session before offering capture. Never restart a countdown.
            if case .interrupted = stage { connect() }
            return
        }
        switch stage {
        case .connecting, .ready, .counting, .taking:
            task?.cancel()
            stage = .interrupted
        case .interrupted, .preparing, .review, .problem: break
        }
    }

    private func cameraDisconnected() {
        switch stage {
        // A photo that was already taken can still be used.
        case .preparing, .review, .problem: break
        case .connecting, .interrupted, .ready, .counting, .taking:
            task?.cancel()
            stage = .problem(PhotoCameraError.disconnected.localizedDescription)
        }
    }

    private func finish(_ photo: Data?) {
        guard !finished else { return }
        finished = true
        task?.cancel()
        camera.onInterruptionChanged = nil
        camera.onDisconnect = nil
        camera.stop()
        onFinish(photo)
    }

    /// UIKit can't dismiss a view that is still being presented.
    @objc private func menuPressed() { if !isBeingPresented { finish(nil) } }

    @objc private func primaryPressed() {
        switch stage {
        case .ready: takePhoto()
        case .review(let photo): finish(photo)
        case .problem: connect()
        case .connecting, .interrupted, .counting, .taking, .preparing: break
        }
    }

    @objc private func secondaryPressed() {
        if case .review = stage { connect() }
    }

    private func showStage() {
        guard isViewLoaded, !finished else { return }
        var photo: UIImage?
        var count: String?
        var primary: String?
        var secondary: String?
        switch stage {
        case .interrupted: message.text = PhotoCameraError.interrupted.localizedDescription
        case .connecting: message.text = "Connecting to your iPhone or iPad…"
        case .ready:
            message.text = "Show the camera a picture, object or place, then press Select."
            primary = "Take Photo"
        case .counting(let remaining):
            message.text = "Hold still…"
            count = "\(remaining)"
        case .taking, .preparing: message.text = "Taking the photo…"
        case .review(let data):
            message.text = "Your Mac sends this photo to Codex."
            photo = UIImage(data: data)
            (primary, secondary) = ("Use Photo", "Retake")
        case .problem(let explanation):
            message.text = explanation
            primary = "Try Again"
        }
        still.image = photo
        still.isHidden = photo == nil
        countdown.text = count
        countdown.isHidden = count == nil
        for (button, title) in [(primaryButton, primary), (secondaryButton, secondary)] {
            button.setTitle(title, for: .normal)
            button.isHidden = title == nil
        }
        (view as? PhotoCaptureView)?.acceptsFocus = primary == nil
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }
}

/// Keeps focus while no button is visible, so Back still arrives here.
private final class PhotoCaptureView: UIView {
    var acceptsFocus = true
    override var canBecomeFocused: Bool { acceptsFocus }
}
