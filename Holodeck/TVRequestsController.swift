import UIKit
import HolodeckCore

@MainActor
struct TVRequestOperations {
    var macID: () async -> String?
    var control: (String, ShaderRequestControl, String?) async throws -> ShaderRequestControlReply
    var capture: () async throws -> ShaderRequestContext
    func requestControl(operation: String, payload: ShaderRequestControl = .init(), mac: String? = nil) async throws -> ShaderRequestControlReply {
        try await control(operation, payload, mac)
    }
}

/// One Shader Request, from opening the keyboard until its text is sent, kept or discarded.
@MainActor
private final class RequestComposer {
    /// A request the Mac never received. Sending the same one again lets the Mac recognize a duplicate.
    var undelivered: ShaderRequest?
    let photo: Data?
    let scene: ShaderDefinition
    var capture: Task<ShaderRequestContext, any Error>?
    /// Runs once the keyboard closes, until the text is sent or kept.
    var finishing: Task<Void, Never>?

    init(undelivered: ShaderRequest?, photo: Data?, scene: ShaderDefinition) {
        self.undelivered = undelivered
        self.photo = photo
        self.scene = scene
    }
    func cancel() { capture?.cancel(); finishing?.cancel() }
}

/// Reports why the keyboard closed. tvOS uses `.cancelled` only when Back closes it.
@MainActor
private final class RequestInputDelegate: NSObject, UITextFieldDelegate {
    var onEnd: ((UITextField.DidEndEditingReason) -> Void)?
    func textFieldDidEndEditing(_: UITextField, reason: UITextField.DidEndEditingReason) { onEnd?(reason) }
}

@MainActor
final class TVRequestsController {
    private struct Draft {
        var text: String
        var photo: Data?
        var undelivered: ShaderRequest?
    }
    private weak var presenter: UIViewController?
    private let renderer: Renderer
    private let operations: TVRequestOperations
    private let session: ViewerSession
    private let defaults: UserDefaults?
    private let covered: () -> Bool
    var onLockChanged: (() -> Void)?
    /// Runs after the keyboard closes, so the presenter can take focus and remote presses back.
    var onInputClosed: (() -> Void)?
    private var pollTask: Task<Void, Never>?
    private var foreground = false
    private var connected = false
    private var enabled = false
    private var supported = false
    private var photosSupported = false
    private var hostID: String?
    private var savedDrafts: [String: Draft] = [:]
    private var hostGeneration = UUID()
    private var pendingManual: UUID?
    private var jobs: [ShaderRequestStatus] = []
    private var seenTerminal: Set<UUID> = []
    private var deliveries: Set<UUID> = []
    private var answering: Set<UUID> = []
    private let reconnectTimeout: Duration
    /// Stays hidden. Editing it opens the full-screen keyboard without a dialog.
    private let input = UITextField()
    private let inputDelegate = RequestInputDelegate()
    private var composer: RequestComposer?
    /// Text and a photo that still need sending, filled in the next time the keyboard opens.
    private var draft: Draft? {
        didSet {
            // Don't keep saying that the draft is kept once it's gone.
            guard draft == nil, banner?.contains(Self.reopenHint) == true else { return }
            banner = nil; bannerUntil = .distantPast; displayProgress()
        }
    }
    /// The manual request the Mac hasn't confirmed yet.
    private var unconfirmed: ShaderRequest?
    private var isSubmittingManual = false
    private weak var clarificationAlert: UIAlertController?
    private var dismissedShaders: Set<String> = []
    private var attemptedVersions: Set<String> = []
    private var optimizationRequests: [String: UUID] = [:]
    private var measuringHash: String?
    private var monitor = ShaderPerformanceMonitor()
    private let performanceSubmission = PerformanceSubmissionGate()
    private var lastRevision: String?
    private var deliveryNonce = UUID().uuidString
    private var requestedDeliveries: Set<UUID> = []
    private let overlay = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    private let label = UILabel()
    private var banner: String?
    private var bannerUntil = Date.distantPast
    private var ticker: Timer?
    var blocksBrowsing: Bool { connected && (pendingManual != nil || jobs.contains { $0.blocksBrowsing }) }
    var canInput: Bool { supported && enabled && connected && !blocksBrowsing }
    /// The keyboard is open.
    var isTyping: Bool { composer.map { $0.finishing == nil } ?? false }
    private var isCovered: Bool { composer != nil || covered() }
    var availabilityMessage = "Connect to a configured Mac to submit requests."

