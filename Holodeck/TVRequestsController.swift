import UIKit
import HolodeckCore

@MainActor
struct TVRequestOperations {
    var control: (String, ShaderRequestControl) async throws -> ShaderRequestControlReply
    var capture: () async throws -> ShaderRequestContext
    func requestControl(operation: String, payload: ShaderRequestControl = .init()) async throws -> ShaderRequestControlReply {
        try await control(operation, payload)
    }
}

/// One open Shader Request dialog. It stays open until its request can be sent.
@MainActor
private final class RequestComposer {
    weak var alert: UIAlertController?
    /// A request the Mac never received. Sending the same one again lets the Mac recognize a duplicate.
    let undelivered: ShaderRequest?
    /// The undelivered request's scene, when a different one is playing now.
    let earlierSceneName: String?
    var sceneName: String { didSet { updateMessage() } }
    var notice: String? { didSet { updateMessage() } }
    var capture: Task<ShaderRequestContext, any Error>?
    var captureFailed = false
    var sending: Task<Void, Never>?

    init(alert: UIAlertController, sceneName: String, undelivered: ShaderRequest?, earlierSceneName: String?, notice: String?) {
        self.alert = alert; self.sceneName = sceneName; self.notice = notice
        self.undelivered = undelivered; self.earlierSceneName = earlierSceneName
        updateMessage()
    }
    private func updateMessage() {
        let guidance = earlierSceneName.map { "This request is about \($0). Change the text to ask about \(sceneName) instead." }
            ?? "Watching \(sceneName). Describe a change or a new scene."
        alert?.message = notice.map { guidance + "\n\n" + $0 } ?? guidance
    }
    func cancel() { capture?.cancel(); sending?.cancel() }
}

@MainActor
final class TVRequestsController {
    private struct Draft {
        var prompt: String
        var undelivered: ShaderRequest?
    }
    private weak var presenter: UIViewController?
    private let renderer: Renderer
    private let operations: TVRequestOperations
    private let client: LocalCatalogClient
    private let session: ViewerSession
    private let defaults: UserDefaults?
    private let covered: () -> Bool
    var onLockChanged: (() -> Void)?
    private var pollTask: Task<Void, Never>?
    private var foreground = false
    private var connected = false
    private var enabled = false
    private var supported = false
    private var hostID: String?
    private var pendingManual: UUID?
    private var jobs: [ShaderRequestStatus] = []
    private var seenTerminal: Set<UUID> = []
    private var deliveries: Set<UUID> = []
    private var answering: Set<UUID> = []
    private let reconnectTimeout: Duration
    private var composer: RequestComposer?
    /// Finished text that still needs sending, offered the next time the dialog opens.
    private var draft: Draft?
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
    var availabilityMessage = "Connect to a configured Mac to submit requests."

