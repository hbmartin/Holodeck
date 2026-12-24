import HolodeckCore
import UIKit
import MetalKit
import Dependencies

@MainActor
struct EmptyPickerFocusRestoration {
    var pending = false
    mutating func accepts(active: Bool, preferred: Bool, heading: UIFocusHeading) -> Bool {
        guard pending else { return true }
        guard active, preferred || !heading.isEmpty else { return false }
        pending = false
        return true
    }
}

/// What one Menu/Back press does. The Gallery is the top level, so Back there leaves the app.
enum BackAction {
    case openGallery, closeGallery, closeChooser
    /// Consumes a press that arrives while a dialog is opening or closing.
    case ignore
    /// Leaves the press to a dialog or tvOS, which returns to the Home screen.
    case system
}

final class GameViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UIGestureRecognizerDelegate {
    @Dependency(\.rendererFactory) private var rendererFactory
    @Dependency(\.shaderPreferences) private var shaderPreferences
    @Dependency(\.catalogService) private var catalogService
    @Dependency(\.localCatalogClient) private var localClient
    @Dependency(\.photoCamera) private var makePhotoCamera
    private lazy var session = withDependencies(from: self) {
        ViewerSession(catalogService: catalogService, preferences: shaderPreferences, policy: .tv)
    }
    private var catalog: ValidatedCatalog? { session.catalog }
    private var shaders: [ShaderDefinition] { session.shaders }
    private var collections: [CatalogCollection] { catalog?.collections ?? [] }
    private var collectionID = "all"
    private var mood = ""
    private var motion = ""
    private let filterCache = SceneFilterCache(newestFirst: true)
    private var visibleShaders: [ShaderDefinition] {
        filterCache.filter(catalog, collectionID: collectionID,
                           mood: mood.isEmpty ? nil : mood, motion: motion.isEmpty ? nil : motion)
    }
    private let filterControls = UIStackView()
    private let localStatusLabel = UILabel()
    private let localControls = UIStackView()
    private let changeMacButton = UIButton(type: .system)
    private let checkUpdatesButton = UIButton(type: .system)
    private let newShaderButton = UIButton(type: .system)
    private let newFromPhotoButton = UIButton(type: .system)
    /// Nil when this Apple TV can't use an iPhone or iPad camera.
    private lazy var photoCamera = makePhotoCamera()
    private weak var emptyPickerFocusButton: UIButton?
    private var emptyPickerRestoration = EmptyPickerFocusRestoration()
    private var sceneIsActive = false
    private var localUpdatesTask: Task<Void, Never>?
    private var localActivityTask: Task<Void, Never>?
    private var localState = LocalClientState()
    private var localGeneration: UInt64 = 0
    private var offeredMacChoice = false
    private var localChoiceID: UUID?
    private var pendingMacChoiceTask: Task<Void, Never>?
    private var macChooser: UIAlertController?
    private var macChooserIsAutomatic = false
    private(set) var sceneIsForeground = false
    private let collectionButton = UIButton(type: .system)
    private let moodButton = UIButton(type: .system)
    private let motionButton = UIButton(type: .system)
    private let resetButton = UIButton(type: .system)
    private let retryUpdatesButton = UIButton(type: .system)
    private let updateNotice = UILabel()
    private let emptyResults = UILabel()
    private var chooser: UIAlertController?
    private let cardsFocusGuide = UIFocusGuide()
    /// Fills the empty slots of a short last row, so Down reaches that row from every column.
    private let lastRowFocusGuide = UIFocusGuide()
    private lazy var lastRowFocusFrame = (
        top: lastRowFocusGuide.topAnchor.constraint(equalTo: collectionView.contentLayoutGuide.topAnchor),
        leading: lastRowFocusGuide.leadingAnchor.constraint(equalTo: collectionView.contentLayoutGuide.leadingAnchor),
        width: lastRowFocusGuide.widthAnchor.constraint(equalToConstant: 0),
        height: lastRowFocusGuide.heightAnchor.constraint(equalToConstant: 0))
    private weak var returnFocusButton: UIButton?
    private weak var chooserSourceButton: UIButton?
    private var startupShader: ShaderDefinition? { session.startupShader }
    private var pendingSelection: ViewerSession.PendingSelection? { session.pendingSelection }
    private typealias SelectionOrigin = ViewerSession.SelectionOrigin
    var shaderSelectionTask: Task<Void, Never>? { session.selectionTask }
    var catalogRefreshTask: Task<Void, Never>? { session.refreshTask }
    @Dependency(\.continuousClock) private var hintClock
    private var catalogErrorMessage: String?
    private var renderer: Renderer?
    private var requestsController: TVRequestsController?
    private var unavailableMessage: String?
    private let picker = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let hint = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
    private let hintLabel = UILabel()
    private(set) var hintTask: Task<Void, Never>?
    private var browsingShaderID: String?
    private var pickerIsVisible = false
    private var browsingIndexPath: IndexPath?
    private lazy var selectGesture = UITapGestureRecognizer(target: self, action: #selector(selectFromRemote))
    private lazy var menuGesture = UITapGestureRecognizer(target: self, action: #selector(menuFromRemote))
    private var receivedBackAction = BackAction.system
    private var needsFirstResponder = false
    private lazy var playbackPan = UIPanGestureRecognizer(target: self, action: #selector(dragShader(_:)))
    private lazy var playPauseGesture = UITapGestureRecognizer(target: self, action: #selector(playPausePressed))
    private lazy var previousSceneGesture = UITapGestureRecognizer(target: self, action: #selector(previousScenePressed))
    private lazy var nextSceneGesture = UITapGestureRecognizer(target: self, action: #selector(nextScenePressed))
    #if DEBUG
    var playPauseTestAction: (() -> Void)?
    #endif
    private let collectionView: UICollectionView = {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        // Four columns fill a 1920-point screen between the safe area and the collection view's insets.
        layout.itemSize = CGSize(width: 400, height: 260)
        layout.minimumLineSpacing = 36
        layout.minimumInteritemSpacing = 36
        return UICollectionView(frame: .zero, collectionViewLayout: layout)
    }()

    deinit {
        hintTask?.cancel()
        localUpdatesTask?.cancel()
        localActivityTask?.cancel()
        pendingMacChoiceTask?.cancel()
    }

    override var canBecomeFirstResponder: Bool { true }
    override var preferredFocusEnvironments: [any UIFocusEnvironment] {
        guard pickerIsVisible, unavailableMessage == nil else { return [view] }
        if let returnFocusButton, !returnFocusButton.isHidden, returnFocusButton.isEnabled { return [returnFocusButton] }
        if shaders.isEmpty {
            guard catalogService.usesLocalNetwork else { return [view] }
            return [preferredEmptyPickerControl]
        }
        if visibleShaders.isEmpty { return [resetButton] }
        if let cell = collectionView.cellForItem(at: browsingIndexPath ?? preferredShaderIndexPath) { return [cell] }
        return [collectionView]
    }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        super.didUpdateFocus(in: context, with: coordinator)
        rememberPickerFocus(context.nextFocusedView, heading: context.focusHeading)
        if context.nextFocusedView === returnFocusButton { returnFocusButton = nil }
        // Focus returns here once a dialog or keyboard that was open during activation closes.
        if needsFirstResponder, context.nextFocusedView?.isDescendant(of: view) == true { reclaimFirstResponder() }
        // Route Down from controls into the preferred card without intercepting Up from cards.
        updateCardsFocusGuide(focused: context.nextFocusedView)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.accessibilityIdentifier = "shader-surface"
        session.onEvent = { [weak self] event in self?.handleSessionEvent(event) }
        buildPicker()
        buildHint()
        if catalogService.usesLocalNetwork { observeLocalConnection() }
        selectGesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.select.rawValue)]
        view.addGestureRecognizer(selectGesture)
        menuGesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        menuGesture.delegate = self
        view.addGestureRecognizer(menuGesture)
        playbackPan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirect.rawValue)]
        playbackPan.allowedPressTypes = []
        playbackPan.delegate = self
        view.addGestureRecognizer(playbackPan)
        playPauseGesture.allowedTouchTypes = []
        playPauseGesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
        playPauseGesture.delegate = self
        view.addGestureRecognizer(playPauseGesture)
        for (gesture, press) in [(previousSceneGesture, UIPress.PressType.leftArrow), (nextSceneGesture, .rightArrow)] {
            gesture.allowedTouchTypes = []
            gesture.allowedPressTypes = [NSNumber(value: press.rawValue)]
            gesture.delegate = self
            view.addGestureRecognizer(gesture)
        }
        guard let metalView = view as? MTKView else {
            showUnavailable(RendererStartupError.metalUnavailable.localizedDescription)
            return
        }
        metalView.isPaused = true
        do {
            let renderer = try withDependencies(from: self) { try rendererFactory(metalView) }
            self.renderer = renderer
            metalView.delegate = renderer
            session.attach(renderer)
            if catalogService.usesLocalNetwork {
                #if DEBUG
                let configuration = UITestConfiguration(applicationID: "me.haroldmartin.Holodeck")
                let preferences = configuration.storageSuite == nil ? UserDefaults.standard : configuration.makeUserDefaults()
                #else
                let preferences = UserDefaults.standard
                #endif
                let requests = TVRequestsController(presenter: self, renderer: renderer, client: localClient, session: session,
                    defaults: preferences, covered: { [weak self] in
                        guard let self else { return true }
                        return self.pickerIsVisible || self.presentedViewController != nil || !self.sceneIsActive || !self.sceneIsForeground
                    })
                requests.onLockChanged = { [weak self] in
                    guard let self else { return }
                    if self.requestsController?.blocksBrowsing == true, self.pickerIsVisible { self.hidePicker() }
                    self.changeMacButton.isEnabled = self.requestsController?.blocksBrowsing != true
                    self.updateNewShaderButton()
                }
                requests.onInputClosed = { [weak self] in
                    guard let self else { return }
                    self.reclaimFirstResponder()
                    self.setNeedsFocusUpdate()
                    self.updateFocusIfNeeded()
                }
                requestsController = requests
            }
        } catch {
            showUnavailable(error.localizedDescription)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        reclaimFirstResponder()
        if let activation = view.window?.windowScene?.activationState,
           activation == .foregroundActive || activation == .foregroundInactive { setSceneForeground(true) }
        if catalogService.usesLocalNetwork {
            if view.window?.windowScene?.activationState == .foregroundActive { setSceneActive(true) }
        } else { setSceneActive(view.window?.windowScene?.activationState == .foregroundActive) }
    }

    func setSceneActive(_ active: Bool) {
        if !active, pickerIsVisible, shaders.isEmpty, catalogService.usesLocalNetwork {
            emptyPickerRestoration.pending = true
        }
        sceneIsActive = active
        session.setActive(active)
        if unavailableMessage != nil { (view as? MTKView)?.isPaused = true }
        if active {
            // UIKit may clear the first responder when the app leaves the foreground.
            reclaimFirstResponder()
            if requestsController?.isTyping == true { return }
            let focused = UIFocusSystem.focusSystem(for: view)?.focusedItem as? UIView
            if !hasRestoredFocus(focused) {
                setNeedsFocusUpdate()
                updateFocusIfNeeded()
            } else { emptyPickerRestoration.pending = false }
        }
    }

    /// Waits for an open dialog or keyboard to close, because taking over from its text field ends editing.
    private func reclaimFirstResponder() {
        needsFirstResponder = requestsController?.isTyping == true || presentedViewController.map { !$0.isBeingDismissed } ?? false
        if !needsFirstResponder { becomeFirstResponder() }
    }

    private var preferredEmptyPickerControl: UIButton {
        if let button = emptyPickerFocusButton, !button.isHidden, button.isEnabled { return button }
        return changeMacButton
    }

    func hasRestoredFocus(_ focused: UIView?) -> Bool {
        if pickerIsVisible, unavailableMessage == nil {
            if shaders.isEmpty, catalogService.usesLocalNetwork { return focused === preferredEmptyPickerControl }
            if !shaders.isEmpty { return focused?.isDescendant(of: picker) == true }
        }
        return focused === view
    }

    func rememberPickerFocus(_ focused: UIView?, heading: UIFocusHeading = []) {
        guard pickerIsVisible, shaders.isEmpty, catalogService.usesLocalNetwork,
              let button = focused as? UIButton, button.isDescendant(of: localControls) else { return }
        guard emptyPickerRestoration.accepts(active: sceneIsActive,
            preferred: button === preferredEmptyPickerControl, heading: heading) else { return }
        // Active directional navigation takes ownership from programmatic restoration.
        emptyPickerFocusButton = button
    }

    func setSceneForeground(_ foreground: Bool) {
        guard sceneIsForeground != foreground else { return }
        sceneIsForeground = foreground
        requestsController?.setForeground(foreground)
        guard catalogService.usesLocalNetwork else { return }
        localActivityTask?.cancel()
        let name = UIDevice.current.name
        let client = localClient
        localActivityTask = Task { await client.setForeground(foreground, deviceName: name) }
        if !foreground { pendingMacChoiceTask?.cancel(); pendingMacChoiceTask = nil }
        else { offerMacChoiceIfNeeded() }
    }

    private func refreshCatalog() {
        guard unavailableMessage == nil else { return }
        session.refresh()
    }

    private func observeLocalConnection() {
        localUpdatesTask = Task { [weak self] in
            guard let client = self?.localClient else { return }
            let stream = await client.updates()
            for await state in stream {
                guard let self, !Task.isCancelled else { return }
                self.applyLocalState(state)
            }
        }
    }

    func applyLocalState(_ state: LocalClientState) {
        localState = state
        requestsController?.applyConnection(state)
        updateNewShaderButton()
        localStatusLabel.text = state.status.message
        if shaders.isEmpty {
            catalogErrorMessage = session.catalogFailure?.message
            updateStatus(); showLoadingHintIfNeeded()
        }
        if state.generation != localGeneration {
            localGeneration = state.generation
            session.refresh(force: true)
        }
        if localChoiceID != state.macChoiceID {
            localChoiceID = state.macChoiceID; offeredMacChoice = false
            pendingMacChoiceTask?.cancel(); pendingMacChoiceTask = nil
        }
        if state.status != .chooseMac {
            pendingMacChoiceTask?.cancel(); pendingMacChoiceTask = nil
            if let macChooser, macChooserIsAutomatic {
                self.macChooser = nil
                macChooser.dismiss(animated: true)
            }
        }
        if macChooser != nil { offeredMacChoice = true }
        offerMacChoiceIfNeeded()
    }

    private func offerMacChoiceIfNeeded() {
        guard sceneIsForeground, localState.status == .chooseMac,
              !offeredMacChoice, pendingMacChoiceTask == nil, macChooser == nil else { return }
        let clock = hintClock
        pendingMacChoiceTask = Task { [weak self] in
            while !Task.isCancelled, self?.localState.status == .chooseMac {
                if let self, self.view.window != nil, self.presentedViewController == nil, self.requestsController?.isTyping != true {
                    self.pendingMacChoiceTask = nil
                    self.showMacChooser(automatic: true)
                    return
                }
                do { try await clock.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    @objc private func checkLocalUpdates() {
        let client = localClient
        Task { await client.retry() }
        session.refresh(force: true)
    }

    @objc private func changeMac() {
        offeredMacChoice = true
        let client = localClient
        Task { await client.changeMac() }
        showMacChooser(automatic: false)
    }

    private func showMacChooser(automatic: Bool) {
        guard presentedViewController == nil else { offeredMacChoice = false; return }
        offeredMacChoice = true
        let alert = UIAlertController(title: "Choose a Mac", message: localState.macs.isEmpty
            ? "Open Holodeck on your Mac and configure its shader folder, then search again." : nil, preferredStyle: .alert)
        let client = localClient
        for mac in localState.macs {
            alert.addAction(UIAlertAction(title: mac.name, style: .default) { [weak self] _ in
                self?.macChooser = nil
                Task { await client.choose(mac.id) }
            })
        }
        alert.addAction(UIAlertAction(title: "Search Again", style: .default) { [weak self] _ in
            self?.offeredMacChoice = false
            self?.macChooser = nil
            Task { await client.retry() }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.cancelMacChoice()
        })
        macChooser = alert; macChooserIsAutomatic = automatic
        present(alert, animated: true)
    }

    func cancelMacChoice() {
        macChooser = nil; offeredMacChoice = true
        let client = localClient
        Task { await client.cancelMacChoice() }
    }

    private func handleSessionEvent(_ event: ViewerSession.Event) {
        defer { updateInteractionState() }
        switch event {
        case .catalogLoading:
            updateCatalogNotice()
            if shaders.isEmpty {
                catalogErrorMessage = nil
                updateStatus()
                showLoadingHintIfNeeded()
            }
        case .catalogCacheChecked:
            if shaders.isEmpty, catalogService.usesLocalNetwork { showPicker() }
            updateStatus()
            showLoadingHintIfNeeded()
        case .catalogFinished:
            updateCatalogNotice()
        case .catalogFailed:
            updateCatalogNotice()
            guard shaders.isEmpty else { return }
            catalogErrorMessage = session.catalogFailure?.message
            updateStatus()
            showLoadingHintIfNeeded()
        case .catalogChanged:
            if !shaders.isEmpty { emptyPickerFocusButton = nil; emptyPickerRestoration.pending = false }
            catalogErrorMessage = nil
            (view as? ShowcaseMetalView)?.acceptsFocus = !pickerIsVisible || unavailableMessage != nil
            refreshBrowsing()
        case .selectionStarted:
            hintTask?.cancel()
            hint.isHidden = true
            showLoadingHintIfNeeded()
            updateStatus()
            updateVisibleCards()
        case .activated(let origin):
            updateStatus()
            updateVisibleCards()
            if origin == .startup {
                if !pickerIsVisible { showStartupHint() }
            } else {
                hidePicker(cancelSelection: false)
            }
        case .selectionFailed:
            if requestsController?.blocksBrowsing != true { showPicker() }
            updateStatus()
        }
    }

    func applyCatalog(_ snapshot: ValidatedCatalog) { session.applyCatalog(snapshot) }

    private func buildPicker() {
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.isHidden = true
        picker.accessibilityIdentifier = "shader-picker"
        view.addSubview(picker)

        let eyebrow = UILabel()
        eyebrow.text = "HOLODECK / SHADER SHOWCASE"
        eyebrow.font = .systemFont(ofSize: 16, weight: .bold)
        eyebrow.textColor = UIColor.white.withAlphaComponent(0.65)
        let title = UILabel()
        title.text = "Choose a shader"
        title.font = .systemFont(ofSize: 36, weight: .semibold)
        title.textColor = .white
        statusLabel.font = .systemFont(ofSize: 20)
        statusLabel.textColor = UIColor.white.withAlphaComponent(0.8)
        statusLabel.accessibilityIdentifier = "shader-status"
        spinner.hidesWhenStopped = true
        spinner.color = .white
        spinner.accessibilityIdentifier = "shader-loading"
        statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let statusRow = UIStackView(arrangedSubviews: [spinner, statusLabel, updateNotice])
        statusRow.accessibilityIdentifier = "shader-status-row"
        statusRow.spacing = 12
        statusRow.alignment = .center
        statusRow.heightAnchor.constraint(equalToConstant: max(40, spinner.intrinsicContentSize.height)).isActive = true
        buildFilterControls()
        updateNotice.font = .systemFont(ofSize: 17)
        updateNotice.textColor = UIColor.white.withAlphaComponent(0.7)
        updateNotice.accessibilityIdentifier = "catalog-update-notice"
        updateNotice.isHidden = true
        localStatusLabel.font = .systemFont(ofSize: 18)
        localStatusLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        localStatusLabel.numberOfLines = 2
        localStatusLabel.accessibilityIdentifier = "mac-connection-status"
        localStatusLabel.isHidden = !catalogService.usesLocalNetwork
        changeMacButton.setTitle("Change Mac", for: .normal)
        changeMacButton.accessibilityIdentifier = "change-mac"
        changeMacButton.addTarget(self, action: #selector(changeMac), for: .primaryActionTriggered)
        checkUpdatesButton.setTitle("Check for Scene Updates", for: .normal)
        checkUpdatesButton.accessibilityIdentifier = "check-scene-updates"
        checkUpdatesButton.addTarget(self, action: #selector(checkLocalUpdates), for: .primaryActionTriggered)
        newShaderButton.setTitle("New", for: .normal)
        newShaderButton.accessibilityIdentifier = "new-shader"
        newShaderButton.addTarget(self, action: #selector(openRequestInput), for: .primaryActionTriggered)
        newShaderButton.isEnabled = false
        localControls.addArrangedSubview(changeMacButton)
        localControls.addArrangedSubview(checkUpdatesButton)
        localControls.addArrangedSubview(newShaderButton)
        newFromPhotoButton.setTitle("New from Photo", for: .normal)
        newFromPhotoButton.accessibilityIdentifier = "new-shader-from-photo"
        newFromPhotoButton.addTarget(self, action: #selector(openPhotoCapture), for: .primaryActionTriggered)
        newFromPhotoButton.isHidden = true
        localControls.addArrangedSubview(newFromPhotoButton)
        localControls.spacing = 24
        localControls.isHidden = !catalogService.usesLocalNetwork
        let heading = UIStackView(arrangedSubviews: [eyebrow, title, statusRow, localStatusLabel, localControls, filterControls])
        heading.axis = .vertical
        heading.spacing = 8
        heading.translatesAutoresizingMaskIntoConstraints = false
        picker.contentView.addSubview(heading)

        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.accessibilityIdentifier = "shader-cards"
        collectionView.backgroundColor = .clear
        // The bottom inset keeps the last row clear of the safe area and the request progress message.
        collectionView.contentInset = UIEdgeInsets(top: 16, left: 16, bottom: 160, right: 16)
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.showsVerticalScrollIndicator = false
        collectionView.remembersLastFocusedIndexPath = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ShaderCardCell.self, forCellWithReuseIdentifier: ShaderCardCell.reuseIdentifier)
        emptyResults.text = "No matching shaders"
        emptyResults.textColor = .white
        emptyResults.textAlignment = .center
        emptyResults.font = .systemFont(ofSize: 24)
        emptyResults.accessibilityIdentifier = "no-matching-shaders"
        collectionView.backgroundView = emptyResults
        updateFilterControls()
        picker.contentView.addSubview(collectionView)
        picker.contentView.addLayoutGuide(cardsFocusGuide)
        cardsFocusGuide.preferredFocusEnvironments = [collectionView]
        collectionView.addLayoutGuide(lastRowFocusGuide)
        lastRowFocusGuide.isEnabled = false
        NSLayoutConstraint.activate([
            cardsFocusGuide.topAnchor.constraint(equalTo: filterControls.bottomAnchor),
            cardsFocusGuide.bottomAnchor.constraint(equalTo: collectionView.topAnchor),
            cardsFocusGuide.leadingAnchor.constraint(equalTo: collectionView.leadingAnchor),
            cardsFocusGuide.trailingAnchor.constraint(equalTo: collectionView.trailingAnchor),
            picker.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            picker.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            picker.topAnchor.constraint(equalTo: view.topAnchor),
            picker.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            heading.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            heading.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            heading.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 10),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            lastRowFocusFrame.top, lastRowFocusFrame.leading, lastRowFocusFrame.width, lastRowFocusFrame.height
        ])
    }

    private func buildHint() {
        hint.translatesAutoresizingMaskIntoConstraints = false
        hint.accessibilityIdentifier = "shader-hint"
        hint.layer.cornerRadius = 18
        hint.clipsToBounds = true
        hintLabel.text = startupShader.map(loadingMessage) ?? catalogLoadingMessage
        hintLabel.font = .systemFont(ofSize: 23, weight: .medium)
        hintLabel.textColor = .white
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hint.contentView.addSubview(hintLabel)
        view.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -28),
            hintLabel.leadingAnchor.constraint(equalTo: hint.contentView.leadingAnchor, constant: 26),
            hintLabel.trailingAnchor.constraint(equalTo: hint.contentView.trailingAnchor, constant: -26),
            hintLabel.topAnchor.constraint(equalTo: hint.contentView.topAnchor, constant: 16),
            hintLabel.bottomAnchor.constraint(equalTo: hint.contentView.bottomAnchor, constant: -16)
        ])
    }

    private var catalogLoadingMessage: String {
        if catalogService.usesLocalNetwork, shaders.isEmpty { return localState.status.message }
        return session.hasCheckedCache ? "Downloading shaders…" : "Loading scenes…"
    }

    private func updateInteractionState() {
        if unavailableMessage == nil && (pendingSelection != nil || (shaders.isEmpty && session.isRefreshing)) {
            spinner.startAnimating()
        } else { spinner.stopAnimating() }
        updateNewShaderButton()
    }

    private func updateNewShaderButton() {
        newShaderButton.isEnabled = session.activeShader != nil && pendingSelection == nil && requestsController?.canInput == true
        newFromPhotoButton.isEnabled = newShaderButton.isEnabled
        newFromPhotoButton.isHidden = photoCamera == nil || !localState.photosSupported
    }

    var backAction: BackAction {
        guard unavailableMessage == nil else { return .system }
        if let dialog = presentedViewController {
            if dialog.isBeingPresented || dialog.isBeingDismissed { return .ignore }
            // Other dialogs handle their own Back press.
            return dialog === chooser ? .closeChooser : .system
        }
        // The request keyboard handles its own Back press.
        if requestsController?.isTyping == true { return .system }
        if pickerIsVisible {
            if pendingSelection != nil { return .closeGallery }
            // Without playback, Back can reveal startup loading but not a failed startup.
            return session.activeShader != nil || session.requiresExplicitSelection ? .system : .closeGallery
        }
        // A request continues on the Mac, so Back can leave while it locks the Gallery.
        if requestsController?.blocksBrowsing == true { return .system }
        return session.activeShader != nil ? .openGallery : .system
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
        // The Gallery and dialogs need arrow presses to move focus.
        if isSceneGesture(gestureRecognizer) { return canSwitchScenes }
        guard gestureRecognizer === menuGesture else { return true }
        // Decide when the press begins. A dialog can finish closing before it ends.
        receivedBackAction = backAction
        return receivedBackAction != .system
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === menuGesture { return true }
        if isSceneGesture(gestureRecognizer) { return canSwitchScenes }
        #if DEBUG
        if gestureRecognizer === playPauseGesture, playPauseTestAction != nil { return true }
        #endif
        return acceptsShaderInput
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        Task { await catalogService.trimPreviewCaches() }
    }

    private func showPicker() {
        guard requestsController?.blocksBrowsing != true else { return }
        let wasVisible = pickerIsVisible
        selectGesture.isEnabled = false
        hintTask?.cancel()
        hint.isHidden = true
        pickerIsVisible = true
        updateInteractionState()
        (view as? ShowcaseMetalView)?.acceptsFocus = unavailableMessage != nil || (shaders.isEmpty && !catalogService.usesLocalNetwork)
        picker.isHidden = false
        updateFilterControls()
        if pendingSelection == nil { updateStatus() }
        updateVisibleCards()
        guard !wasVisible else { return }
        returnFocusButton = nil
        let openingIndexPath = preferredShaderIndexPath
        browsingIndexPath = openingIndexPath
        browsingShaderID = visibleShaders.indices.contains(preferredShaderIndexPath.item) ? visibleShaders[preferredShaderIndexPath.item].id : nil
        view.layoutIfNeeded()
        if unavailableMessage == nil, !visibleShaders.isEmpty {
            collectionView.scrollToItem(at: preferredShaderIndexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        // Layout can deliver focus callbacks for the previously visible item.
        emptyPickerFocusButton = nil
        emptyPickerRestoration.pending = false
        browsingIndexPath = openingIndexPath
        browsingShaderID = visibleShaders.indices.contains(openingIndexPath.item) ? visibleShaders[openingIndexPath.item].id : nil
        collectionView.setNeedsFocusUpdate()
        collectionView.updateFocusIfNeeded()
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    private func hidePicker(cancelSelection: Bool = true) {
        defer { updateInteractionState() }
        guard unavailableMessage == nil else { return }
        if cancelSelection, pendingSelection?.origin == .user {
            session.cancelPendingSelection(resumeStartup: true)
            updateVisibleCards()
        }
        // Back can reveal a loading startup, but never an empty viewer after a compile failure.
        if !shaders.isEmpty, session.activeShader == nil, pendingSelection == nil {
            updateStatus()
            return
        }
        pickerIsVisible = false
        chooser?.dismiss(animated: false)
        chooser = nil
        chooserSourceButton = nil
        returnFocusButton = nil
        emptyPickerFocusButton = nil
        emptyPickerRestoration.pending = false
        selectGesture.isEnabled = true
        (view as? ShowcaseMetalView)?.acceptsFocus = true
        picker.isHidden = true
        showLoadingHintIfNeeded()
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    private func chooseShader(_ shader: ShaderDefinition, origin: SelectionOrigin = .user) {
        guard renderer != nil, unavailableMessage == nil else { return }
        if let active = session.activeShader, active.id == shader.id, active.sourceHash == shader.sourceHash {
            // Return to the playing scene without restarting it.
            if let failure = session.selectionFailure { session.dismissFailure(id: failure.id) }
            hidePicker()
            updateStatus()
            return
        }
        session.select(shader, origin: origin)
    }

    @objc private func selectFromRemote() {
        guard !pickerIsVisible, presentedViewController == nil, requestsController?.blocksBrowsing != true else { return }
        if session.activeShader == nil { openPickerFromRemote() }
        else { openRequestInput() }
    }

    @objc private func menuFromRemote() {
        switch receivedBackAction {
        case .openGallery: openPickerFromRemote()
        case .closeGallery, .closeChooser: closePickerFromRemote()
        case .ignore, .system: break
        }
    }

    @objc private func openRequestInput() {
        guard session.activeShader != nil, pendingSelection == nil else { return }
        requestsController?.compose()
        // Focus comes back to New once the keyboard closes.
        if pickerIsVisible, requestsController?.isTyping == true { returnFocusButton = newShaderButton }
    }

    @objc private func openPhotoCapture() {
        guard let photoCamera, presentedViewController == nil, session.activeShader != nil, pendingSelection == nil else { return }
        let capture = withDependencies(from: self) {
            PhotoCaptureViewController(camera: photoCamera) { [weak self] photo in self?.closePhotoCapture(using: photo) }
        }
        present(capture, animated: true)
    }

    /// Returns to the Gallery, then opens the keyboard if there is a photo to describe.
    private func closePhotoCapture(using photo: Data?) {
        let resume = { [self] in
            if let photo { requestsController?.compose(photo: photo) }
            if pickerIsVisible, requestsController?.isTyping == true { returnFocusButton = newFromPhotoButton }
            else { restoreControlFocus(to: newFromPhotoButton) }
        }
        // UIKit may have dismissed the camera already.
        if presentedViewController == nil { resume() } else { dismiss(animated: true, completion: resume) }
    }

    private var acceptsPlaybackInput: Bool {
        sceneIsActive && sceneIsForeground && unavailableMessage == nil
            && !pickerIsVisible && presentedViewController == nil && requestsController?.blocksBrowsing != true
            && requestsController?.isTyping != true
    }

    private var acceptsShaderInput: Bool { acceptsPlaybackInput && renderer?.acceptsInteraction == true }

    private var canSwitchScenes: Bool { acceptsPlaybackInput && session.activeShader != nil }

    private func isSceneGesture(_ gesture: UIGestureRecognizer) -> Bool {
        gesture === previousSceneGesture || gesture === nextSceneGesture
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === playbackPan || otherGestureRecognizer === playbackPan else { return false }
        let buttonGesture = gestureRecognizer === playbackPan ? otherGestureRecognizer : gestureRecognizer
        return buttonGesture === selectGesture || buttonGesture === menuGesture || buttonGesture === playPauseGesture
            || isSceneGesture(buttonGesture)
    }

    @objc private func dragShader(_ pan: UIPanGestureRecognizer) {
        let translation = pan.translation(in: view)
        pan.setTranslation(.zero, in: view)
        guard acceptsShaderInput, pan.state == .began || pan.state == .changed || pan.state == .ended else { return }
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        renderer?.moveInteraction(by: SIMD2(Float(translation.x / size.width), Float(translation.y / size.height)))
    }

    @objc private func playPausePressed() {
        #if DEBUG
        if let playPauseTestAction {
            playPauseTestAction()
            return
        }
        #endif
        guard acceptsShaderInput else { return }
        renderer?.triggerInteractionRipple()
    }

    @objc private func previousScenePressed() { switchScene(by: -1) }
    @objc private func nextScenePressed() { switchScene(by: 1) }

    /// Plays the neighboring scene in the Gallery's filtered order, wrapping at either end.
    func switchScene(by offset: Int) {
        // Count from a scene that is still loading so quick presses keep advancing.
        guard canSwitchScenes, let current = pendingSelection?.shader ?? session.activeShader else { return }
        let scenes = visibleShaders
        guard !scenes.isEmpty else { return }
        // Filters or a catalog update can leave the current scene out. Start from the end being entered.
        let index = scenes.firstIndex { $0.id == current.id }.map { $0 + offset } ?? (offset > 0 ? 0 : -1)
        chooseShader(scenes[(index + scenes.count) % scenes.count])
    }

    @objc func openPickerFromRemote() {
        showPicker()
        if shaders.isEmpty { refreshCatalog() }
    }

    @objc func closePickerFromRemote() {
        guard pickerIsVisible, unavailableMessage == nil else { return }
        if let chooser, chooser.presentingViewController != nil {
            let sender = chooserSourceButton
            chooser.dismiss(animated: true) { [weak self] in self?.restoreControlFocus(to: sender) }
            self.chooser = nil
            chooserSourceButton = nil
            return
        }
        chooser = nil
        hidePicker()
    }

    private func showLoadingHintIfNeeded() {
        guard unavailableMessage == nil else { hint.isHidden = true; return }
        if shaders.isEmpty {
            hintLabel.text = catalogErrorMessage ?? catalogLoadingMessage
            hint.isHidden = pickerIsVisible
            return
        }
        guard !pickerIsVisible, renderer?.activeShader == nil,
              let selection = pendingSelection, selection.origin == .startup else { return }
        hintLabel.text = loadingMessage(selection.shader)
        hint.isHidden = false
    }

    private func showStartupHint() {
        hintLabel.text = requestsController?.canInput == true ? "Menu for Gallery · Select for Input" : "Menu for Gallery"
        hint.isHidden = false
        let clock = hintClock
        hintTask = withDependencies(from: self) {
            Task { [weak self] in
                do { try await clock.sleep(for: .seconds(4)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.hint.isHidden = true
            }
        }
    }

    private func updateStatus() {
        if let unavailableMessage {
            statusLabel.text = unavailableMessage
        } else if shaders.isEmpty {
            statusLabel.text = catalogErrorMessage ?? catalogLoadingMessage
        } else if let pendingSelection {
            statusLabel.text = loadingMessage(pendingSelection.shader)
        } else if case .selection(let shader, _) = session.failure?.operation {
            statusLabel.text = "Couldn’t load \(shader.title). Choose another shader."
        } else if let active = renderer?.activeShader {
            statusLabel.text = "Now showing \(active.title) · Select to play · Back to exit"
        } else {
            statusLabel.text = "Select a shader to begin"
        }
    }

    private func loadingMessage(_ shader: ShaderDefinition) -> String { "Loading \(shader.title)…" }

    private func showUnavailable(_ message: String) {
        unavailableMessage = message
        session.cancelPendingSelection()
        (view as? MTKView)?.isPaused = true
        spinner.stopAnimating()
        collectionView.isUserInteractionEnabled = false
        showPicker()
    }

    private var preferredShaderIndexPath: IndexPath {
        let ids = [renderer?.activeShader?.id, startupShader?.id, catalog?.initialShader.id].compactMap { $0 }
        let visible = visibleShaders
        let index = ids.lazy.compactMap { id in visible.firstIndex { $0.id == id } }.first ?? 0
        return IndexPath(item: index, section: 0)
    }

    private func updateVisibleCards() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) as? ShaderCardCell else { continue }
            configure(cell, at: indexPath)
        }
    }

    private func configure(_ cell: ShaderCardCell, at indexPath: IndexPath) {
        guard visibleShaders.indices.contains(indexPath.item) else { return }
        let shader = visibleShaders[indexPath.item]
        cell.configure(shader: shader, active: renderer?.activeShader?.id == shader.id,
                       loading: pendingSelection?.shader.id == shader.id, catalogService: catalogService)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        visibleShaders.count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ShaderCardCell.reuseIdentifier, for: indexPath) as! ShaderCardCell
        configure(cell, at: indexPath)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard visibleShaders.indices.contains(indexPath.item) else { return }
        chooseShader(visibleShaders[indexPath.item])
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard indexPath.item == visibleShaders.count - 1 else { return }
        let insets = collectionView.adjustedContentInset
        let emptyWidth = collectionView.bounds.width - insets.left - insets.right - cell.frame.maxX
        lastRowFocusFrame.top.constant = cell.frame.minY
        lastRowFocusFrame.leading.constant = cell.frame.maxX
        lastRowFocusFrame.width.constant = max(0, emptyWidth)
        lastRowFocusFrame.height.constant = cell.frame.height
        lastRowFocusGuide.preferredFocusEnvironments = [cell]
        lastRowFocusGuide.isEnabled = emptyWidth > 0
    }

    func indexPathForPreferredFocusedView(in collectionView: UICollectionView) -> IndexPath? {
        guard !visibleShaders.isEmpty else { return nil }
        return browsingIndexPath ?? preferredShaderIndexPath
    }

    func collectionView(_ collectionView: UICollectionView, didUpdateFocusIn context: UICollectionViewFocusUpdateContext,
                        with coordinator: UIFocusAnimationCoordinator) {
        if let indexPath = context.nextFocusedIndexPath {
            returnFocusButton = nil
            browsingIndexPath = indexPath
            browsingShaderID = visibleShaders.indices.contains(indexPath.item) ? visibleShaders[indexPath.item].id : nil
        }
    }

    private func buildFilterControls() {
        filterControls.axis = .horizontal
        filterControls.spacing = 24
        filterControls.alignment = .center
        for (button, id) in [(collectionButton, "collection-filter"), (moodButton, "mood-filter"), (motionButton, "motion-filter"), (resetButton, "reset-filters"), (retryUpdatesButton, "retry-scene-updates")] {
            button.accessibilityIdentifier = id
            button.titleLabel?.font = .systemFont(ofSize: 20, weight: .medium)
            filterControls.addArrangedSubview(button)
            button.heightAnchor.constraint(equalToConstant: 54).isActive = true
        }
        collectionButton.addTarget(self, action: #selector(chooseCollection), for: .primaryActionTriggered)
        moodButton.addTarget(self, action: #selector(chooseMood), for: .primaryActionTriggered)
        motionButton.addTarget(self, action: #selector(chooseMotion), for: .primaryActionTriggered)
        resetButton.addTarget(self, action: #selector(resetFilters), for: .primaryActionTriggered)
        retryUpdatesButton.setTitle("Retry Updates", for: .normal)
        retryUpdatesButton.isHidden = true
        retryUpdatesButton.addTarget(self, action: #selector(retryUpdates), for: .primaryActionTriggered)
    }

    private func updateFilterControls() {
        // Hidden filters keep their space, so the cards below don't move.
        let showsFilters = !shaders.isEmpty && unavailableMessage == nil
        filterControls.alpha = showsFilters ? 1 : 0
        filterControls.isUserInteractionEnabled = showsFilters
        collectionButton.setTitle("Collection: " + (collections.first { $0.id == collectionID }?.name ?? "All"), for: .normal)
        moodButton.setTitle("Mood: " + (mood.isEmpty ? "Any" : mood.capitalized), for: .normal)
        motionButton.setTitle("Motion: " + (motion.isEmpty ? "Any" : motion.capitalized), for: .normal)
        moodButton.isHidden = catalog?.moods.isEmpty != false
        motionButton.isHidden = catalog?.motions.isEmpty != false
        resetButton.setTitle("Reset Filters", for: .normal)
        resetButton.isHidden = collectionID == "all" && mood.isEmpty && motion.isEmpty
        emptyResults.isHidden = shaders.isEmpty || !visibleShaders.isEmpty
        updateCatalogNotice()
        updateCardsFocusGuide(focused: UIFocusSystem.focusSystem(for: view)?.focusedItem as? UIView)
    }

    private func updateCatalogNotice() {
        updateNotice.text = session.catalogUpdateFailure?.message
        updateNotice.isHidden = session.catalogUpdateFailure == nil
        let wasFocused = UIFocusSystem.focusSystem(for: view)?.focusedItem === retryUpdatesButton
        retryUpdatesButton.isHidden = session.catalogUpdateFailure == nil
        retryUpdatesButton.isEnabled = !session.isRefreshing
        if wasFocused, retryUpdatesButton.isHidden { restoreControlFocus(to: collectionButton) }
    }

    private func updateCardsFocusGuide(focused: UIView?) {
        cardsFocusGuide.isEnabled = pickerIsVisible && unavailableMessage == nil && !visibleShaders.isEmpty
            && (focused?.isDescendant(of: filterControls) == true || focused?.isDescendant(of: localControls) == true)
    }

    @objc private func retryUpdates() {
        if let failure = session.catalogUpdateFailure { session.retry(failure) }
    }

    private func refreshBrowsing(returningTo button: UIButton? = nil) {
        let focused = UIFocusSystem.focusSystem(for: view)?.focusedItem as? UIButton
        let focusedControl = focused?.isDescendant(of: filterControls) == true || focused?.isDescendant(of: localControls) == true ? focused : nil
        if !collections.contains(where: { $0.id == collectionID }) { collectionID = "all" }
        if catalog?.moods.contains(mood) != true { mood = "" }
        if catalog?.motions.contains(motion) != true { motion = "" }
        updateFilterControls()
        browsingIndexPath = browsingShaderID.flatMap { id in visibleShaders.firstIndex { $0.id == id }.map { IndexPath(item: $0, section: 0) } }
        browsingIndexPath = browsingIndexPath ?? (visibleShaders.isEmpty ? nil : preferredShaderIndexPath)
        browsingShaderID = browsingIndexPath.map { visibleShaders[$0.item].id }
        lastRowFocusGuide.isEnabled = false
        collectionView.reloadData()
        updateStatus()
        if pickerIsVisible {
            view.layoutIfNeeded()
            if let browsingIndexPath { collectionView.scrollToItem(at: browsingIndexPath, at: .centeredVertically, animated: false) }
            collectionView.layoutIfNeeded()
            if chooser?.presentingViewController == nil { restoreControlFocus(to: button ?? focusedControl) }
        }
    }

    private func restoreControlFocus(to button: UIButton? = nil) {
        // While the keyboard is open, focus stays there.
        guard pickerIsVisible, requestsController?.isTyping != true else { return }
        returnFocusButton = button.map { $0.isHidden || !$0.isEnabled ? collectionButton : $0 }
        defer { returnFocusButton = nil }
        setNeedsFocusUpdate()
        updateFocusIfNeeded()
    }

    private func showOptions(_ title: String, values: [(String, String)], selected: String, sender: UIButton,
                             apply: @escaping (String) -> Void) {
        guard chooser?.presentingViewController == nil else { return }
        chooserSourceButton = sender
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        for (value, label) in values {
            let action = UIAlertAction(title: label, style: .default) { [weak self] _ in
                apply(value)
                self?.chooser = nil
                self?.chooserSourceButton = nil
                self?.refreshBrowsing(returningTo: sender)
            }
            alert.addAction(action)
            if value == selected { alert.preferredAction = action }
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.chooser = nil
            self?.chooserSourceButton = nil
            self?.restoreControlFocus(to: sender)
        })
        chooser = alert
        present(alert, animated: true)
    }

    @objc private func chooseCollection() {
        showOptions("Collection", values: [("all", "All")] + collections.map { ($0.id, $0.name) }, selected: collectionID, sender: collectionButton) { [weak self] in self?.collectionID = $0 }
    }
    @objc private func chooseMood() {
        showOptions("Mood", values: [("", "Any")] + (catalog?.moods ?? []).map { ($0, $0.capitalized) }, selected: mood, sender: moodButton) { [weak self] in self?.mood = $0 }
    }
    @objc private func chooseMotion() {
        showOptions("Motion", values: [("", "Any")] + (catalog?.motions ?? []).map { ($0, $0.capitalized) }, selected: motion, sender: motionButton) { [weak self] in self?.motion = $0 }
    }
    @objc private func resetFilters() { collectionID = "all"; mood = ""; motion = ""; refreshBrowsing(returningTo: collectionButton) }
}