    init(presenter: UIViewController, renderer: Renderer, client: LocalCatalogClient,
         session: ViewerSession, defaults: UserDefaults?, covered: @escaping () -> Bool, operations: TVRequestOperations? = nil,
         reconnectTimeout: Duration = .seconds(5)) {
        self.reconnectTimeout = reconnectTimeout
        self.presenter = presenter; self.renderer = renderer
        self.session = session; self.defaults = defaults; self.covered = covered
        self.operations = operations ?? TVRequestOperations(
            macID: { await client.requestMacID() },
            control: { operation, payload, mac in
                try await client.requestControl(operation: operation, payload: payload, expectedMacID: mac)
            },
            capture: { try await renderer.captureSnapshot() })
        label.numberOfLines = 4; label.font = .systemFont(ofSize: 21, weight: .medium); label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        overlay.translatesAutoresizingMaskIntoConstraints = false; overlay.isHidden = true
        overlay.layer.cornerRadius = 16; overlay.clipsToBounds = true
        overlay.accessibilityIdentifier = "request-progress"
        overlay.contentView.addSubview(label); presenter.view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: presenter.view.safeAreaLayoutGuide.leadingAnchor, constant: 30),
            overlay.trailingAnchor.constraint(equalTo: presenter.view.safeAreaLayoutGuide.trailingAnchor, constant: -30),
            overlay.bottomAnchor.constraint(equalTo: presenter.view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            label.leadingAnchor.constraint(equalTo: overlay.contentView.leadingAnchor, constant: 24),
            label.trailingAnchor.constraint(equalTo: overlay.contentView.trailingAnchor, constant: -24),
            label.topAnchor.constraint(equalTo: overlay.contentView.topAnchor, constant: 18),
            label.bottomAnchor.constraint(equalTo: overlay.contentView.bottomAnchor, constant: -18)
        ])
        input.isHidden = true
        input.accessibilityIdentifier = "shader-request-input"
        input.returnKeyType = .done
        input.delegate = inputDelegate
        // Only the keyboard's Done key sends this event. Editing also ends when the field loses focus.
        input.addAction(UIAction { [weak self] _ in self?.send() }, for: .editingDidEndOnExit)
        inputDelegate.onEnd = { [weak self] reason in self?.inputEnded(reason) }
        presenter.view.addSubview(input)
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.displayProgress() }
        }
        renderer.onDisplayCadence = { [weak self] target in
            self?.monitor.setTargetFramesPerSecond(target, at: ProcessInfo.processInfo.systemUptime)
        }
        renderer.onPresentedFrame = { [weak self] time, gpu in self?.presented(time: time, gpu: gpu) }
        renderer.onDisplayObservation = { [weak self] time in self?.presented(time: time, gpu: nil, deliveredFrames: 0) }
        renderer.onMeasurementReset = { [weak self] in self?.monitor.reset(at: ProcessInfo.processInfo.systemUptime) }
    }
    deinit { pollTask?.cancel(); ticker?.invalidate() }
    func setForeground(_ value: Bool) {
        foreground = value
        monitor.reset(at: ProcessInfo.processInfo.systemUptime)
        pollTask?.cancel(); pollTask = nil
        if value {
            if bannerUntil == .distantFuture { bannerUntil = Date().addingTimeInterval(Self.bannerDuration) }
            deliveryNonce = UUID().uuidString; requestedDeliveries.removeAll()
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.poll()
                    do { try await Task.sleep(for: .seconds(2)) } catch { break }
                }
            }
        } else { connected = false; clarificationAlert?.dismiss(animated: false); onLockChanged?(); displayProgress() }
    }
    func applyConnection(_ state: LocalClientState) {
        supported = state.requestsSupported
        photosSupported = state.photosSupported
        if case .connected = state.status { } else { connected = false; clarificationAlert?.dismiss(animated: true); onLockChanged?() }
    }
    private var pendingKey: String? { hostID.map { "holodeck.pendingRequest.\($0)" } }
    private func savePending(_ id: UUID?) {
        pendingManual = id
        if let pendingKey { defaults?.set(id?.uuidString, forKey: pendingKey) }
        onLockChanged?(); displayProgress()
    }
    private func switchHost(to mac: String?) {
        if let hostID {
            if let composer {
                let text = input.text ?? ""
                let retry = composer.undelivered
                composer.cancel()
                self.composer = nil
                input.resignFirstResponder()
                draft = Self.prompt(text, photo: composer.photo).map { prompt in
                    Draft(text: text, photo: composer.photo, undelivered: retry?.prompt == prompt ? retry : nil)
                }
            } else if let unconfirmed {
                draft = Draft(text: unconfirmed.prompt, photo: unconfirmed.photo, undelivered: unconfirmed)
            }
            savedDrafts[hostID] = draft
        }
        hostGeneration = UUID()
        hostID = mac
        connected = false
        unconfirmed = nil
        isSubmittingManual = false
        jobs = []
        banner = nil
        draft = mac.flatMap { savedDrafts.removeValue(forKey: $0) }
        pendingManual = pendingKey.flatMap { defaults?.string(forKey: $0) }.flatMap(UUID.init(uuidString:))
    }
    /// Stops waiting for a Mac that is no longer in use. Its request and text come back when it does.
    private func leavePendingHost() { if pendingManual != nil { switchHost(to: nil) } }
    private func poll() async {
        guard foreground else { return }
        do {
            guard supported else { leavePendingHost(); connected = false; onLockChanged?(); return }
            guard let mac = await operations.macID() else { leavePendingHost(); throw LocalCatalogError.disconnected }
            try Task.checkCancellation()
            if hostID != mac { switchHost(to: mac) }
            let reply = try await operations.requestControl(operation: "requestStatus", mac: mac)
            try Task.checkCancellation()
            connected = true; enabled = reply.enabled; availabilityMessage = reply.message
            var current = reply.jobs
            var lostRequest = false
            // While a submission is in flight, its absence doesn't mean the Mac missed it.
            if let pendingManual, !isSubmittingManual, !current.contains(where: { $0.id == pendingManual }) {
                let specific = try await operations.requestControl(operation: "requestStatus", payload: .init(requestID: pendingManual), mac: mac)
                try Task.checkCancellation()
                current += specific.jobs
                if specific.jobs.isEmpty {
                    // After a switch to another Mac and back, the draft is already restored.
                    lostRequest = restoreDraft(for: pendingManual, resendsRequest: true) || draft?.undelivered?.id == pendingManual
                    savePending(nil)
                }
            }
            for previous in jobs where !previous.stage.terminal && !current.contains(where: { $0.id == previous.id }) {
                let terminal = try await operations.requestControl(operation: "requestStatus", payload: .init(requestID: previous.id), mac: mac)
                try Task.checkCancellation()
                current += terminal.jobs.filter { incoming in !current.contains { $0.id == incoming.id } }
            }
            jobs = current
            confirmDeliveries(in: current)
            if let revision = reply.publicationRevision, revision != lastRevision {
                lastRevision = revision
                // Finished jobs are reported only once, so handle them below even if this poll was cancelled.
                await session.refresh(force: true).value
            }
            onLockChanged?(); displayProgress()
            if lostRequest { showBanner("Your request didn’t reach your Mac.\n" + keptMessage) }
            for job in current {
                if job.stage.terminal, seenTerminal.insert(job.id).inserted {
                    if pendingManual == job.id { savePending(nil) }
                    if job.stage == .completed, let result = job.result {
                        let name = session.shaders.first(where: { $0.id == result.shaderID })?.title ?? result.shaderID
                        showBanner((result.changed ? (result.outputKind == .new ? "Created " : "Updated ") : "Already matches: ") + name +
                                   (result.approximations.isEmpty ? "" : "\n" + result.approximations.joined(separator: "; ")))
                    } else if job.stage == .failed || job.stage == .cancelled {
                        showBanner(job.message)
                        if job.request.purpose == .performance, let context = job.request.context {
                            attemptedVersions.insert(context.shaderID + ":" + context.sourceHash)
                        }
                    }
                } else if Task.isCancelled {
                    // Sending from a cancelled poll would close the connection the next poll uses.
                    continue
                } else if job.stage == .awaitingClarification {
                    offerClarification(job)
                } else if job.stage == .awaitingActivation, !isCovered, !deliveries.contains(job.id) {
                    await deliver(job)
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            connected = false
            availabilityMessage = error.localizedDescription
            clarificationAlert?.dismiss(animated: true)
            if case LocalCatalogError.rejected = error {
                if let pendingManual { restoreDraft(for: pendingManual, resendsRequest: false) }
                savePending(nil)
            }
            onLockChanged?(); displayProgress()
        }
    }
    /// Opens the keyboard. A request that couldn't be sent is filled in, and a new photo replaces its photo.
    func compose(photo: Data? = nil) {
        if let photo {
            // The Mac can change while the camera is open, and an older one would ignore the photo.
            guard photosSupported else { showBanner(Self.photosUnsupported); return }
            // Kept first, so a problem below doesn't lose it.
            draft = Draft(text: draft?.text ?? "", photo: photo)
        }
        guard canInput, let presenter else {
            showBanner(availabilityMessage + (photo == nil ? "" : "\n" + keptMessage))
            return
        }
        // A scene that is still loading would make the request about the previous one.
        guard composer == nil, presenter.presentedViewController == nil, session.pendingSelection == nil,
              let shader = session.activeShader else {
            if photo != nil { showBanner(keptMessage) }
            return
        }
        let composer = RequestComposer(undelivered: draft?.undelivered, photo: draft?.photo, scene: shader)
        self.composer = composer
        input.text = draft?.text ?? ""
        input.placeholder = composer.photo == nil ? "Describe a change to \(shader.title) or a new scene"
            : "Describe a scene, or leave this empty to use only the photo"
        input.inputAccessoryView = Self.accessory(photo: composer.photo, note: earlierSceneLabel(playing: shader))
        if composer.undelivered == nil { startCapture(for: composer) }
        if !input.becomeFirstResponder() {
            composer.cancel()
            self.composer = nil
            showBanner("Couldn’t open the keyboard. Try again.")
        }
    }
    /// Explains saved text that is about a different scene from the one playing.
    private func earlierSceneLabel(playing shader: ShaderDefinition) -> UIView? {
        guard let context = draft?.undelivered?.context,
              context.shaderID != shader.id || context.sourceHash != shader.sourceHash else { return nil }
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: 0, height: 60))
        label.text = "This request is about \(context.name). Change the text to ask about \(shader.title) instead."
        if context.shaderID == shader.id {
            label.text = "This request is about an earlier version of \(context.name). Change the text to ask about the current version."
        }
        label.font = .systemFont(ofSize: 29, weight: .medium)
        label.textAlignment = .center
        return label
    }
    /// Shows what the request includes above the keyboard.
    private static func accessory(photo: Data?, note: UIView?) -> UIView? {
        guard let picture = photo.flatMap(UIImage.init(data:)) else { return note }
        let image = UIImageView(image: picture)
        image.contentMode = .scaleAspectFit
        image.isAccessibilityElement = true
        image.accessibilityLabel = "Your photo"
        image.accessibilityIdentifier = "request-photo"
        let stack = UIStackView(arrangedSubviews: [image] + (note.map { [$0] } ?? []))
        stack.axis = .vertical
        stack.spacing = 16
        stack.frame = CGRect(x: 0, y: 0, width: 0, height: note == nil ? 240 : 300)
        return stack
    }
    @discardableResult
    private func startCapture(for composer: RequestComposer) -> Task<ShaderRequestContext, any Error> {
        let scene = composer.scene
        let capture = Task { [operations] in
            func attempt() async throws -> ShaderRequestContext {
                let context = try await operations.capture()
                guard context.shaderID == scene.id, context.sourceHash == scene.sourceHash else {
                    throw ShaderRequestError.unavailable("Another scene started playing first.")
                }
                return context
            }
            do { return try await attempt() }
            catch {
                // A performance capture may be finishing, or playback may have just resumed.
                try await Task.sleep(for: .milliseconds(500))
                return try await attempt()
            }
        }
        composer.capture = capture
        return capture
    }
    private func inputEnded(_ reason: UITextField.DidEndEditingReason) {
        let ended = composer
        if reason == .cancelled, isTyping { discard() }
        // The Done key's own event can follow the end of editing.
        Task { [weak self] in
            guard let self else { return }
            // Something else closed the keyboard, such as Control Center.
            if let ended, ended === self.composer, self.isTyping { self.keep(self.input.text ?? "", from: ended) }
            self.onInputClosed?()
        }
    }
    private func discard() {
        composer?.cancel()
        composer = nil
        draft = nil
    }
    /// Saves an unsent request with the scene it is about, for the next time the keyboard opens.
    private func keep(_ text: String, from composer: RequestComposer) {
        guard let prompt = Self.prompt(text, photo: composer.photo) else { discard(); return }
        composer.finishing = Task { [weak self] in
            var request: ShaderRequest?
            var problem = ""
            do { request = try await self?.request(for: prompt, from: composer) }
            catch { problem = Self.captureProblem(error) + "\n" }
            guard let self, !Task.isCancelled, composer === self.composer else { return }
            self.composer = nil
            self.draft = Draft(text: text, photo: composer.photo, undelivered: request)
            self.showBanner(problem + self.keptMessage)
        }
    }
    /// What to ask for, or nil if there is nothing to send. A photo is enough by itself.
    private static func prompt(_ text: String, photo: Data?) -> String? {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        return photo == nil ? nil : "Create a new scene inspired by this photo."
    }
    private func send() {
        guard let composer, composer.finishing == nil else { return }
        let text = input.text ?? ""
        if let prompt = Self.prompt(text, photo: composer.photo) {
            showBanner("Sending your request…")
            composer.finishing = Task { [weak self] in await self?.send(prompt, typed: text, from: composer) }
        } else { discard() }
        input.resignFirstResponder()
    }
    private func send(_ prompt: String, typed text: String, from composer: RequestComposer) async {
        var request: ShaderRequest?
        var problem: String?
        do {
            request = try await self.request(for: prompt, from: composer)
            composer.undelivered = request
            problem = await inputProblem()
            // The Mac can also have changed since a kept photo was taken.
            if problem == nil, request?.photo != nil, !photosSupported { problem = Self.photosUnsupported }
        } catch { problem = Self.captureProblem(error) }
        guard !Task.isCancelled, composer === self.composer else { return }
        self.composer = nil
        if let request, problem == nil {
            draft = nil
            submit(request)
        } else {
            draft = Draft(text: text, photo: composer.photo, undelivered: request)
            showBanner((problem ?? availabilityMessage) + "\n" + keptMessage)
        }
    }
    private static let photosUnsupported = "Update Holodeck on your Mac to use photos."
    private static let reopenHint = "Press Select during playback to try again."
    private var keptMessage: String { "Your \(draft?.photo == nil ? "text" : "photo request") is kept. " + Self.reopenHint }
    private static func captureProblem(_ error: any Error) -> String { "Couldn’t capture the scene. \(error.localizedDescription)" }
    private func request(for prompt: String, from composer: RequestComposer) async throws -> ShaderRequest {
        if let undelivered = composer.undelivered, undelivered.prompt == prompt { return undelivered }
        if let context = try? await composer.capture?.value { return ShaderRequest(prompt: prompt, context: context, photo: composer.photo) }
        // Either the first capture failed, or changed text is now about the scene playing instead of the earlier one.
        try Task.checkCancellation()
        return ShaderRequest(prompt: prompt, context: try await startCapture(for: composer).value, photo: composer.photo)
    }
    /// Waits out a brief disconnection, then returns the reason a request still can't be sent.
    private func inputProblem() async -> String? {
        let deadline = ContinuousClock.now.advanced(by: reconnectTimeout)
        while !canInput, !Task.isCancelled {
            if connected, supported { return enabled ? "Another request is still in progress." : availabilityMessage }
            guard ContinuousClock.now < deadline else { return "Your Mac isn’t connected." }
            showBanner("Reconnecting to your Mac…")
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        return nil
    }
    @discardableResult
    private func restoreDraft(for id: UUID, resendsRequest: Bool) -> Bool {
        guard let request = unconfirmed, request.id == id else { return false }
        unconfirmed = nil
        draft = Draft(text: request.prompt, photo: request.photo, undelivered: resendsRequest ? request : nil)
        return true
    }
    private func confirmDeliveries(in jobs: [ShaderRequestStatus]) {
        func arrived(_ request: ShaderRequest?) -> Bool { request.map { sent in jobs.contains { $0.id == sent.id } } ?? false }
        if arrived(unconfirmed) { unconfirmed = nil }
        // The first attempt can still arrive after it was offered again.
        if arrived(draft?.undelivered) { draft = nil }
        if let composer, arrived(composer.undelivered) {
            if Self.prompt(input.text ?? "", photo: composer.photo) != composer.undelivered?.prompt {
                composer.undelivered = nil
                input.inputAccessoryView = Self.accessory(photo: composer.photo, note: nil)
                input.reloadInputViews()
                return
            }
            composer.cancel()
            self.composer = nil
            input.resignFirstResponder()
        }
    }
    @discardableResult
    private func submit(_ request: ShaderRequest) -> Task<Void, Never> {
        let generation = hostGeneration
        let mac = hostID
        if request.purpose == .creative {
            session.cancelPendingSelection()
            unconfirmed = request; isSubmittingManual = true
            savePending(request.id)
        }
        return Task {
            defer { if generation == hostGeneration, request.purpose == .creative { isSubmittingManual = false } }
            do {
                guard let mac, generation == hostGeneration else { return }
                let reply = try await operations.requestControl(operation: "requestSubmit", payload: .init(request: request), mac: mac)
                guard generation == hostGeneration else { return }
                jobs += reply.jobs.filter { incoming in !jobs.contains { $0.id == incoming.id } }
                connected = true
                if unconfirmed?.id == request.id { unconfirmed = nil }
                if request.purpose == .creative { banner = nil; bannerUntil = .distantPast }
                if request.purpose == .performance, let context = request.context {
                    showBanner("Requesting performance improvements for \(context.name)…")
                }
                onLockChanged?(); displayProgress()
            } catch {
                guard generation == hostGeneration else { return }
                // An uncertain transport acknowledgement keeps the stable request ID for reconciliation.
                if error is ShaderRequestError {
                    let keepsDraft = restoreDraft(for: request.id, resendsRequest: false)
                    if request.purpose == .creative { savePending(nil) }
                    showBanner(error.localizedDescription + (keepsDraft ? "\n" + keptMessage : ""))
                } else { connected = false; onLockChanged?() }
            }
        }
    }
    private func offerClarification(_ job: ShaderRequestStatus) {
        guard !answering.contains(job.id), let question = job.clarification,
              let presenter, presenter.presentedViewController == nil, foreground, !isCovered else { return }
        let alert = UIAlertController(title: "One detail needed", message: question.question, preferredStyle: .alert)
        func answer(_ text: String) {
            answering.insert(job.id)
            Task { [weak self] in
                guard let self else { return }
                defer { self.answering.remove(job.id) }
                do {
                    let reply = try await self.operations.requestControl(operation: "requestAnswer",
                        payload: .init(requestID: job.id, answer: text, clarificationSequence: job.sequence))
                    self.applyAnswerStatus(reply, id: job.id)
                } catch {
                    self.showBanner(error.localizedDescription)
                    if let reply = try? await self.operations.requestControl(operation: "requestStatus", payload: .init(requestID: job.id)) {
                        self.applyAnswerStatus(reply, id: job.id)
                    }
                }
            }
        }
        for option in question.options.prefix(6) {
            let action = UIAlertAction(title: option, style: .default) { _ in answer(option) }
            alert.addAction(action)
            if alert.preferredAction == nil { alert.preferredAction = action }
        }
        alert.addTextField { $0.placeholder = "Your answer"; $0.returnKeyType = .done }
        alert.addAction(UIAlertAction(title: "Send Answer", style: .default) { [weak alert] _ in
            if let text = alert?.textFields?.first?.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { answer(text) }
        })
        clarificationAlert = alert
        presenter.present(alert, animated: true)
    }

    private func applyAnswerStatus(_ reply: ShaderRequestControlReply, id: UUID) {
        guard let updated = reply.jobs.first(where: { $0.id == id }), let index = jobs.firstIndex(where: { $0.id == id }),
              updated.sequence >= jobs[index].sequence else { return }
        jobs[index] = updated
    }
    func deliver(_ job: ShaderRequestStatus) async {
        guard let result = job.result else { return }
        deliveries.insert(job.id)
        defer { deliveries.remove(job.id) }
        do {
            if !requestedDeliveries.contains(job.id) {
                _ = try await operations.requestControl(operation: "requestDelivery", payload: .init(requestID: job.id, answer: deliveryNonce))
                requestedDeliveries.insert(job.id)
                return
            }
            try await session.refreshForDelivery()
            guard let output = session.shaders.first(where: { $0.id == result.shaderID }) else {
                throw ShaderDeliveryDefect.outputMissing(result.shaderID)
            }
            if job.request.purpose == .performance {
                attemptedVersions.insert(output.id + ":" + output.sourceHash)
                optimizationRequests[output.id] = job.id
                if session.activeShader?.id != job.request.context?.shaderID || pendingManual != nil {
                    _ = try await operations.requestControl(operation: "requestActivated", payload: .init(requestID: job.id))
                    return
                }
            }
            if session.activeShader?.id != output.id || session.activeShader?.sourceHash != output.sourceHash {
                switch await session.selectForDelivery(output) {
                case .activated: break
                case .failed(let diagnostic): throw ShaderDeliveryDefect.activation(diagnostic)
                case .temporarilyUnavailable(let diagnostic): throw ShaderRequestError.unavailable("The TV renderer could not activate the scene. Delivery will retry. " + diagnostic)
                case .superseded, .cancelled: return
                case .unavailable: throw ShaderRequestError.unavailable("The TV renderer is unavailable. Delivery will retry.")
                }
            }
            if job.request.purpose == .performance, session.activeShader?.id != output.id || pendingManual != nil {
                _ = try await operations.requestControl(operation: "requestActivated", payload: .init(requestID: job.id))
                return
            }
            guard session.activeShader?.id == output.id, session.activeShader?.sourceHash == output.sourceHash else {
                throw ShaderRequestError.unavailable("Playback changed during delivery. Delivery will retry.")
            }
            let activated = try await operations.capture()
            guard activated.sourceHash == output.sourceHash else { throw ShaderRequestError.unavailable("The activated frame does not match the delivered shader.") }
            _ = try await operations.requestControl(operation: "requestActivated", payload: .init(requestID: job.id, sourceHash: output.sourceHash))
            monitor.reset(at: ProcessInfo.processInfo.systemUptime)
        } catch {
            guard foreground, !isCovered else { return }
            if error is ShaderDeliveryDefect {
                _ = try? await operations.requestControl(operation: "requestActivated", payload: .init(requestID: job.id, diagnostic: error.localizedDescription))
                requestedDeliveries.remove(job.id)
            } else if !(error is CancellationError) {
                showBanner(error.localizedDescription)
                if !(error is ShaderRequestError) { connected = false; onLockChanged?() }
            }
        }
    }
    private func presented(time: Double, gpu: Double?, deliveredFrames: Int = 1) {
        guard foreground, connected, enabled, !isCovered, !blocksBrowsing, let shader = session.activeShader else {
            monitor.reset(at: time); return
        }
        if measuringHash != shader.sourceHash { measuringHash = shader.sourceHash; monitor.reset(at: time) }
        guard !dismissedShaders.contains(shader.id), !performanceSubmission.isSubmitting,
              !jobs.contains(where: { !$0.stage.terminal && $0.request.purpose == .performance && $0.request.context?.shaderID == shader.id }),
              let evidence = monitor.observe(at: time, deliveredFrames: deliveredFrames, gpuMilliseconds: gpu) else { return }
        performanceSubmission.start { [self] in
            do {
                let context = try await operations.capture()
                guard context.sourceHash == shader.sourceHash else { return }
                let evidence = PerformanceEvidence(framesPerSecond: evidence.fps, gpuMilliseconds: evidence.gpu,
                                                   device: "\(UIDevice.current.model) / \(renderer.device.name) / \(UIDevice.current.systemVersion)", sourceHash: shader.sourceHash, targetFramesPerSecond: monitor.targetFramesPerSecond)
                if attemptedVersions.contains(shader.id + ":" + shader.sourceHash) {
                    offerPerformanceRetry(context: context, evidence: evidence)
                } else {
                    await submit(performanceRequest(context: context, evidence: evidence, origin: .automatic)).value
                }
            } catch { showBanner(error.localizedDescription) }
        }
    }
    private func performanceRequest(context: ShaderRequestContext, evidence: PerformanceEvidence, origin: ShaderRequest.Origin) -> ShaderRequest {
        ShaderRequest(purpose: .performance, origin: origin,
                      prompt: "Improve playback performance of \(context.name) without changing composition, colors, motion or visible detail. Observed playback remains below \((evidence.targetFramesPerSecond ?? 30) * 0.9) fps at an attainable \(evidence.targetFramesPerSecond ?? 30) fps target.",
                      context: context, performance: evidence, parentRequestID: origin == .manual ? optimizationRequests[context.shaderID] : nil)
    }
    private func offerPerformanceRetry(context: ShaderRequestContext, evidence: PerformanceEvidence) {
        guard let presenter, presenter.presentedViewController == nil, composer == nil else { return }
        let alert = UIAlertController(title: "This shader is still slow", message: "Request another performance improvement for \(context.name)?", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Retry", style: .default) { [weak self] _ in
            guard let self else { return }; self.submit(self.performanceRequest(context: context, evidence: evidence, origin: .manual))
        })
        alert.addAction(UIAlertAction(title: "Dismiss", style: .cancel) { [weak self] _ in self?.dismissedShaders.insert(context.shaderID) })
        presenter.present(alert, animated: true)
    }
    private static let bannerDuration: TimeInterval = 12
    private func showBanner(_ message: String) {
        banner = message
        // A message that arrives in the background starts its time when the app returns.
        bannerUntil = foreground ? Date().addingTimeInterval(Self.bannerDuration) : .distantFuture
        displayProgress()
    }
    private func progressMessage(_ job: ShaderRequestStatus) -> String {
        let now = Date()
        func elapsed(since date: Date) -> String {
            let seconds = max(0, Int(now.timeIntervalSince(date)))
            return seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
        }
        return "\(job.message) · \(elapsed(since: job.updatedAt)) this step · \(elapsed(since: job.createdAt)) total"
    }

    private func displayProgress() {
        if let job = jobs.first(where: { $0.blocksBrowsing }), connected {
            label.text = "\(progressMessage(job))\n\(job.request.prompt)"
        } else if pendingManual != nil, !connected {
            label.text = "Reconnecting to your Mac. Your request continues; cached Gallery browsing is available."
        } else if bannerUntil > Date() { label.text = banner }
        else if let job = jobs.first(where: { !$0.stage.terminal && $0.request.purpose == .performance }) {
            label.text = "Optimizing \(job.request.context?.name ?? "scene") · \(progressMessage(job))"
        }
        else { label.text = nil }
        overlay.isHidden = label.text == nil
    }
}

/// Keeps capture and submission in one lifetime, including a delayed acknowledgement.
@MainActor final class PerformanceSubmissionGate {
    private(set) var isSubmitting = false
    func start(_ operation: @escaping @MainActor () async -> Void) {
        guard !isSubmitting else { return }
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            await operation()
        }
    }
}