    init(presenter: UIViewController, renderer: Renderer, client: LocalCatalogClient,
         session: ViewerSession, defaults: UserDefaults?, covered: @escaping () -> Bool, operations: TVRequestOperations? = nil,
         reconnectTimeout: Duration = .seconds(5)) {
        self.reconnectTimeout = reconnectTimeout
        self.presenter = presenter; self.renderer = renderer; self.client = client
        self.session = session; self.defaults = defaults; self.covered = covered
        self.operations = operations ?? TVRequestOperations(
            control: { operation, payload in try await client.requestControl(operation: operation, payload: payload) },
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
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.displayProgress() }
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
        if case .connected = state.status { } else { connected = false; clarificationAlert?.dismiss(animated: true); onLockChanged?() }
    }
    private var pendingKey: String? { hostID.map { "holodeck.pendingRequest.\($0)" } }
    private func savePending(_ id: UUID?) {
        pendingManual = id
        if let pendingKey { defaults?.set(id?.uuidString, forKey: pendingKey) }
        onLockChanged?(); displayProgress()
    }
    private func poll() async {
        guard foreground else { return }
        do {
            guard supported else { connected = false; onLockChanged?(); return }
            let mac = await client.requestMacID()
            if hostID != mac {
                hostID = mac
                pendingManual = pendingKey.flatMap { defaults?.string(forKey: $0) }.flatMap(UUID.init(uuidString:))
            }
            let reply = try await operations.requestControl(operation: "requestStatus")
            connected = true; enabled = reply.enabled; availabilityMessage = reply.message
            var current = reply.jobs
            var offersDraft = false
            // While a submission is in flight, its absence doesn't mean the Mac missed it.
            if let pendingManual, !isSubmittingManual, !current.contains(where: { $0.id == pendingManual }) {
                let specific = try await operations.requestControl(operation: "requestStatus", payload: .init(requestID: pendingManual))
                current += specific.jobs
                if specific.jobs.isEmpty {
                    offersDraft = restoreDraft(for: pendingManual, resendsRequest: true)
                    savePending(nil)
                }
            }
            for previous in jobs where !previous.stage.terminal && !current.contains(where: { $0.id == previous.id }) {
                let terminal = try await operations.requestControl(operation: "requestStatus", payload: .init(requestID: previous.id))
                current += terminal.jobs.filter { incoming in !current.contains { $0.id == incoming.id } }
            }
            jobs = current
            confirmDeliveries(in: current)
            if let revision = reply.publicationRevision, revision != lastRevision {
                lastRevision = revision
                await session.refresh(force: true).value
            }
            onLockChanged?(); displayProgress()
            if offersDraft { offerDraft() }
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
                } else if job.stage == .awaitingClarification {
                    offerClarification(job)
                } else if job.stage == .awaitingActivation, !covered(), !deliveries.contains(job.id) {
                    await deliver(job)
                }
            }
        } catch {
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
    func compose(notice: String? = nil) {
        guard canInput, let presenter else { showBanner(availabilityMessage); return }
        // A scene that is still loading would make the request about the previous one.
        guard presenter.presentedViewController == nil, session.pendingSelection == nil, let shader = session.activeShader else { return }
        composer?.cancel()
        let draft = draft
        let alert = UIAlertController(title: "Shader Request", message: nil, preferredStyle: .alert)
        let earlierSceneName = draft?.undelivered?.context.flatMap { $0.shaderID == shader.id ? nil : $0.name }
        let composer = RequestComposer(alert: alert, sceneName: shader.title, undelivered: draft?.undelivered,
                                       earlierSceneName: earlierSceneName, notice: notice)
        self.composer = composer
        alert.addTextField { field in
            field.text = draft?.prompt
            field.placeholder = "What would you like to see?"
            field.accessibilityIdentifier = "shader-request-input"
            field.returnKeyType = .done
            // Only the keyboard's Done key sends this event. Editing also ends when the field loses focus.
            field.addAction(UIAction { [weak self, weak composer, weak field] _ in
                guard let self, let composer else { return }
                self.send(field?.text ?? "", from: composer)
            }, for: .editingDidEndOnExit)
        }
        alert.addAction(UIAlertAction(title: "Back", style: .cancel) { [weak self, weak composer] _ in
            composer?.cancel()
            self?.composer = nil
            self?.draft = nil
        })
        if composer.undelivered == nil { startCapture(for: composer) }
        presenter.present(alert, animated: true)
    }
    private func startCapture(for composer: RequestComposer) {
        composer.captureFailed = false
        let capture = Task { [operations] in
            do { return try await operations.capture() }
            catch {
                // A performance capture may be finishing, or playback may have just resumed.
                try await Task.sleep(for: .milliseconds(500))
                return try await operations.capture()
            }
        }
        composer.capture = capture
        Task { [weak composer] in
            do { composer?.sceneName = try await capture.value.name }
            catch {
                guard !capture.isCancelled else { return }
                composer?.captureFailed = true
                composer?.notice = "Couldn’t capture the scene. \(error.localizedDescription) Your text is kept. Press Done in the text field to try again."
            }
        }
    }
    private func send(_ prompt: String, from composer: RequestComposer) {
        guard composer === self.composer, composer.sending == nil,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        composer.notice = nil
        composer.sending = Task { [weak self] in
            defer { composer.sending = nil }
            guard let self, var request = await self.request(for: prompt, from: composer) else { return }
            if let problem = await self.inputProblem(for: composer) { composer.notice = problem; return }
            if let original = composer.undelivered, original.prompt != prompt, !self.matchesPlayback(request.context) {
                self.startCapture(for: composer)
                guard let refreshed = await self.request(for: prompt, from: composer) else { return }
                request = refreshed
                if let problem = await self.inputProblem(for: composer) { composer.notice = problem; return }
                guard self.matchesPlayback(request.context) else {
                    composer.notice = "The scene changed. Your text is kept. Press Done to try again."
                    return
                }
            }
            guard !Task.isCancelled, composer === self.composer else { return }
            self.composer = nil
            self.draft = nil
            composer.alert?.dismiss(animated: true)
            self.submit(request)
        }
    }
    private func matchesPlayback(_ context: ShaderRequestContext?) -> Bool {
        guard let context, let shader = session.activeShader else { return false }
        return context.shaderID == shader.id && context.sourceHash == shader.sourceHash
    }
    /// Returns nil when the frame can't be captured. The capture reports its own failure.
    private func request(for prompt: String, from composer: RequestComposer) async -> ShaderRequest? {
        if let undelivered = composer.undelivered, undelivered.prompt == prompt { return undelivered }
        // Changed text is about the scene playing now, so it can't reuse an undelivered request's capture.
        if composer.capture == nil || composer.captureFailed { startCapture(for: composer) }
        guard let context = try? await composer.capture?.value else { return nil }
        return ShaderRequest(prompt: prompt, context: context)
    }
    /// Waits out a brief disconnection, then returns the reason a request still can't be sent.
    private func inputProblem(for composer: RequestComposer) async -> String? {
        let deadline = ContinuousClock.now.advanced(by: reconnectTimeout)
        while !canInput, !Task.isCancelled {
            if connected, supported {
                return enabled ? "Another request is still in progress. Your text is kept." : availabilityMessage
            }
            guard ContinuousClock.now < deadline else {
                return "Your Mac isn’t connected. Your text is kept. Press Done in the text field again after it reconnects."
            }
            composer.notice = "Reconnecting to your Mac…"
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
        }
        return nil
    }
    @discardableResult
    private func restoreDraft(for id: UUID, resendsRequest: Bool) -> Bool {
        guard let request = unconfirmed, request.id == id else { return false }
        unconfirmed = nil
        draft = Draft(prompt: request.prompt, undelivered: resendsRequest ? request : nil)
        return true
    }
    private func offerDraft() {
        if canInput, !covered(), session.pendingSelection == nil {
            compose(notice: "This request didn’t reach your Mac. Press Done in the text field to send it again.")
        } else { showBanner("Your request didn’t reach your Mac. Your text is saved for the next request.") }
    }
    private func confirmDeliveries(in jobs: [ShaderRequestStatus]) {
        func arrived(_ request: ShaderRequest?) -> Bool { request.map { sent in jobs.contains { $0.id == sent.id } } ?? false }
        if arrived(unconfirmed) { unconfirmed = nil }
        // The first attempt can still arrive after it was offered again.
        if arrived(draft?.undelivered) { draft = nil }
        if let composer, arrived(composer.undelivered) {
            composer.cancel()
            self.composer = nil
            composer.alert?.dismiss(animated: true)
        }
    }
    @discardableResult
    private func submit(_ request: ShaderRequest) -> Task<Void, Never> {
        if request.purpose == .creative {
            session.cancelPendingSelection()
            unconfirmed = request; isSubmittingManual = true
            savePending(request.id)
        }
        return Task {
            defer { if request.purpose == .creative { isSubmittingManual = false } }
            do {
                let reply = try await operations.requestControl(operation: "requestSubmit", payload: .init(request: request))
                jobs += reply.jobs.filter { incoming in !jobs.contains { $0.id == incoming.id } }
                connected = true
                if unconfirmed?.id == request.id { unconfirmed = nil }
                if request.purpose == .performance, let context = request.context {
                    showBanner("Requesting performance improvements for \(context.name)…")
                }
                onLockChanged?(); displayProgress()
            } catch {
                // An uncertain transport acknowledgement keeps the stable request ID for reconciliation.
                if error is ShaderRequestError {
                    let keepsText = restoreDraft(for: request.id, resendsRequest: false)
                    if request.purpose == .creative { savePending(nil) }
                    showBanner(error.localizedDescription + (keepsText ? "\nYour text is saved for the next request." : ""))
                } else { connected = false; onLockChanged?() }
            }
        }
    }
    private func offerClarification(_ job: ShaderRequestStatus) {
        guard !answering.contains(job.id), let question = job.clarification,
              let presenter, presenter.presentedViewController == nil, foreground, !covered() else { return }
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
            guard foreground, !covered() else { return }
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
        guard foreground, connected, enabled, !covered(), !blocksBrowsing, let shader = session.activeShader else {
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
        guard let presenter, presenter.presentedViewController == nil else { return }
        let alert = UIAlertController(title: "This shader is still slow", message: "Request another performance improvement for \(context.name)?", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Retry", style: .default) { [weak self] _ in
            guard let self else { return }; self.submit(self.performanceRequest(context: context, evidence: evidence, origin: .manual))
        })
        alert.addAction(UIAlertAction(title: "Dismiss", style: .cancel) { [weak self] _ in self?.dismissedShaders.insert(context.shaderID) })
        presenter.present(alert, animated: true)
    }
    private func showBanner(_ message: String) { banner = message; bannerUntil = Date().addingTimeInterval(12); displayProgress() }
    private func displayProgress() {
        if let job = jobs.first(where: { $0.blocksBrowsing }), connected {
            label.text = "\(job.message) · \(Int(Date().timeIntervalSince(job.createdAt)))s\n\(job.request.prompt)"
        } else if pendingManual != nil, !connected {
            label.text = "Reconnecting to your Mac. Your request continues; cached Gallery browsing is available."
        } else if let job = jobs.first(where: { !$0.stage.terminal && $0.request.purpose == .performance }) {
            label.text = "Optimizing \(job.request.context?.name ?? "scene") · \(job.message)"
        } else if bannerUntil > Date() { label.text = banner }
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
