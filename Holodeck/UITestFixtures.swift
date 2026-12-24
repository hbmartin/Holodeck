import HolodeckCore
#if DEBUG
import UIKit
import MetalKit
import Dependencies

/// App-side controls let UI regressions finish startup without timing delays.
final class UITestFixtures: NSObject {
    private let arguments: [String]
    private let configuration: UITestConfiguration
    private let gate = InitialShaderGate()
    private weak var controller: GameViewController?
    private var catalogFixture: ValidatedCatalog?

    init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        let configuration = UITestConfiguration(arguments: arguments, applicationID: "me.haroldmartin.Holodeck")
        self.configuration = configuration
        self.arguments = arguments
        catalogFixture = configuration.catalog
    }

    func configure(_ dependencies: inout DependencyValues) {
        let holdsStartup = arguments.contains("--ui-test-hold-initial-shader")
        let failsStartup = arguments.contains("--ui-test-fail-initial-shader")
        precondition(!(holdsStartup || failsStartup || arguments.contains("--ui-test-pending-pairing")) || catalogFixture != nil,
                     "Startup UI test controls require a valid HOLODECK_UI_TEST_CATALOG fixture")
        if configuration.storageSuite != nil {
            dependencies.sunLocation = { NoSunLocation() }
            dependencies.photoCamera = { nil }
            configuration.cleanupStorageSuite()
            if configuration.contains("--ui-test-cleanup-storage-suite"), let suite = configuration.storageSuite {
                try? LocalCatalogClient.removeTestingSecrets(namespace: suite)
            }
            dependencies.shaderPreferences = configuration.makeUserDefaults().map(ShaderPreferences.userDefaults) ?? .inMemory()
            dependencies.catalogService = configuration.makeCatalogService()
            if let client = configuration.makeShaderRequestsClient() ?? configuration.makePendingPairingClient() { dependencies.localCatalogClient = client }
        }
        if arguments.contains("--ui-test-photo-camera") { dependencies.photoCamera = { FixturePhotoCamera() } }
        if arguments.contains("--ui-test-metal-unavailable") {
            dependencies.metalDevice = nil
        } else if holdsStartup || failsStartup {
            let gate = gate
            let failsInitial = arguments.contains("--ui-test-fail-initial-shader")
            let savedID = dependencies.shaderPreferences.lastShaderID()
            let startupID = catalogFixture!.startupShader(savedID: savedID).id
            dependencies.shaderCompilerFactory = { device, pixelFormat in
                HeldInitialShaderCompiler(device: device, pixelFormat: pixelFormat, startupID: startupID,
                                          gate: gate, holdsInitial: holdsStartup, failsInitial: failsInitial)
            }
        }
    }

    func installControls(on controller: GameViewController) {
        self.controller = controller
        if arguments.contains("--ui-test-hold-initial-shader") {
            controller.playPauseTestAction = { [weak self] in self?.releaseInitialShader() }
        } else if arguments.contains("--ui-test-refresh-catalog") {
            controller.playPauseTestAction = { [weak self] in self?.refreshCatalog() }
        } else if arguments.contains("--ui-test-repeat-activation") {
            controller.playPauseTestAction = { [weak self] in self?.repeatActivation() }
        }
    }

    private func releaseInitialShader() {
        Task { await gate.release() }
    }

    private func refreshCatalog() {
        guard var snapshot = catalogFixture?.snapshot else { return }
        var added = snapshot.manifest.shaders[0]
        added.id = "ninth-shader"
        added.name = "Ninth Shader"
        added.sourcePath = "sources/ninth-shader.metal"
        added.previewPath = "previews/ninth-shader.png"
        snapshot.sources[added.id] = snapshot.sources[snapshot.manifest.shaders[0].id]
        snapshot.manifest.shaders.reverse()
        snapshot.manifest.shaders.append(added)
        snapshot.publicationRevision = String(repeating: "a", count: 40)
        if let validated = try? snapshot.validated() { controller?.applyCatalog(validated) }
    }

    private func repeatActivation() {
        controller?.setSceneActive(false)
        controller?.setSceneActive(true)
        controller?.setSceneActive(true)
    }
}

/// The Simulator has no camera, so this one always shows the same picture.
private final class FixturePhotoCamera: PhotoCamera {
    let preview = UIView()
    var onDisconnect: (() -> Void)?
    var onInterruptionChanged: ((Bool) -> Void)?
    init() { preview.backgroundColor = .systemTeal }
    func start(presenting _: UIViewController) async throws -> Bool { true }
    func capture() async throws -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            UIColor.systemOrange.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 200, y: 120, width: 240, height: 240))
        }
    }
    func stop() {}
}

private actor HeldInitialShaderCompiler: ShaderCompiling {
    private let compiler: ShaderCompiler
    private let gate: InitialShaderGate
    private let failsInitial: Bool
    private let holdsInitial: Bool
    private let startupID: String
    private var receivedInitial = false

    init(device: any MTLDevice, pixelFormat: MTLPixelFormat, startupID: String,
         gate: InitialShaderGate, holdsInitial: Bool, failsInitial: Bool) {
        compiler = ShaderCompiler(device: device, pixelFormat: pixelFormat)
        self.startupID = startupID
        self.gate = gate
        self.failsInitial = failsInitial
        self.holdsInitial = holdsInitial
    }

    func pipeline(for shader: any ShaderProgram) async throws -> ShaderPipeline {
        if shader.id == startupID {
            let isFirst = !receivedInitial
            receivedInitial = true
            if holdsInitial { await gate.wait() }
            if isFirst && failsInitial { throw ShaderCompilationError.missingFunction("fragmentShader") }
        }
        return try await compiler.pipeline(for: shader)
    }
}

private actor InitialShaderGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}
#endif
