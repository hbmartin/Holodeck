#if os(macOS)
import Foundation
import Darwin
import HolodeckCatalog
import HolodeckRequestModel

nonisolated enum RequestPaths {
    static func canonical(_ url: URL, remainingLinks: Int = 40) -> String {
        if let path = realpath(url.path, nil) { defer { free(path) }; return String(cString: path) }
        if remainingLinks > 0, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) {
            let destination = target.hasPrefix("/") ? URL(fileURLWithPath: target)
                : url.deletingLastPathComponent().appendingPathComponent(target)
            return canonical(destination.standardizedFileURL, remainingLinks: remainingLinks - 1)
        }
        let parent = url.deletingLastPathComponent()
        guard parent.path != url.path else { return url.standardizedFileURL.path }
        return URL(fileURLWithPath: canonical(parent, remainingLinks: remainingLinks)).appendingPathComponent(url.lastPathComponent).path
    }
}

nonisolated struct DetachedCheckoutAcknowledgement: Codable, Sendable, Equatable {
    var requestID: UUID
    var directory: String
    var repository: String
    var checkoutID: String?
}

nonisolated public struct ShaderRequestConfiguration: Codable, Sendable, Equatable {
    public var repository: String
    public var codex: String
    public var python: String
    public var git: String
    public var shaderTool: String
    public var model: String
    public var reasoning: String
    public var fastMode = false
    public var checkoutID: String?
    var detachedOwner: DetachedCheckoutAcknowledgement?
    public var enabled: Bool
    private enum CodingKeys: String, CodingKey {
        case repository, codex, python, git, shaderTool, model, reasoning, fastMode, checkoutID, detachedOwner, enabled
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        repository = try values.decode(String.self, forKey: .repository)
        codex = try values.decode(String.self, forKey: .codex)
        python = try values.decode(String.self, forKey: .python)
        git = try values.decode(String.self, forKey: .git)
        shaderTool = try values.decode(String.self, forKey: .shaderTool)
        model = try values.decode(String.self, forKey: .model)
        reasoning = try values.decode(String.self, forKey: .reasoning)
        // Older preferences and captured jobs predate the Fast opt-in.
        fastMode = values.contains(.fastMode) ? try values.decode(Bool.self, forKey: .fastMode) : false
        checkoutID = try values.decodeIfPresent(String.self, forKey: .checkoutID)
        detachedOwner = try values.decodeIfPresent(DetachedCheckoutAcknowledgement.self, forKey: .detachedOwner)
        enabled = try values.decode(Bool.self, forKey: .enabled)
    }
    /// Only preferences and their UserDefaults copy support these two legacy omissions.
    /// Captured requests, operation bindings and recovery evidence use strict Codable.
    public static func decodePreferences(_ bytes: Data) throws -> Self {
        guard var object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            return try JSONDecoder().decode(Self.self, from: bytes)
        }
        if object["shaderTool"] == nil { object["shaderTool"] = "" }
        if object["reasoning"] == nil { object["reasoning"] = "high" }
        return try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: object))
    }
    public init(repository: String = "", codex: String = "/opt/homebrew/bin/codex", python: String = "/usr/bin/python3",
                git: String = "/usr/bin/git", shaderTool: String = "", model: String = "", reasoning: String = "high", enabled: Bool = false) {
        self.repository = repository; self.codex = codex; self.python = python; self.git = git
        self.shaderTool = shaderTool; self.model = model; self.reasoning = reasoning; self.enabled = enabled
    }
}

nonisolated private struct RequestWorkerReplyLimitError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

nonisolated private struct RequestClarificationLimitError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

nonisolated private struct RequestWorkerRetainedFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

nonisolated struct RequestWorkerEvent: Decodable, Sendable {
    var event: String
    var timing: RequestWorkerTiming?
    var recoveryRequired: Bool?
    var failureKind: String?
    var retryable: Bool?
    var stage: String?
    var message: String?
    var question: String?
    var options: [String]?
    var requiredPreviewShaderIDs: [String]?
    var checkoutID: String?
    var result: ShaderRequestResult?
    var failureError: Error? {
        guard event == "failure" else { return nil }
        let detail = message ?? "Shader worker failed"
        if failureKind == "malformedImplementationReply" { return RequestWorkerReplyLimitError(message: detail) }
        if failureKind == "clarificationLimit" { return RequestClarificationLimitError(message: detail) }
        if failureKind == "requestFailedWithFilesRetained", recoveryRequired != true {
            return RequestWorkerRetainedFailure(message: detail)
        }
        if failureKind == "checkoutCleanup", recoveryRequired == true { return RequestWorkerEvidenceError(cause: detail) }
        if recoveryRequired == true { return RequestWorkerTeardownError(cause: detail) }
        if failureKind == "supervision" || failureKind == "interrupted" {
            return RequestWorkerSupervisionError(message: detail, retryable: failureKind == "supervision" && retryable != false)
        }
        return ShaderRequestError.unavailable(detail)
    }
}

public enum ShaderCheckoutDetachTarget: Sendable {
    case request(UUID)
    case recovery(UUID)
    case selectedCheckout
}

public struct ShaderRequestRecoveryStatus: Sendable, Identifiable {
    public enum Kind: Sendable { case cleanup, reconciliation, persistence }
    public let id: UUID
    public let kind: Kind
    public let repository: String
    public let python: String
    public let git: String
    public let message: String
    public let isRunning: Bool
    public var requestID: UUID? = nil
    public var journal: URL? = nil
    public var checkout: ShaderRequestConfiguration? = nil
    public var disposition: ShaderRequestRecoveryDisposition? = nil
    public var isRetrying = false
    public var repairConfiguration: ShaderRequestConfiguration? = nil
    public var blocksCheckoutWork = true
}

public struct ShaderRequestPublicationStatus: Sendable {
    public let revision: String
    public let sequence: UInt64
    public let warnings: [ShaderPreviewWarning]
}

/// Local publication failures are separate from the TV request protocol.
public struct ShaderRequestPublicationFailure: LocalizedError, Sendable, Equatable {
    public let generation: UUID
    public let operationSequence: UInt64
    public let message: String
    public let recoveryRequired: Bool
    public var correlationID: UUID? = nil
    public var errorDescription: String? { message }
}

public struct ShaderRequestPublicationOperationStatus: Sendable, Equatable {
    public enum Phase: Sendable { case idle, preparing, failed }
    public let sequence: UInt64
    public let phase: Phase
    public let failure: ShaderRequestPublicationFailure?
    /// Set only when this operation successfully restores or installs this revision.
    public let revision: String?
    public var correlationID: UUID? = nil
}

public struct ShaderRequestPublicationEvent: Sendable {
    public let generation: UUID
    public let operation: ShaderRequestPublicationOperationStatus
    public let publication: ShaderRequestPublicationStatus?
    public let unresolvedFailure: ShaderRequestPublicationFailure?
}

public struct ShaderRepositorySelection: Sendable {
    public let configuration: ShaderRequestConfiguration
    public let publication: CatalogReloadResult
}

/// Local accepted setup; draft fields and blocked initialization are never preferences.
public struct ShaderRequestSetupSnapshot: Sendable, Equatable {
    public enum Phase: Sendable { case blockedInitialization, accepted, requiresVerification }
    public let revision: UInt64
    public let phase: Phase
    public let configuration: ShaderRequestConfiguration?
    public let blocked: Bool
}

public struct ShaderRequestLocalState: Sendable {
    public let jobs: [ShaderRequestStatus]
    public let recoveries: [ShaderRequestRecoveryStatus]
    public let pendingCleanup: Bool
    public let canDisableRequests: Bool
    public let setup: ShaderRequestSetupSnapshot
}

public actor ShaderRequestService {
    nonisolated private let hostOwners = RequestServiceOwners()
    nonisolated public func retainOwner() -> RequestServiceOwnerLease {
        let id = hostOwners.acquire()
        Task { [weak self] in await self?.hostOwnershipChanged() }
        return RequestServiceOwnerLease { [self] in
            hostOwners.release(id)
            Task { await self.hostOwnershipChanged() }
        }
    }
    private func hostOwnershipChanged() { emitUpdates(); kick() }
    private func pauseOwnerlessPublication() {
        if let request = pendingPublication {
            pendingPublication = nil
            retryPublicationForce = (retryPublicationForce ?? false) || request.force
            let error = ShaderRequestError.unavailable("Library preparation is paused until a local host reconnects.")
            for waiter in request.waiters { waiter.continuation.resume(throwing: error) }
        }
    }

    private struct DispatchState: Codable, Sendable, Equatable {
        let executionID: UUID
        var workerOperationID: UUID?
        var launched = false
        var retirementPending = false
        let priorStage: ShaderRequestStatus.Stage
    }
    // A missing identity denotes an older journal. An empty identity denotes a text-only request.
    private struct PhotoIdentity: Codable, Sendable, Equatable {
        let digest: String?

        init(_ photo: Data?) { digest = photo.map(CatalogHash.sha256) }
    }
    private struct Record: Codable, Sendable, Equatable {
        var status: ShaderRequestStatus
        var configuration: ShaderRequestConfiguration
        var photoIdentity: PhotoIdentity?
        var revoked = false
        var deliveryNonce: String?
        var cleanupPending: Bool?
        var cleanupFailure: String?
        var cleanupMessage: String?
        var interrupted: Bool?
        var executionID: UUID?
        var detached: Bool?
        var deletionPending: Bool?
        var deletionFailure: String?
        var dispatch: DispatchState?
    }
    private let directory: URL
    private let timings: RequestTimingRecorder
    private let catalog: DirectoryCatalog
    private let workerScript: URL?
    private(set) var recoveryRevision: UInt64 = 0
    private var recovery = RequestRecoveryStore() { didSet {
        recoveryRevision &+= 1
        if !revokedCleanupAdmissions.isEmpty {
            revokedCleanupAdmissions = revokedCleanupAdmissions.filter { key, id in
                let entry = recovery.entries[key]
                return entry?.id == id && entry?.disposition == .cleanup && entry?.cleanupAfterRevocation == true
            }
        }
        if !recovery.entries.isEmpty { invalidateDepartureRetirement() }
    } }
    private struct ProposalInput: Equatable, Sendable {
        let id: UUID; let journal: String; let generation: UInt64; let configuration: ShaderRequestConfiguration
    }
    private struct MaintenanceProposal: Sendable { let input: ProposalInput; let configuration: ShaderRequestConfiguration? }
    private var maintenanceProposals: [UUID: MaintenanceProposal] = [:]
    private var proposalGenerations: [String: UInt64] = [:]
    private var proposalTask: Task<Void, Never>?
    private(set) var maintenanceProposalReadCount = 0
    private let readMaintenanceProposal: @Sendable (URL) throws -> RequestWorkerOperation?
    private let waitForWorker: @Sendable (RequestWorkerProcess) async throws -> Void
    private let reconcileWorker: @Sendable (URL) async throws -> Void
    private let metadataAdmission = RequestPersistence.MetadataAdmission()
    private let persistence: RequestPersistence
    private var persistenceRevision: UInt64 = 0
    private var resolvedPersistenceGeneration: UInt64 = 0
    private var pendingCommits = 0
    private var persistenceFault: RequestPersistence.Fault? { didSet { if persistenceFault != nil { invalidateDepartureRetirement() } } }
    private var validationBlocker: RequestPersistence.ValidationBlocker? { didSet { if validationBlocker != nil { invalidateDepartureRetirement() } } }
    private var resolvedValidationRevision: UInt64 = 0
    private struct MetadataIssue: LocalizedError, Sendable {
        let id = UUID()
        let file: String
        let reason: String
        var preferencesOnly = false
        var errorDescription: String? {
            "Request metadata is unreadable or unsupported at " + file + ": " + reason +
            " Retain this file and restore or repair it, then choose Retry Recovery. Checkout work stays disabled; the cached library remains available."
        }
    }
    private var metadataIssue: MetadataIssue? { didSet { if metadataIssue != nil { invalidateDepartureRetirement() } } }
    private var startupFinalizationFailure: String? { didSet { if startupFinalizationFailure != nil { invalidateDepartureRetirement() } } }
    private let beforeStartupFinalization: @Sendable () async throws -> Void
    private let beforeRecoveryDiagnosticLog: (@Sendable (String) async -> Void)?
    private let afterRecoveryDiagnosticSave: (@Sendable () async -> Void)?
    // Inspection completion releases shared load waiters; only a fully decoded
    // baseline and an inspected fault marker authorize metadata mutation.
    private var acceptedMetadataAvailable = false
    private var storageFaultInspected = false
    private var metadataRecoveryAttempt: UUID?
    private var metadataRecoveryIssueID: UUID?
    private enum MetadataAuthority { @TaskLocal static var recovery: UUID? }
    @discardableResult private func admitMetadataMutation() throws -> RequestPersistence.MetadataAdmission.Permit {
        guard acceptedMetadataAvailable, storageFaultInspected,
              metadataIssue == nil || (metadataRecoveryAttempt != nil && MetadataAuthority.recovery == metadataRecoveryAttempt && metadataIssue?.id == metadataRecoveryIssueID) else {
            throw MetadataUnavailable(message: metadataIssue?.localizedDescription ?? "Request metadata inspection has not established an accepted baseline. Choose Retry Recovery.")
        }
        return try metadataAdmission.permit(recovery: MetadataAuthority.recovery)
    }
    private func inspectStorage() async throws {
        let root = directory
        do { try await persistence.perform { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) } }
        catch { throw MetadataIssue(file: root.path, reason: error.localizedDescription) }
        if !storageFaultInspected {
            if let fault = try await persistence.loadFault() { publishStorageFault(fault) }
            storageFaultInspected = true; metadataAdmission.inspectedStorage()
        }
    }
    private var persistenceFailure: String? { persistenceFault?.localizedDescription ?? metadataIssue?.localizedDescription ?? validationBlocker?.message }
    private func publishMetadataIssue(_ error: Error, file: String, preferencesOnly: Bool = false) {
        var issue = error as? MetadataIssue ?? MetadataIssue(file: file, reason: RequestRecoveryStore.Entry.bounded(error.localizedDescription, bytes: 4096))
        issue.preferencesOnly = preferencesOnly
        metadataIssue = issue; metadataAdmission.block()
        if !acceptedMetadataAvailable { startupWasBlocked = true }
        activeProcess?.shutdown(); failPendingPublicationForRecovery(metadataIssue!.localizedDescription); emitUpdates()
    }
    private struct MetadataUnavailable: LocalizedError { let message: String; var errorDescription: String? { message } }
    private var settledExecutions: Set<UUID> = []
    private var pendingRetirements: [UUID: UUID] = [:] { didSet { if !pendingRetirements.isEmpty { invalidateDepartureRetirement() } } }
    private var verifiedRetirements: Set<UUID> = []
    private var retirementTask: Task<Void, Error>?
    private(set) var retirementDrainCount = 0
    private var retirementBoundary: TrustedWorkerRetirement?
    var trustedRetirementWaiters: Int { retirementBoundary?.completion.waiterCount ?? 0 }

    private var schedulingWakeupPending = false
    private(set) var schedulingDeferred = false
    private struct ClarificationHistory: Codable, Sendable {
        static let roundsLimit = 8
        static let textLimit = 48 * 1024
        static let questionLimit = 4 * 1024
        static let optionsLimit = 8
        static let fileLimit = 512 * 1024
        static let limitMessage = "The clarification limit was reached. Submit a narrower shader request."

        struct Round: Codable, Sendable {
            let question: String?
            let options: [String]
            let answer: String

            init(answer: String, clarification: ShaderClarification?) {
                question = clarification?.question
                options = clarification?.options ?? []
                self.answer = answer
            }

            var questionBytes: Int { (question?.utf8.count ?? 0) + options.reduce(0) { $0 + $1.utf8.count } }
            var fitsBudget: Bool {
                options.count <= ClarificationHistory.optionsLimit && questionBytes <= ClarificationHistory.questionLimit &&
                    answer.utf8.count <= ShaderClarification.answerByteLimit
            }
        }

        enum CodingKeys: String, CodingKey { case clarifications }
        enum LegacyKeys: String, CodingKey { case answer, clarification }
        var clarifications: [Round] = []

        init(from decoder: any Decoder) throws {
            if let answer = try? decoder.singleValueContainer().decode(String.self) {
                clarifications = [.init(answer: answer, clarification: nil)]
            } else {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if container.contains(.clarifications) {
                    clarifications = try container.decode([Round].self, forKey: .clarifications)
                } else {
                    let legacy = try decoder.container(keyedBy: LegacyKeys.self)
                    clarifications = [.init(answer: try legacy.decode(String.self, forKey: .answer),
                                            clarification: try legacy.decodeIfPresent(ShaderClarification.self, forKey: .clarification))]
                }
            }
        }

        private init() {}

        static func read(at url: URL) throws -> Self {
            guard RequestProcessIdentity.evidenceExists(url) else { return Self() }
            do {
                let bytes = try BoundedCatalogReader(root: url.deletingLastPathComponent()).read(url.lastPathComponent, limit: fileLimit).bytes
                return try JSONDecoder().decode(Self.self, from: bytes)
            } catch is CatalogFileSizeError {
                throw RequestClarificationLimitError(message: limitMessage)
            }
        }

        mutating func append(_ round: Round) throws {
            let existingBytes = clarifications.reduce(0) { $0 + $1.questionBytes + $1.answer.utf8.count }
            guard clarifications.count < Self.roundsLimit, round.fitsBudget, clarifications.allSatisfy(\.fitsBudget),
                  existingBytes + round.questionBytes + round.answer.utf8.count <= Self.textLimit else {
                throw RequestClarificationLimitError(message: Self.limitMessage)
            }
            clarifications.append(round)
        }
    }

    /// Caller drafts never enter accepted state while the writer is suspended.
    private struct StorageProposal {
        var records: [UUID: Record] = [:]
        var configuration: ShaderRequestConfiguration?
        var acknowledgements: [DetachedCheckoutAcknowledgement]?
        var files: [RequestPersistence.File] = []
        var timingRepairAttempt: String?
    }
    private enum RecordCommand {
        case stage(ShaderRequestStatus.Stage, String)
        case cleanupPending(String), cleanupComplete(notice: String?), cleanupFailure(String?)
        case configuration(ShaderRequestConfiguration, ShaderRequestConfiguration)
        case detached, interrupted, revoked, ownedRecovery
        case launchBinding(UUID, UUID), launch(UUID, Bool)
        case clarification(ShaderClarification), result(ShaderRequestResult), deliveredHash(String)
        case metadataPause(UUID), finish(UUID, interrupted: Bool, settled: Bool), retired(UUID)
    }
    private typealias RecordReceipt = RequestPersistence.CommitTicket<Record?>
    private enum RecordApplication {
        case immediate(Result<Record?, Error>)
        case queued(RecordReceipt)
    }
    private struct RecordTransition {
        let id: UUID; let command: RecordCommand; let execution: UUID?; let receipt: RecordReceipt?
    }
    private var recordTransitions: [RecordTransition] = []
    private var recordTicketAllocations = 0
    /// Immediate facts return directly; only queued, awaited transitions need a ticket.
    @discardableResult private func transitionRecord(_ id: UUID, _ command: RecordCommand, execution: UUID? = nil, awaiting: Bool = false) -> RecordApplication {
        if storageCommit != nil {
            let receipt = awaiting ? RecordReceipt() : nil
            if receipt != nil { recordTicketAllocations += 1 }
            recordTransitions.append(RecordTransition(id: id, command: command, execution: execution, receipt: receipt))
            return receipt.map(RecordApplication.queued) ?? .immediate(.success(nil))
        }
        return .immediate(applyRecordTransition(RecordTransition(id: id, command: command, execution: execution, receipt: nil)))
    }
    private func appliedRecord(_ id: UUID, _ command: RecordCommand, execution: UUID? = nil) async throws -> Record? {
        switch transitionRecord(id, command, execution: execution, awaiting: true) {
        case .immediate(let result): return try result.get()
        case .queued(let receipt): return try await withCheckedThrowingContinuation { receipt.attach($0) }
        }
    }
    private func completeTransition(_ transition: RecordTransition, _ result: Result<Record?, Error>) -> Result<Record?, Error> {
        transition.receipt?.complete(result); return result
    }
    @discardableResult private func applyRecordTransition(_ transition: RecordTransition) -> Result<Record?, Error> {
        let id = transition.id
        guard var record = records[id], record.deletionPending != true,
              transition.execution == nil || record.executionID == transition.execution else {
            switch transition.command {
            case .finish(let operation, _, let settled):
                if records[id]?.executionID == nil || records[id]?.executionID == operation {
                    pendingRetirements[id] = operation
                    if settled { verifiedRetirements.insert(operation) }
                    scheduleRetirement(); scheduleWakeup()
                }
            case .retired(let operation):
                if pendingRetirements[id] == operation, records[id]?.executionID == nil || records[id]?.executionID == operation {
                    if recoveryID == id { recoveryID = nil }
                    scheduleWakeup()
                }
            default: break
            }
            return completeTransition(transition, .success(nil))
        }
        var finished = false
        switch transition.command {
        case .stage(let stage, let message):
            if !record.status.stage.terminal || stage.terminal { Self.setStatus(&record, stage: stage, message: message) }
        case .cleanupPending(let message): record.cleanupPending = true; record.cleanupMessage = message
        case .cleanupFailure(let message): record.cleanupFailure = message
        case .cleanupComplete(let notice):
            record.cleanupPending = false; record.cleanupFailure = nil
            if record.status.result == nil || (record.status.stage != .awaitingActivation && record.status.stage != .completed) {
                let summary = record.cleanupMessage ?? "Owned checkout cleanup completed; see the retained request diagnostic"
                Self.setStatus(&record, stage: .failed, message: [summary, notice].compactMap { $0 }.joined(separator: "\n"))
            }
        case .configuration(let previous, let corrected):
            guard record.configuration == previous || record.configuration == corrected else { return completeTransition(transition, .failure(RequestWorkerOwnershipError())) }
            record.configuration = corrected
        case .detached:
            let wasDetached = record.detached == true
            record.detached = true; record.interrupted = true; record.cleanupPending = false; record.cleanupFailure = nil
            if !wasDetached, !record.status.stage.terminal { Self.setStatus(&record, stage: .failed, message: "Checkout detached; unpublished files and evidence were retained") }
        case .interrupted: record.interrupted = true
        case .revoked: Self.markRevoked(&record, active: activeID == id)
        case .ownedRecovery:
            if record.detached != true {
                recoveryID = id
                let stage = record.status.stage
                if stage.terminal || stage == .awaitingActivation || stage == .awaitingClarification {
                    record.cleanupPending = true; record.cleanupMessage = "Cleaning interrupted owned work; pushed commits are retained"
                    if !stage.terminal && stage != .awaitingActivation { Self.setStatus(&record, stage: .failed, message: "Interrupted checkout cleanup is required") }
                } else if stage != .repairing { Self.setStatus(&record, stage: .repairing, message: "Recovering interrupted owned work") }
            }
        case .launchBinding(let operation, let worker):
            if record.dispatch?.executionID == operation { record.dispatch?.workerOperationID = worker }
        case .launch(let operation, let launched):
            if record.dispatch?.executionID == operation { record.dispatch?.launched = launched }
        case .clarification(let clarification):
            record.status.clarification = clarification
            if record.revoked {
                record.cleanupPending = true; record.cleanupMessage = "TV access was revoked; any pushed commit remains"
                Self.setStatus(&record, stage: .failed, message: "Discarding revoked unpublished work")
            } else if !record.status.stage.terminal {
                Self.setStatus(&record, stage: .awaitingClarification,
                               message: record.status.isLocal ? "Waiting for your answer" : "Waiting for a TV answer")
            }
        case .result(let result): record.status.result = result
        case .deliveredHash(let hash): record.status.result?.deliveredSourceHash = hash
        case .metadataPause(let operation):
            if record.dispatch?.executionID == operation, record.dispatch?.launched == true,
               !record.status.stage.terminal, ![.awaitingActivation, .awaitingClarification].contains(record.status.stage) {
                Self.setStatus(&record, stage: .repairing, message: "Waiting for metadata recovery; unpublished work was retained")
                recoveryID = id
            }
        case .finish(let operation, let interrupted, let settled):
            finished = true
            if record.dispatch?.executionID == operation {
                let retained = record.detached != true && (record.cleanupPending == true || (interrupted && !record.status.stage.terminal))
                if retained { recoveryID = id }
                if !(retained && record.dispatch?.launched == true) {
                    if record.dispatch?.launched == false, !record.status.stage.terminal, let prior = record.dispatch?.priorStage { record.status.stage = prior }
                    if settled || record.dispatch?.launched != true {
                        pendingRetirements[id] = operation; verifiedRetirements.insert(operation)
                        record.dispatch?.retirementPending = true
                    }
                }
            }
        case .retired(let operation):
            guard record.executionID == nil || record.executionID == operation else { return completeTransition(transition, .success(record)) }
            if record.dispatch?.executionID == operation { record.dispatch = nil }
            if recoveryID == id, record.status.stage != .repairing, record.cleanupPending != true { recoveryID = nil }
        }
        observeTimingTransition(id, from: records[id], to: record)
        records[id] = record
        if finished { scheduleRetirement(); if !suspended { kick() } }
        return completeTransition(transition, .success(record))
    }
    private func scheduleRetirement() {
        guard !pendingRetirements.isEmpty, persistenceFailure == nil, startupFinalizationFailure == nil,
              metadataRecoveryAttempt == nil, retirementTask == nil else { return }
        startRetirementDrain(recoveryToken: nil)
    }
    private struct ReportedRetirementFailure: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }
    private func startRetirementDrain(recoveryToken: RequestPersistence.RecoveryToken?) {
        precondition(retirementTask == nil)
        retirementDrainCount += 1
        let boundary = TrustedWorkerRetirement(pendingRetirements)
        retirementBoundary = boundary
        retirementTask = Task { [self] in
            let result: Result<Void, Error>
            do { try await self.drainPendingWorkers(recoveryToken: recoveryToken); result = .success(()) }
            catch { result = .failure(error) }
            self.finishRetirementTask(boundary, result: result)
            if case .failure(let error) = result { throw ReportedRetirementFailure(underlying: error) }
        }
    }
    private var storageCommit: UUID?
    private var storageWaiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    private let prepareCleanup: @Sendable () async -> Void
    private let removeRecordDirectory: @Sendable (URL) throws -> Void
    private var configuration = ShaderRequestConfiguration()
    private var records: [UUID: Record] = [:]
    /// Finished requests already seen without a photo.
    private var photolessRequests: Set<UUID> = []
    private var observers: [UUID: AsyncStream<[ShaderRequestStatus]>.Continuation] = [:]
    private var localObservers: [UUID: AsyncStream<ShaderRequestLocalState>.Continuation] = [:]
    private var localSnapshots = 0, setupQueries = 0
    private var activeID: UUID?
    private var activeProcess: RequestWorkerProcess? { didSet { invalidateDepartureRetirement() } }
    private var workerTask: Task<Void, Never>?
    private var preparedID: UUID? { didSet { if preparedID == nil { preparedAttemptID = nil } } }
    private var preparedAttemptID: UUID?
    private struct Execution {
        let id = UUID()
        var interrupted = false
        // Verified history across attempts, independent of provisional dispatch launch state.
        var checkoutLaunched = false
        var processID: ObjectIdentifier?
    }
    private var execution: Execution? { didSet { invalidateDepartureRetirement() } }
    private var selectingRepository = false
    private var acceptingRepository = false
    private var maintenanceLease: UUID?
    private var detaching = false { didSet { if detaching { invalidateDepartureRetirement() } } }
    private var maintenanceWaiters: [CheckedContinuation<Void, Never>] = []
    private var maintenanceBusy: Bool { maintenanceLease != nil || detaching }
    private struct ReconciliationResult: Sendable { var owner: UUID?; var acknowledgements: [DetachedCheckoutAcknowledgement] }
    private struct FullReconciliation: Equatable {
        var paused: Set<String> = []
        var resumedReplyPauses: Set<String> = []
        var journalFailures: [String: String] = [:]
    }
    private enum ReconciliationScope: Equatable {
        case full(FullReconciliation)
        case revokedCleanup([String: UUID])
    }
    private enum ReconciliationOutcome { case completed(UInt64), superseded }
    private struct ReconciliationAttempt {
        let id: UUID
        let scope: ReconciliationScope
        let task: Task<ReconciliationOutcome, Error>
    }
    private var reconciliationTask: ReconciliationAttempt?
    private var fullReconciliationRequired = true
    private var dirtyJournals: Set<String> = []
    private var reconciliationEpoch: UInt64 = 0
    private var reconciled: Bool {
        get { !fullReconciliationRequired && dirtyJournals.isEmpty }
        set {
            invalidateDepartureRetirement()
            reconciliationEpoch &+= 1
            fullReconciliationRequired = !newValue
            if newValue { dirtyJournals.removeAll() }
        }
    }
    private func invalidateJournal(_ key: String) {
        invalidateDepartureRetirement()
        dirtyJournals.insert(key); reconciliationEpoch &+= 1
        invalidateMaintenanceProposal(key)
    }
    private var reconciliationKickID: UUID?
    private var revokedCleanupAdmissions: [String: UUID] = [:]
    private struct RecoveryEntryIdentity: Hashable {
        let journal: String
        let id: UUID
        init(journal: String, id: UUID) { self.journal = journal; self.id = id }
        init(_ entry: RequestRecoveryStore.Entry) { self.init(journal: entry.journal, id: entry.id) }
    }
    private struct RecoveryDiagnosticSave {
        let attemptGeneration: UInt64
        var requiredReceiptGeneration: UInt64
        var inFlight = true
        var metadataAcknowledged = false
        var failure: String?
    }
    private var recoveryDiagnosticSaves: [RecoveryEntryIdentity: RecoveryDiagnosticSave] = [:]
    private struct ReconciliationDiagnostic {
        let source: RecoveryEntryIdentity
        let configuration: ShaderRequestConfiguration?
        let message: String
        init(_ entry: RequestRecoveryStore.Entry) {
            source = .init(entry); configuration = entry.configuration; message = entry.message
        }
    }
    private var reconciliationDiagnostic: ReconciliationDiagnostic?
    private var reconciliationFailure: String? {
        guard let diagnostic = reconciliationDiagnostic else { return nil }
        return reconciliationRecoveryEntry?.message ?? diagnostic.message
    }
    private var reconciliationJournal: URL? { reconciliationDiagnostic.map { URL(fileURLWithPath: $0.source.journal) } }
    private var reconciliationConfiguration: ShaderRequestConfiguration? {
        reconciliationRecoveryEntry?.configuration ?? reconciliationDiagnostic?.configuration
    }
    private struct ReconciliationError: LocalizedError {
        let journal: URL; let configuration: ShaderRequestConfiguration?; let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }
    private struct DetachRemovalFailure: Error {
        let journal: String
        let entryID: UUID
        let underlying: Error
    }
    private struct SavedRepairRequiresRetry: LocalizedError {
        let journal: String
        var errorDescription: String? { "A saved recovery repair is pending. Choose Retry Recovery to finish it.\n" + journal }
    }
    private static let persistenceStatusID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private static let reconciliationStatusID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private var latestPublication: ShaderRequestPublicationStatus?
    private var publicationSequence: UInt64 = 0
    private var publicationObservers: [UUID: AsyncStream<ShaderRequestPublicationEvent>.Continuation] = [:]
    private var publicationGeneration = UUID()
    private enum PublicationFailureSource {
        case recoveryEntry(RecoveryEntryIdentity)
        case request(UUID)

        init(_ entry: RequestRecoveryStore.Entry) { self = .recoveryEntry(.init(entry)) }
    }
    private struct UnresolvedPublicationFailure {
        let failure: ShaderRequestPublicationFailure
        let source: PublicationFailureSource?
        var detachmentCommitted = false
    }
    private var unresolvedPublicationFailure: UnresolvedPublicationFailure?
    private struct PublicationWaiter { let id: UUID; let continuation: CheckedContinuation<Void, Error> }
    private struct PublicationRequest {
        var force: Bool
        var waiters: [PublicationWaiter]
        var ownsRetry = false
        var deferredRecoverySource: RecoveryEntryIdentity?
    }
    // Independent of caller continuations; nil means no recovery-triggered retry.
    private var retryPublicationForce: Bool?
    private var publicationOperation = ShaderRequestPublicationOperationStatus(sequence: 0, phase: .idle, failure: nil, revision: nil)
    private var pendingPublication: PublicationRequest?
    private var activePublication: PublicationRequest?
    private enum ScheduledWork { case execute(UUID), cleanup(UUID), publication }
    private var schedulingActive = false
    private let bundledShaderTool: String?
    private var initialized = false
    private var detachedOwners: [DetachedCheckoutAcknowledgement] = []
    private var suspended = false
    private var loaded = false
    private var loadingTask: Task<Void, Never>?
    private var initializationInput: ShaderRequestConfiguration?
    private var configurationAccepted = false
    private var startupWasBlocked = false
    private var requiresVerification = false
    private var lastSetupSnapshot: ShaderRequestSetupSnapshot?
    private(set) var acceptedMetadataLoadCount = 0
    private(set) var preferencesReadCount = 0
    private var activeRetryJournals: [String: UUID] = [:]
    private var recoveryID: UUID?
    nonisolated let runtimeID = UUID()
    private struct HostRecoveryObserver {
        let subscription: TrustedRecoverySubscription
        let changed: @Sendable (ShaderRequestService, UInt64, Bool) async -> Void
    }
    private var hostRecoveryObservers: [UUID: HostRecoveryObserver] = [:]
    private var hostRecoveryRevision: UInt64 = 0
    private var lastHostRecoveryRequirement: Bool?
    private var requiresHostRecoveryPin: Bool {
        persistenceFailure != nil || startupFinalizationFailure != nil || !recovery.entries.isEmpty || !pendingRetirements.isEmpty || retirementTask != nil
    }
    func observeHostRecovery(_ subscription: TrustedRecoverySubscription, changed: @escaping @Sendable (ShaderRequestService, UInt64, Bool) async -> Void) {
        guard subscription.serviceID == runtimeID else { return }
        hostRecoveryObservers[subscription.authority]?.subscription.invalidate()
        hostRecoveryObservers[subscription.authority] = .init(subscription: subscription, changed: changed)
        let required = requiresHostRecoveryPin, revision = hostRecoveryRevision
        Task { if subscription.isCurrent { await changed(self, revision, required) } }
    }
    func removeHostRecoveryObserver(_ subscription: TrustedRecoverySubscription) {
        subscription.invalidate()
        guard hostRecoveryObservers[subscription.authority]?.subscription === subscription else { return }
        hostRecoveryObservers[subscription.authority] = nil
    }
    private func publishHostRecoveryRequirement() {
        let required = requiresHostRecoveryPin
        guard required != lastHostRecoveryRequirement else { return }
        lastHostRecoveryRequirement = required; hostRecoveryRevision &+= 1
        let revision = hostRecoveryRevision
        for observer in hostRecoveryObservers.values {
            Task { if observer.subscription.isCurrent { await observer.changed(self, revision, required) } }
        }
    }
    struct AuthorityTransfer: Sendable {
        let id: UUID
        let predecessor: TrustedApprovalsCoordinator
        let registration: UUID
        let departure: TrustedAuthorityDeparture
    }
    private weak var trustedAuthority: TrustedApprovalsCoordinator?
    private var trustedRegistrationPreparations: Set<UUID> = []
    func beginTrustedRegistration(ticket: UUID) {
        if trustedRegistrationPreparations.insert(ticket).inserted { emitUpdates() }
    }
    func endTrustedRegistration(ticket: UUID) {
        if trustedRegistrationPreparations.remove(ticket) != nil { emitUpdates() }
    }
    private var pendingTrustedAuthority: UUID?
    private var unacceptedRetirement: TrustedLocalPreparation?
    private var authorityTransfer: UUID?
    func rememberTrustedAuthority(_ authority: TrustedApprovalsCoordinator) { trustedAuthority = authority }
    private func requirePendingTrustedAuthority(_ id: UUID) throws {
        if let pendingTrustedAuthority, pendingTrustedAuthority != id {
            throw ShaderRequestError.unavailable("An earlier TV authority inspection is unresolved. Recover that authority and explicitly register before switching approval accounts.")
        }
    }
    func prepareTrustedAuthority(id: UUID, preparation: TrustedRegistrationPreparation? = nil) async throws -> AuthorityTransfer? {
        while let retirement = unacceptedRetirement {
            do {
                try await TrustedBoundaryWait.value(changes: preparation.map { [$0.changed] } ?? []) {
                    try await retirement.wait()
                }
            } catch {
                try preparation?.check(); try Task.checkCancellation()
                throw error
            }
            try preparation?.check(); try Task.checkCancellation()
        }
        try requirePendingTrustedAuthority(id)
        if revocationCoordinatorID == nil {
            // Inspection readiness is provisional; it does not install an
            // authority or authorize restored TV jobs before the first read.
            revocationInspectionPending = true; emitUpdates()
            return nil
        }
        guard let prior = revocationCoordinatorID, prior != id, let predecessor = trustedAuthority, predecessor.id != id else { return nil }
        guard authorityTransfer == nil else { throw ShaderRequestError.unavailable("A trusted authority handoff is pending; retry after it finishes.") }
        guard acceptedMetadataAvailable || loaded else { throw TrustedSetupPending() }
        let ticket = UUID(); authorityTransfer = ticket; emitUpdates()
        do {
            let departure = try await predecessor.prepareDeparture(self, ticket: ticket, preparation: preparation)
            try Task.checkCancellation()
            return AuthorityTransfer(id: ticket, predecessor: predecessor, registration: revocationRegistration, departure: departure)
        } catch { await predecessor.cancelDeparture(serviceID: runtimeID, ticket: ticket); authorityTransfer = nil; emitUpdates(); scheduleWakeup(); throw error }
    }
    func settleTrustedAuthorityDeparture() async throws {
        if let activeID, records[activeID]?.revoked == true, let workerTask {
            let receipt = RequestPersistence.CommitTicket<Void>()
            Task { await workerTask.value; receipt.complete(.success(())) }
            try await receipt.value()
        }
        while let boundary = retirementBoundary { try await boundary.completion.wait() }
        try requireDepartureOwnership()
    }
    private enum DepartureReadiness {
        case ready, retiring(TrustedWorkerRetirement), blocked(String)
    }
    private var departureReadiness: DepartureReadiness {
        if let persistenceFailure { return .blocked(persistenceFailure) }
        if let startupFinalizationFailure { return .blocked(startupFinalizationFailure) }
        guard acceptedMetadataAvailable else { return .blocked("Request metadata is not accepted; finish setup or choose Retry Recovery before changing authority.") }
        if detaching { return .blocked("Checkout Detach owns the service; wait for its exact settlement before changing authority.") }
        if let entry = recovery.entries.values.min(by: { $0.journal < $1.journal }) {
            return .blocked("Checkout recovery at " + entry.journal + ": " + recoveryMessage(entry))
        }
        if !durableRevocations.isEmpty { return .blocked("Durable TV cancellation must finish before changing authority.") }
        if let activeProcess {
            let matches = execution?.processID == ObjectIdentifier(activeProcess) && execution?.interrupted == false
            let request = activeID.map { records[$0]?.revoked == false } == true
            let publication = activeID == nil && activePublication != nil && maintenanceLease == execution?.id
            guard matches && (request || publication) else { return .blocked("The active checkout execution is interrupted or its process ownership is unverified; retain its journal and choose Retry Recovery.") }
        }
        if !pendingRetirements.isEmpty {
            if let boundary = retirementBoundary, retirementTask != nil,
               pendingRetirements.allSatisfy({ boundary.executions[$0.key] == $0.value && verifiedRetirements.contains($0.value) }) {
                return .retiring(boundary)
            }
            let verified = pendingRetirements.values.allSatisfy { verifiedRetirements.contains($0) }
            return .blocked((verified ? "Verified worker settlement is awaiting metadata retirement for " : "Worker settlement is unverified for ") + pendingRetirements.keys.map(\.uuidString).sorted().joined(separator: ", ") + "; retain its journal and choose Retry Recovery.")
        }
        return .ready
    }
    private func requireDepartureOwnership() throws {
        switch departureReadiness {
        case .ready: return
        case .retiring(let retirement): throw TrustedWorkerRetirementPending(retirement: retirement)
        case .blocked(let detail): throw ShaderRequestError.unavailable(detail)
        }
    }
    private var departureOwnershipVerified: Bool {
        if case .ready = departureReadiness { return true }
        return false
    }
    private var retirementAssessment: TrustedDepartureOwnership?
    private var departureRetirementEvidence: TrustedDepartureRetirement.Evidence? {
        guard localPreparation == nil, localRecoveryPhase == nil, !detaching, reconciled,
              departureOwnershipVerified else { return nil }
        return .init(serviceID: runtimeID, registration: revocationRegistration, authority: revocationCoordinatorID,
            ownershipGeneration: reconciliationEpoch, recoveryGeneration: localRecoveryGeneration,
            executionID: execution?.id, processID: execution?.processID)
    }
    private func invalidateDepartureRetirement() {
        retirementAssessment?.invalidate(); retirementAssessment = nil
    }
    private func refreshDepartureRetirement() {
        if let receipt = retirementAssessment, !receipt.isCurrent || receipt.evidence != departureRetirementEvidence {
            invalidateDepartureRetirement()
        }
    }
    func departureRetirementAssessment(authority: UUID? = nil, ticket: UUID = UUID()) -> TrustedDepartureRetirement? {
        refreshDepartureRetirement()
        guard let evidence = departureRetirementEvidence else { return nil }
        let ownership = retirementAssessment ?? TrustedDepartureOwnership(evidence)
        retirementAssessment = ownership
        return .init(ownership, authority: authority, ticket: ticket)
    }
    func validateDepartureRetirement(_ receipt: TrustedDepartureRetirement, authority: UUID? = nil, ticket: UUID? = nil) -> Bool {
        refreshDepartureRetirement()
        return retirementAssessment === receipt.ownership && receipt.isCurrent && receipt.evidence == departureRetirementEvidence &&
            (authority == nil || receipt.authority == authority) && (ticket == nil || receipt.ticket == ticket)
    }
    func settleCancelledLocalRecovery() async {
        if let phase = localRecoveryPhase, phase.task.isCancelled { await phase.task.settle() }
    }
    func finishTrustedAuthority(_ transfer: AuthorityTransfer, authority: TrustedApprovalsCoordinator) {
        guard authorityTransfer == transfer.id else { return }
        trustedAuthority = authority; authorityTransfer = nil; emitUpdates(); scheduleWakeup()
        let serviceID = runtimeID
        Task { await transfer.predecessor.finishDeparture(serviceID: serviceID, ticket: transfer.id) }
    }
    func cancelTrustedAuthority(_ transfer: AuthorityTransfer) async {
        guard authorityTransfer == transfer.id else { return }
        await transfer.predecessor.cancelDeparture(serviceID: runtimeID, ticket: transfer.id)
        authorityTransfer = nil; emitUpdates(); scheduleWakeup()
    }
    private var revocationReservations: [UUID: TrustedRevocationReservation] = [:]
    var trustedReservationCount: Int { revocationReservations.count }
    private var revocationRegistration = UUID()
    private var revocationApplications: [UUID: TrustedRevocationApplication] = [:]
    private var pendingRevocations: [UUID: RequestRevocationIntent] = [:]
    private var durableRevocations: Set<UUID> = [] { didSet { if !durableRevocations.isEmpty { invalidateDepartureRetirement() } } }
    private var revocationCoordinatorID: UUID?
    private var revocationRevision: UInt64 = 0
    private struct ControlScope: Sendable {
        let id = UUID()
        var users = 0
    }
    private var controlScopes: [String: ControlScope] = [:]
    private var revocationCoordinator: (@Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion)?
    private var localRecoveryAttempt: UUID?
    private var localRecoveryPhase: (id: UUID, task: TrustedRecoveryTask<TrustedLocalRecovery>)?
    private var localRecoveryResult: TrustedLocalRecovery?
    private var localRecoveryGeneration: UInt64 = 0
    private var localPreparation: TrustedLocalPreparation?
    var localPreparationWaiters: Int { localPreparation?.waiterCount ?? 0 }
    var localRecoveryPhaseCount: UInt64 { localRecoveryGeneration }
    var explicitLocalRecoveryRequested: Bool { localRecoveryAttempt != nil }
    private var trustedRecoveryHolds: Set<UUID> = []
    private var departureRecoveryHolds: Set<UUID> = []
    private var recoveryHoldRelease: RequestPersistence.CommitTicket<Void>?
    private struct FailedRegistrationRecovery {
        let identity: TrustedFailedRegistration
        let departure: TrustedAuthorityRecoveryEndpoint?
        let message: String
        let recover: @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion
    }
    private var failedRegistrationRecoveries: [UUID: FailedRegistrationRecovery] = [:]
    private var ordinaryRecoveryAuthority: UUID? { revocationCoordinatorID ?? pendingTrustedAuthority }

    func rememberFailedRegistration(_ identity: TrustedFailedRegistration, error: Error, departure: TrustedAuthorityRecoveryEndpoint? = nil,
        recover: @escaping @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion) {
        let authority = identity.authority
        guard !(failedRegistrationRecoveries[authority].map { $0.identity.generation > identity.generation } ?? false) else { return }
        let message = BoundedDiagnostics.bounded("TV server registration requires recovery: " + error.localizedDescription, bytes: 8192)
        guard identity.whileCurrent({
            failedRegistrationRecoveries[authority] = .init(identity: identity, departure: departure, message: message, recover: recover)
        }) != nil else { return }
        emitUpdates()
    }

    func forgetFailedRegistration(_ identity: TrustedFailedRegistration) {
        guard failedRegistrationRecoveries[identity.authority]?.identity === identity else { return }
        failedRegistrationRecoveries[identity.authority] = nil
        emitUpdates()
    }
    private var authorityRecoveryEndpoints: [UUID: TrustedAuthorityRecoveryEndpoint] = [:]
    nonisolated func trustedRecoveryJournal() -> URL { directory }
    func rememberAuthorityRecovery(_ endpoint: TrustedAuthorityRecoveryEndpoint) {
        authorityRecoveryEndpoints = authorityRecoveryEndpoints.filter { $0.value.isCurrent }
        guard endpoint.isCurrent else { return }
        authorityRecoveryEndpoints[endpoint.ticketID] = endpoint; emitUpdates(); scheduleWakeup()
    }
    func authorityRecoveryChanged(_ endpoint: TrustedAuthorityRecoveryEndpoint) {
        guard authorityRecoveryEndpoints[endpoint.ticketID] === endpoint else { return }
        emitUpdates()
    }
    func forgetAuthorityRecovery(_ endpoint: TrustedAuthorityRecoveryEndpoint) {
        guard authorityRecoveryEndpoints[endpoint.ticketID] === endpoint else { return }
        authorityRecoveryEndpoints[endpoint.ticketID] = nil; emitUpdates(); scheduleWakeup()
    }
    private var authorityRecoveryFailure: String? {
        authorityRecoveryEndpoints.values.filter(\.isCurrent).min { $0.ticketID.uuidString < $1.ticketID.uuidString }?.message
    }
    private var revocationInspectionPending = false
    private var revocationFailure: String?
    private var revocationFailures: [UUID: String] = [:]
    private var unknownRevocationBlocker: String? {
        if authorityTransfer != nil { return "TV authority handoff is pending; requests are fenced until cancellation settles." }
        return approvalInspectionBlocker
    }
    private var approvalInspectionBlocker: String? {
        if let revocationFailure { return "TV approval inspection requires recovery: " + revocationFailure }
        guard revocationInspectionPending else { return nil }
        if !trustedRegistrationPreparations.isEmpty { return "Local catalog server registration is inspecting TV approvals. TV requests remain paused until acceptance." }
        return revocationCoordinator == nil
            ? "TV approvals have not been inspected. Register a local catalog server for this service before TV requests resume."
            : "TV approvals have not been inspected. TV requests are paused; choose Retry Recovery."
    }
    private func revocationBlocker(for deviceID: String) -> String? {
        guard deviceID != ShaderRequestStatus.localOwnerID else { return nil }
        if let unknownRevocationBlocker { return unknownRevocationBlocker }
        return pendingRevocationBlocker(for: deviceID)
    }
    private func pendingRevocationBlocker(for deviceID: String) -> String? {
        guard let intent = pendingRevocations.values.first(where: { $0.deviceID == deviceID }) else { return nil }
        if let failure = revocationFailures[intent.operationID] { return "TV revocation recovery required for " + deviceID + ": " + failure }
        return "TV access revocation is pending for " + deviceID + "; request cancellation must be durably replayed. Choose Retry Recovery if it does not finish."
    }
    private var revocationBlocker: String? {
        if let unknownRevocationBlocker { return unknownRevocationBlocker }
        guard let device = pendingRevocations.values.map(\.deviceID).sorted().first else { return nil }
        return revocationBlocker(for: device)
    }
    private func preferredBlockingRequest(_ isEligible: (Record) -> Bool) -> Record? {
        let eligible = records.values.lazy.filter(isEligible).map(\.status.id)
        return ShaderRequestScheduling.preferredBlockingRequest(in: eligible, recoveringID: recoveryID).flatMap { records[$0] }
    }
    private var failedCleanupRequest: Record? {
        preferredBlockingRequest { $0.cleanupPending == true && $0.cleanupFailure != nil }
    }
    private var revocationCheckoutBlocker: (requestID: UUID, message: String)? {
        preferredBlockingRequest { record in
            guard record.detached != true, !record.status.isLocal,
                  approvalInspectionBlocker != nil || pendingRevocationBlocker(for: record.status.deviceID) != nil else { return false }
            return record.cleanupPending == true || record.dispatch?.launched == true ||
                (!record.status.stage.terminal && ![.queued, .awaitingActivation].contains(record.status.stage))
        }.map { ($0.status.id, "TV revocation must settle its owned checkout before starting other checkout work: " + $0.status.deviceID) }
    }
    func installTrustedAuthority(_ transfer: AuthorityTransfer, id: UUID, intents: [RequestRevocationIntent], revision: TrustedRevocationRevision,
                                 coordinator: @escaping @Sendable (TrustedLocalRecovery) async throws -> Void,
                                 authority: TrustedApprovalsCoordinator? = nil) throws -> (UUID, TrustedRevocationInspection) {
        try installTrustedAuthority(transfer, id: id, intents: intents, revision: revision,
            completion: validatedRecoveryCompletion(coordinator), authority: authority, admitActivation: {})
    }
    func installTrustedAuthority(_ transfer: AuthorityTransfer, id: UUID, intents: [RequestRevocationIntent], revision: TrustedRevocationRevision,
                                 completion: @escaping @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion,
                                 authority: TrustedApprovalsCoordinator? = nil,
                                 installation: TrustedTargetInstallation? = nil,
                                 admitActivation: @Sendable () throws -> Void) throws -> (UUID, TrustedRevocationInspection) {
        try requirePendingTrustedAuthority(id)
        try requireLocalPreparationFinished(changingTo: id)
        if let installation { try validateTargetInstallation(installation, authority: id) }
        return try transfer.departure.activate {
            guard authorityTransfer == transfer.id, revocationRegistration == transfer.registration,
                  transfer.departure.registrationID == revocationRegistration,
                  revision.coordinator == id else {
                throw ShaderRequestError.unavailable("The previous authority changed during handoff; retain its registration and retry recovery.")
            }
            // No suspension between validating departure, changing registration and
            // loading the already validated replacement authority snapshot.
            try requireDepartureOwnership()
            try admitActivation()
            let registration = bindRevocationCoordinator(id: id, registration: installation?.registration, completion)
            if let authority { trustedAuthority = authority }
            installation?.publish()
            return (registration, try loadTrustedRevocations(intents, revision: revision))
        }
    }
    @discardableResult func registerRevocationCoordinator(id: UUID, _ coordinator: @escaping @Sendable () async throws -> Void) async -> UUID {
        await registerRevocationCoordinator(id: id, recovery: { _ in try await coordinator() })
    }
    @discardableResult func registerRevocationCoordinator(id: UUID, recovery: @escaping @Sendable (TrustedLocalRecovery) async throws -> Void) async -> UUID {
        // Compatibility callers do not own an authority lane. Production uses
        // the throwing admission below and releases its lane before waiting.
        while let preparation = bindingPreparation(changingTo: id) { try? await preparation.wait(cancellable: false) }
        return bindRevocationCoordinator(id: id, validatedRecoveryCompletion(recovery))
    }
    private func validatedRecoveryCompletion(_ recovery: @escaping @Sendable (TrustedLocalRecovery) async throws -> Void)
        -> @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion {
        let serviceID = runtimeID
        return { [weak self] local in
            try await recovery(local)
            guard let self else {
                throw ShaderRequestError.unavailable("The local recovery service ended before completion could be verified.")
            }
            let valid = await self.validateTrustedRecovery(local)
            return .init(completedServices: valid.completed ? [serviceID] : [])
        }
    }
    func hasConflictingTrustedPreparation(authority: UUID) -> Bool {
        pendingTrustedAuthority.map { $0 != authority } ?? false
    }
    @discardableResult func failedTrustedRegistration(_ error: Error, authority: UUID, proposal: TrustedFailedRegistration? = nil,
        recovery: @escaping @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion) -> Bool {
        guard pendingTrustedAuthority == nil || pendingTrustedAuthority == authority,
              revocationCoordinatorID == nil || (trustedAuthority?.id == authority && revocationCoordinatorID != authority) else { return false }
        // Recovery routing is provisional; it grants no registration or request
        // authorization and local repair remains unbound until activation.
        let claim = {
            self.pendingTrustedAuthority = authority
            self.revocationCoordinator = recovery
        }
        if let proposal {
            guard proposal.whileCurrent(claim) != nil else { return false }
        } else { claim() }
        revocationReplayFailed(ShaderRequestError.unavailable("Trusted TV approval inspection requires recovery: " + error.localizedDescription))
        return true
    }
    func prepareUnacceptedTargetRetirement(authority: UUID, proposal: UUID) throws -> TrustedLocalPreparation {
        guard revocationCoordinatorID == nil, pendingTrustedAuthority == authority else { throw TrustedRecoveryInterrupted() }
        if let preparation = unacceptedRetirement {
            guard preparation.attempt == proposal, preparation.authority == authority else { throw TrustedRecoveryInterrupted() }
            return preparation
        }
        let preparation = TrustedLocalPreparation(serviceID: runtimeID, authority: authority, registration: revocationRegistration,
            attempt: proposal, generation: localRecoveryGeneration, consumerAuthority: nil)
        unacceptedRetirement = preparation
        return preparation
    }
    private func validateUnacceptedTargetRetirement(_ preparation: TrustedLocalPreparation) throws {
        guard unacceptedRetirement === preparation, preparation.serviceID == runtimeID,
              preparation.registration == revocationRegistration, revocationCoordinatorID == nil,
              pendingTrustedAuthority == preparation.authority else { throw TrustedRecoveryInterrupted() }
    }
    func retireUnacceptedRequests(_ intents: [RequestRevocationIntent], preparation: TrustedLocalPreparation) async throws {
        try validateUnacceptedTargetRetirement(preparation)
        for intent in intents {
            try await revoke(intent.deviceID)
            try validateUnacceptedTargetRetirement(preparation)
        }
        try await settleTrustedAuthorityDeparture()
        try validateUnacceptedTargetRetirement(preparation)
    }
    func completeUnacceptedTargetRetirement(_ preparation: TrustedLocalPreparation) throws {
        try validateUnacceptedTargetRetirement(preparation)
        try requireDepartureOwnership()
        guard departureRetirementEvidence != nil else {
            throw ShaderRequestError.unavailable("Retained proposal retirement is awaiting verified metadata and checkout settlement; finish local recovery and choose Retry Recovery.")
        }
        pendingTrustedAuthority = nil; revocationCoordinator = nil; revocationFailure = nil
        // No binding was installed: a future host must still inspect approvals.
        revocationInspectionPending = true
        endUnacceptedTargetRetirement(preparation)
        emitUpdates(); scheduleWakeup()
    }
    func endUnacceptedTargetRetirement(_ preparation: TrustedLocalPreparation) {
        guard unacceptedRetirement === preparation else { return }
        unacceptedRetirement = nil; preparation.finish()
    }
    private func bindingPreparation(changingTo id: UUID) -> TrustedLocalPreparation? {
        unacceptedRetirement ?? (revocationCoordinatorID != id ? localPreparation : nil)
    }
    private func requireLocalPreparationFinished(changingTo id: UUID) throws {
        if let preparation = bindingPreparation(changingTo: id) { throw TrustedLocalPreparationPending(preparation: preparation) }
    }
    func prepareTargetInstallation(authority: UUID) -> TrustedTargetInstallation {
        .init(serviceID: runtimeID, authority: authority, predecessorAuthority: revocationCoordinatorID,
              predecessorRegistration: revocationRegistration)
    }
    private func validateTargetInstallation(_ installation: TrustedTargetInstallation, authority: UUID) throws {
        guard installation.serviceID == runtimeID, installation.authority == authority,
              installation.predecessorAuthority == revocationCoordinatorID,
              installation.predecessorRegistration == revocationRegistration else {
            throw ShaderRequestError.unavailable("The request-service registration changed before binding installation; explicitly retry registration.")
        }
    }
    // Compatibility callers do not own a transport registration ticket.
    func installRevocationCoordinator(authority: TrustedApprovalsCoordinator,
                                     installation: TrustedTargetInstallation? = nil,
                                     recovery: @escaping @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion) throws -> UUID {
        try installRevocationCoordinator(authority: authority, installation: installation, recovery: recovery, admitActivation: {})
    }
    func installRevocationCoordinator(authority: TrustedApprovalsCoordinator,
                                     installation: TrustedTargetInstallation? = nil,
                                     recovery: @escaping @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion,
                                     admitActivation: @Sendable () throws -> Void,
                                     intents: [RequestRevocationIntent]? = nil, revision: TrustedRevocationRevision? = nil) throws -> UUID {
        try requirePendingTrustedAuthority(authority.id)
        try requireLocalPreparationFinished(changingTo: authority.id)
        if let installation { try validateTargetInstallation(installation, authority: authority.id) }
        if let intents, let revision {
            guard revision.coordinator == authority.id,
                  revocationCoordinatorID != authority.id || (revision.sequence >= revocationRevision && durableRevocations.isSubset(of: Set(intents.map(\.operationID)))) else {
                throw ShaderRequestError.unavailable("Trusted inspection does not cover retained TV cancellation evidence. Choose Retry Recovery.")
            }
        }
        try admitActivation()
        let registration = bindRevocationCoordinator(id: authority.id, registration: installation?.registration, recovery)
        trustedAuthority = authority; installation?.publish()
        if let intents, let revision { _ = try loadTrustedRevocations(intents, revision: revision) }
        return registration
    }
    private func bindRevocationCoordinator(id: UUID, registration: UUID? = nil, _ coordinator: @escaping @Sendable (TrustedLocalRecovery) async throws -> TrustedRecoveryCompletion) -> UUID {
        if pendingTrustedAuthority == id { pendingTrustedAuthority = nil }
        if revocationCoordinatorID == id { revocationCoordinator = coordinator; return revocationRegistration }
        revocationRegistration = registration ?? UUID(); revocationApplications.removeAll()
        controlScopes.removeAll()
        revocationCoordinatorID = id; revocationRevision = 0
        revocationCoordinator = coordinator; revocationInspectionPending = true; emitUpdates()
        return revocationRegistration
    }
    private func acceptRevocationRevision(_ revision: TrustedRevocationRevision) throws {
        guard revision.coordinator == revocationCoordinatorID, revision.sequence >= revocationRevision else {
            throw ShaderRequestError.unavailable("The trusted TV revocation coordinator changed; retry recovery.")
        }
        revocationRevision = revision.sequence
    }
    @discardableResult func reserveRevocation(_ intent: RequestRevocationIntent, revision: TrustedRevocationRevision) throws -> TrustedRevocationReservation {
        try acceptRevocationRevision(revision)
        let receipt = TrustedRevocationReservation(serviceID: runtimeID, registrationID: revocationRegistration, intent: intent, authority: revision.coordinator)
        revocationReservations[intent.operationID] = receipt
        pendingRevocations[intent.operationID] = intent; emitUpdates()
        return receipt
    }
    func cancelRevocationReservation(_ receipt: TrustedRevocationReservation) {
        let id = receipt.intent.operationID
        guard receipt.serviceID == runtimeID, revocationReservations[id]?.token == receipt.token else { return }
        revocationReservations[id] = nil
        if !durableRevocations.contains(id), pendingRevocations[id] == receipt.intent { pendingRevocations[id] = nil }
        emitUpdates(); kick()
    }
    func commitTrustedRevocation(_ intent: RequestRevocationIntent, revision: TrustedRevocationRevision) throws {
        try acceptRevocationRevision(revision)
        pendingRevocations[intent.operationID] = intent; durableRevocations.insert(intent.operationID)
        revocationReservations[intent.operationID] = nil
        controlScopes[intent.deviceID] = nil
        if let activeID, records[activeID]?.status.deviceID == intent.deviceID {
            execution?.interrupted = true; activeProcess?.stop()
        }
        emitUpdates()
    }
    @discardableResult func loadTrustedRevocations(_ intents: [RequestRevocationIntent], revision: TrustedRevocationRevision) throws -> TrustedRevocationInspection {
        try acceptRevocationRevision(revision)
        let ids = Set(intents.map(\.operationID))
        // The coordinator holds its mutation lease: absent provisional reservations
        // cannot still publish. Missing durable ownership requires explicit recovery.
        pendingRevocations = pendingRevocations.filter { ids.contains($0.key) || durableRevocations.contains($0.key) }
        revocationReservations = revocationReservations.filter { ids.contains($0.key) }
        for intent in intents { try commitTrustedRevocation(intent, revision: revision) }
        if !durableRevocations.isSubset(of: ids) {
            throw ShaderRequestError.unavailable("Trusted TV storage omitted an unacknowledged durable revocation. Retain the approval evidence and retry recovery.")
        }
        let receipt = TrustedRevocationInspection(registrationID: revocationRegistration)
        revocationInspectionPending = false; revocationFailure = nil; emitUpdates(); scheduleWakeup()
        return receipt
    }
    @discardableResult func applyTrustedRevocation(_ intent: RequestRevocationIntent, revision: TrustedRevocationRevision) async throws -> TrustedRevocationApplication {
        guard revision.coordinator == revocationCoordinatorID,
              pendingRevocations[intent.operationID] == intent, durableRevocations.contains(intent.operationID) else {
            throw ShaderRequestError.unavailable("The TV revocation intent changed; retry recovery.")
        }
        let registration = revocationRegistration
        try await revoke(intent.deviceID)
        guard registration == revocationRegistration, revision.coordinator == revocationCoordinatorID else {
            throw ShaderRequestError.unavailable("The trusted TV authority changed during request cancellation. Retain the intent and retry recovery.")
        }
        let proof = TrustedRevocationApplication(serviceID: runtimeID, registrationID: registration, authority: revision.coordinator, intent: intent)
        revocationApplications[intent.operationID] = proof
        return proof
    }
    func validateTrustedRevocation(_ application: TrustedRevocationApplication) throws {
        guard application.serviceID == runtimeID, application.registrationID == revocationRegistration,
              application.authority == revocationCoordinatorID,
              revocationApplications[application.intent.operationID] == application,
              pendingRevocations[application.intent.operationID] == application.intent,
              durableRevocations.contains(application.intent.operationID) else {
            throw ShaderRequestError.unavailable("The TV revocation application no longer belongs to this service registration. Retain the intent and retry recovery.")
        }
    }
    func finalizeTrustedRevocation(_ application: TrustedRevocationApplication, removal: TrustedRevocationRemoval) throws {
        try validateTrustedRevocation(application)
        guard removal.authority == application.authority, removal.intent == application.intent,
              removal.applications[runtimeID] == application else { throw ShaderRequestError.invalidRequest }
        let id = application.intent.operationID
        pendingRevocations[id] = nil; durableRevocations.remove(id); revocationReservations[id] = nil
        revocationApplications[id] = nil; revocationFailures[id] = nil
        emitUpdates(); kick()
    }
    // Compatibility for internal direct callers; production removal is coordinated
    // once across every service application by the trusted authority.
    func acknowledgeTrustedRevocation(_ intent: RequestRevocationIntent, revision: TrustedRevocationRevision,
                                      persistRemoval: @escaping @Sendable () throws -> Void) async throws {
        try acceptRevocationRevision(revision)
        let application: TrustedRevocationApplication
        if let existing = revocationApplications[intent.operationID] { application = existing }
        else { application = try await applyTrustedRevocation(intent, revision: revision) }
        try validateTrustedRevocation(application)
        do { try await Task.detached { try persistRemoval() }.value }
        catch { revocationReplayFailed(error, intent: intent, revision: revision); throw error }
        try finalizeTrustedRevocation(application, removal: .init(authority: revision.coordinator, intent: intent, applications: [runtimeID: application]))
    }
    func revocationReplayFailed(_ error: Error, intent: RequestRevocationIntent? = nil, revision: TrustedRevocationRevision? = nil) {
        if let revision {
            if let intent {
                guard revision.coordinator == revocationCoordinatorID, pendingRevocations[intent.operationID] == intent else { return }
            } else if (try? acceptRevocationRevision(revision)) == nil { return }
        }
        let detail = RequestRecoveryStore.Entry.bounded(error.localizedDescription, bytes: 8192)
        if let intent {
            guard revocationFailures[intent.operationID] != detail else { return }
            revocationFailures[intent.operationID] = detail
        } else {
            guard revocationFailure != detail else { return }
            revocationFailure = detail
        }
        emitUpdates(); kick()
    }
    private var setupMessage = "Enable shader requests in Mac Settings."

    public init(catalog: DirectoryCatalog, directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Holodeck/Requests")) {
        self.catalog = catalog; self.directory = directory; self.workerScript = nil
        self.timings = RequestTimingRecorder(directory: directory)
        self.waitForWorker = { try await $0.waitForExit() }
        self.reconcileWorker = { try RequestWorkerProcess.reconcileOrphan(in: $0) }
        self.persistence = RequestPersistence(directory: directory, metadataAdmission: metadataAdmission)
        self.prepareCleanup = {}
        self.beforeStartupFinalization = {}
        self.beforeRecoveryDiagnosticLog = nil
        self.afterRecoveryDiagnosticSave = nil
        self.removeRecordDirectory = { try FileManager.default.removeItem(at: $0) }
        self.readMaintenanceProposal = { try RequestWorkerOperation.read(in: $0) }
        self.bundledShaderTool = Bundle.main.resourceURL?.appendingPathComponent("Tools/holodeck-shader-tool").path
    }
    init(catalog: DirectoryCatalog, directory: URL, workerScript: URL,
         reconcileWorker: @escaping @Sendable (URL) async throws -> Void = { try RequestWorkerProcess.reconcileOrphan(in: $0) },
         waitForWorker: @escaping @Sendable (RequestWorkerProcess) async throws -> Void = { try await $0.waitForExit() },
         recoveryWriter: @escaping @Sendable (Data, URL) throws -> Void = { try RequestJournalWriter.write($0, to: $1) },
         prepareCleanup: @escaping @Sendable () async -> Void = {}, bundledShaderTool: String? = nil,
         beforePersistenceReplacement: @escaping @Sendable (URL) throws -> Void = { _ in },
         readMaintenanceProposal: @escaping @Sendable (URL) throws -> RequestWorkerOperation? = { try RequestWorkerOperation.read(in: $0) },
         removeRecordDirectory: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) },
         beforeStartupFinalization: @escaping @Sendable () async throws -> Void = {},
         beforeRecoveryDiagnosticLog: (@Sendable (String) async -> Void)? = nil,
         afterRecoveryDiagnosticSave: (@Sendable () async -> Void)? = nil) {
        self.catalog = catalog; self.directory = directory; self.workerScript = workerScript
        self.timings = RequestTimingRecorder(directory: directory)
        self.reconcileWorker = reconcileWorker; self.waitForWorker = waitForWorker; self.persistence = RequestPersistence(directory: directory, metadataAdmission: metadataAdmission, recoveryWriter: recoveryWriter, beforeReplacement: beforePersistenceReplacement)
        self.prepareCleanup = prepareCleanup
        self.beforeStartupFinalization = beforeStartupFinalization
        self.beforeRecoveryDiagnosticLog = beforeRecoveryDiagnosticLog
        self.afterRecoveryDiagnosticSave = afterRecoveryDiagnosticSave
        self.removeRecordDirectory = removeRecordDirectory
        self.readMaintenanceProposal = readMaintenanceProposal
        self.bundledShaderTool = bundledShaderTool ?? Bundle.main.resourceURL?.appendingPathComponent("Tools/holodeck-shader-tool").path
    }
    private func workerProcess() -> RequestWorkerProcess { RequestWorkerProcess(script: workerScript) }
    private func waitForStorageChange(cancellable: Bool = true) async throws {
        if !cancellable {
            while storageCommit != nil {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in storageWaiters.append((UUID(), c)) }
            }
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            while storageCommit != nil {
                try Task.checkCancellation()
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { c.resume(throwing: CancellationError()) }
                    else { storageWaiters.append((id, c)) }
                }
            }
            try Task.checkCancellation()
        } onCancel: { Task { await self.cancelStorageWaiter(id) } }
    }
    private func cancelStorageWaiter(_ id: UUID) {
        let cancelled = storageWaiters.filter { $0.0 == id }
        storageWaiters.removeAll { $0.0 == id }
        cancelled.forEach { $0.1.resume(throwing: CancellationError()) }
    }
    private func releaseStorageCommit() {
        storageCommit = nil
        let transitions = recordTransitions; recordTransitions.removeAll()
        for transition in transitions { applyRecordTransition(transition) }
        let waiting = storageWaiters; storageWaiters.removeAll()
        waiting.forEach { $0.1.resume() }
        emitUpdates()
        if schedulingDeferred { scheduleWakeup() }
        else if pendingCommits == 0 { resolveDetachedPublicationFailureIfUnblocked() }
    }
    private func scheduleWakeup() {
        guard !schedulingWakeupPending else { return }
        schedulingWakeupPending = true
        // Scheduling must not inherit a caller mutation token or its actor context.
        Task.detached { [weak self] in await self?.performSchedulingWakeup() }
    }
    private func performSchedulingWakeup() { schedulingWakeupPending = false; schedulingDeferred = false; kick() }
    private func publishStorageFault(_ error: Error) {
        guard let fault = error as? RequestPersistence.Fault, fault.generation > resolvedPersistenceGeneration else { return }
        guard persistenceFault == nil || fault.generation >= persistenceFault!.generation else { return }
        persistenceFault = fault
        activeProcess?.shutdown()
        failPendingPublicationForRecovery(fault.localizedDescription)
        emitUpdates()
    }
    private func publishValidation(_ error: Error) {
        guard let validation = error as? RequestPersistence.ValidationError,
              let source = validation.revision, let origin = validation.operation,
              source > resolvedValidationRevision,
              validationBlocker == nil || source >= validationBlocker!.revision else { return }
        let detail = "Metadata validation recovery required for " + RequestRecoveryStore.Entry.bounded(origin, bytes: 1024) + ": " + RequestRecoveryStore.Entry.bounded(validation.localizedDescription, bytes: 8192)
        let value = RequestPersistence.ValidationBlocker(revision: source, message: detail)
        validationBlocker = value; persistenceRevision = max(persistenceRevision, source)
        activeProcess?.shutdown(); failPendingPublicationForRecovery(detail)
        persistence.recordValidation(value) { [weak self] error in Task { await self?.progressPersistenceFailed(error) } }
        emitUpdates()
    }
    private func writeFile(to file: URL, bytes: (isolated ShaderRequestService) throws -> Data) async throws {
        try await waitForStorageChange(cancellable: false)
        let permit = try admitMetadataMutation()
        let id = UUID(); storageCommit = id
        defer { releaseStorageCommit() }
        let data = try bytes(self)
        do {
            let writer = persistence
            try await Task.detached { try await writer.write(data, to: file, metadataPermit: permit) }.value
        }
        catch { publishStorageFault(error); throw error }
    }
    private func journalChange<T: Sendable>(_ operation: String, in journal: URL, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        let permit = try admitMetadataMutation()
        defer { invalidateMaintenanceProposal(RequestPaths.canonical(journal)) }
        do { return try await persistence.journal(operation, files: [journal.appendingPathComponent(RequestWorkerOperation.filename), journal.appendingPathComponent("configuration.json")], metadataPermit: permit, body) }
        catch { publishStorageFault(error); throw error }
    }
    private func commitProposal(_ operation: String, cancellable: Bool = true, build: (isolated ShaderRequestService) throws -> StorageProposal) async throws {
        try await waitForStorageChange(cancellable: cancellable)
        try admitMetadataMutation()
        if let persistenceFailure { throw persistenceFault as Error? ?? MetadataUnavailable(message: persistenceFailure) }
        let id = UUID(); storageCommit = id
        defer { releaseStorageCommit() }
        try await persistence.begin(id, operation: operation, cancellable: cancellable)
        var proposal: StorageProposal
        let receipt: RequestPersistence.CommitReceipt
        do {
            // Revalidate after writer registration: independent facts can arrive
            // while that queue is busy, even though this caller owns the short gate.
            proposal = try build(self)
            proposal.records = proposal.records.filter { records[$0.key] != $0.value }
            if proposal.records.isEmpty, proposal.configuration == nil, proposal.acknowledgements == nil, proposal.files.isEmpty {
                persistence.abandon(id); return
            }
            var rows = records
            proposal.records.forEach { rows[$0.key] = $0.value }
            let acknowledgements = proposal.acknowledgements ?? detachedOwners
            var files = proposal.files
            if !proposal.records.isEmpty || proposal.acknowledgements != nil {
                files += metadataFiles(rows: rows, acknowledgements: acknowledgements, store: recovery)
            }
            receipt = try await commitFiles(files, transaction: id, cancellable: cancellable)
            await persistence.accept(id)
        } catch {
            if error is CancellationError { persistence.abandon(id); throw error }
            let original = error
            do { try await persistence.reject(id) } catch { publishStorageFault(error) }
            publishStorageFault(original); throw original
        }
        for (key, value) in proposal.records {
            let previous = records[key]
            observeTimingTransition(key, from: previous, to: value)
            switch operation {
            case "requestSubmit" where previous == nil:
                timings.record(.accepted, for: key)
            case "dispatch request" where value.status.stage == .implementing:
                timings.record(.dispatched, for: key)
            case "requestDelivery" where previous?.deliveryNonce != value.deliveryNonce:
                timings.record(.deliveryRefresh, for: key)
            case "requestActivated":
                if let repair = proposal.timingRepairAttempt {
                    timings.record(.repair(repair), for: key)
                } else if value.status.stage == .completed {
                    timings.record(.activated(value.status.result?.deliveredSourceHash == nil ? .skipped : .activated), for: key)
                }
            default: break
            }
            records[key] = value
        }
        if let candidate = proposal.configuration { acceptRepository(candidate); if detaching { configuration.enabled = false } }
        if let acknowledgements = proposal.acknowledgements { detachedOwners = acknowledgements }
        acknowledgeRecoveryDiagnosticSaves(receipt)
    }


    private func beginMaintenance(id: UUID = UUID(), forDetachment: Bool = false) throws -> UUID {
        guard maintenanceLease == nil, !detaching || forDetachment else {
            throw ShaderRequestError.unavailable("Wait for active checkout maintenance to finish.")
        }
        maintenanceLease = id
        emitUpdates()
        return id
    }
    private func checkMaintenance(_ lease: UUID) throws {
        try Task.checkCancellation()
        guard maintenanceLease == lease, !detaching else { throw CancellationError() }
    }
    private func endMaintenance(_ lease: UUID, schedule: Bool = true) {
        if maintenanceLease == lease {
            maintenanceLease = nil
            let waiters = maintenanceWaiters; maintenanceWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        emitUpdates()
        if schedule { kick() }
    }
    private func waitForMaintenance() async {
        while maintenanceLease != nil {
            await withCheckedContinuation { maintenanceWaiters.append($0) }
        }
    }

    public func start(configuration: ShaderRequestConfiguration) async throws {
        try await initialize(configuration: configuration)
        activateScheduling()
    }
    public func initialize(configuration incoming: ShaderRequestConfiguration) async throws {
        // Capture the first proposal before load suspends; concurrent callers cannot
        // replace it with defaults while authoritative preferences are unavailable.
        if initializationInput == nil { initializationInput = incoming }
        let wasInitialized = initialized
        try await load()
        guard !selectingRepository else { throw ShaderRequestError.unavailable("Wait for the selected folder to finish loading.") }
        if acceptedMetadataAvailable, metadataIssue == nil {
            if wasInitialized {
                do {
                    let saved = try await readAcceptedPreferences(reason: "Preferences conflict with the accepted setup. Restore its settings before retrying recovery.")
                    // With authoritative absence, initialize retains its existing
                    // in-session configuration-input contract. A saved or selected
                    // setup always takes precedence over this input.
                    if saved == nil { acceptRepository(incoming) }
                } catch { publishMetadataIssue(error, file: directory.appendingPathComponent("preferences.json").path, preferencesOnly: true) }
            } else if !configurationAccepted {
                configuration = initializationInput ?? incoming; configurationAccepted = true
            }
        }
        // The application may relocate its own bundled executable, never an unrelated tool.
        if let bundledShaderTool, incoming.shaderTool == bundledShaderTool, configurationAccepted { configuration.shaderTool = bundledShaderTool }
        let paths = Self.canonicalRepositories([configuration.repository] + detachedOwners.map(\.repository))
        if detachedOwners.contains(where: { Self.matchesDetachedCheckout(configuration, acknowledgement: $0, paths: paths) }) { configuration.enabled = false }
        if !configuration.enabled { cancelPublicationRequests() }
        initialized = true
        refreshSetupMessage()
        emitUpdates()
        await proposalTask?.value
    }
    private func refreshSetupMessage() {
        setupMessage = requiresVerification ? "Settings restored. Verify setup on the Mac to enable requests." :
            configuration.enabled ? "Ready for shader requests" : "Enable shader requests in Mac Settings."
    }
    private func readAcceptedPreferences(reason: String) async throws -> ShaderRequestConfiguration? {
        let preferences = directory.appendingPathComponent("preferences.json"), tool = bundledShaderTool
        while true {
            let accepted = configuration
            preferencesReadCount += 1
            let saved = try await persistence.perform { try Self.readPreferences(at: preferences) }
            // Initialization may race an independently accepted selection. Validate
            // against one current configuration rather than mixing two revisions.
            if configuration != accepted { continue }
            if let saved, !Self.preferencesMatch(saved, accepted: accepted, bundledTool: tool) {
                throw MetadataIssue(file: preferences.path, reason: reason, preferencesOnly: true)
            }
            return saved
        }
    }
    nonisolated private static func preferencesMatch(_ saved: ShaderRequestConfiguration, accepted: ShaderRequestConfiguration, bundledTool: String?) -> Bool {
        var candidate = saved, current = accepted
        candidate.repository = RequestPaths.canonical(URL(fileURLWithPath: candidate.repository))
        current.repository = RequestPaths.canonical(URL(fileURLWithPath: current.repository))
        if let bundledTool, current.shaderTool == bundledTool, candidate.shaderTool.isEmpty || trustedBundledTool(candidate.shaderTool) { candidate.shaderTool = bundledTool }
        return candidate == current
    }
    nonisolated private static func trustedBundledTool(_ path: String) -> Bool {
        path.hasSuffix(".app/Contents/Resources/Tools/holodeck-shader-tool")
    }
    public func setupSnapshot() -> ShaderRequestSetupSnapshot { setupQueries += 1; return acceptedSetupSnapshot() }
    private func acceptedSetupSnapshot() -> ShaderRequestSetupSnapshot {
        let phase: ShaderRequestSetupSnapshot.Phase = !acceptedMetadataAvailable || !configurationAccepted ? .blockedInitialization : requiresVerification ? .requiresVerification : .accepted
        let accepted = configurationAccepted ? configuration : nil
        let blocked = persistenceFailure != nil || startupFinalizationFailure != nil
        if let old = lastSetupSnapshot, old.phase == phase, old.configuration == accepted, old.blocked == blocked { return old }
        let value = ShaderRequestSetupSnapshot(revision: (lastSetupSnapshot?.revision ?? 0) &+ 1, phase: phase, configuration: accepted, blocked: blocked)
        lastSetupSnapshot = value; return value
    }
    public func activateScheduling() { schedulingActive = true; kick() }
    private func load() async throws {
        guard !loaded else { return }
        let shared: Task<Void, Never>
        if let loadingTask { shared = loadingTask }
        else {
            let task = Task { await self.performInitialLoad() }
            loadingTask = task; shared = task
        }
        // Cancelling one caller releases that waiter without cancelling the shared
        // metadata inspection or a different caller's exact-journal reconciliation.
        let ticket = RequestPersistence.CommitTicket<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                ticket.attach(c)
                Task { await shared.value; ticket.complete(.success(())) }
            }
        } onCancel: { ticket.cancel() }
    }
    private func performInitialLoad() async {
        defer { loaded = true; loadingTask = nil; emitUpdates() }
        do {
            try await inspectStorage()
            try await reloadAcceptedMetadata()
        } catch {
            if error is MetadataIssue { publishMetadataIssue(error, file: directory.path) }
            else { publishStorageFault(error) }
            return
        }
        guard persistenceFailure == nil else { return }
        // Rollback may still need the original photo even when there is no journal row.
        removeOrphanedPhotos()
        do {
            try await beforeStartupFinalization()
            try await persist()
            try await retirePendingWorkers()
            for id in records.keys where records[id]?.deletionPending == true { await finishDeletion(id) }
        } catch {
            // Retirement owns its journal-specific recovery. An operational failure
            // after decoding must never be reported as unreadable shared metadata.
            if error is ReportedRetirementFailure { return }
            progressPersistenceFailed(error)
            if !Self.isMetadataBlocker(error), reconciliationFailure == nil {
                startupFinalizationFailure = "Request startup finalization failed: " + RequestRecoveryStore.Entry.bounded(error.localizedDescription, bytes: 8192) + ". Choose Retry Recovery."
                emitUpdates()
            }
        }
    }
    nonisolated private static func readPreferences(at file: URL) throws -> ShaderRequestConfiguration? {
        guard RequestProcessIdentity.evidenceExists(file) else { return nil }
        do {
            return try ShaderRequestConfiguration.decodePreferences(
                BoundedCatalogReader(root: file.deletingLastPathComponent()).read(file.lastPathComponent, limit: CatalogLimits.headBytes).bytes)
        } catch { throw MetadataIssue(file: file.path, reason: RequestRecoveryStore.Entry.bounded(error.localizedDescription, bytes: 4096)) }
    }
    private func folder(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString) }
    public func artifacts(for id: UUID) -> URL { folder(id) }
    public func configurationValue() -> ShaderRequestConfiguration {
        return configuration
    }
    var hasPendingStorageChange: Bool { storageCommit != nil }
    var hasActiveCheckoutWork: Bool { activeID != nil || workerTask != nil || maintenanceBusy }
    var isSuspended: Bool { suspended }
    var pendingRecordTransitionCount: Int { recordTransitions.count }
    func persistenceStatistics() async -> [String: Int] {
        var statistics = await persistence.statistics(); statistics["recordTickets"] = recordTicketAllocations
        statistics["localSnapshots"] = localSnapshots; statistics["setupQueries"] = setupQueries
        statistics["controlScopes"] = controlScopes.count
        return statistics
    }
    private func requireRepositorySelection() throws {
        if let startupFinalizationFailure { throw ShaderRequestError.unavailable(startupFinalizationFailure) }
        if let revocationCheckoutBlocker { throw ShaderRequestError.unavailable(revocationCheckoutBlocker.message) }
        guard !configuration.enabled else { throw ShaderRequestError.unavailable("Disable shader requests before selecting another checkout.") }
        guard activeID == nil, !maintenanceBusy, workerTask == nil else { throw ShaderRequestError.unavailable("Wait for active library preparation or checkout work before selecting another folder.") }
        guard recovery.entries.isEmpty, reconciliationFailure == nil else { throw ShaderRequestError.unavailable(recoveryBlocker ?? "Retry checkout recovery before selecting another folder.") }
        guard !records.values.contains(where: { !$0.status.stage.terminal || $0.cleanupPending == true }) else {
            throw ShaderRequestError.unavailable("Finish or cancel queued requests before selecting another folder.")
        }
    }
    private func selectedConfiguration(_ repository: URL) -> ShaderRequestConfiguration {
        var selected = configuration
        selected.repository = RequestPaths.canonical(repository)
        if selected.repository != RequestPaths.canonical(URL(fileURLWithPath: configuration.repository)) { selected.checkoutID = nil }
        return selected
    }
    private func retireMaintenanceOperations(replacing accepted: ShaderRequestConfiguration) async throws {
        guard !Self.samePublicationCheckout(configuration, accepted) else { return }
        for name in ["setup", "publication"] {
            let journal = directory.appendingPathComponent(name)
            var target: ShaderRequestConfiguration?
            do {
                if let saved = try Self.savedConfiguration(in: journal), Self.samePublicationCheckout(saved, configuration) {
                    target = saved
                    try await journalChange("retire worker operation", in: journal) { try RequestWorkerOperation.retire(in: journal) }
                }
            } catch { await holdForRecovery(journal: journal, configuration: target, error: error); throw error }
        }
    }
    private func acceptRepository(_ accepted: ShaderRequestConfiguration) {
        configurationAccepted = true
        if Self.samePublicationCheckout(configuration, accepted) { configuration = accepted; return }
        cancelPublicationRequests()
        configuration = accepted
        publicationGeneration = UUID(); latestPublication = nil; unresolvedPublicationFailure = nil
        _ = publicationState(.idle)
    }
    @discardableResult public func selectRepository(_ repository: URL) async throws -> ShaderRequestConfiguration {
        try await load()
        if RequestPaths.canonical(repository) == RequestPaths.canonical(URL(fileURLWithPath: configuration.repository)) { return configuration }
        try requireRepositorySelection()
        try await reconcileWorkers(); try requireRepositorySelection()
        let lease = try beginMaintenance(); defer { endMaintenance(lease) }
        let candidate = selectedConfiguration(repository)
        try await retireMaintenanceOperations(replacing: candidate)
        try await commitProposal("select repository") { service in
            try service.checkMaintenance(lease)
            let accepted = service.selectedConfiguration(repository)
            return StorageProposal(configuration: accepted, files: [.init(url: service.directory.appendingPathComponent("preferences.json"), value: accepted)])
        }
        return configuration
    }
    /// Preparation owns the maintenance lease, never the metadata commit gate.
    public func reloadRepository(_ repository: URL) async throws -> ShaderRepositorySelection {
        try await load(); try requireRepositorySelection()
        try await reconcileWorkers(); try requireRepositorySelection()
        let lease = try beginMaintenance(); selectingRepository = true
        defer { acceptingRepository = false; selectingRepository = false; endMaintenance(lease) }
        let accepted = selectedConfiguration(repository)
        let prepared = try await catalog.prepare(from: repository)
        do {
            try checkMaintenance(lease)
            try await retireMaintenanceOperations(replacing: accepted)
            try checkMaintenance(lease)
            acceptingRepository = true
            let publication = try await catalog.install(prepared.id)
            do {
                try await commitProposal("reload repository", cancellable: false) { service in
                    guard service.maintenanceLease == lease else { throw RequestWorkerOwnershipError() }
                    return StorageProposal(configuration: accepted, files: [.init(url: service.directory.appendingPathComponent("preferences.json"), value: accepted)])
                }
            } catch { published(publication); throw error }
            published(publication)
            return ShaderRepositorySelection(configuration: configuration, publication: publication)
        } catch { await catalog.discard(prepared.id); throw error }
    }
    public func hasPendingCleanup() -> Bool { records.values.contains { $0.cleanupPending == true } }
    private func isActiveRetry(_ key: String) -> Bool {
        activeRetryJournals[key] == execution?.id && execution?.interrupted == false
    }
    private var blockingRecoveryEntry: RequestRecoveryStore.Entry? {
        recovery.entries.values.filter { !isActiveRetry($0.journal) }.min { $0.journal < $1.journal }
    }
    private var reconciliationRecoveryEntry: RequestRecoveryStore.Entry? {
        reconciliationDiagnostic.flatMap { recoveryEntry(matching: $0.source) }
    }
    private func recoveryEntry(matching source: RecoveryEntryIdentity) -> RequestRecoveryStore.Entry? {
        recovery.entries[source.journal].flatMap { $0.id == source.id ? $0 : nil }
    }
    private func recoveryMessage(_ entry: RequestRecoveryStore.Entry) -> String {
        guard let failure = recoveryDiagnosticSaves[.init(entry)]?.failure else { return entry.message }
        return entry.message + "\n" + failure
    }
    private var hasInFlightRecoveryDiagnosticSave: Bool {
        recoveryDiagnosticSaves.contains { source, save in save.inFlight && recoveryEntry(matching: source) != nil }
    }
    private func refreshReconciliationFailure() {
        reconciliationDiagnostic = blockingRecoveryEntry.map(ReconciliationDiagnostic.init)
    }
    @discardableResult private func reclassifyRevokedReplyPauses() -> Bool {
        var changed = false
        for (key, entry) in recovery.entries where entry.disposition == .resume &&
            entry.configurationRepair == nil && entry.maintenanceRepair == nil && entry.preferencesRollback == nil {
            guard let id = entry.requestID, let record = records[id], record.revoked,
                  record.cleanupPending == true, record.detached != true else { continue }
            recovery.entries[key]?.disposition = .cleanup
            recovery.entries[key]?.cleanupAfterRevocation = true
            revokedCleanupAdmissions[key] = entry.id
            invalidateJournal(key)
            changed = true
        }
        return changed
    }
    private var scheduledReconciliationEntries: [String: UUID]? {
        guard !reconciled else { return nil }
        if recovery.entries.isEmpty { return reconciliationFailure == nil ? [:] : nil }
        let entries = recovery.entries.mapValues(\.id)
        return scheduledReconciliationMatches(entries) && entries.allSatisfy { revokedCleanupAdmissions[$0.key] == $0.value }
            ? entries : nil
    }
    private func scheduledReconciliationMatches(_ entries: [String: UUID]) -> Bool {
        guard recovery.entries.mapValues(\.id) == entries,
              recovery.entries.values.allSatisfy({
                  $0.cleanupAfterRevocation == true && $0.disposition == .cleanup &&
                      $0.configurationRepair == nil && $0.maintenanceRepair == nil && $0.preferencesRollback == nil &&
                      recoveryDiagnosticSaves[.init($0)] == nil
              }) else { return false }
        if let diagnostic = reconciliationDiagnostic {
            guard entries[diagnostic.source.journal] == diagnostic.source.id else {
                return false
            }
        }
        return true
    }
    private func restoreRevokedCleanupAdmissions(_ entries: [String: UUID]) {
        for (key, id) in entries where recovery.entries[key]?.id == id && recovery.entries[key]?.disposition == .cleanup
            && recovery.entries[key]?.cleanupAfterRevocation == true {
            revokedCleanupAdmissions[key] = id
        }
    }
    private var recoveryBlocker: String? { checkoutRecoveryBlocker(includeRevokedCleanup: true) }
    private var requestAcceptanceBlocker: String? { checkoutRecoveryBlocker(includeRevokedCleanup: false) }
    private func checkoutRecoveryBlocker(includeRevokedCleanup: Bool) -> String? {
        if let startupFinalizationFailure { return startupFinalizationFailure }
        if let persistenceFailure { return "Mac persistence recovery required: " + persistenceFailure }
        if let authorityRecoveryFailure { return authorityRecoveryFailure }
        if let entry = blockingRecoveryEntry { return "Mac checkout recovery required: " + recoveryMessage(entry) }
        if let reconciliationFailure { return "Mac checkout recovery required: " + reconciliationFailure }
        if let record = preferredBlockingRequest({ $0.cleanupPending == true && (includeRevokedCleanup || !$0.revoked || $0.cleanupFailure != nil) }) {
            return "Mac checkout recovery required: " + (record.cleanupFailure ?? record.cleanupMessage ?? "Checkout cleanup is pending.")
        }
        return nil
    }
    public func publicationStatus() async -> ShaderRequestPublicationStatus? {
        let revision = await catalog.publicationRevisionValue()
        guard let latestPublication, latestPublication.revision == revision else { return nil }
        return latestPublication
    }
    public func isCurrentPublication(_ status: ShaderRequestPublicationStatus, generation: UUID) async -> Bool {
        let revision = await catalog.publicationRevisionValue()
        return publicationGeneration == generation && latestPublication?.sequence == status.sequence &&
            latestPublication?.revision == status.revision && revision == status.revision
    }
    public func publicationOperationStatus() -> ShaderRequestPublicationOperationStatus { publicationOperation }
    public func publicationUpdates() -> AsyncStream<ShaderRequestPublicationEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            publicationObservers[id] = continuation; continuation.yield(publicationEvent())
            continuation.onTermination = { [weak self] _ in Task { await self?.removePublicationObserver(id) } }
        }
    }
    private func removePublicationObserver(_ id: UUID) { publicationObservers[id] = nil }
    private func publicationEvent() -> ShaderRequestPublicationEvent {
        .init(generation: publicationGeneration, operation: publicationOperation, publication: latestPublication, unresolvedFailure: unresolvedPublicationFailure?.failure)
    }
    private func emitPublication() { for observer in publicationObservers.values { observer.yield(publicationEvent()) } }
    private func resolvePublicationFailure() { unresolvedPublicationFailure = nil; _ = publicationState(.idle) }
    private func resolveDetachedPublicationFailureIfUnblocked() {
        guard unresolvedPublicationFailure?.detachmentCommitted == true,
              !hasActiveCheckoutWork, reconciliationTask == nil, localRecoveryAttempt == nil, localRecoveryPhase == nil,
              trustedRecoveryHolds.isEmpty, departureRecoveryHolds.isEmpty, publicationOperation.phase != .preparing,
              recoveryBlocker == nil, revocationCheckoutBlocker == nil else { return }
        if storageCommit != nil || pendingCommits != 0 {
            schedulingDeferred = true
            return
        }
        resolvePublicationFailure()
    }
    private func publicationState(_ phase: ShaderRequestPublicationOperationStatus.Phase, message: String? = nil,
                                  recoveryRequired: Bool = false, revision: String? = nil,
                                  correlationID: UUID? = nil, recoverySource: PublicationFailureSource? = nil) -> ShaderRequestPublicationFailure? {
        let sequence = publicationOperation.sequence &+ 1
        let correlationID = correlationID ?? execution?.id
        let failure = message.map { ShaderRequestPublicationFailure(generation: publicationGeneration, operationSequence: sequence,
            message: $0, recoveryRequired: recoveryRequired, correlationID: correlationID) }
        if let failure {
            unresolvedPublicationFailure = .init(failure: failure, source: recoverySource)
        }
        if revision != nil { unresolvedPublicationFailure = nil }
        publicationOperation = .init(sequence: sequence, phase: phase, failure: failure, revision: revision, correlationID: correlationID)
        emitPublication()
        return failure
    }
    @discardableResult private func failPendingPublicationForRecovery(_ message: String, source: PublicationFailureSource? = nil) -> Bool {
        guard !suspended || persistenceFailure != nil, let request = pendingPublication else { return false }
        pendingPublication = nil
        retryPublicationForce = (retryPublicationForce ?? false) || request.force
        let failure = publicationState(.failed, message: "Library preparation needs checkout recovery: " + message,
                                       recoveryRequired: true, recoverySource: source)!
        for waiter in request.waiters { waiter.continuation.resume(throwing: failure) }
        return true
    }
    private func reportReconciliationFailure(for source: RecoveryEntryIdentity) {
        if let persistenceFailure {
            failPendingPublicationForRecovery(persistenceFailure)
            return
        }
        guard recoveryEntry(matching: source) != nil, pendingPublication != nil else { return }
        let pendingSource = pendingPublication?.deferredRecoverySource
        if pendingSource.flatMap({ recoveryEntry(matching: $0) }) == nil {
            pendingPublication?.deferredRecoverySource = source
        }
        _ = settleDeferredReconciliationFailure()
    }

    /// The pending publication owns its recovery source even if another journal
    /// has since supplied the diagnostic shown in Settings.
    private func settleDeferredReconciliationFailure(waitForSave: Bool = true) -> Bool {
        guard let source = pendingPublication?.deferredRecoverySource else { return false }
        guard let entry = recoveryEntry(matching: source) else {
            pendingPublication?.deferredRecoverySource = nil
            return false
        }
        if recoveryDiagnosticSaves[source]?.inFlight == true { return waitForSave }
        return failPendingPublicationForRecovery(recoveryMessage(entry), source: .recoveryEntry(source))
    }

    nonisolated static func reconciliationAdmissionFailure(_ metadataFailure: String, checkoutFailure: String?) -> String {
        guard let checkoutFailure, checkoutFailure != metadataFailure else { return metadataFailure }
        return metadataFailure + " Checkout recovery also needs attention. " + checkoutFailure
    }
    private func cancelPublicationRequests() {
        retryPublicationForce = nil
        for waiter in pendingPublication?.waiters ?? [] { waiter.continuation.resume(throwing: CancellationError()) }
        pendingPublication = nil
        for waiter in activePublication?.waiters ?? [] { waiter.continuation.resume(throwing: CancellationError()) }
        if activePublication != nil {
            activePublication?.waiters = []; activePublication?.ownsRetry = false
            execution?.interrupted = true; activeProcess?.stop()
        } else { _ = publicationState(.idle) }
    }
    public func cancelPublication() { cancelPublicationRequests() }
    var pendingPublicationWaiterCount: Int { pendingPublication?.waiters.count ?? 0 }
    private func published(_ publication: CatalogReloadResult) {
        publicationSequence &+= 1
        latestPublication = ShaderRequestPublicationStatus(revision: publication.catalog.publicationRevision,
            sequence: publicationSequence, warnings: publication.previewWarnings)
        unresolvedPublicationFailure = nil
        emitPublication()
    }
    public func recoveryStatuses() -> [ShaderRequestRecoveryStatus] {
        var statuses = records.values.filter { $0.cleanupPending == true }.map {
            ShaderRequestRecoveryStatus(id: $0.status.id, kind: .cleanup, repository: $0.configuration.repository,
                python: $0.configuration.python, git: $0.configuration.git,
                message: $0.cleanupFailure ?? $0.cleanupMessage ?? "Checkout cleanup is pending",
                isRunning: activeID == $0.status.id)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        for entry in recovery.entries.values.sorted(by: { $0.journal < $1.journal }) {
            statuses.append(ShaderRequestRecoveryStatus(id: entry.id, kind: .reconciliation,
                repository: entry.configuration?.repository ?? "", python: entry.configuration?.python ?? "", git: entry.configuration?.git ?? "",
                message: recoveryMessage(entry), isRunning: reconciliationTask != nil || maintenanceBusy || activeID != nil, requestID: entry.requestID,
                journal: URL(fileURLWithPath: entry.journal), checkout: entry.configuration, disposition: entry.disposition, isRetrying: isActiveRetry(entry.journal), repairConfiguration: proposedMaintenanceConfiguration(entry)))
        }
        if recovery.entries.isEmpty, let reconciliationFailure {
            statuses.append(ShaderRequestRecoveryStatus(id: Self.reconciliationStatusID, kind: .reconciliation,
                repository: reconciliationConfiguration?.repository ?? "", python: reconciliationConfiguration?.python ?? "", git: reconciliationConfiguration?.git ?? "",
                message: reconciliationFailure, isRunning: reconciliationTask != nil,
                requestID: records.keys.first { folder($0) == reconciliationJournal }, journal: reconciliationJournal, checkout: reconciliationConfiguration))
        }
        if let startupFinalizationFailure {
            statuses.append(ShaderRequestRecoveryStatus(id: Self.startupStatusID, kind: .persistence,
                repository: "", python: "", git: "", message: startupFinalizationFailure,
                isRunning: maintenanceBusy, journal: directory))
        }
        if let persistenceFailure {
            statuses.append(ShaderRequestRecoveryStatus(id: Self.persistenceStatusID, kind: .persistence,
                repository: "", python: "", git: "", message: persistenceFailure,
                isRunning: maintenanceBusy || activeID != nil, journal: directory))
        }
        for record in records.values where record.deletionPending == true && record.deletionFailure != nil && persistenceFailure == nil {
            statuses.append(ShaderRequestRecoveryStatus(id: record.status.id, kind: .persistence,
                repository: "", python: "", git: "", message: "Record deletion is pending: " + (record.deletionFailure ?? ""),
                isRunning: maintenanceBusy, journal: folder(record.status.id)))
        }
        if let revocationBlocker {
            statuses.append(ShaderRequestRecoveryStatus(id: Self.revocationStatusID, kind: .persistence, repository: "", python: "", git: "", message: revocationBlocker, isRunning: maintenanceBusy, journal: directory, blocksCheckoutWork: revocationCheckoutBlocker != nil))
        }
        for endpoint in authorityRecoveryEndpoints.values.filter(\.isCurrent).sorted(by: { $0.ticketID.uuidString < $1.ticketID.uuidString }) {
            statuses.append(.init(id: endpoint.ticketID, kind: .persistence, repository: "", python: "", git: "",
                message: endpoint.message, isRunning: localRecoveryAttempt != nil, journal: endpoint.journal))
        }
        for (authority, pending) in failedRegistrationRecoveries.sorted(by: { $0.key.uuidString < $1.key.uuidString })
            where pending.identity.isCurrent && (authority != ordinaryRecoveryAuthority || approvalInspectionBlocker == nil) {
            statuses.append(.init(id: authority, kind: .persistence, repository: "", python: "", git: "",
                message: pending.message, isRunning: localRecoveryAttempt != nil, journal: directory, blocksCheckoutWork: false))
        }
        return statuses
    }
    private static let startupStatusID = UUID(uuidString: "B61AC7DF-7CEB-44D2-869B-D0FE952F469B")!
    private static let revocationStatusID = UUID(uuidString: "E6DD4EA0-9EB5-4B79-A118-8CE5715BC2B3")!

    private func reconcileWorkers(retaining paused: Set<String> = [], resumedReplyPauses: Set<String> = [],
                                  journalFailures: [String: String] = [:], lease: UUID? = nil) async throws {
        let scope = ReconciliationScope.full(.init(paused: paused, resumedReplyPauses: resumedReplyPauses, journalFailures: journalFailures))
        while true {
            try Task.checkCancellation()
            try admitMetadataMutation()
            try checkReconciliationAdmission(lease: lease)
            guard !reconciled else { return }
            let attempt = reconciliationTask ?? startReconciliation(scope)
            let outcome = try await attempt.task.value
            try Task.checkCancellation()
            try checkReconciliationAdmission(lease: lease)
            if case .completed(let epoch) = outcome, reconciled, reconciliationEpoch == epoch {
                if attempt.scope == scope { return }
                // Another full pass used a different journal policy. Recheck with ours.
                reconciled = false
            }
        }
    }

    private func checkReconciliationAdmission(lease: UUID?) throws {
        if let lease { try checkMaintenance(lease) }
        else if detaching { throw CancellationError() }
        else if maintenanceBusy { throw ShaderRequestError.unavailable("Wait for active checkout maintenance to finish.") }
    }

    private func startReconciliation(_ scope: ReconciliationScope) -> ReconciliationAttempt {
        let id = UUID(), epoch = reconciliationEpoch
        let task = Task { try await performReconciliation(scope, id: id, epoch: epoch) }
        let attempt = ReconciliationAttempt(id: id, scope: scope, task: task)
        reconciliationTask = attempt
        if case .revokedCleanup(let entries) = scope {
            for key in entries.keys { revokedCleanupAdmissions[key] = nil }
        }
        return attempt
    }

    private func retireReconciliation(restoreAdmissions: Bool) -> ReconciliationAttempt? {
        guard let attempt = reconciliationTask else { return nil }
        reconciliationTask = nil
        if restoreAdmissions, case .revokedCleanup(let entries) = attempt.scope {
            restoreRevokedCleanupAdmissions(entries)
        }
        return attempt
    }

    private func isCurrentReconciliation(_ id: UUID, epoch: UInt64) -> Bool {
        reconciliationTask?.id == id && reconciliationEpoch == epoch && !detaching
    }

    private func performReconciliation(_ scope: ReconciliationScope, id: UUID, epoch: UInt64) async throws -> ReconciliationOutcome {
        var superseded = true
        defer {
            if reconciliationTask?.id == id {
                _ = retireReconciliation(restoreAdmissions: superseded)
                resolveDetachedPublicationFailureIfUnblocked()
                emitUpdates()
                if reconciliationKickID == nil, pendingPublication != nil || !revokedCleanupAdmissions.isEmpty {
                    scheduleWakeup()
                }
            }
        }
        let unreadable: [String: String]
        do {
            guard isCurrentReconciliation(id, epoch: epoch) else { return .superseded }
            switch scope {
            case .full(let policy):
                guard let result = try await reconcileFull(policy, id: id, epoch: epoch) else { return .superseded }
                unreadable = result
            case .revokedCleanup(let entries):
                guard try await reconcileRevokedCleanup(entries, id: id, epoch: epoch) else { return .superseded }
                unreadable = [:]
            }
            guard isCurrentReconciliation(id, epoch: epoch) else { return .superseded }
        } catch {
            guard isCurrentReconciliation(id, epoch: epoch) else { return .superseded }
            superseded = false
            if let blocker = error as? SavedRepairRequiresRetry {
                failPendingPublicationForRecovery(blocker.localizedDescription, source: recovery.entries[blocker.journal].map(PublicationFailureSource.init))
                throw blocker
            }
            if let failure = error as? DetachRemovalFailure {
                reportReconciliationFailure(for: .init(journal: failure.journal, id: failure.entryID))
                throw failure.underlying
            }
            let source: RecoveryEntryIdentity
            if let detail = error as? ReconciliationError {
                source = await holdForRecovery(journal: detail.journal, configuration: detail.configuration, error: detail.underlying)
            } else {
                source = await holdForRecovery(journal: reconciliationJournal ?? directory.appendingPathComponent("setup"),
                    configuration: reconciliationConfiguration, error: error)
            }
            if reconciliationTask?.id == id, !detaching {
                reportReconciliationFailure(for: source)
            }
            throw error
        }
        superseded = false
        if case .full = scope { reconciled = true }
        refreshReconciliationFailure()
        if !unreadable.isEmpty {
            let details = unreadable.sorted { $0.key < $1.key }.map { $0.key + ": " + $0.value }
            throw ShaderRequestError.unavailable(details.joined(separator: "\n"))
        }
        return .completed(reconciliationEpoch)
    }

    private typealias ReconciliationRecord = (UUID, ShaderRequestConfiguration, URL, Bool)

    nonisolated private static func validateRevokedCleanup(_ entry: RequestRecoveryStore.Entry, known: [ReconciliationRecord]) throws {
        let job = URL(fileURLWithPath: entry.journal)
        do {
            guard let id = entry.requestID, let target = entry.configuration,
                  let record = known.first(where: { $0.0 == id && RequestPaths.canonical($0.2) == entry.journal }),
                  Self.samePublicationCheckout(record.1, target) else { throw RequestWorkerOwnershipError() }
            if let configuration = try Self.savedConfiguration(in: job),
               !Self.samePublicationCheckout(configuration, target) { throw RequestWorkerOwnershipError() }
            try RequestWorkerOperation.validateDiscardBinding(in: job, configuration: target)
            try Self.validateRecoveryCheckout(target, id: id, job: job)
        } catch {
            throw ReconciliationError(journal: job, configuration: entry.configuration, underlying: error)
        }
    }

    private func reconcileRevokedCleanup(_ entries: [String: UUID], id: UUID, epoch: UInt64) async throws -> Bool {
        guard scheduledReconciliationMatches(entries) else { return false }
        let targets = entries.keys.sorted().compactMap { recovery.entries[$0] }
        let known = targets.compactMap { entry -> ReconciliationRecord? in
            guard let id = entry.requestID, let record = records[id], record.detached != true,
                  record.revoked, record.cleanupPending == true else { return nil }
            return (id, record.configuration, folder(id), false)
        }
        let reconcile = reconcileWorker
        try await Task.detached {
            for entry in targets {
                let job = URL(fileURLWithPath: entry.journal)
                do { try await reconcile(job) }
                catch { throw ReconciliationError(journal: job, configuration: entry.configuration, underlying: error) }
                try Self.validateRevokedCleanup(entry, known: known)
            }
        }.value
        try await waitForStorageChange(cancellable: false)
        guard isCurrentReconciliation(id, epoch: epoch), scheduledReconciliationMatches(entries) else { return false }
        for entry in targets {
            if let request = entry.requestID { transitionRecord(request, .cleanupFailure(nil)) }
        }
        try await persist()
        guard isCurrentReconciliation(id, epoch: epoch), scheduledReconciliationMatches(entries) else { return false }
        try await persistRemovingRecoveryEntries(targets)
        return isCurrentReconciliation(id, epoch: epoch)
    }

    func persistRemovingRecoveryEntries(_ entries: [RequestRecoveryStore.Entry]) async throws {
        var removed: [String: RequestRecoveryStore.Entry] = [:]
        for entry in entries {
            if let current = recovery.entries[entry.journal], current.id == entry.id { removed[entry.journal] = current }
        }
        let admissions = revokedCleanupAdmissions.filter { removed[$0.key] != nil }
        let publicationFailure = unresolvedPublicationFailure?.failure
        for key in removed.keys { recovery.entries[key] = nil }
        do { try await persist() }
        catch {
            var pendingDetaches: [RequestRecoveryStore.Entry] = []
            var restored: Set<RecoveryEntryIdentity> = []
            for (key, var entry) in removed {
                let source = RecoveryEntryIdentity(entry)
                if let current = recovery.entries[key] {
                    if current.id != entry.id { recoveryDiagnosticSaves[source] = nil }
                    continue
                }
                if entry.disposition == .detach {
                    Self.setDetachmentStatus(Self.detachmentAwaitingSave, on: &entry)
                    entry.appendDiagnostic(error.localizedDescription)
                    pendingDetaches.append(entry)
                }
                recovery.entries[key] = entry
                recoveryDiagnosticSaves[source]?.requiredReceiptGeneration = recoveryRevision
                recoveryDiagnosticSaves[source]?.metadataAcknowledged = false
                restored.insert(source)
                if let admission = admissions[key] { restoreRevokedCleanupAdmissions([key: admission]) }
            }
            let pendingDetach = pendingDetaches.min(by: { $0.journal < $1.journal })
            if pendingDetach != nil { refreshReconciliationFailure() }
            if !restored.isEmpty {
                // The failed write may already have replaced the recovery file.
                try? await persistRecovery(retainingEvidence: true)
                await persistRestoredRecoveryMetadata(restored)
            }
            if let entry = pendingDetach {
                throw DetachRemovalFailure(journal: entry.journal, entryID: entry.id, underlying: error)
            }
            throw error
        }
        for entry in removed.values where recovery.entries[entry.journal]?.id != entry.id {
            recoveryDiagnosticSaves[.init(entry)] = nil
        }
        finishCommittedDetachment(removed.values.filter { $0.disposition == .detach }, publicationFailure: publicationFailure)
    }

    private func persistRestoredRecoveryMetadata(_ restored: Set<RecoveryEntryIdentity>) async {
        guard persistenceFailure == nil else { return }
        let pendingSaves = recoveryDiagnosticSaves.filter { source, _ in
            restored.contains(source) && recoveryEntry(matching: source) != nil
        }
        guard !pendingSaves.isEmpty else { return }
        do { try await persist(operation: "save restored recovery metadata") }
        catch {
            let warning = Self.recoverySaveWarning(error, savingRequestMetadata: true)
            var changed = false
            for (source, pending) in pendingSaves {
                guard let current = recoveryDiagnosticSaves[source], recoveryEntry(matching: source) != nil,
                      current.attemptGeneration == pending.attemptGeneration,
                      current.requiredReceiptGeneration == pending.requiredReceiptGeneration,
                      !current.metadataAcknowledged, current.failure != warning else { continue }
                recoveryDiagnosticSaves[source]?.failure = warning
                changed = true
            }
            if changed { emitUpdates() }
        }
    }

    private func finishCommittedDetachment(_ entries: [RequestRecoveryStore.Entry], publicationFailure: ShaderRequestPublicationFailure?) {
        let completed = entries.filter { recovery.entries[$0.journal] == nil }
        guard !completed.isEmpty else { return }
        refreshReconciliationFailure()
        if !configuration.enabled {
            if requiresVerification { refreshSetupMessage() }
            else { setupMessage = Self.detachmentCompleteMessage }
        }
        if let publicationFailure, let unresolved = unresolvedPublicationFailure, unresolved.failure == publicationFailure,
           let source = unresolved.source, completed.contains(where: { entry in
               switch source {
               case .recoveryEntry(let identity): RecoveryEntryIdentity(entry) == identity
               case .request(let id): entry.requestID == id && records[id]?.detached == true
               }
           }) {
            unresolvedPublicationFailure?.detachmentCommitted = true
        }
        emitUpdates()
    }

    private func requireCompletedRecoveryRepairs() throws {
        let pending = recovery.entries.values.filter { $0.configurationRepair != nil || $0.maintenanceRepair != nil }
        if let entry = pending.min(by: { $0.journal < $1.journal }) { throw SavedRepairRequiresRetry(journal: entry.journal) }
    }

    private func reconcileFull(_ policy: FullReconciliation, id: UUID, epoch: UInt64) async throws -> [String: String]? {
        try requireCompletedRecoveryRepairs()
        let legacyDetachKeys = recovery.entries.filter { $0.value.disposition == .detach && $0.value.archiveID == nil }.map(\.key)
        for key in legacyDetachKeys { recovery.entries[key]?.archiveID = UUID() }
        // A prior failed write may have left a new archive ID only in memory.
        if recovery.entries.values.contains(where: { $0.disposition == .detach }) {
            try await persistRecovery()
            guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
            try requireCompletedRecoveryRepairs()
        }
        let all = records.values.map { ($0.status.id, $0.configuration, folder($0.status.id), $0.detached == true) }
        let known = all.filter { !$0.3 }
        let retained = recovery.entries
        let legacyRecords = recovery.legacyMigrationComplete ? [] : all.filter { item in
            item.3 && !detachedOwners.contains { $0.requestID == item.0 }
        }
        var folders = Set(known.map { $0.2 })
        folders.formUnion([directory.appendingPathComponent("setup"), directory.appendingPathComponent("publication")])
        folders.formUnion(retained.keys.map { URL(fileURLWithPath: $0) })
        if let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for child in children where UUID(uuidString: child.lastPathComponent) != nil {
                if Self.hasProcessEvidence(child) { folders.insert(child) }
            }
        }
        let reconcile = reconcileWorker
        let observation = Task.detached {
            for folder in folders.sorted(by: { $0.path < $1.path }) {
                do { try await reconcile(folder) }
                catch {
                    let key = RequestPaths.canonical(folder)
                    if retained[key]?.disposition == .detach, !(error is RequestWorkerTeardownError), !(error is RequestWorkerOwnershipError), !(error is CancellationError) { continue }
                    let target = all.first { RequestPaths.canonical($0.2) == key }?.1 ?? retained[key]?.configuration
                        ?? (try? Self.savedConfiguration(in: folder))
                    throw ReconciliationError(journal: folder, configuration: target, underlying: error)
                }
            }
            for entry in retained.values where entry.cleanupAfterRevocation == true && entry.disposition == .cleanup {
                try Self.validateRevokedCleanup(entry, known: known)
            }
            var result = ReconciliationResult(owner: nil, acknowledgements: [])
            // Migration is retryable and never marks completion after an unreadable proof.
            for (id, configuration, job, _) in legacyRecords {
                do {
                    if let owner = try Self.ownerMarker(configuration), owner.id == id, owner.directory == RequestPaths.canonical(job) {
                        result.acknowledgements.append(Self.acknowledgement(id: id, job: job, configuration: configuration))
                    }
                } catch { throw ReconciliationError(journal: job, configuration: configuration, underlying: error) }
            }
            var inspected: Set<String> = []
            let paths = Self.canonicalRepositories(known.map { $0.1.repository })
            for (_, configuration, job, _) in known {
                let key = RequestPaths.canonical(URL(fileURLWithPath: configuration.repository)) + "\0" + configuration.git
                guard inspected.insert(key).inserted, let gitdir = try? Self.gitDirectory(configuration) else { continue }
                let owner: OwnerMarker?
                do { owner = try Self.readOwner(in: gitdir) }
                catch { throw ReconciliationError(journal: job, configuration: configuration, underlying: error) }
                guard let owner else { continue }
                if let match = known.first(where: {
                    $0.0 == owner.id && owner.directory == RequestPaths.canonical($0.2) &&
                    Self.samePublicationCheckout($0.1, configuration, paths: paths)
                }) {
                    result.owner = result.owner ?? match.0
                }
                else if !result.acknowledgements.contains(where: { $0.requestID == owner.id }) {
                    throw ReconciliationError(journal: job, configuration: configuration, underlying:
                        ShaderRequestError.unavailable("Checkout ownership does not match its original path. Restore the original checkout or detach it and select a fresh clean checkout."))
                }
            }
            return result
        }
        let result = try await observation.value
        try await waitForStorageChange(cancellable: false)
        guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
        for acknowledgement in result.acknowledgements {
            guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
            detachedOwners.removeAll { $0.requestID == acknowledgement.requestID }; detachedOwners.append(acknowledgement)
            if Self.matchesDetachedCheckout(configuration, acknowledgement: acknowledgement) {
                try await writeFile(to: directory.appendingPathComponent("preferences.json")) { service in
                    if Self.matchesDetachedCheckout(service.configuration, acknowledgement: acknowledgement) { service.configuration.enabled = false }
                    return try JSONEncoder().encode(service.configuration)
                }
            }
        }
        // Finalization is idempotent; entries remain durable until record/ack writes finish.
        guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
        var retainedPauses = policy.paused.filter { recovery.entries[$0]?.disposition == .resume }
        var unreadable = policy.journalFailures
        for entry in recovery.entries.values where entry.disposition == .resume
            && unreadable[entry.journal] == nil && !retainedPauses.contains(entry.journal) && !policy.resumedReplyPauses.contains(entry.journal) {
            let journal = URL(fileURLWithPath: entry.journal)
            do {
                if let operation = try RequestWorkerOperation.read(in: journal),
                   try operation.exhaustedReplyDiagnostic(in: journal) != nil {
                    retainedPauses.insert(entry.journal)
                }
            } catch {
                unreadable[entry.journal] = error.localizedDescription
            }
        }
        for (key, message) in unreadable {
            recovery.entries[key]?.appendDiagnostic(message)
        }
        let retainedJournals = retainedPauses.union(unreadable.keys)
        let finalized = recovery.entries.values.filter { !retainedJournals.contains($0.journal) }
        for entry in finalized where entry.disposition == .detach {
            guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
            try await finalizeDetachment(entry)
        }
        for entry in finalized {
            guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
            if let rollback = entry.preferencesRollback {
                var applied = false
                try await writeFile(to: directory.appendingPathComponent("preferences.json")) { service in
                    guard service.recovery.entries[entry.journal]?.preferencesRollback == rollback else { return try JSONEncoder().encode(service.configuration) }
                    applied = true
                    return try JSONEncoder().encode(rollback)
                }
                if applied { configuration = rollback; if detaching { configuration.enabled = false } }
            }
            guard let id = entry.requestID, records[id]?.detached != true else { continue }
            switch entry.disposition {
            case .resume:
                if records[id]?.cleanupPending != true, records[id]?.status.stage != .awaitingClarification,
                   records[id]?.status.stage != .awaitingActivation, records[id]?.status.stage.terminal == false {
                    recoveryID = id; try await update(id, stage: .repairing, message: "Resuming preserved work after process recovery")
                }
            case .cleanup: transitionRecord(id, .cleanupFailure(nil))
            case .retainResult, .detach: break
            }
        }
        guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
        if let owner = result.owner, !retainedJournals.contains(RequestPaths.canonical(folder(owner))) {
            _ = try await appliedRecord(owner, .ownedRecovery)
        }
        recovery.legacyMigrationComplete = true
        try await persist()
        guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
        try await persistRemovingRecoveryEntries(finalized)
        guard isCurrentReconciliation(id, epoch: epoch) else { return nil }
        return unreadable
    }

    nonisolated private static func hasProcessEvidence(_ journal: URL) -> Bool {
        ["process.json", "children.json", "supervision.json"].contains { RequestProcessIdentity.evidenceExists(journal.appendingPathComponent($0)) }
    }
    private func persistRecovery(retainingEvidence: Bool = false) async throws {
        try await commitFiles([.init(url: directory.appendingPathComponent("recovery.json"), recovery: recovery, generation: recoveryRevision)], retainingEvidence: retainingEvidence)
    }
    @discardableResult private func commitFiles(_ files: [RequestPersistence.File], retainingEvidence: Bool = false, transaction: UUID? = nil, operation: String = "request metadata", cancellable: Bool = true, recoveryToken: RequestPersistence.RecoveryToken? = nil, metadataPermit: RequestPersistence.MetadataAdmission.Permit? = nil) async throws -> RequestPersistence.CommitReceipt {
        let permit = try metadataPermit ?? admitMetadataMutation()
        persistenceRevision &+= 1
        let snapshot = RequestPersistence.Snapshot(revision: persistenceRevision, files: files, operation: operation, metadataPermit: permit)
        pendingCommits += 1
        defer {
            pendingCommits -= 1
            if pendingCommits == 0 {
                if schedulingDeferred { scheduleWakeup() }
                else if storageCommit == nil { resolveDetachedPublicationFailureIfUnblocked() }
            }
        }
        do {
            let submission = persistence.submit(snapshot, retainingEvidence: retainingEvidence, transaction: transaction, recovery: recoveryToken, cancellable: transaction != nil && cancellable)
            let receipt = try await submission.value(cancellable: transaction != nil && cancellable)
            applyPersistenceReceipt(receipt, accepted: transaction == nil)
            return receipt
        }
        catch {
            publishStorageFault(error)
            if transaction == nil { publishValidation(error) }
            throw error
        }
    }
    private struct AcceptedMetadata: Sendable {
        let records: [Record]
        let acknowledgements: [DetachedCheckoutAcknowledgement]
        let recovery: RequestRecoveryStore
        let configuration: ShaderRequestConfiguration?
        let active: UUID?
        let operations: [UUID: RequestWorkerOperation]
        let replyPauses: [UUID: String]
        let launchEvidence: Set<UUID>
        let validation: RequestPersistence.ValidationBlocker?
        let paths: [String: String]
    }
    private func reloadAcceptedMetadata() async throws {
        let root = directory
        let priorRecords = records, priorAcknowledgements = detachedOwners, priorConfiguration = configuration, priorRecoveryRevision = recoveryRevision
        acceptedMetadataLoadCount += 1; preferencesReadCount += 1
        let accepted = try await persistence.perform {
            let reader: BoundedCatalogReader
            do { reader = try BoundedCatalogReader(root: root) }
            catch { throw MetadataIssue(file: root.path, reason: error.localizedDescription) }
            func read<T: Decodable>(_ name: String, as: T.Type, limit: Int = CatalogLimits.manifestBytes) throws -> T? {
                guard RequestProcessIdentity.evidenceExists(root.appendingPathComponent(name)) else { return nil }
                do { return try JSONDecoder().decode(T.self, from: reader.read(name, limit: limit).bytes) }
                catch { throw MetadataIssue(file: root.appendingPathComponent(name).path, reason: RequestRecoveryStore.Entry.bounded(error.localizedDescription, bytes: 4096)) }
            }
            var store = try read("recovery.json", as: RequestRecoveryStore.self) ?? RequestRecoveryStore()
            guard store.formatVersion == 1, store.entries.allSatisfy({ $0.key == $0.value.journal && URL(fileURLWithPath: $0.key).deletingLastPathComponent().path == RequestPaths.canonical(root) }) else { throw MetadataIssue(file: root.appendingPathComponent("recovery.json").path, reason: "Expected recovery format 1 and journal paths belonging to this request directory.") }
            for key in store.entries.keys { store.entries[key]?.removeLegacySaveDiagnostics() }
            let rows = try read("journal.json", as: [Record].self, limit: 128 * 1024 * 1024) ?? []
            let acknowledgements = try read("detached-checkouts.json", as: [DetachedCheckoutAcknowledgement].self) ?? []
            let configuration = try Self.readPreferences(at: root.appendingPathComponent("preferences.json"))
            var operations: [UUID: RequestWorkerOperation] = [:]
            var replyPauses: [UUID: String] = [:]
            for row in rows where row.dispatch != nil {
                let journal = root.appendingPathComponent(row.status.id.uuidString)
                if let operation = try? RequestWorkerOperation.read(in: journal) {
                    operations[row.status.id] = operation
                    if operation.id == row.dispatch?.workerOperationID,
                       let message = try? operation.exhaustedReplyDiagnostic(in: journal) {
                        replyPauses[row.status.id] = message
                    }
                }
            }
            return AcceptedMetadata(records: rows, acknowledgements: acknowledgements,
                recovery: store, configuration: configuration,
                active: try read("active.json", as: UUID.self), operations: operations,
                replyPauses: replyPauses,
                launchEvidence: Set(rows.filter { row in
                    if replyPauses[row.status.id] != nil { return true }
                    if Self.hasProcessEvidence(root.appendingPathComponent(row.status.id.uuidString)) { return true }
                    guard let operationID = row.dispatch?.workerOperationID else { return false }
                    return operations[row.status.id]?.id == operationID && operations[row.status.id]?.phase == .complete
                }.map { $0.status.id }),
                validation: try read("metadata-validation.json", as: RequestPersistence.ValidationBlocker.self, limit: 65536),
                paths: Self.canonicalRepositories((configuration.map { [$0.repository] } ?? []) + acknowledgements.map(\.repository)))
        }
        guard Set(accepted.records.map { $0.status.id }).count == accepted.records.count else { throw MetadataIssue(file: root.appendingPathComponent("journal.json").path, reason: "Duplicate request identities.") }
        try await waitForStorageChange(cancellable: false)
        let changed = Set(Set(priorRecords.keys).union(records.keys).filter { priorRecords[$0] != records[$0] })
        var reconstructed = Dictionary(uniqueKeysWithValues: accepted.records.map { ($0.status.id, $0) })
        for id in changed { reconstructed[id] = records[id] }
        records = reconstructed
        if detachedOwners == priorAcknowledgements { detachedOwners = accepted.acknowledgements }
        if recoveryRevision == priorRecoveryRevision {
            recovery = accepted.recovery
            recoveryDiagnosticSaves = recoveryDiagnosticSaves.filter { recoveryEntry(matching: $0.key) != nil }
        }
        // Full reconstruction is reserved for startup and on-disk storage recovery.
        // Independently accepted facts arriving during inspection take precedence.
        if let id = recoveryID, records[id] == nil { recoveryID = nil }
        maintenanceProposals.removeAll()
        if var restored = accepted.configuration, configuration == priorConfiguration {
            // Initialization's trusted app relocation is launch context, not a
            // rejected preference edit. Captured request configurations stay exact.
            if let bundledShaderTool, configuration.shaderTool == bundledShaderTool || initializationInput?.shaderTool == bundledShaderTool { restored.shaderTool = bundledShaderTool }
            configuration = restored; configurationAccepted = true; requiresVerification = false
        } else if !configurationAccepted, var proposed = initializationInput {
            if startupWasBlocked { proposed.enabled = false; requiresVerification = true }
            configuration = proposed; configurationAccepted = true
        }
        if validationBlocker == nil { validationBlocker = accepted.validation }
        if let validationBlocker { persistenceRevision = max(persistenceRevision, validationBlocker.revision) }
        normalizeAcceptedMetadata(active: accepted.active, operations: accepted.operations, replyPauses: accepted.replyPauses,
                                  launchEvidence: accepted.launchEvidence, paths: accepted.paths, preserving: changed)
        reclassifyRevokedReplyPauses()
        if !loaded {
            for entry in recovery.entries.values where entry.cleanupAfterRevocation == true && entry.disposition == .cleanup {
                revokedCleanupAdmissions[entry.journal] = entry.id
            }
        }
        for (id, message) in accepted.replyPauses where !changed.contains(id) {
            guard let record = records[id], record.detached != true, !record.revoked, record.cleanupPending != true,
                  !record.status.stage.terminal, record.deletionPending != true else { continue }
            let journal = RequestPaths.canonical(folder(id))
            if recovery.entries[journal] == nil {
                recovery.entries[journal] = .init(journal: journal, requestID: id, configuration: record.configuration,
                                                  disposition: .resume, message: message)
            }
        }
        acceptedMetadataAvailable = true; metadataAdmission.establishBaseline(blocked: metadataIssue != nil)
        reconciled = false; refreshReconciliationFailure()
    }
    private func normalizeAcceptedMetadata(active: UUID?, operations: [UUID: RequestWorkerOperation], replyPauses: [UUID: String],
                                           launchEvidence: Set<UUID>, paths: [String: String], preserving changed: Set<UUID> = []) {
        if recoveryID.map({ !changed.contains($0) }) ?? true { recoveryID = nil }
        for id in records.keys where !changed.contains(id) {
            guard let original = records[id] else { continue }
            var record = original
            if let dispatch = record.dispatch {
                if !dispatch.launched && !launchEvidence.contains(id) {
                    if !record.status.stage.terminal && ![.awaitingActivation, .awaitingClarification].contains(record.status.stage) { record.status.stage = dispatch.priorStage }
                    pendingRetirements[id] = dispatch.executionID
                } else if dispatch.retirementPending || (operations[id]?.id == dispatch.workerOperationID && operations[id]?.phase == .complete) {
                    pendingRetirements[id] = dispatch.executionID
                    if !record.status.stage.terminal && ![.awaitingActivation, .awaitingClarification].contains(record.status.stage) {
                        if let pause = replyPauses[id] {
                            record.status.stage = .repairing; record.status.message = pause
                        } else {
                            record.status.stage = .failed; record.status.message = "Worker settled before metadata recovery; inspect its retained log."
                        }
                    }
                } else if active == id, ![.awaitingActivation, .awaitingClarification].contains(record.status.stage),
                          !record.status.stage.terminal || record.cleanupPending == true {
                    recoveryID = id
                    if !record.status.stage.terminal { record.status.stage = .repairing }
                }
            } else if active == id, (!record.status.stage.terminal || record.cleanupPending == true), ![.awaitingActivation, .awaitingClarification].contains(record.status.stage) {
                recoveryID = id
                if !record.status.stage.terminal { record.status.stage = .repairing; record.status.message = "Recovering interrupted request" }
            }
            if detachedOwners.contains(where: { $0.requestID == id }) {
                record.detached = true; record.cleanupPending = false
                if !record.status.stage.terminal { record.status.stage = .failed; record.status.message = "Checkout detached; unpublished files and evidence were retained" }
            }
            if record.revoked, !record.status.stage.terminal, record.detached != true {
                record.cleanupPending = true; record.cleanupMessage = "TV access was revoked; any pushed commit remains"
                record.status.stage = .failed; record.status.message = "TV access was revoked; checkout cleanup is pending"
            }
            if record.detached == true, recoveryID == id { recoveryID = nil }
            record.cleanupFailure = nil
            observeTimingTransition(id, from: original, to: record)
            records[id] = record
        }
        if detachedOwners.contains(where: { Self.matchesDetachedCheckout(configuration, acknowledgement: $0, paths: paths) }) { configuration.enabled = false }
    }
    private func resetPersistenceFailure() async throws {
        let attempt = UUID()
        metadataRecoveryAttempt = attempt; metadataRecoveryIssueID = metadataIssue?.id; metadataAdmission.beginRecovery(attempt)
        defer {
            if metadataRecoveryAttempt == attempt { metadataRecoveryAttempt = nil; metadataRecoveryIssueID = nil }
            metadataAdmission.endRecovery(attempt, accepted: metadataIssue == nil && acceptedMetadataAvailable && storageFaultInspected)
        }
        try await MetadataAuthority.$recovery.withValue(attempt) {
            var token: RequestPersistence.RecoveryToken?
            let issueID = metadataIssue?.id
            let retryPhotoCleanup = persistenceFailure != nil
            do {
                while let retirementTask { _ = try? await retirementTask.value }
                try await inspectStorage()
                token = try await persistence.restoreForRecovery()
                if !acceptedMetadataAvailable || token?.reloadAccepted == true {
                    try await reloadAcceptedMetadata()
                } else if metadataIssue?.preferencesOnly == true {
                    _ = try await readAcceptedPreferences(reason: "Repaired preferences must match the accepted setup.")
                }
                if configurationAccepted, metadataIssue?.preferencesOnly == true || requiresVerification {
                    let permit = try admitMetadataMutation(), bytes = try JSONEncoder().encode(configuration)
                    try await persistence.write(bytes, to: directory.appendingPathComponent("preferences.json"), recovery: token, metadataPermit: permit)
                }
                if startupFinalizationFailure != nil { try await beforeStartupFinalization() }
                let validationRevision = try await persist(recoveryToken: token)
                try await retirePendingWorkers(recoveryToken: token)
                try await persistence.clearValidation(through: validationRevision)
                let receipt = try await persistence.finishRecovery(token)
                resolvedPersistenceGeneration = max(resolvedPersistenceGeneration, receipt.clearedGeneration)
                if let fault = persistenceFault, fault.generation > receipt.clearedGeneration { throw fault }
                persistenceFault = nil
                if metadataIssue?.id == issueID { metadataIssue = nil }
                resolvedValidationRevision = max(resolvedValidationRevision, validationRevision)
                if (validationBlocker?.revision ?? 0) <= validationRevision { validationBlocker = nil }
                if let validationBlocker { throw RequestPersistence.ValidationError(message: validationBlocker.message) }
                startupFinalizationFailure = nil
                if retryPhotoCleanup, persistenceFailure == nil { removeOrphanedPhotos() }
                // Recovery can clear a different blocker after Detach already disabled requests.
                if setupMessage != Self.detachmentCompleteMessage || configuration.enabled || requiresVerification {
                    refreshSetupMessage()
                }
                emitUpdates(); if schedulingDeferred { scheduleWakeup() }
            } catch {
                await persistence.abortRecovery(token)
                if error is MetadataIssue { publishMetadataIssue(error, file: directory.path, preferencesOnly: metadataIssue?.preferencesOnly == true) }
                if !(error is ReportedRetirementFailure) { publishStorageFault(error) }
                throw error
            }
        }
    }
    func applyPersistenceReceipt(_ receipt: RequestPersistence.CommitReceipt, accepted: Bool = true) {
        if let value = receipt.recovery[directory.appendingPathComponent("recovery.json")], value.generation == recoveryRevision {
            recovery = value.store
        }
        if accepted { acknowledgeRecoveryDiagnosticSaves(receipt) }
    }
    func acknowledgeRecoveryDiagnosticSaves(_ receipt: RequestPersistence.CommitReceipt) {
        guard !recoveryDiagnosticSaves.isEmpty,
              receipt.includedFiles.contains(directory.appendingPathComponent("journal.json")),
              let saved = receipt.recovery[directory.appendingPathComponent("recovery.json")] else { return }
        var changed = false
        // A provisional removal can roll back even if another snapshot omitted the same entry.
        for (source, save) in recoveryDiagnosticSaves where !save.metadataAcknowledged &&
            saved.generation >= save.requiredReceiptGeneration && saved.store.entries[source.journal]?.id == source.id &&
            recoveryEntry(matching: source) != nil {
            if save.inFlight {
                // The receipt settles metadata. The log append still owns the in-flight marker.
                recoveryDiagnosticSaves[source]?.metadataAcknowledged = true
                recoveryDiagnosticSaves[source]?.failure = nil
            } else {
                recoveryDiagnosticSaves[source] = nil
            }
            changed = true
        }
        if changed {
            emitUpdates()
            if pendingPublication != nil || (!revokedCleanupAdmissions.isEmpty && scheduledReconciliationEntries != nil) { scheduleWakeup() }
        }
    }
    func progressPersistenceFailed(_ error: Error) {
        publishStorageFault(error)
        publishValidation(error)
    }
    @discardableResult private func holdForRecovery(journal: URL, configuration target: ShaderRequestConfiguration?, error: Error,
                                 preferencesRollback: ShaderRequestConfiguration? = nil) async -> RecoveryEntryIdentity {
        let key = RequestPaths.canonical(journal), id = records.keys.first { RequestPaths.canonical(folder($0)) == key }
        let disposition: ShaderRequestRecoveryDisposition
        if let id, records[id]?.cleanupPending == true || records[id]?.revoked == true { disposition = .cleanup }
        else if let id, records[id]?.status.stage == .awaitingActivation || records[id]?.status.stage == .completed { disposition = .retainResult }
        else { disposition = .resume }
        var entry = recovery.entries[key] ?? .init(journal: key, requestID: id, configuration: target, disposition: disposition, message: error.localizedDescription)
        entry.configuration = entry.configuration ?? target
        let detail = error.localizedDescription
        entry.appendDiagnostic(detail)
        if let preferencesRollback { entry.preferencesRollback = preferencesRollback }
        recovery.entries[key] = entry
        reconciliationDiagnostic = .init(entry); invalidateJournal(key)
        let source = RecoveryEntryIdentity(entry)
        await persistRecoveryDiagnostic(detail, source: source)
        return source
    }
    func appendRecoveryFailure(journal: URL, configuration: ShaderRequestConfiguration?, error: Error) async {
        let key = RequestPaths.canonical(journal)
        guard var entry = recovery.entries[key] else { await holdForRecovery(journal: journal, configuration: configuration, error: error); return }
        let detail = error.localizedDescription
        entry.appendDiagnostic(detail)
        recovery.entries[key] = entry; reconciliationDiagnostic = .init(entry); invalidateJournal(key)
        await persistRecoveryDiagnostic(detail, source: .init(entry))
    }

    private static func recoverySaveWarning(_ error: any Error, savingRequestMetadata: Bool) -> String {
        let prefix = savingRequestMetadata ? "Request metadata could not be saved: " : "Recovery state could not be saved: "
        return prefix + BoundedDiagnostics.bounded(error.localizedDescription, bytes: 2048)
    }

    private func persistRecoveryDiagnostic(_ detail: String, source: RecoveryEntryIdentity) async {
        let log = URL(fileURLWithPath: source.journal).appendingPathComponent("recovery-diagnostic.log")
        let generation = recoveryRevision
        let previousFailure = recoveryDiagnosticSaves[source]?.failure
        recoveryDiagnosticSaves[source] = .init(attemptGeneration: generation, requiredReceiptGeneration: generation, failure: previousFailure)
        var savingRequestMetadata = false
        var saveDetail: String?
        do {
            try await persistRecovery(retainingEvidence: true)
            savingRequestMetadata = true
            try await persist()
        }
        catch {
            let message = Self.recoverySaveWarning(error, savingRequestMetadata: savingRequestMetadata)
            saveDetail = message
            if let save = recoveryDiagnosticSaves[source], save.attemptGeneration == generation, !save.metadataAcknowledged {
                recoveryDiagnosticSaves[source]?.failure = message
            }
            if recoveryEntry(matching: source) == nil, reconciliationDiagnostic?.source == source {
                refreshReconciliationFailure()
                scheduleWakeup()
            }
            emitUpdates()
        }
        let diagnostic = [detail, saveDetail].compactMap { $0 }.joined(separator: "\n")
        await beforeRecoveryDiagnosticLog?(detail)
        _ = try? await persistence.perform { try RequestJournalWriter.appendDiagnostic(diagnostic, to: log) }
        if let save = recoveryDiagnosticSaves[source], save.attemptGeneration == generation {
            if save.metadataAcknowledged {
                recoveryDiagnosticSaves[source] = nil
            } else {
                recoveryDiagnosticSaves[source]?.inFlight = false
            }
            if pendingPublication != nil || (!revokedCleanupAdmissions.isEmpty && scheduledReconciliationEntries != nil) {
                scheduleWakeup()
            }
        }
        await afterRecoveryDiagnosticSave?()
    }
    private func finalizeDetachment(_ entry: RequestRecoveryStore.Entry) async throws {
        let permit = try admitMetadataMutation()
        guard let archiveID = entry.archiveID else {
            throw RequestWorkerEvidenceError(cause: "Detachment archive intent is missing; retry explicit Detach.")
        }
        try await persistence.mutate(metadataPermit: permit) { try RequestJournalWriter.archive(in: URL(fileURLWithPath: entry.journal), id: archiveID) }
        guard let id = entry.requestID, let target = entry.configuration else { return }
        let acknowledgement = Self.acknowledgement(id: id, job: URL(fileURLWithPath: entry.journal), configuration: target)
        try await waitForStorageChange(cancellable: false)
        detachedOwners.removeAll { $0.requestID == id }; detachedOwners.append(acknowledgement)
        _ = try await appliedRecord(id, .detached)
    }

    private func drainReconciliation(lease: UUID) async throws {
        // Invalidate its actor callback before awaiting the detached observer. The
        // maintenance lease prevents a replacement worker or observer from starting.
        let previous = retireReconciliation(restoreAdmissions: true)
        reconciliationKickID = nil; reconciled = false
        if let previous { _ = try? await previous.task.value }
        try checkMaintenance(lease)
    }

    public func retryReconciliation() async throws { try await retryReconciliation(replayTrusted: true) }
    func retryReconciliation(replayTrusted: Bool) async throws {
        try Task.checkCancellation()
        guard activeID == nil, localRecoveryAttempt == nil,
              localRecoveryPhase?.task.isCancelled != true,
              !maintenanceBusy || localRecoveryPhase != nil else { throw TrustedRecoveryAdmissionError() }
        // Reserve the explicit request while an automatic phase settles so
        // checkout scheduling cannot start work between the two phases.
        if localRecoveryPhase == nil, trustedRecoveryHolds.isEmpty { localRecoveryResult = nil }
        let attempt = UUID(); localRecoveryAttempt = attempt
        defer {
            if localRecoveryAttempt == attempt {
                localRecoveryAttempt = nil
                if trustedRecoveryHolds.isEmpty, departureRecoveryHolds.isEmpty { localRecoveryResult = nil }
                resolveDetachedPublicationFailureIfUnblocked()
                emitUpdates(); scheduleWakeup()
            }
        }
        var local = try await recoverExplicitLocalPhase(replayTrusted: replayTrusted)
        try Task.checkCancellation()
        let hasTrustedPhase = replayTrusted && revocationCoordinator != nil
        var failures: [String] = [], completed: Set<UUID> = !hasTrustedPhase && local.completed ? [runtimeID] : []
        var abortedPasses: [TrustedPartialRecovery.AbortedPass] = []
        let hasIndependentPhase = replayTrusted && (revocationCoordinator != nil || authorityRecoveryEndpoints.values.contains(where: \.isCurrent) || failedRegistrationRecoveries.values.contains(where: { $0.identity.isCurrent }))
        var attemptedDepartures: Set<TrustedDepartureRecoveryKey> = []
        var committedDepartures: Set<TrustedDepartureRecoveryKey> = []
        func collect(_ result: TrustedRecoveryCompletion) {
            completed.formUnion(result.completedServices)
            attemptedDepartures.formUnion(result.attemptedDepartures)
            committedDepartures.formUnion(result.committedDepartures)
        }
        func collect(_ partial: TrustedPartialRecovery) {
            completed.formUnion(partial.completedServices)
            attemptedDepartures.formUnion(partial.attemptedDepartures)
            committedDepartures.formUnion(partial.committedDepartures)
            failures += partial.otherFailures
            abortedPasses += partial.abortedPasses
        }
        let recoveredAuthority = replayTrusted ? ordinaryRecoveryAuthority : nil
        if replayTrusted, let coordinator = revocationCoordinator {
            do {
                collect(try await coordinator(local))
            } catch {
                try Task.checkCancellation()
                if let partial = error as? TrustedPartialRecovery {
                    collect(partial)
                    // Only the requester's own coordinator can leave this
                    // decision unmade. Later independent routes cannot reverse it.
                    if let abort = partial.abortedPasses.first, let original = local.receipt {
                        let exact = abort.replacements[original.attemptID] ?? local
                        if let receipt = exact.receipt, !abort.evaluatedAttempts.contains(receipt.attemptID),
                           validateTrustedRecovery(exact).completed {
                            local = exact
                            completed.insert(runtimeID)
                        }
                    }
                } else {
                    // This set records verified local phases, not whole-pass
                    // success. The trusted failure still makes the result partial.
                    if validateTrustedRecovery(local).completed { completed.insert(runtimeID) }
                    failures.append(error.localizedDescription)
                }
            }
        }
        if completed.contains(runtimeID), let refreshed = localRecoveryResult,
           refreshed.receipt?.attemptID != local.receipt?.attemptID, validateTrustedRecovery(refreshed).completed {
            local = refreshed
        }
        let independentRegistrations = failedRegistrationRecoveries.filter {
            $0.key != recoveredAuthority && $0.key != ordinaryRecoveryAuthority && $0.value.identity.isCurrent
        }.sorted { $0.key.uuidString < $1.key.uuidString }
        let registrationDependencies = Set(independentRegistrations.compactMap { $0.value.departure?.key })
        // These exact old-authority routes survive replacement of the ordinary
        // coordinator callback. Each owns only its retained departure evidence.
        if replayTrusted {
            for endpoint in authorityRecoveryEndpoints.values.filter(\.isCurrent).sorted(by: { $0.ticketID.uuidString < $1.ticketID.uuidString })
                where !registrationDependencies.contains(endpoint.key) && attemptedDepartures.insert(endpoint.key).inserted {
                try Task.checkCancellation()
                do { if try await endpoint.retry() { committedDepartures.insert(endpoint.key) } }
                catch { try Task.checkCancellation(); failures.append(error.localizedDescription) }
            }
        }
        if replayTrusted {
            for (authority, pending) in independentRegistrations where pending.identity.isCurrent {
                try Task.checkCancellation()
                guard authority != recoveredAuthority, authority != ordinaryRecoveryAuthority,
                      failedRegistrationRecoveries[authority]?.identity === pending.identity else { continue }
                if let departure = pending.departure, departure.isCurrent, attemptedDepartures.contains(departure.key) { continue }
                do {
                    collect(try await pending.recover(local))
                } catch {
                    try Task.checkCancellation()
                    if let partial = error as? TrustedPartialRecovery {
                        collect(partial)
                    } else { failures.append(error.localizedDescription) }
                }
            }
            // A registration pass can exit before attempting its dependency.
            // Give the issuing authority its own opportunity after those passes.
            for endpoint in authorityRecoveryEndpoints.values.sorted(by: { $0.ticketID.uuidString < $1.ticketID.uuidString })
                where endpoint.isCurrent && attemptedDepartures.insert(endpoint.key).inserted {
                try Task.checkCancellation()
                do { if try await endpoint.retry() { committedDepartures.insert(endpoint.key) } }
                catch { try Task.checkCancellation(); failures.append(error.localizedDescription) }
            }
        }
        if !abortedPasses.isEmpty || !failures.isEmpty {
            if let failure = local.failure { failures.insert(failure, at: 0) }
            throw TrustedPartialRecovery(completedServices: completed.sorted { $0.uuidString < $1.uuidString },
                otherFailures: failures, attemptedDepartures: attemptedDepartures,
                committedDepartures: committedDepartures, abortedPasses: abortedPasses)
        }
        if hasIndependentPhase, let failure = local.failure {
            throw TrustedPartialRecovery(completedServices: completed.sorted { $0.uuidString < $1.uuidString },
                otherFailures: [failure], attemptedDepartures: attemptedDepartures, committedDepartures: committedDepartures)
        }
        if let original = local.initiatingError { throw original }
        if let failure = local.failure { throw TrustedPartialRecovery(completedServices: [], otherFailures: [failure]) }
    }
    private func cachedRecoveryOutcome(pass: UUID? = nil) -> TrustedLocalRecovery? {
        guard localRecoveryPhase == nil, let result = localRecoveryResult,
              localRecoveryAttempt != nil || !trustedRecoveryHolds.isEmpty || !departureRecoveryHolds.isEmpty else { return nil }
        return validateTrustedRecovery(result, pass: pass)
    }
    private func recoverExplicitLocalPhase(replayTrusted: Bool) async throws -> TrustedLocalRecovery {
        while true {
            try Task.checkCancellation()
            if let phase = localRecoveryPhase {
                guard !phase.task.isCancelled else { throw TrustedRecoveryAdmissionError() }
                do { _ = try await phase.task.subscribe().value() }
                catch { try Task.checkCancellation() }
                continue
            }
            guard activeID == nil, !maintenanceBusy else { throw TrustedRecoveryAdmissionError() }
            if trustedRecoveryHolds.isEmpty, departureRecoveryHolds.isEmpty {
                return try await recoverLocalPhase(consumingAuthority: replayTrusted ? revocationCoordinatorID : nil, explicit: true)
            }
            if recovery.entries.isEmpty, persistenceFailure == nil, let cached = cachedRecoveryOutcome(), cached.completed {
                return cached
            }
            let release = RequestPersistence.CommitTicket<Void>()
            recoveryHoldRelease = release
            defer { recoveryHoldRelease = nil }
            try await release.value()
        }
    }

    func holdDepartureRecovery() -> UUID {
        let id = UUID()
        departureRecoveryHolds.insert(id)
        return id
    }
    func releaseDepartureRecovery(_ id: UUID) {
        departureRecoveryHolds.remove(id)
        resumeAfterRecoveryHolds()
        if departureRecoveryHolds.isEmpty, trustedRecoveryHolds.isEmpty, localRecoveryAttempt == nil {
            localRecoveryResult = nil
        }
        resolveDetachedPublicationFailureIfUnblocked()
    }
    private func resumeAfterRecoveryHolds() {
        if trustedRecoveryHolds.isEmpty, departureRecoveryHolds.isEmpty {
            recoveryHoldRelease?.complete(.success(()))
        }
    }

    private func recoverLocalPhase(pass: UUID? = nil, consumingAuthority: UUID? = nil, explicit: Bool = false) async throws -> TrustedLocalRecovery {
        if let phase = localRecoveryPhase {
            if let pass { trustedRecoveryHolds.insert(pass) }
            return try await phase.task.subscribe().value()
        }
        if !explicit, let cached = cachedRecoveryOutcome(pass: pass) { return cached }
        if let pass { trustedRecoveryHolds.insert(pass) }
        invalidateDepartureRetirement()
        let attempt = UUID(); localRecoveryGeneration &+= 1
        let generation = localRecoveryGeneration
        let task = TrustedRecoveryTask {
            try await self.performLocalRecovery(attempt: attempt, generation: generation, consumerAuthority: consumingAuthority, explicit: explicit)
        }
        localRecoveryPhase = (attempt, task)
        return try await task.subscribe().value()
    }
    private func performLocalRecovery(attempt: UUID, generation: UInt64, consumerAuthority: UUID?, explicit: Bool) async throws -> TrustedLocalRecovery {
        let authority = trustedAuthority
        let preparation = TrustedLocalPreparation(serviceID: runtimeID, authority: revocationCoordinatorID,
            registration: revocationRegistration, attempt: attempt, generation: generation, consumerAuthority: consumerAuthority)
        localPreparation = preparation
        defer {
            if localPreparation === preparation { localPreparation = nil }
            if localRecoveryPhase?.id == attempt { localRecoveryPhase = nil }
            preparation.finish()
            resolveDetachedPublicationFailureIfUnblocked()
        }
        let registration = preparation.registration
        var fenced = false
        let phase: TrustedRecoveryPhase
        var initiatingError: (any Error)?
        do {
            // Internal progress fences this target before metadata changes. Only
            // an already admitted trusted write may delay the notification.
            if let authority {
                guard authority.id == preparation.authority else { throw TrustedRecoveryInterrupted() }
                fenced = try await authority.beginTargetRecovery(self, preparation: preparation)
                guard fenced else { throw TrustedRecoveryInterrupted() }
            }
            try Task.checkCancellation()
            guard preparation.authority == revocationCoordinatorID, registration == revocationRegistration else {
                throw TrustedRecoveryInterrupted()
            }
            try await recoverLocalMetadata(explicit: explicit); phase = .completed
        } catch {
            if Task.isCancelled {
                if fenced { await authority?.endTargetRecovery(serviceID: runtimeID, registration: registration, attempt: attempt, outcome: nil) }
                throw CancellationError()
            }
            initiatingError = error
            let detail = BoundedDiagnostics.bounded(error.localizedDescription, bytes: 8192)
            if error is TrustedRecoveryAdmissionError { phase = .refused(detail) }
            else if error is TrustedRecoveryInterrupted || error is CancellationError {
                let interruption = TrustedRecoveryInterrupted()
                initiatingError = interruption; phase = .interrupted(interruption.localizedDescription)
            } else { phase = .failed(detail) }
        }
        let outcome = TrustedLocalRecovery(phase: phase, receipt: .init(serviceID: runtimeID,
            registrationID: preparation.registration, authority: preparation.authority, attemptID: attempt,
            generation: preparation.generation, metadataRevision: persistenceRevision, ownershipGeneration: reconciliationEpoch), initiatingError: initiatingError)
        localRecoveryResult = outcome
        if fenced { await authority?.endTargetRecovery(serviceID: runtimeID, registration: registration, attempt: attempt, outcome: outcome, requiresTrustedPass: preparation.requiresTrustedPass) }
        return outcome
    }
    /// Exact departure endpoints may repair this target without entering either
    /// its current trusted pass or its own endpoint callbacks.
    func recoverDepartureLocal() async throws -> TrustedLocalRecovery {
        guard localRecoveryPhase != nil || (activeID == nil && !maintenanceBusy) else {
            return .init(phase: .refused(TrustedRecoveryAdmissionError().localizedDescription))
        }
        do { return validateTrustedRecovery(try await recoverLocalPhase()) }
        catch {
            try Task.checkCancellation()
            return .init(phase: .interrupted(error.localizedDescription), initiatingError: error)
        }
    }
    func validateTrustedRecovery(_ outcome: TrustedLocalRecovery, pass: UUID? = nil) -> TrustedLocalRecovery {
        // Receipt-less failures carry no authority and need no second wrapper.
        if outcome.receipt == nil, !outcome.completed { return outcome }
        guard let receipt = outcome.receipt, receipt.serviceID == runtimeID,
              receipt.registrationID == revocationRegistration, receipt.authority == revocationCoordinatorID,
              receipt.generation == localRecoveryGeneration, receipt.metadataRevision == persistenceRevision,
              receipt.ownershipGeneration == reconciliationEpoch else {
            let original = outcome.failure.map { " Original local recovery error: " + $0 } ?? ""
            return .init(phase: .interrupted(BoundedDiagnostics.bounded("Local recovery evidence changed before trusted cancellation; retry recovery." + original, bytes: 8192)), initiatingError: outcome.initiatingError)
        }
        if let pass { trustedRecoveryHolds.insert(pass) }
        return outcome
    }
    func recoverAfterTrustedBinding(pass: UUID, installation: TrustedTargetInstallation) async throws -> TrustedLocalRecovery {
        guard installation.isPublished, installation.serviceID == runtimeID,
              revocationCoordinatorID == installation.authority, revocationRegistration == installation.registration,
              localRecoveryPhase == nil else { throw TrustedRecoveryInterrupted() }
        if localRecoveryResult?.receipt?.registrationID != revocationRegistration { localRecoveryResult = nil }
        return try await trustedRecoveryOutcome(pass: pass, authority: installation.authority)
    }
    /// Join only the local phase, never the authority pass which is asking us.
    func trustedRecoveryOutcome(pass: UUID? = nil, authority: UUID? = nil) async throws -> TrustedLocalRecovery {
        if localRecoveryPhase?.task.isCancelled == true {
            return .init(phase: .interrupted("A previous local recovery was cancelled and is still settling. Retry when it finishes."))
        }
        if let cached = cachedRecoveryOutcome(pass: pass) { return cached }
        guard localRecoveryPhase != nil || (activeID == nil && !maintenanceBusy) else {
            return .init(phase: .refused(TrustedRecoveryAdmissionError().localizedDescription))
        }
        do { return try await recoverLocalPhase(pass: pass, consumingAuthority: authority ?? (pass == nil ? nil : revocationCoordinatorID)) }
        catch {
            try Task.checkCancellation()
            let detail = error is CancellationError ? "The joined local recovery was cancelled before completion. Retry after it settles." : error.localizedDescription
            return .init(phase: .interrupted(BoundedDiagnostics.bounded(detail, bytes: 8192)), initiatingError: error)
        }
    }
    func hasTrustedRecoveryConsumer(attempt: UUID) -> Bool {
        (localRecoveryPhase?.id == attempt) ||
        (localRecoveryResult?.receipt?.attemptID == attempt && (localRecoveryAttempt != nil || !trustedRecoveryHolds.isEmpty))
    }
    func finishTrustedRecovery(pass: UUID) async {
        if Task.isCancelled, trustedRecoveryHolds.contains(pass), let phase = localRecoveryPhase, phase.task.isCancelled {
            await phase.task.settle()
        }
        trustedRecoveryHolds.remove(pass)
        resumeAfterRecoveryHolds()
        if trustedRecoveryHolds.isEmpty, departureRecoveryHolds.isEmpty, localRecoveryAttempt == nil { localRecoveryResult = nil }
        resolveDetachedPublicationFailureIfUnblocked()
        emitUpdates(); scheduleWakeup()
    }
    private func recoverLocalMetadata(explicit: Bool) async throws {
        guard activeID == nil, !maintenanceBusy else { throw TrustedRecoveryAdmissionError() }
        let lease = try beginMaintenance()
        defer { endMaintenance(lease) }
        // Invalidate the previous observer before storage recovery's first await;
        // its late result must not publish a new failure into the restored state.
        try await drainReconciliation(lease: lease); try await resetPersistenceFailure()
        reclassifyRevokedReplyPauses()
        for id in records.keys.sorted(by: { $0.uuidString < $1.uuidString }) where records[id]?.deletionPending == true { await finishDeletion(id) }
        var failures: [String] = [], paused: Set<String> = [], resumed: Set<String> = []
        var unreadable: [String: String] = [:]
        for key in recovery.entries.keys.sorted() {
            guard let entry = recovery.entries[key] else { continue }
            do {
                let journal = URL(fileURLWithPath: entry.journal)
                do { try await reconcileWorker(journal) }
                catch where entry.disposition == .detach && !(error is RequestWorkerTeardownError) && !(error is RequestWorkerOwnershipError) && !(error is CancellationError) {
                    // Exact-entry finalization archives unverifiable markers after settlement.
                }
                try checkMaintenance(lease)
                // Revocation may have committed while process settlement was suspended.
                guard let entry = recovery.entries[key] else { continue }
                if let repair = entry.maintenanceRepair {
                    try await completeMaintenanceRepair(key, repair: repair, lease: lease)
                } else if let repair = entry.configurationRepair {
                    guard let id = entry.requestID else { throw RequestWorkerOwnershipError() }
                    try await Task.detached { try Self.validateRecoveryCheckout(repair.corrected, id: id, job: journal) }.value
                    try checkMaintenance(lease)
                    try await completeConfigurationRepair(key, lease: lease)
                } else if entry.disposition != .detach {
                    if entry.cleanupAfterRevocation == true && entry.disposition == .cleanup { continue }
                    let operation: RequestWorkerOperation
                    let replyLimit: String?
                    do {
                        guard let saved = try RequestWorkerOperation.read(in: journal) else { continue }
                        operation = saved
                        replyLimit = entry.disposition == .resume ? try saved.exhaustedReplyDiagnostic(in: journal) : nil
                    } catch {
                        try Task.checkCancellation()
                        unreadable[key] = error.localizedDescription
                        continue
                    }
                    if entry.disposition == .retainResult {
                        try await journalChange("retire worker operation", in: journal) { try RequestWorkerOperation.retire(in: journal) }
                        try await persist()
                        continue
                    }
                    if replyLimit != nil, !explicit {
                        paused.insert(key)
                        continue
                    }
                    guard let target = entry.configuration else { throw RequestWorkerOwnershipError() }
                    let saved = try Self.savedConfiguration(in: journal)
                    guard saved.map({ Self.samePublicationCheckout($0, target) }) == true else { throw RequestWorkerOwnershipError() }
                    if let id = entry.requestID {
                        try await Task.detached { try Self.validateRecoveryCheckout(target, id: id, job: journal) }.value
                    } else {
                        try await Task.detached { try Self.validateMaintenanceRecoveryCheckout(target) }.value
                    }
                    try checkMaintenance(lease)
                    let exhaustedOperationID = replyLimit == nil ? nil : operation.id
                    try await journalChange("restart recovered operation", in: journal) {
                        try RequestWorkerOperation.restartPaused(in: journal, configuration: target,
                            repairLegacyMismatch: true, exhaustedReplyOperationID: exhaustedOperationID)
                    }
                    if exhaustedOperationID != nil { resumed.insert(key) }
                }
                try await persist()
            } catch is CancellationError {
                try Task.checkCancellation()
                throw TrustedRecoveryInterrupted()
            }
            catch {
                failures.append(entry.journal + ": " + error.localizedDescription)
                await appendRecoveryFailure(journal: URL(fileURLWithPath: entry.journal), configuration: entry.configuration, error: error)
            }
        }
        if !failures.isEmpty { throw ShaderRequestError.unavailable(failures.joined(separator: "\n")) }
        try await reconcileWorkers(retaining: paused, resumedReplyPauses: resumed, journalFailures: unreadable, lease: lease)
        try checkMaintenance(lease)
        try await persist()
    }

    private func completeConfigurationRepair(_ key: String, lease: UUID) async throws {
        guard let entry = recovery.entries[key], var repair = entry.configurationRepair else { return }
        guard repair.version == nil || repair.version == 1 || repair.version == 2 else { throw RequestWorkerEvidenceError(cause: "Unsupported cleanup repair intent version.") }
        if repair.participants == nil {
            var participants: [RequestRecoveryStore.ConfigurationRepair.Participant] = []
            for id in repair.requestIDs {
                guard let record = records[id] else {
                    let path = folder(id)
                    guard !RequestProcessIdentity.evidenceExists(path), try Self.ownerMarker(repair.corrected)?.id != id else { throw RequestWorkerOwnershipError() }
                    continue // Older versions permitted deleting a terminal participant and its entire folder.
                }
                guard record.detached != true, Self.samePublicationCheckout(record.configuration, repair.previous) || Self.samePublicationCheckout(record.configuration, repair.corrected) else { throw RequestWorkerOwnershipError() }
                let corrected = repair.applying(to: record.configuration, primary: id == entry.requestID)
                if corrected != record.configuration || id == entry.requestID {
                    participants.append(.init(requestID: id, change: .init(previous: record.configuration, corrected: corrected),
                        mode: record.cleanupPending == true ? "discard" : "run", oldID: try RequestWorkerOperation.read(in: folder(id))?.id))
                }
            }
            repair.version = 2; repair.participants = participants; repair.requestIDs = participants.map(\.requestID)
            if repair.updatePreferences {
                guard Self.samePublicationCheckout(configuration, repair.previous) || Self.samePublicationCheckout(configuration, repair.corrected) else { throw RequestWorkerOwnershipError() }
                repair.preferences = .init(previous: configuration, corrected: repair.applying(to: configuration))
            }
            recovery.entries[key]?.configurationRepair = repair; try await persistRecovery()
        }
        guard repair.version == 2, Set(repair.requestIDs).count == repair.requestIDs.count,
              Set(repair.participants?.map(\.requestID) ?? []) == Set(repair.requestIDs) else { throw RequestWorkerOwnershipError() }
        func validChange(_ change: RequestRecoveryStore.ConfigurationRepair.Change) -> Bool {
            var expected = change.previous
            expected.repository = change.corrected.repository; expected.python = change.corrected.python; expected.git = change.corrected.git
            return expected == change.corrected && Self.samePublicationCheckout(change.previous, change.corrected)
        }
        if let preferences = repair.preferences, !validChange(preferences) { throw RequestWorkerOwnershipError() }
        if var preferences = repair.preferences, configuration != preferences.previous, configuration != preferences.corrected,
           let bundledShaderTool, configuration.shaderTool == bundledShaderTool {
            preferences.previous.shaderTool = bundledShaderTool; preferences.corrected.shaderTool = bundledShaderTool
            guard configuration == preferences.previous || configuration == preferences.corrected else { throw RequestWorkerOwnershipError() }
            // Only the app's current bundled executable may relocate preference replay.
            // Captured request configurations keep their original tools.
            repair.preferences = preferences; recovery.entries[key]?.configurationRepair = repair
            try await persistRecovery()
        }
        for participant in repair.participants ?? [] {
            guard validChange(participant.change), ["run", "discard"].contains(participant.mode) else { throw RequestWorkerOwnershipError() }
            try await reconcileWorker(folder(participant.requestID))
            try checkMaintenance(lease)
            guard let record = records[participant.requestID], record.detached != true,
                  record.configuration == participant.change.previous || record.configuration == participant.change.corrected else { throw RequestWorkerOwnershipError() }
        }
        for participant in repair.participants ?? [] {
            let journal = folder(participant.requestID)
            try await journalChange("repair operation binding", in: journal) { try RequestWorkerOperation.repair(in: journal, mode: participant.mode,
                previous: participant.change.previous, corrected: participant.change.corrected, oldID: participant.oldID, newID: participant.newID, repairLegacyMismatch: true) }
            try checkMaintenance(lease)
        }
        for participant in repair.participants ?? [] {
            guard try await appliedRecord(participant.requestID, .configuration(participant.change.previous, participant.change.corrected)) != nil else { throw RequestWorkerOwnershipError() }
        }
        try await persist() // Retain the intent until bindings, records and preferences converge.
        try checkMaintenance(lease)
        if let preferences = repair.preferences {
            guard configuration == preferences.previous || configuration == preferences.corrected else { throw RequestWorkerOwnershipError() }
            try await writeFile(to: directory.appendingPathComponent("preferences.json")) { service in
                try service.checkMaintenance(lease)
                guard service.configuration == preferences.previous || service.configuration == preferences.corrected else { throw RequestWorkerOwnershipError() }
                return try JSONEncoder().encode(preferences.corrected)
            }
            configuration = preferences.corrected
        }
        recovery.entries[key]?.configuration = records[entry.requestID ?? UUID()]?.configuration ?? repair.corrected
        recovery.entries[key]?.configurationRepair = nil
        if let id = entry.requestID { transitionRecord(id, .cleanupFailure(nil)); recoveryID = id }
        try await persist()
    }

    private func proposalInput(_ entry: RequestRecoveryStore.Entry) -> ProposalInput? {
        guard entry.requestID == nil, entry.disposition != .detach, entry.maintenanceRepair == nil,
              entry.configurationRepair == nil, ["setup", "publication"].contains(URL(fileURLWithPath: entry.journal).lastPathComponent) else { return nil }
        return ProposalInput(id: entry.id, journal: entry.journal, generation: proposalGenerations[entry.journal, default: 0], configuration: configuration)
    }
    private func proposedMaintenanceConfiguration(_ entry: RequestRecoveryStore.Entry) -> ShaderRequestConfiguration? {
        guard let input = proposalInput(entry), maintenanceProposals[entry.id]?.input == input else { return nil }
        return maintenanceProposals[entry.id]?.configuration
    }
    private func invalidateMaintenanceProposal(_ journal: String) {
        proposalGenerations[journal, default: 0] &+= 1
        scheduleMaintenanceProposals()
    }
    private func scheduleMaintenanceProposals() {
        guard initialized, proposalTask == nil,
              recovery.entries.values.compactMap(proposalInput).contains(where: { maintenanceProposals[$0.id]?.input != $0 }) else { return }
        proposalTask = Task { [weak self] in await self?.prepareMaintenanceProposals() }
    }
    private func prepareMaintenanceProposals() async {
        defer { proposalTask = nil }
        while true {
            maintenanceProposals = maintenanceProposals.filter { cached in recovery.entries.values.contains { $0.id == cached.key } }
            let inputs = recovery.entries.values.compactMap(proposalInput).filter { maintenanceProposals[$0.id]?.input != $0 }
            guard !inputs.isEmpty else { return }
            let read = readMaintenanceProposal
            maintenanceProposalReadCount += inputs.count
            let proposals = (try? await persistence.perform {
                inputs.map { input -> MaintenanceProposal in
                    var proposed: ShaderRequestConfiguration?
                    if let operation = try? read(URL(fileURLWithPath: input.journal)),
                       ["preflight", "publication"].contains(operation.mode), let target = operation.target {
                        var value = operation.binding.flatMap { try? JSONDecoder().decode(ShaderRequestConfiguration.self, from: $0.replacement) } ?? input.configuration
                        value.repository = target.repository; value.checkoutID = target.checkoutID
                        proposed = value
                    }
                    return MaintenanceProposal(input: input, configuration: proposed)
                }
            }) ?? []
            for proposal in proposals {
                guard let entry = recovery.entries[proposal.input.journal], proposalInput(entry) == proposal.input else { continue }
                maintenanceProposals[entry.id] = proposal
            }
            emitUpdates()
        }
    }
    public func repairMaintenanceRecovery(_ id: UUID, configuration candidate: ShaderRequestConfiguration) async throws {
        guard activeID == nil, !maintenanceBusy, let entry = recovery.entries.values.first(where: { $0.id == id }),
              entry.requestID == nil, entry.disposition != .detach, entry.configurationRepair == nil else { throw RequestWorkerOwnershipError() }
        let lease = try beginMaintenance(); defer { endMaintenance(lease) }
        try await drainReconciliation(lease: lease)
        let journal = URL(fileURLWithPath: entry.journal)
        let original: RequestWorkerOperation
        if let pending = entry.maintenanceRepair { original = pending.operation }
        else {
            original = try await persistence.perform { guard let operation = try RequestWorkerOperation.read(in: journal) else { throw RequestWorkerOwnershipError() }; return operation }
            invalidateMaintenanceProposal(entry.journal)
        }
        guard ["preflight", "publication"].contains(original.mode), let target = original.target else { throw RequestWorkerOwnershipError() }
        var candidate = candidate; candidate.repository = RequestPaths.canonical(URL(fileURLWithPath: candidate.repository)); candidate.checkoutID = target.checkoutID
        guard RequestWorkerOperation.Target(candidate) == target else { throw RequestWorkerOwnershipError() }
        if let pending = entry.maintenanceRepair, try !RequestWorkerOperation.matches(JSONEncoder().encode(pending.configuration), configuration: candidate, id: nil) { throw RequestWorkerEvidenceError(cause: "A different maintenance repair is already pending. Retry its saved configuration before proposing another repair.") }
        try await Task.detached { [candidate] in try Self.validateMaintenanceRecoveryCheckout(candidate) }.value
        try checkMaintenance(lease); try await reconcileWorker(journal); try checkMaintenance(lease)
        try await resetPersistenceFailure()
        guard recovery.entries[entry.journal]?.id == id, recovery.entries[entry.journal]?.disposition != .detach else { throw RequestWorkerOwnershipError() }
        let repair: RequestRecoveryStore.MaintenanceRepair
        if let pending = entry.maintenanceRepair { repair = pending }
        else {
            repair = RequestRecoveryStore.MaintenanceRepair(operation: original, configuration: candidate)
            let prior = recovery.entries[entry.journal]
            recovery.entries[entry.journal]?.maintenanceRepair = repair
            try await commitRepairIntent(key: entry.journal, previous: prior)
        }
        try checkMaintenance(lease)
        try await completeMaintenanceRepair(entry.journal, repair: repair, lease: lease)
        try await reconcileWorkers(lease: lease)
    }
    private func commitRepairIntent(key: String, previous: RequestRecoveryStore.Entry?) async throws {
        let root = directory
        let priorBytes = try? await persistence.perform { try BoundedCatalogReader(root: root).read("recovery.json", limit: CatalogLimits.manifestBytes).bytes }
        do { try await persistRecovery() }
        catch {
            // A writer can fail after atomic replacement. Only discard a proposal when
            // the last committed file is provably unchanged; otherwise keep it pending.
            let savedBytes = try? await persistence.perform { try BoundedCatalogReader(root: root).read("recovery.json", limit: CatalogLimits.manifestBytes).bytes }
            if let priorBytes, savedBytes == priorBytes {
                recovery.entries[key] = previous; refreshReconciliationFailure()
            }
            else {
                recovery.entries[key]?.appendDiagnostic("Configuration repair persistence is uncertain; Retry Recovery must finish it.")
                // An already-published repair is durable recovery intent, not a rejected
                // caller proposal. Confirm it independently of the ordinary storage gate.
                try? await persistRecovery(retainingEvidence: true)
            }
            throw error
        }
    }
    private func completeMaintenanceRepair(_ key: String, repair: RequestRecoveryStore.MaintenanceRepair, lease: UUID) async throws {
        let journal = URL(fileURLWithPath: key)
        guard repair.operation.target == RequestWorkerOperation.Target(repair.configuration),
              ["setup", "publication"].contains(journal.lastPathComponent), journal.deletingLastPathComponent().path == RequestPaths.canonical(directory) else { throw RequestWorkerOwnershipError() }
        try await Task.detached { try Self.validateMaintenanceRecoveryCheckout(repair.configuration) }.value
        try checkMaintenance(lease); try await reconcileWorker(journal); try checkMaintenance(lease)
        let archive = journal.appendingPathComponent("detached-" + repair.archiveID.uuidString)
        let current = try RequestWorkerOperation.read(in: journal)
        if current?.id != repair.replacementID {
            if let current { guard current.id == repair.operation.id, current.target == repair.operation.target else { throw RequestWorkerOwnershipError() } }
            else { guard try RequestWorkerOperation.read(in: archive)?.id == repair.operation.id else { throw RequestWorkerOwnershipError() } }
            let permit = try admitMetadataMutation()
            try await persistence.mutate(metadataPermit: permit) { try RequestJournalWriter.archive(in: journal, id: repair.archiveID) }
            try checkMaintenance(lease)
        }
        try await journalChange("create repaired operation", in: journal) { try RequestWorkerOperation.createRepaired(in: journal, mode: repair.operation.mode, configuration: repair.configuration, id: repair.replacementID) }
        recovery.entries[key]?.configuration = repair.configuration; recovery.entries[key]?.maintenanceRepair = nil
        try await persist()
    }

    public func retryCleanup(_ id: UUID, repository: String, python: String, git: String) async throws {
        guard activeID == nil, !maintenanceBusy, let record = records[id], record.cleanupPending == true else {
            throw ShaderRequestError.unavailable("Wait for active checkout work to finish before retrying cleanup.")
        }
        let lease = try beginMaintenance(); defer { endMaintenance(lease) }
        try await drainReconciliation(lease: lease)
        var corrected = record.configuration
        corrected.repository = RequestPaths.canonical(URL(fileURLWithPath: repository)); corrected.python = python; corrected.git = git
        guard corrected.repository == RequestPaths.canonical(URL(fileURLWithPath: record.configuration.repository)) else {
            throw ShaderRequestError.unavailable("Restore the owned checkout's original path, or detach it and select a fresh clean checkout.")
        }
        let job = folder(id)
        try await Task.detached { [corrected] in try Self.validateRecoveryCheckout(corrected, id: id, job: job) }.value
        try checkMaintenance(lease)
        guard records[id]?.detached != true else { throw CancellationError() }
        try await reconcileWorker(job); try checkMaintenance(lease)
        try await resetPersistenceFailure()
        let key = RequestPaths.canonical(job)
        var entry = recovery.entries[key] ?? .init(journal: key, requestID: id, configuration: record.configuration,
            disposition: .cleanup, message: record.cleanupFailure ?? "Completing saved cleanup configuration repair")
        entry.configurationRepair = .init(previous: record.configuration, corrected: corrected,
            requestIDs: records.values.filter { $0.detached != true && Self.samePublicationCheckout($0.configuration, record.configuration) }.map { $0.status.id },
            updatePreferences: Self.samePublicationCheckout(configuration, record.configuration))
        let previous = recovery.entries[key]
        recovery.entries[key] = entry
        try await commitRepairIntent(key: key, previous: previous)
        try checkMaintenance(lease)
        do { try await completeConfigurationRepair(key, lease: lease) }
        catch { await appendRecoveryFailure(journal: job, configuration: record.configuration, error: error); throw error }
        reconciled = false
        try await reconcileWorkers(lease: lease)
    }

    private typealias DetachmentTarget = (journal: URL, requestID: UUID?, checkout: ShaderRequestConfiguration)
    private func detachmentTargets(for selected: ShaderRequestConfiguration) -> [String: DetachmentTarget] {
        var targets: [String: DetachmentTarget] = [:]
        func add(_ journal: URL, _ id: UUID?, _ checkout: ShaderRequestConfiguration) {
            let key = RequestPaths.canonical(journal)
            targets[key] = (URL(fileURLWithPath: key), id, checkout)
        }
        let paths = Self.canonicalRepositories([selected.repository] + records.values.map { $0.configuration.repository })
        for (id, record) in records where Self.samePublicationCheckout(record.configuration, selected, paths: paths) {
            add(folder(id), id, record.configuration)
        }
        for entry in recovery.entries.values {
            if let checkout = entry.configuration, Self.samePublicationCheckout(checkout, selected) {
                add(URL(fileURLWithPath: entry.journal), entry.requestID, checkout)
            }
        }
        for name in ["setup", "publication"] {
            let journal = directory.appendingPathComponent(name)
            if let checkout = try? Self.savedConfiguration(in: journal), Self.samePublicationCheckout(checkout, selected) {
                let key = RequestPaths.canonical(journal)
                if targets[key] == nil { add(journal, nil, checkout) }
            }
        }
        if targets.isEmpty { add(directory.appendingPathComponent("detachment"), nil, selected) }
        return targets
    }
    private static let detachmentAwaitingWorkers = "Detachment is pending until worker processes are confirmed stopped."
    private static let detachmentAwaitingSave = "Detach is waiting for its final save."
    private static let detachmentCompleteMessage = "Requests disabled. Select a checkout and verify setup before enabling requests again."
    private static func setDetachmentStatus(_ status: String, on entry: inout RequestRecoveryStore.Entry) {
        let previous = entry.primaryDiagnostic ?? entry.message
        let statuses = [detachmentAwaitingWorkers, detachmentAwaitingSave]
        entry.secondaryDiagnostics?.removeAll { statuses.contains($0) }
        entry.primaryDiagnostic = status
        entry.appendDiagnostic(previous.isEmpty || statuses.contains(previous) ? status : previous)
    }
    private func markPendingDetachment(_ targets: [String: DetachmentTarget]) {
        for (key, target) in targets {
            var entry = recovery.entries[key] ?? .init(journal: key, requestID: target.requestID,
                configuration: target.checkout, disposition: .detach, message: "")
            entry.disposition = .detach
            entry.archiveID = entry.archiveID ?? UUID()
            Self.setDetachmentStatus(Self.detachmentAwaitingWorkers, on: &entry)
            recovery.entries[key] = entry
        }
    }

    public func detachCheckout(_ target: ShaderCheckoutDetachTarget) async throws {
        guard !selectingRepository || acceptingRepository else { throw ShaderRequestError.unavailable("Wait for the selected folder to finish loading before detaching.") }
        guard !detaching else { throw ShaderRequestError.unavailable("Checkout detachment is already in progress.") }
        let selected: ShaderRequestConfiguration
        switch target {
        case .request(let id):
            guard let record = records[id] else { throw ShaderRequestError.invalidRequest }
            selected = record.configuration
        case .recovery(let id):
            guard let entry = recovery.entries.values.first(where: { $0.id == id }), let checkout = entry.configuration else {
                throw ShaderRequestError.unavailable("This recovery journal has no verified checkout target. Repair its configuration; no selected checkout has been detached.")
            }
            selected = checkout
        case .selectedCheckout:
            guard recovery.entries.isEmpty, reconciliationFailure == nil else {
                throw ShaderRequestError.unavailable("Select an exact recovery entry; there is no verified checkout target for a global detachment.")
            }
            selected = configuration
        }
        let paths = Self.canonicalRepositories([selected.repository] + records.values.map { $0.configuration.repository })
        let ids = records.keys.filter { Self.samePublicationCheckout(records[$0]!.configuration, selected, paths: paths) }
        guard activeID == nil || ids.contains(activeID!) else { throw ShaderRequestError.unavailable("Wait for the other checkout’s active request before detaching this checkout.") }
        detaching = true
        defer { detaching = false; kick() }
        // Reserve detachment before yielding. Existing maintenance owns its lease until it retires.
        var targets = detachmentTargets(for: selected)
        markPendingDetachment(targets)
        configuration.enabled = false; refreshSetupMessage(); execution?.interrupted = true
        try await persistRecovery()
        cancelPublicationRequests(); activeProcess?.stop()
        try await persist()
        try await writeFile(to: directory.appendingPathComponent("preferences.json")) { service in try JSONEncoder().encode(service.configuration) }
        if let process = activeProcess {
            do { try await settleProcess(process) }
            catch is RequestWorkerEvidenceError {
                // Verified processes have retired. Drain the operation, then let the
                // exact-journal reconciliation below retain its unverifiable markers.
            }
        }
        if let task = workerTask { await task.value }
        await waitForMaintenance()
        let lease = try beginMaintenance(forDetachment: true)
        defer { endMaintenance(lease) }
        // Reconciliation may have been running before the reservation. It must finish before handoff.
        reconciliationKickID = nil
        if let attempt = retireReconciliation(restoreAdmissions: true) { _ = try? await attempt.task.value }
        // Work can discover an additional recovery journal while it is draining.
        targets.merge(detachmentTargets(for: selected)) { _, current in current }
        markPendingDetachment(targets)
        try await persistRecovery(); try await persist()
        for (_, target) in targets.sorted(by: { $0.key < $1.key }) {
            let (journal, _, checkout) = target
            do { try await reconcileWorker(journal) }
            catch {
                if error is CancellationError { throw error }
                if error is RequestWorkerTeardownError || error is RequestWorkerOwnershipError {
                    await holdForRecovery(journal: journal, configuration: checkout, error: error); throw error
                }
                // Finalization archives all markers and both binding files under the
                // already durable archive ID, including dangling symlinks.

            }
        }
        var finalized: [RequestRecoveryStore.Entry] = []
        for key in targets.keys.sorted() {
            if let entry = recovery.entries[key] {
                try await finalizeDetachment(entry)
                finalized.append(entry)
            }
        }
        try await persist()
        do { try await persistRemovingRecoveryEntries(finalized) }
        catch let failure as DetachRemovalFailure { throw failure.underlying }
        reconciled = false
        refreshReconciliationFailure()
    }

    /// Cache restoration and forced rebuilds share the checkout scheduler with recovery and jobs.
    public func ensurePublication(force: Bool = false) async throws {
        guard initialized else { throw ShaderRequestError.unavailable("Initialize shader requests before preparing the library.") }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                var request = pendingPublication ?? PublicationRequest(force: force, waiters: [])
                request.force = request.force || force
                request.waiters.append(PublicationWaiter(id: id, continuation: continuation))
                pendingPublication = request
                kick()
            }
        } onCancel: { Task { await self.cancelPublicationWaiter(id) } }
    }
    private func cancelPublicationWaiter(_ id: UUID) {
        if let index = pendingPublication?.waiters.firstIndex(where: { $0.id == id }) {
            pendingPublication?.waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            if pendingPublication?.waiters.isEmpty == true, pendingPublication?.ownsRetry != true { pendingPublication = nil }
        }
        if let index = activePublication?.waiters.firstIndex(where: { $0.id == id }) {
            activePublication?.waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            if activePublication?.waiters.isEmpty == true, activePublication?.ownsRetry != true {
                execution?.interrupted = true; activeProcess?.stop()
            }
        }
    }
    private func runPublication(operation: UUID) async {
        var publicationCheckout: ShaderRequestConfiguration?
        let journal = directory.appendingPathComponent("publication")
        do {
            if activePublication?.force != true {
                do {
                    if let cached = try await catalog.cached() {
                        try checkExecution(operation); finishPublication(revision: cached.publicationRevision); return
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { Diagnostics.catalog.error("Previous publication unavailable; rebuilding: \(error.localizedDescription, privacy: .public)") }
            }
            try checkExecution(operation)
            let checkout = configuration
            publicationCheckout = checkout
            let outcome = try await runWorker(mode: "publication", configuration: checkout, journal: journal, operation: operation) { event, process, attempt in
                try checkExecution(operation)
                switch event.event {
                case "preparePublication": try await preparePublication(event, process: process, operation: operation, attempt: attempt)
                default: break
                }
            }
            try checkExecution(operation)
            guard let preparedID, preparedAttemptID == outcome.attemptID else { throw ShaderRequestError.unavailable("Publication rebuild did not complete.") }
            let publication = try await catalog.install(preparedID)
            self.preparedID = nil; published(publication)
            try await persist()
            finishPublication(revision: publication.catalog.publicationRevision)
        } catch {
            if let preparedID { await catalog.discard(preparedID); self.preparedID = nil }
            if execution?.interrupted == true,
               activePublication?.waiters.isEmpty == false || activePublication?.ownsRetry == true {
                let request = activePublication!
                if pendingPublication == nil { pendingPublication = request }
                else {
                    var pending = pendingPublication!
                    pending.force = pending.force || request.force; pending.waiters += request.waiters
                    pending.ownsRetry = pending.ownsRetry || request.ownsRetry
                    pendingPublication = pending
                }
                activePublication = nil
                finishPublication()
            } else {
                let entry = recovery.entries[RequestPaths.canonical(journal)].flatMap { entry -> RequestRecoveryStore.Entry? in
                    guard let publicationCheckout, let target = entry.configuration,
                          Self.samePublicationCheckout(target, publicationCheckout) else { return nil }
                    let detail = error.localizedDescription
                    guard Self.requiresCheckoutRecovery(error) ||
                          entry.primaryDiagnostic == BoundedDiagnostics.bounded(detail, bytes: 8192) ||
                          entry.secondaryDiagnostics?.contains(BoundedDiagnostics.bounded(detail, bytes: 2048)) == true else { return nil }
                    return entry
                }
                finishPublication(error: execution?.interrupted == true ? CancellationError() : error, recoveryEntry: entry)
            }
        }
    }
    private func finishPublication(error: Error? = nil, revision: String? = nil, recoveryEntry: RequestRecoveryStore.Entry? = nil) {
        let waiters = activePublication?.waiters ?? []
        let lease = execution?.id
        activePublication = nil; activeProcess = nil; execution = nil; workerTask = nil
        if let lease { endMaintenance(lease, schedule: false) }
        let reported: Error?
        if let error, !(error is CancellationError) {
            reported = publicationState(.failed, message: error.localizedDescription, correlationID: lease,
                recoverySource: recoveryEntry.map(PublicationFailureSource.init))
        } else {
            _ = publicationState(.idle, revision: revision, correlationID: lease)
            reported = error
        }
        for waiter in waiters {
            if let reported { waiter.continuation.resume(throwing: reported) }
            else { waiter.continuation.resume() }
        }
        kick()
    }

    private func settleProcess(_ process: RequestWorkerProcess) async throws {
        let operation = execution?.id, processID = ObjectIdentifier(process)
        do {
            try await waitForWorker(process)
            if let operation, execution?.id == operation, execution?.processID == processID {
                let launched = execution?.checkoutLaunched == true || process.checkoutLaunched
                execution?.checkoutLaunched = launched
                if let id = activeID {
                    transitionRecord(id, .launch(operation, launched), execution: operation)
                    settledExecutions.insert(operation)
                }
            }
        }
        catch {
            if let operation, execution?.id == operation, execution?.processID == processID { settledExecutions.remove(operation) }
            await holdForRecovery(journal: process.recoveryTarget?.directory ?? activeID.map(folder) ?? directory.appendingPathComponent("publication"),
                configuration: process.recoveryTarget?.configuration ?? configurationForActiveWorker, error: error)
            throw error
        }
    }
    private func stopAndDrain(_ process: RequestWorkerProcess) async -> Error? {
        process.shutdown()
        do { try await settleProcess(process); return nil } catch { return error }
    }

    private func workerFailure(_ event: RequestWorkerEvent) async -> Error  {
        let failure = event.failureError ?? ShaderRequestError.unavailable("Shader worker failed")
        if event.recoveryRequired == true {
            await holdForRecovery(journal: activeProcess?.recoveryTarget?.directory ?? activeID.map(folder) ?? directory.appendingPathComponent("publication"),
                configuration: activeProcess?.recoveryTarget?.configuration ?? configurationForActiveWorker, error: failure)
        }
        return failure
    }

    private struct WorkerOutcome {
        let attemptID: UUID
        let completion: RequestWorkerEvent
    }
    private func finishWorkerOperation(_ attempt: RequestWorkerOperation, journal: URL) async throws {
        var finished = attempt; finished.phase = .complete; finished.replyLimitMessage = nil
        do { let snapshot = finished; try await journalChange("finish worker operation", in: journal) { try snapshot.save(in: journal) } }
        catch { await appendRecoveryFailure(journal: journal, configuration: activeProcess?.recoveryTarget?.configuration, error: error); throw error }
        let key = RequestPaths.canonical(journal), retained = recovery.entries[key], admission = revokedCleanupAdmissions[key]
        let mayRemoveEntry = retained?.disposition != .detach && retained?.configurationRepair == nil && retained?.maintenanceRepair == nil
        if mayRemoveEntry { recovery.entries[key] = nil }
        do { try await persist() }
        catch {
            if recovery.entries[key] == nil {
                recovery.entries[key] = retained
                if let admission { restoreRevokedCleanupAdmissions([key: admission]) }
            } else if let retained, recovery.entries[key]?.id != retained.id {
                recoveryDiagnosticSaves[.init(retained)] = nil
            }
            let failure = RequestWorkerEvidenceError(cause: "Cannot finalize worker recovery: " + error.localizedDescription)
            await appendRecoveryFailure(journal: journal, configuration: retained?.configuration, error: failure)
            throw failure
        }
        if mayRemoveEntry, let retained, recovery.entries[key]?.id != retained.id { recoveryDiagnosticSaves[.init(retained)] = nil }
        dirtyJournals.remove(key) // Process settlement and the exact-journal retry were verified under this execution lease.
        refreshReconciliationFailure()
    }
    private func saveOperation(_ operation: RequestWorkerOperation, in journal: URL) async throws {
        try await journalChange("save worker operation", in: journal) { try operation.save(in: journal) }
    }
    @discardableResult
    private func runWorker(mode: String, configuration: ShaderRequestConfiguration, journal: URL, operation: UUID,
                           receive: (RequestWorkerEvent, RequestWorkerProcess, UUID) async throws -> Void) async throws -> WorkerOutcome {
        let journalKey = RequestPaths.canonical(journal)
        defer { activeRetryJournals[journalKey] = nil; refreshReconciliationFailure() }
        var attempt: RequestWorkerOperation
        do {
            try checkExecution(operation)
            try await reconcileWorker(journal)
            try checkExecution(operation)
            attempt = try await journalChange("bind worker operation", in: journal) { try RequestWorkerOperation.begin(mode: mode, configuration: configuration, in: journal, replacingInitialMaintenance: true) }
            if attempt.phase == .retryPending { attempt.phase = .retryRunning; try await saveOperation(attempt, in: journal) }
        } catch {
            if !(error is CancellationError) && !Self.isMetadataBlocker(error) {
                let target = (try? Self.savedConfiguration(in: journal)) ?? (RequestProcessIdentity.evidenceExists(journal.appendingPathComponent("configuration.json")) ? nil : configuration)
                await holdForRecovery(journal: journal, configuration: target, error: error)
            }
            throw error
        }
        while true {
            do {
                try checkExecution(operation)
                if let id = activeID {
                    transitionRecord(id, .launchBinding(operation, attempt.id), execution: operation)
                    try await persist()
                }
                try checkExecution(operation)
            } catch {
                if attempt.phase == .initial, ["preflight", "publication"].contains(mode) { try await finishWorkerOperation(attempt, journal: journal) }
                throw error
            }
            let process = workerProcess()
            if let id = activeID { transitionRecord(id, .launch(operation, true), execution: operation) }
            activeProcess = process
            execution?.processID = ObjectIdentifier(process)
            settledExecutions.remove(operation)
            let attemptID = UUID()
            let timingRequest = mode == "run" ? activeID : nil
            let startup = RequestTimingStamp.now()
            let startupID = UUID()
            var observedWorker = false
            var startupFailureAt: RequestTimingStamp?
            defer {
                if let id = timingRequest {
                    if !observedWorker {
                        timings.record(.bind(run: attemptID, attempt: nil), for: id, at: startup)
                        timings.record(.stageBegan(id: startupID, run: attemptID, stage: .workerStartup, pass: nil), for: id, at: startup)
                        timings.record(.stageEnded(id: startupID, run: attemptID, seconds: nil,
                                                  outcome: execution?.interrupted == true ? .interrupted : .failed), for: id,
                                       at: process.earlyFailureAt ?? startupFailureAt ?? .now())
                    }
                    timings.record(.workerEnded(attemptID), for: id)
                }
            }
            var completion: RequestWorkerEvent?
            do {
                for try await event in process.run(mode: mode, configuration: configuration, directory: journal, operationID: attempt.id) {
                    try checkExecution(operation)
                    if let id = timingRequest, !observedWorker {
                        observedWorker = true
                        timings.record(.bind(run: attemptID, attempt: event.timing?.attemptID), for: id, at: startup)
                        timings.record(.stageBegan(id: startupID, run: attemptID, stage: .workerStartup, pass: nil), for: id, at: startup)
                        timings.record(.stageEnded(id: startupID, run: attemptID, seconds: nil,
                                                  outcome: event.event == "failure" ? .failed : .completed), for: id)
                    }
                    if let id = timingRequest, let timing = event.timing, let span = timing.id {
                        switch timing.kind {
                        case .begin:
                            if let stage = timing.stage {
                                timings.record(.stageBegan(id: span, run: attemptID, stage: stage, pass: timing.pass), for: id)
                            }
                        case .end:
                            if let seconds = timing.seconds, seconds.isFinite, seconds >= 0, let outcome = timing.outcome {
                                timings.record(.stageEnded(id: span, run: attemptID, seconds: seconds, outcome: outcome), for: id)
                            }
                        case .attempt: break
                        }
                    }
                    if event.event == "failure" { throw await workerFailure(event) }
                    try await receive(event, process, attemptID)
                    let terminal: Bool
                    switch mode {
                    case "preflight": terminal = event.event == "preflight"
                    case "publication": terminal = event.event == "publicationReady"
                    case "discard": terminal = event.event == "discarded"
                    default: terminal = event.event == "result" || event.event == "clarification"
                    }
                    if terminal { completion = event }
                }
                if !observedWorker { startupFailureAt = .now() }
                try await settleProcess(process)
                if completion != nil, let persistenceFailure {
                    var finished = attempt; finished.phase = .complete; finished.replyLimitMessage = nil
                    let snapshot = finished
                    try await journalChange("retain settled worker completion", in: journal) { try snapshot.save(in: journal) }
                    throw MetadataUnavailable(message: persistenceFailure)
                }
                try checkExecution(operation)
                guard let completion else { throw ShaderRequestError.unavailable("Worker ended without the required " + mode + " completion event for this attempt.") }
                try await finishWorkerOperation(attempt, journal: journal)
                return WorkerOutcome(attemptID: attemptID, completion: completion)
            } catch {
                if !observedWorker, startupFailureAt == nil { startupFailureAt = .now() }
                let recorded = process.recordedFailure
                let hostFault = recorded.map(Self.requiresCheckoutRecovery) ?? false
                var error = error is CancellationError || (error is ShaderRequestError && hostFault) ? (recorded ?? error) : error
                let settlementError = await stopAndDrain(process)
                if let fault = error as? RequestWorkerSupervisionError {
                    await appendRecoveryFailure(journal: journal, configuration: configuration, error: fault)
                }
                if let limit = error as? RequestWorkerReplyLimitError {
                    await holdForRecovery(journal: journal, configuration: configuration, error: limit)
                } else if let message = try? attempt.exhaustedReplyDiagnostic(in: journal) {
                    let limit = RequestWorkerReplyLimitError(message: message)
                    await holdForRecovery(journal: journal, configuration: configuration, error: limit)
                    if !Self.requiresCheckoutRecovery(error), !Self.isMetadataBlocker(error) { error = limit }
                }
                if let settlementError { throw settlementError }
                if error is CancellationError, attempt.phase == .initial,
                   mode == "preflight" || mode == "publication" {
                    // Settled maintenance cancellation must not bind the next attempt to this configuration.
                    try await finishWorkerOperation(attempt, journal: journal)
                }
                try checkExecution(operation)
                if let limit = error as? RequestWorkerReplyLimitError {
                    attempt.phase = .paused
                    attempt.replyLimitMessage = limit.message
                    try await saveOperation(attempt, in: journal)
                    throw error
                }
                if let terminal = error as? RequestWorkerRetainedFailure, mode == "run", let id = activeID {
                    try await update(id, stage: .failed, message: terminal.message)
                    try await finishWorkerOperation(attempt, journal: journal)
                    throw error
                }
                guard let fault = error as? RequestWorkerSupervisionError else {
                    if !Self.requiresCheckoutRecovery(error) && !(error is RequestPersistence.Fault) {
                        try await finishWorkerOperation(attempt, journal: journal)
                    }
                    throw error
                }
                do {
                    try await persistRecovery() // A failed recovery write must prevent automatic relaunch.
                    guard fault.retryable, attempt.phase == .initial else {
                        attempt.phase = .paused; try await saveOperation(attempt, in: journal); throw fault
                    }
                    attempt.phase = .retryPending; try await saveOperation(attempt, in: journal)
                    if let preparedID { await catalog.discard(preparedID); self.preparedID = nil }
                    try checkExecution(operation)
                    try await reconcileWorker(journal)
                    try checkExecution(operation)
                    attempt.phase = .retryRunning; try await saveOperation(attempt, in: journal)
                    activeRetryJournals[journalKey] = operation; refreshReconciliationFailure()
                    // Keep the original recovery diagnostic until this attempt completes.
                    try await persist()
                    if mode == "run", let id = activeID, records[id]?.status.stage.terminal == false,
                       records[id]?.status.stage != .awaitingActivation, records[id]?.status.stage != .awaitingClarification {
                        try await update(id, stage: .repairing, message: "Retrying preserved work after a supervision failure")
                    }
                } catch {
                    if !(error is CancellationError) { await appendRecoveryFailure(journal: journal, configuration: configuration, error: error) }
                    throw error
                }
            }
        }
    }

    private func checkExecution(_ id: UUID) throws {
        try Task.checkCancellation()
        if let persistenceFailure { throw MetadataUnavailable(message: persistenceFailure) }
        if let startupFinalizationFailure { throw ShaderRequestError.unavailable(startupFinalizationFailure) }
        // A reservation fences unlaunched work, not another TV's running command.
        // Trusted commit interrupts its matching execution explicitly.
        if let activeID, !(activeProcess?.checkoutLaunched ?? (records[activeID]?.dispatch?.launched == true)), let deviceID = records[activeID]?.status.deviceID,
           let blocker = revocationBlocker(for: deviceID) { throw MetadataUnavailable(message: blocker) }
        guard execution?.id == id, execution?.interrupted == false, !suspended else { throw CancellationError() }
    }

    private func preparePublication(_ event: RequestWorkerEvent, process: RequestWorkerProcess, operation: UUID, attempt: UUID,
                                    requestID: UUID? = nil) async throws {
        let span = UUID()
        var accepted = false
        if let requestID { timings.record(.stageBegan(id: span, run: attempt, stage: .catalogPreparation, pass: nil), for: requestID) }
        defer {
            if let requestID {
                let outcome: RequestTimingEntry.Outcome = accepted ? .completed : execution?.interrupted == true ? .interrupted : .failed
                timings.record(.stageEnded(id: span, run: attempt, seconds: nil, outcome: outcome), for: requestID)
            }
        }
        if let preparedID { await catalog.discard(preparedID); self.preparedID = nil }
        let prepared: PreparedCatalogPublication
        do {
            prepared = try await catalog.prepare(from: URL(fileURLWithPath: configurationForActiveWorker.repository))
        } catch {
            try checkExecution(operation)
            try process.reply(false, message: error.localizedDescription)
            return
        }
        do {
            try checkExecution(operation)
            if let required = event.requiredPreviewShaderIDs {
                guard required.count <= CatalogLimits.shaderCount, Set(required).count == required.count,
                      required.allSatisfy(ShaderRequest.validID) else { throw ShaderRequestError.invalidRequest }
            }
            let failures = prepared.previewWarnings.filter { event.requiredPreviewShaderIDs?.contains($0.shaderID) ?? true }
            if !failures.isEmpty {
                await catalog.discard(prepared.id)
                try process.reply(false, message: failures.map { "\($0.shaderID): \($0.message)" }.joined(separator: "\n"))
            } else {
                preparedID = prepared.id; preparedAttemptID = attempt
                try process.reply(true)
                accepted = true
            }
        } catch { await catalog.discard(prepared.id); throw error }
    }
    private var configurationForActiveWorker: ShaderRequestConfiguration { activeID.flatMap { records[$0]?.configuration } ?? configuration }

    public func allJobs() -> [ShaderRequestStatus] {
        records.values.filter { $0.deletionPending != true }.map(\.status).sorted { $0.createdAt > $1.createdAt }
    }
    public func requestTimings(for id: UUID) -> AsyncStream<ShaderRequestTiming> {
        timings.updates(for: id)
    }

    private func observeTimingTransition(_ id: UUID, from previous: Record?, to record: Record) {
        if record.revoked, previous?.revoked != true {
            timings.record(.revoked(workerActive: activeID == id), for: id)
        }
        guard record.status.stage != previous?.status.stage else { return }
        switch record.status.stage {
        case .awaitingClarification: timings.record(.clarification, for: id)
        case .queued where previous?.status.stage == .awaitingClarification ||
            (previous?.dispatch?.priorStage == .queued && previous?.dispatch?.launched == false):
            timings.record(.queued, for: id)
        case .failed: timings.record(.ended(record.revoked ? .endedEarly : .failed), for: id)
        case .cancelled: timings.record(.ended(.cancelled), for: id)
        default: break
        }
    }
    public func updates() -> AsyncStream<[ShaderRequestStatus]> {
        let id = UUID()
        return AsyncStream { continuation in
            observers[id] = continuation; continuation.yield(allJobs())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }
    private func removeObserver(_ id: UUID) { observers[id] = nil }
    private func metadataFiles(rows: [UUID: Record], acknowledgements: [DetachedCheckoutAcknowledgement], store: RequestRecoveryStore) -> [RequestPersistence.File] {
        let values = Array(rows.values)
        return [
            .init(url: directory.appendingPathComponent("recovery.json"), recovery: store, generation: recoveryRevision),
            .init(url: directory.appendingPathComponent("detached-checkouts.json"), value: acknowledgements),
            .init(url: directory.appendingPathComponent("journal.json"), encode: {
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                return try encoder.encode(values.sorted { $0.status.id.uuidString < $1.status.id.uuidString })
            })]
    }
    @discardableResult private func persist(progress: Bool = false, operation: String = "request metadata", recoveryToken: RequestPersistence.RecoveryToken? = nil) async throws -> UInt64 {
        try await waitForStorageChange(cancellable: false)
        let permit = try admitMetadataMutation()
        let files = metadataFiles(rows: records, acknowledgements: detachedOwners, store: recovery)
        let committedRevision: UInt64
        if progress {
            persistenceRevision &+= 1
            let revision = persistenceRevision; committedRevision = revision
            persistence.enqueueProgress(.init(revision: revision, files: files, operation: operation, metadataPermit: permit), completed: { [weak self] receipt in
                Task { await self?.applyPersistenceReceipt(receipt) }
            }, failed: { [weak self] error in
                Task { await self?.progressPersistenceFailed(error) }
            })
        } else { committedRevision = try await commitFiles(files, operation: operation, recoveryToken: recoveryToken, metadataPermit: permit).revision }
        emitUpdates()
        return committedRevision
    }
    public func localUpdates() -> AsyncStream<ShaderRequestLocalState> {
        let id = UUID()
        return AsyncStream { continuation in
            localObservers[id] = continuation; continuation.yield(localState())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeLocalObserver(id) } }
        }
    }
    private func removeLocalObserver(_ id: UUID) { localObservers[id] = nil }
    private func localState(jobs: [ShaderRequestStatus]? = nil) -> ShaderRequestLocalState {
        localSnapshots += 1
        return .init(jobs: jobs ?? allJobs(), recoveries: recoveryStatuses(), pendingCleanup: hasPendingCleanup(),
                     canDisableRequests: canDisableRequests(), setup: acceptedSetupSnapshot())
    }
    private func emitUpdates() {
        refreshDepartureRetirement()
        publishHostRecoveryRequirement()
        scheduleMaintenanceProposals()
        guard !observers.isEmpty || !localObservers.isEmpty else { return }
        let jobs = allJobs()
        for observer in observers.values { observer.yield(jobs) }
        if !localObservers.isEmpty {
            let state = localState(jobs: jobs)
            for observer in localObservers.values { observer.yield(state) }
        }
    }
    private func update(_ id: UUID, stage: ShaderRequestStatus.Stage, message: String, progress: Bool = false) async throws {
        _ = try await appliedRecord(id, .stage(stage, message), execution: activeID == id ? execution?.id : nil)
        let context = "request " + id.uuidString + " stage " + stage.rawValue + " operation " + (execution?.id.uuidString ?? "local")
        try await persist(progress: progress, operation: context)
    }
    public func verify(configuration candidate: ShaderRequestConfiguration) async throws {
        guard !maintenanceBusy else { throw ShaderRequestError.unavailable("Wait for active checkout maintenance to finish.") }
        try await load()
        guard activeID == nil, !maintenanceBusy, !records.values.contains(where: { !$0.status.stage.terminal || $0.cleanupPending == true }) else {
            throw ShaderRequestError.unavailable("Finish or cancel queued requests before changing setup.")
        }
        var candidate = candidate
        candidate.repository = RequestPaths.canonical(URL(fileURLWithPath: candidate.repository))
        let operation = Execution()
        let lease = try beginMaintenance(id: operation.id)
        execution = operation
        defer {
            if execution?.id == operation.id { activeProcess = nil; execution = nil }
            endMaintenance(lease)
        }
        try await reconcileWorkers(lease: lease)
        try checkExecution(operation.id)
        guard recovery.entries.isEmpty else { throw ShaderRequestError.unavailable("Retry checkout recovery before changing setup.") }
        let acknowledgements = detachedOwners
        let checkout = candidate
        candidate.detachedOwner = try await Task.detached { try Self.detachedOwner(for: checkout, acknowledgements: acknowledgements) }.value
        candidate.checkoutID = nil
        try checkExecution(operation.id)
        let outcome = try await runWorker(mode: "preflight", configuration: candidate, journal: directory.appendingPathComponent("setup"), operation: operation.id) { _, _, _ in
            try checkExecution(operation.id)
        }
        try checkExecution(operation.id)
        candidate.checkoutID = outcome.completion.checkoutID
        candidate.detachedOwner = nil
        try await retireMaintenanceOperations(replacing: candidate)
        candidate.enabled = true
        let verified = candidate
        try await commitProposal("verify setup") { service in
            try service.checkExecution(operation.id)
            let paths = Self.canonicalRepositories([verified.repository] + service.detachedOwners.map(\.repository))
            let acknowledgements = service.detachedOwners.filter { !Self.matchesDetachedCheckout(verified, acknowledgement: $0, paths: paths) }
            return StorageProposal(configuration: verified, acknowledgements: acknowledgements,
                files: [.init(url: service.directory.appendingPathComponent("preferences.json"), value: verified)])
        }
        if !initialized { initialized = true; schedulingActive = true }
        requiresVerification = false
        setupMessage = "Ready for shader requests"; resolvePublicationFailure(); kick()
    }
    public func canDisableRequests() -> Bool {
        initialized && pendingCommits == 0 && storageCommit == nil && activeID == nil && !maintenanceBusy && !records.values.contains(where: { !$0.status.stage.terminal || $0.cleanupPending == true })
    }
    public func disable() async throws {
        try await commitProposal("disable requests") { service in
            guard service.canDisableRequestsIgnoringCommit else { throw ShaderRequestError.unavailable("Requests are still in progress.") }
            var accepted = service.configuration; accepted.enabled = false
            return StorageProposal(configuration: accepted, files: [.init(url: service.directory.appendingPathComponent("preferences.json"), value: accepted)])
        }
        setupMessage = "Shader requests are disabled."; cancelPublicationRequests()
    }
    private var canDisableRequestsIgnoringCommit: Bool {
        initialized && pendingCommits == 0 && activeID == nil && !maintenanceBusy && !records.values.contains(where: { !$0.status.stage.terminal || $0.cleanupPending == true })
    }
    public func cancelQueued(_ id: UUID) async throws {
        try await commitProposal("cancel request") { service in
            guard var record = service.records[id], record.status.stage == .queued, service.activeID != id else {
                throw ShaderRequestError.unavailable("Only queued requests can be cancelled.")
            }
            Self.setStatus(&record, stage: .cancelled, message: "Cancelled on the Mac")
            return StorageProposal(records: [id: record])
        }
        kick()
    }
    public func cancelLocalClarification(id: UUID, sequence: UInt64) async throws {
        try await load()
        if activeID == id, records[id]?.status.stage == .awaitingClarification { await workerTask?.value }
        try await commitProposal("cancel Mac clarification") { service in
            guard var record = service.records[id], record.status.isLocal, record.deletionPending != true else {
                throw ShaderRequestError.notFound
            }
            guard record.status.stage == .awaitingClarification, record.status.sequence == sequence else {
                throw ShaderRequestError.unavailable("This request is no longer waiting for that answer.")
            }
            let journal = service.folder(id)
            guard service.activeID != id, record.cleanupPending != true, record.detached != true,
                  service.recovery.entries[RequestPaths.canonical(journal)] == nil, !Self.hasProcessEvidence(journal) else {
                throw ShaderRequestError.unavailable("Finish checkout recovery before cancelling this request.")
            }
            // The worker parks the draft and releases checkout ownership before asking.
            // Leave the checkpoint and logs in this request's evidence directory.
            record.status.clarification = nil
            Self.setStatus(&record, stage: .cancelled, message: "Cancelled on the Mac")
            return StorageProposal(records: [id: record])
        }
        kick()
    }

    public func deleteFinished(_ id: UUID) async throws {
        try await commitProposal("delete record") { service in
            guard !service.recovery.entries.values.contains(where: { $0.configurationRepair?.requestIDs.contains(id) == true }) else { throw ShaderRequestError.unavailable("Finish the pending configuration repair before deleting this record.") }
            guard !service.recovery.entries.values.contains(where: { $0.requestID == id }), !Self.hasProcessEvidence(service.folder(id)),
                  var record = service.records[id], record.status.stage.terminal, record.cleanupPending != true, service.activeID != id else { throw ShaderRequestError.invalidRequest }
            record.deletionPending = true
            return StorageProposal(records: [id: record])
        }
        await finishDeletion(id)
    }
    private func finishDeletion(_ id: UUID) async {
        guard let permit = try? admitMetadataMutation() else { return }
        guard records[id]?.deletionPending == true else { return }
        let tombstone = records[id]
        do {
            guard activeID != id, records[id]?.status.stage.terminal == true, !Self.hasProcessEvidence(folder(id)),
                  !recovery.entries.values.contains(where: { $0.requestID == id || $0.configurationRepair?.requestIDs.contains(id) == true }) else {
                throw RequestWorkerOwnershipError()
            }
            let job = folder(id), remove = removeRecordDirectory
            try await persistence.mutate(metadataPermit: permit) { if RequestProcessIdentity.evidenceExists(job) { try remove(job) } }
            try await waitForStorageChange(cancellable: false)
            records[id] = nil
            try await persist(operation: "finish accepted record deletion")
            timings.forget(id)
        } catch {
            try? await waitForStorageChange(cancellable: false)
            records[id] = tombstone; records[id]?.deletionFailure = error.localizedDescription
            if !(error is RequestPersistence.Fault) { _ = try? await persist() }
            emitUpdates()
        }
    }
    public func revoke(_ deviceID: String) async throws {
        guard deviceID != ShaderRequestStatus.localOwnerID else { throw ShaderRequestError.notFound }
        try await load()
        try admitMetadataMutation()
        if let activeID, records[activeID]?.status.deviceID == deviceID { execution?.interrupted = true; activeProcess?.stop() }
        // Revocation is an independently accepted trusted fact. Wait for prior
        // submissions, then keep its cancellation state even if the writer is faulted.
        try await waitForStorageChange(cancellable: false)
        let permit = try admitMetadataMutation()
        storageCommit = UUID(); defer { releaseStorageCommit() }
        var changed = false
        for (id, var record) in records where record.status.deviceID == deviceID && record.deletionPending != true {
            let previous = record
            Self.markRevoked(&record, active: activeID == id)
            if record != previous {
                observeTimingTransition(id, from: previous, to: record)
                records[id] = record; changed = true
            }
        }
        let recoveryChanged = reclassifyRevokedReplyPauses()
        if changed || recoveryChanged {
            let files = metadataFiles(rows: records, acknowledgements: detachedOwners, store: recovery)
            try await commitFiles(files, operation: "revoke requests from TV " + deviceID, metadataPermit: permit)
        } else if let persistenceFailure {
            // A no-op cannot acknowledge trusted replay while accepted metadata is
            // still waiting for explicit storage convergence.
            throw persistenceFault as Error? ?? MetadataUnavailable(message: persistenceFailure)
        }
        kick()
    }
    private static func markRevoked(_ record: inout Record, active: Bool) {
        guard !record.status.stage.terminal else { return }
        record.revoked = true
        if !active {
            if record.status.stage == .queued { Self.setStatus(&record, stage: .cancelled, message: "TV access was revoked") }
            else {
                record.cleanupPending = true; record.cleanupMessage = "TV access was revoked; any pushed commit remains"
                Self.setStatus(&record, stage: .failed, message: "TV access was revoked; checkout cleanup is pending")
            }
        }
    }

    private func acceptedPerformanceID(_ request: ShaderRequest, deviceID: String) -> UUID? {
        guard request.purpose == .performance else { return nil }
        return records.values.first {
            $0.status.deviceID == deviceID && !$0.status.stage.terminal && $0.status.request.purpose == .performance &&
            $0.status.request.context?.shaderID == request.context?.shaderID && $0.status.request.context?.sourceHash == request.context?.sourceHash
        }?.status.id
    }

    public func submitLocalCreation(id: UUID, prompt: String, reference: ShaderRequestContext?) async throws {
        let request = ShaderRequest(id: id, prompt: prompt, context: reference, intent: .createNew)
        _ = try await performControl(operation: "requestSubmit", payload: .init(request: request),
                                     deviceID: ShaderRequestStatus.localOwnerID, authorization: nil)
    }

    public func answerLocalClarification(id: UUID, sequence: UInt64, answer: String) async throws {
        _ = try await performControl(operation: "requestAnswer", payload: .init(requestID: id, answer: answer, clarificationSequence: sequence),
                                     deviceID: ShaderRequestStatus.localOwnerID, authorization: nil)
    }

    public func control(operation: String, payload: ShaderRequestControl, deviceID: String) async throws -> ShaderRequestControlReply {
        guard deviceID != ShaderRequestStatus.localOwnerID else { throw ShaderRequestError.notFound }
        return try await performControl(operation: operation, payload: payload, deviceID: deviceID, authorization: nil)
    }
    func control(operation: String, payload: ShaderRequestControl, deviceID: String, authorization: TrustedRequestAuthorization) async throws -> ShaderRequestControlReply {
        guard deviceID != ShaderRequestStatus.localOwnerID else { throw ShaderRequestError.notFound }
        return try await performControl(operation: operation, payload: payload, deviceID: deviceID, authorization: authorization)
    }
    private func checkControlAdmission(deviceID: String, scope: ControlScope, coordinator: UUID?, authorization: TrustedRequestAuthorization?) throws {
        if deviceID == ShaderRequestStatus.localOwnerID { return }
        guard controlScopes[deviceID]?.id == scope.id, coordinator == revocationCoordinatorID,
              authorization.map({ $0.coordinator == revocationCoordinatorID && $0.deviceID == deviceID && $0.isCurrent }) ?? true else {
            throw ShaderRequestError.unavailable("TV access changed before this request was accepted. Reconnect before submitting again.")
        }
    }
    private func performControl(operation: String, payload: ShaderRequestControl, deviceID: String, authorization: TrustedRequestAuthorization?) async throws -> ShaderRequestControlReply {
        if operation == "requestStatus" {
            try await load()
            return try await reply(deviceID: deviceID, requestID: payload.request?.id ?? payload.requestID)
        }
        var scope = controlScopes[deviceID] ?? ControlScope()
        let coordinator = revocationCoordinatorID
        scope.users += 1; controlScopes[deviceID] = scope
        defer {
            if controlScopes[deviceID]?.id == scope.id {
                controlScopes[deviceID]?.users -= 1
                if controlScopes[deviceID]?.users == 0 { controlScopes[deviceID] = nil }
            }
        }
        try await load()
        if ["requestSubmit", "requestAnswer", "requestActivated", "requestDelivery"].contains(operation) {
            // Only already accepted records can take this path. A duplicate of an
            // in-flight submission still waits for its original commit's outcome.
            try checkControlAdmission(deviceID: deviceID, scope: scope, coordinator: coordinator, authorization: authorization)
            let candidateID = payload.request?.id ?? payload.requestID
            let canInspect = candidateID.flatMap { records[$0] } != nil ||
                (operation == "requestSubmit" && payload.request.flatMap { acceptedPerformanceID($0, deviceID: deviceID) } != nil)
            let legacyClarificationSequence: UInt64?
            if operation == "requestAnswer" {
                if let blocker = revocationBlocker(for: deviceID) { throw ShaderRequestError.unavailable(blocker) }
                guard let id = payload.requestID, let record = records[id], record.deletionPending != true,
                      record.status.deviceID == deviceID, !record.revoked else { throw ShaderRequestError.notFound }
                _ = try Self.clarificationAnswer(payload, for: record)
                legacyClarificationSequence = payload.clarificationSequence == nil ? record.status.sequence : nil
            } else { legacyClarificationSequence = nil }
            let unchanged: Bool
            if operation != "requestAnswer", canInspect {
                let proposal = try controlProposal(operation: operation, payload: payload, deviceID: deviceID)
                unchanged = proposal.files.isEmpty && proposal.configuration == nil && proposal.acknowledgements == nil && proposal.records.allSatisfy { records[$0.key] == $0.value }
            } else { unchanged = false }
            if !unchanged {
                try await commitProposal(operation) { service in
                    try service.checkControlAdmission(deviceID: deviceID, scope: scope, coordinator: coordinator, authorization: authorization)
                    return try service.controlProposal(operation: operation, payload: payload, deviceID: deviceID,
                                                       legacyClarificationSequence: legacyClarificationSequence)
                }
            }
            kick()
            if operation == "requestAnswer", payload.clarificationSequence == nil {
                // The legacy client keeps polling this ID through its terminal status.
                throw ShaderRequestError.unavailable(Self.legacyClarificationMessage)
            }
        }
        var responseID = payload.request?.id ?? payload.requestID
        if operation == "requestSubmit", let request = payload.request, request.purpose == .performance, records[request.id] == nil {
            responseID = acceptedPerformanceID(request, deviceID: deviceID)
        }
        return try await reply(deviceID: deviceID, requestID: responseID)
    }
    private static func setStatus(_ record: inout Record, stage: ShaderRequestStatus.Stage, message: String) {
        record.status.stage = stage; record.status.message = message
        record.status.updatedAt = Date(); record.status.sequence &+= 1
    }
    private static let legacyClarificationMessage = "Update Holodeck on this TV to answer clarifications, then submit the request again."
    private static func clarificationAnswer(_ payload: ShaderRequestControl, for record: Record,
                                            legacySequence: UInt64? = nil) throws -> String? {
        guard let answer = payload.answer,
              !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ShaderRequestError.invalidRequest }
        guard answer.utf8.count <= ShaderClarification.answerByteLimit else {
            if record.status.isLocal { throw ShaderRequestError.unavailable(ShaderClarification.answerLengthMessage) }
            throw ShaderRequestError.invalidRequest
        }
        if payload.clarificationSequence == nil, record.status.stage == .failed, record.status.message == legacyClarificationMessage {
            throw ShaderRequestError.unavailable(legacyClarificationMessage)
        }
        guard record.status.stage == .awaitingClarification else { throw ShaderRequestError.invalidRequest }
        if let sequence = payload.clarificationSequence ?? legacySequence, sequence != record.status.sequence {
            let message = record.status.isLocal
                ? "This clarification has changed. Answer the latest question."
                : "This clarification has changed. Answer the latest question on this TV."
            throw ShaderRequestError.unavailable(message)
        }
        return payload.clarificationSequence == nil ? nil : answer
    }

    private func controlProposal(operation: String, payload: ShaderRequestControl, deviceID: String,
                                 legacyClarificationSequence: UInt64? = nil) throws -> StorageProposal {
        if let blocker = revocationBlocker(for: deviceID) { throw ShaderRequestError.unavailable(blocker) }
        if operation == "requestSubmit" {
            guard configuration.enabled else { throw ShaderRequestError.unavailable(setupMessage) }
            if let blocker = requestAcceptanceBlocker { throw ShaderRequestError.unavailable(blocker) }
            let isLocal = deviceID == ShaderRequestStatus.localOwnerID
            guard let request = payload.request, isLocal == (request.intent == .createNew) else { throw ShaderRequestError.invalidRequest }
            try request.validate()
            // The photo has its own file, so the saved request, journal and status replies never contain it.
            var stored = request; stored.photo = nil
            let photo = folder(request.id).appendingPathComponent(RequestPhoto.filename)
            if let existing = records[request.id] {
                guard existing.status.deviceID == deviceID else { throw ShaderRequestError.notFound }
                let original = try JSONDecoder().decode(ShaderRequest.self, from: Data(contentsOf: folder(request.id).appendingPathComponent("request.json")))
                guard original == stored else { throw ShaderRequestError.invalidRequest }
                if let identity = existing.photoIdentity {
                    guard identity == PhotoIdentity(request.photo) else { throw ShaderRequestError.invalidRequest }
                    if existing.status.stage.terminal { return StorageProposal() }
                }
                // Older journals can only verify a photo while its bytes still exist.
                if RequestProcessIdentity.evidenceExists(photo) {
                    guard let bytes = request.photo, try Data(contentsOf: photo) == bytes else { throw ShaderRequestError.invalidRequest }
                } else if request.photo != nil {
                    throw ShaderRequestError.invalidRequest
                }
                return StorageProposal()
            }
            if acceptedPerformanceID(request, deviceID: deviceID) != nil { return StorageProposal() }
            if request.purpose == .creative, records.values.contains(where: { $0.status.deviceID == deviceID && $0.status.blocksBrowsing }) {
                throw ShaderRequestError.unavailable(isLocal ? "This Mac already has a request in progress." : "This TV already has a manual request in progress.")
            }
            var lightweight = stored; lightweight.context?.source = ""; lightweight.context?.screenshot = Data()
            // Never let a new request inherit an uncommitted photo, even if startup cleanup failed.
            if RequestProcessIdentity.evidenceExists(photo) {
                try removeOrphanedPhoto(in: folder(request.id), id: request.id)
            }
            let record = Record(status: ShaderRequestStatus(request: lightweight, deviceID: deviceID), configuration: configuration,
                                photoIdentity: PhotoIdentity(request.photo))
            var files = [RequestPersistence.File(url: folder(request.id).appendingPathComponent("request.json"), value: stored)]
            if let bytes = request.photo { files.append(.init(url: photo, bytes: bytes)) }
            return StorageProposal(records: [request.id: record], files: files)
        }
        guard let id = payload.requestID, var record = records[id], record.deletionPending != true, record.status.deviceID == deviceID, !record.revoked else { throw ShaderRequestError.notFound }
        var files: [RequestPersistence.File] = []
        var timingRepairAttempt: String?
        if operation == "requestDelivery" {
            guard let nonce = payload.answer, UUID(uuidString: nonce) != nil else { throw ShaderRequestError.invalidRequest }
            if record.status.stage == .awaitingActivation, record.deliveryNonce != nonce {
                record.deliveryNonce = nonce
                Self.setStatus(&record, stage: .queued, message: "Refreshing latest committed result for this TV")
            }
        } else if operation == "requestAnswer" {
            guard let answer = try Self.clarificationAnswer(payload, for: record, legacySequence: legacyClarificationSequence) else {
                Self.setStatus(&record, stage: .failed, message: Self.legacyClarificationMessage)
                record.status.clarification = nil
                return StorageProposal(records: [id: record])
            }
            let url = folder(id).appendingPathComponent("answer.json")
            do {
                var history = try ClarificationHistory.read(at: url)
                try history.append(.init(answer: answer, clarification: record.status.clarification))
                files.append(.init(url: url, value: history))
                Self.setStatus(&record, stage: .queued, message: "Ready to continue after clarification")
            } catch let limit as RequestClarificationLimitError {
                // A request awaiting clarification already has a parked checkout.
                Self.setStatus(&record, stage: .failed, message: limit.message)
            }
            record.status.clarification = nil
        } else if record.status.stage == .awaitingActivation {
            if let diagnostic = payload.diagnostic {
                guard diagnostic.utf8.count <= RequestActivationRepair.diagnosticByteLimit else { throw ShaderRequestError.invalidRequest }
                let repair = RequestActivationRepair(shaderID: record.status.result?.shaderID ?? "", diagnostic: diagnostic)
                timingRepairAttempt = repair.attemptID.lowercased()
                files.append(.init(url: folder(id).appendingPathComponent(RequestActivationRepair.filename), encode: repair.encoded))
                Self.setStatus(&record, stage: .repairing, message: "Repairing the TV activation error")
            } else {
                guard (record.status.request.purpose == .performance && payload.sourceHash == nil) ||
                      (payload.sourceHash.map({ CatalogHash.isSHA($0) }) == true && payload.sourceHash == record.status.result?.deliveredSourceHash) else { throw ShaderRequestError.invalidRequest }
                record.status.result?.deliveredSourceHash = payload.sourceHash
                Self.setStatus(&record, stage: .completed, message: record.status.result?.summary ?? "Request completed")
            }
        }
        return StorageProposal(records: [id: record], files: files, timingRepairAttempt: timingRepairAttempt)
    }
    private func reply(deviceID: String, requestID: UUID?) async throws -> ShaderRequestControlReply {
        let owned = allJobs().filter { $0.deviceID == deviceID }
        let jobs = requestID.map { id in owned.filter { $0.id == id } } ?? owned.filter { !$0.stage.terminal }
        let blocker = requestAcceptanceBlocker ?? revocationBlocker(for: deviceID)
        return ShaderRequestControlReply(enabled: configurationValue().enabled && blocker == nil,
                                        message: blocker ?? (configuration.enabled ? "Ready for shader requests" : setupMessage), jobs: jobs,
                                        publicationRevision: await catalog.publicationRevisionValue())
    }
    // A crash can leave request files on disk before the journal replacement.
    private func removeOrphanedPhotos() {
        // A submission owns this gate from before writing the JPEG until its record is visible.
        guard storageCommit == nil else { return }
        guard let children = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for child in children {
            guard let id = UUID(uuidString: child.lastPathComponent), records[id] == nil,
                  RequestProcessIdentity.evidenceExists(child.appendingPathComponent(RequestPhoto.filename)) else { continue }
            try? removeOrphanedPhoto(in: child, id: id)
        }
    }

    private func removeOrphanedPhoto(in job: URL, id: UUID) throws {
        guard records[id] == nil, activeID != id, recoveryID != id,
              try job.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              !Self.hasProcessEvidence(job), recovery.entries[RequestPaths.canonical(job)] == nil,
              !recovery.entries.values.contains(where: { $0.requestID == id }),
              !detachedOwners.contains(where: { $0.requestID == id }) else { throw ShaderRequestError.invalidRequest }
        try RequestJournalWriter.remove(job.appendingPathComponent(RequestPhoto.filename))
    }

    /// A photo is needed only while its request runs. Every wakeup, including startup, retries an unfinished removal.
    private func removeFinishedPhotos() {
        let finished = records.filter { $0.value.status.stage.terminal && $0.key != activeID }.map(\.key)
        // A deleted request's ID can be submitted again with a photo.
        photolessRequests.formIntersection(finished)
        var photos: [URL] = []
        for id in finished where !photolessRequests.contains(id) {
            let photo = folder(id).appendingPathComponent(RequestPhoto.filename)
            if RequestProcessIdentity.evidenceExists(photo) { photos.append(photo) } else { photolessRequests.insert(id) }
        }
        guard !photos.isEmpty, let permit = try? admitMetadataMutation() else { return }
        let removing = photos
        Task {
            try? await persistence.mutate(metadataPermit: permit) {
                for photo in removing { try? RequestJournalWriter.remove(photo) }
            }
        }
    }
    private func kick() {
        removeFinishedPhotos()
        // Recheck after worker cleanup or revocation settles, outside provisional recovery mutations.
        resolveDetachedPublicationFailureIfUnblocked()
        // Host loss concerns new waiters, including ones queued behind an active
        // worker. It never cancels an already admitted publication or execution.
        if !hostOwners.mayDispatch {
            let idle = !maintenanceBusy && activeID == nil && workerTask == nil &&
                localRecoveryAttempt == nil && localRecoveryPhase == nil && trustedRecoveryHolds.isEmpty
            let failedCleanup = idle ? failedCleanupRequest : nil
            // Explicit metadata faults remain actionable immediately. Checkout
            // diagnostics owned by an active attempt are not settled failures.
            let independentFailure = persistenceFailure ?? (idle ? startupFinalizationFailure ?? authorityRecoveryFailure : nil)
            let earlierFailure = independentFailure ?? failedCleanup?.cleanupFailure
            let cleanupSource = independentFailure == nil ? failedCleanup.map { PublicationFailureSource.request($0.status.id) } : nil
            if let earlierFailure, failPendingPublicationForRecovery(earlierFailure, source: cleanupSource) { return }
            if earlierFailure == nil, idle, settleDeferredReconciliationFailure(waitForSave: false) { return }
            if earlierFailure == nil, idle, !hasInFlightRecoveryDiagnosticSave {
                let entry = reconciliationFailure == nil ? blockingRecoveryEntry : reconciliationRecoveryEntry
                if let failure = reconciliationFailure ?? entry?.message,
                   failPendingPublicationForRecovery(failure, source: entry.map(PublicationFailureSource.init)) { return }
            }
            pauseOwnerlessPublication()
            return
        }
        // A recovery attempt owns its publication waiters until its result is
        // known. Active worker/maintenance entries are not settled blockers.
        guard localRecoveryAttempt == nil, trustedRecoveryHolds.isEmpty else { return }
        if let startupFinalizationFailure { failPendingPublicationForRecovery(startupFinalizationFailure); return }
        if let persistenceFailure { failPendingPublicationForRecovery(persistenceFailure); return }
        if let authorityRecoveryFailure { failPendingPublicationForRecovery(authorityRecoveryFailure); return }
        guard !maintenanceBusy, activeID == nil, workerTask == nil else { return }
        guard reconciliationKickID == nil else { return }
        if settleDeferredReconciliationFailure() { return }
        guard !hasInFlightRecoveryDiagnosticSave else { return }
        let scheduledEntries = scheduledReconciliationEntries
        if scheduledEntries == nil {
            if let reconciliationFailure {
                failPendingPublicationForRecovery(reconciliationFailure, source: reconciliationRecoveryEntry.map(PublicationFailureSource.init)); return
            }
            if let entry = blockingRecoveryEntry { failPendingPublicationForRecovery(entry.message, source: .init(entry)); return }
        }
        guard loaded, initialized, !suspended else { return }
        if storageCommit != nil || pendingCommits != 0 || !pendingRetirements.isEmpty || retirementTask != nil { schedulingDeferred = true; return }
        if !reconciled {
            guard let scheduledEntries, reconciliationTask == nil else { return }
            do { try admitMetadataMutation() }
            catch {
                failPendingPublicationForRecovery(Self.reconciliationAdmissionFailure(error.localizedDescription, checkoutFailure: reconciliationFailure))
                return
            }
            let scope: ReconciliationScope = scheduledEntries.isEmpty ? .full(.init()) : .revokedCleanup(scheduledEntries)
            let attempt = startReconciliation(scope)
            let id = UUID(); reconciliationKickID = id
            Task {
                guard reconciliationKickID == id else { return }
                _ = try? await attempt.task.value
                guard reconciliationKickID == id else { return }
                reconciliationKickID = nil; kick()
            }
            return
        }
        let eligible = records.values.filter { !$0.revoked && $0.detached != true && revocationBlocker(for: $0.status.deviceID) == nil }.map(\.status)
        if let recoveryID, let failure = records[recoveryID]?.cleanupFailure {
            failPendingPublicationForRecovery(failure, source: .request(recoveryID)); return
        }
        let ownerCleanup = recoveryID.flatMap { records[$0]?.cleanupPending == true ? $0 : nil }
        let cleanupID = ownerCleanup ?? records.values.filter { $0.cleanupPending == true && $0.cleanupFailure == nil }.sorted { $0.status.createdAt < $1.status.createdAt }.first?.status.id
        let interrupted = recoveryID.flatMap { id -> UUID? in
            guard configuration.enabled, schedulingActive || pendingPublication != nil || retryPublicationForce != nil,
                  let value = records[id], !value.revoked, value.detached != true, revocationBlocker(for: value.status.deviceID) == nil,
                  value.cleanupPending != true, value.status.stage == .repairing || value.status.stage == .queued else { return nil }
            return id
        }
        let work: ScheduledWork
        if let interrupted { work = .execute(interrupted) }
        else if let cleanupID { work = .cleanup(cleanupID) }
        else if hasPendingCleanup() {
            let failedCleanup = failedCleanupRequest
            failPendingPublicationForRecovery(failedCleanup?.cleanupFailure ?? "Checkout cleanup is required.",
                source: failedCleanup.map { .request($0.status.id) }); return
        }
        else if let revocationCheckoutBlocker {
            failPendingPublicationForRecovery(revocationCheckoutBlocker.message, source: .request(revocationCheckoutBlocker.requestID)); return
        }
        // Required cleanup above may make this transfer safe. New publication
        // admission waits for acceptance instead of reporting checkout recovery.
        else if authorityTransfer != nil { return }
        else if pendingPublication != nil || (retryPublicationForce != nil && configuration.enabled) { work = .publication }
        else if schedulingActive, configuration.enabled, let id = ShaderRequestScheduling.next(in: eligible, recoveringID: recoveryID) { work = .execute(id) }
        else { return }
        let operation = Execution(); execution = operation
        if case .publication = work {
            if let force = retryPublicationForce, configuration.enabled {
                var request = pendingPublication ?? PublicationRequest(force: force, waiters: [])
                request.force = request.force || force; request.ownsRetry = true
                pendingPublication = request; retryPublicationForce = nil
            }
            guard (try? beginMaintenance(id: operation.id)) != nil else { execution = nil; return }
            activePublication = pendingPublication; pendingPublication = nil
            _ = publicationState(.preparing)
            workerTask = Task { [weak self] in await self?.runPublication(operation: operation.id) }
            return
        }
        let id: UUID
        switch work { case .execute(let job), .cleanup(let job): id = job; case .publication: return }
        activeID = id
        workerTask = Task { [weak self] in await self?.runScheduledWork(id: id, operation: operation.id, work: work) }
    }
    private func runScheduledWork(id: UUID, operation: UUID, work: ScheduledWork) async {
        do {
            try checkExecution(operation)
            try await commitProposal("dispatch request") { service in
                try service.checkExecution(operation)
                guard var record = service.records[id] else { throw ShaderRequestError.notFound }
                record.executionID = operation; record.interrupted = false
                record.dispatch = DispatchState(executionID: operation, priorStage: record.status.stage)
                if case .execute = work { Self.setStatus(&record, stage: .implementing, message: "Checking the shader folder on your Mac") }
                return StorageProposal(records: [id: record], files: [.init(url: service.directory.appendingPathComponent("active.json"), value: id)])
            }
            try checkExecution(operation)
            switch work {
            case .cleanup(let id): await cleanup(id, operation: operation)
            case .execute(let id): await execute(id, operation: operation)
            case .publication: break
            }
        } catch {
            if !(error is CancellationError) && !Self.isMetadataBlocker(error) {
                await holdForRecovery(journal: folder(id), configuration: records[id]?.configuration, error: error)
            }
            finishWorker(id)
        }
    }

    private static func isMetadataBlocker(_ error: Error) -> Bool {
        if let reported = error as? ReportedRetirementFailure { return isMetadataBlocker(reported.underlying) }
        return error is MetadataUnavailable || error is RequestPersistence.MetadataAdmission.Unavailable || error is RequestPersistence.Fault || error is RequestPersistence.ValidationError
    }
    private static func requiresCheckoutRecovery(_ error: Error) -> Bool {
        if let reported = error as? ReportedRetirementFailure { return requiresCheckoutRecovery(reported.underlying) }
        return error is RequestWorkerEvidenceError || error is RequestWorkerOwnershipError || error is RequestWorkerTeardownError ||
            error is RequestWorkerSupervisionError || error is RequestWorkerReplyLimitError
    }
    private func cleanup(_ id: UUID, operation: UUID) async {
        guard let record = records[id] else { finishWorker(id); return }
        await prepareCleanup()
        do {
            try checkExecution(operation)
            let job = folder(id)
            let outcome = try await runWorker(mode: "discard", configuration: record.configuration, journal: job, operation: operation) { _, _, _ in
                try checkExecution(operation)
            }
            try checkExecution(operation)
            _ = try await appliedRecord(id, .cleanupComplete(notice: outcome.completion.message), execution: operation)
            try await persist()
        } catch {
            if Self.isMetadataBlocker(error) {
                // Storage recovery retains the cleanup intent and resumes it after convergence.
            } else if Self.requiresCheckoutRecovery(error) {
                await holdForRecovery(journal: folder(id), configuration: record.configuration, error: error)
            } else if execution?.interrupted == false, records[id]?.detached != true {
                transitionRecord(id, .cleanupFailure(error.localizedDescription), execution: operation)
                setupMessage = "Checkout recovery is required. Correct the saved folder/tool paths and retry cleanup, or detach the checkout."
                try? await update(id, stage: .failed, message: "Cleanup failed: \(error.localizedDescription). \(setupMessage)")
            }
        }
        finishWorker(id)
    }
    private func finishWorker(_ id: UUID) {
        let interrupted = execution?.interrupted == true, operation = execution?.id
        let settled = operation.map { settledExecutions.remove($0) != nil } ?? false
        activeProcess = nil; activeID = nil; workerTask = nil; execution = nil
        if let operation { transitionRecord(id, .finish(operation, interrupted: interrupted, settled: settled)) }
        emitUpdates()
    }
    private func finishRetirementTask(_ boundary: TrustedWorkerRetirement, result: Result<Void, Error>) {
        guard retirementBoundary === boundary else { return }
        retirementTask = nil; retirementBoundary = nil
        if case .failure(let error) = result {
            progressPersistenceFailed(error)
            if !Self.isMetadataBlocker(error), reconciliationFailure == nil {
                startupFinalizationFailure = "Worker metadata retirement failed: " + BoundedDiagnostics.bounded(error.localizedDescription, bytes: 8192) + ". Choose Retry Recovery."
            }
        }
        boundary.completion.finish()
        emitUpdates(); kick()
    }
    private func retirePendingWorkers(recoveryToken: RequestPersistence.RecoveryToken? = nil) async throws {
        // All callers join one drain. Only its owner removes markers and advances
        // pending identities; recovery cannot run a second loop beside it.
        while let active = retirementTask { try await active.value }
        guard !pendingRetirements.isEmpty else { return }
        startRetirementDrain(recoveryToken: recoveryToken)
        if let active = retirementTask { try await active.value }
    }
    private func requireRetirementStorage() throws {
        if let persistenceFailure { throw persistenceFault as Error? ?? MetadataUnavailable(message: persistenceFailure) }
    }
    private func drainPendingWorkers(recoveryToken: RequestPersistence.RecoveryToken?) async throws {
        try admitMetadataMutation()
        var parked: [UUID: UUID] = [:], diagnostics: [UUID: String] = [:]
        while true {
            let candidates = pendingRetirements.filter { parked[$0.key] != $0.value }.sorted { $0.key.uuidString < $1.key.uuidString }
            guard !candidates.isEmpty else { break }
            for (id, operation) in candidates {
                guard pendingRetirements[id] == operation else { continue }
                guard records[id]?.dispatch?.executionID == operation || records[id]?.dispatch == nil,
                      records[id]?.executionID == nil || records[id]?.executionID == operation else {
                    parked[id] = operation
                    diagnostics[id] = "Pending retirement " + operation.uuidString + " conflicts with a newer execution for " + id.uuidString + ". Its active marker was retained."
                    continue
                }
                let job = folder(id)
                if !verifiedRetirements.contains(operation) {
                    do { try await reconcileWorker(job); verifiedRetirements.insert(operation) }
                    catch {
                        if Self.isMetadataBlocker(error) { throw error }
                        await holdForRecovery(journal: job, configuration: records[id]?.configuration, error: error)
                        try requireRetirementStorage()
                        parked[id] = operation; diagnostics[id] = error.localizedDescription
                        continue
                    }
                }
                let marker = directory.appendingPathComponent("active.json")
                do {
                    try await persistence.journal("retire settled worker", files: [marker], metadataPermit: try admitMetadataMutation()) {
                        if RequestProcessIdentity.evidenceExists(marker) {
                            let bytes = try BoundedCatalogReader(root: marker.deletingLastPathComponent()).read(marker.lastPathComponent, limit: 4096).bytes
                            if try JSONDecoder().decode(UUID.self, from: bytes) == id { try RequestJournalWriter.remove(marker) }
                        }
                    }
                } catch {
                    if Self.isMetadataBlocker(error) { throw error }
                    let detail = "Cannot retire active marker at " + marker.path + ": " + error.localizedDescription
                    await holdForRecovery(journal: job, configuration: records[id]?.configuration, error: RequestWorkerEvidenceError(cause: detail))
                    try requireRetirementStorage()
                    parked[id] = operation; diagnostics[id] = detail
                    continue
                }
                _ = try await appliedRecord(id, .retired(operation))
                try await persist(recoveryToken: recoveryToken)
                if pendingRetirements[id] == operation { pendingRetirements[id] = nil }
                verifiedRetirements.remove(operation)
            }
        }
        let unresolved = diagnostics.keys.filter { pendingRetirements[$0] == parked[$0] }.sorted { $0.uuidString < $1.uuidString }
        if !unresolved.isEmpty {
            let details = unresolved.prefix(8).compactMap { diagnostics[$0] }.map { BoundedDiagnostics.bounded($0, bytes: 2048) }.joined(separator: "\n")
            throw RequestWorkerEvidenceError(cause: "Unresolved worker retirement evidence:\n" + details)
        }
    }
    private func execute(_ id: UUID, operation: UUID) async {
        guard let record = records[id] else { finishWorker(id); return }
        var deliveredCommits: Set<String> = []
        var replayRun: UUID?
        do {
            try checkExecution(operation)
            let job = folder(id)
            try await runWorker(mode: "run", configuration: record.configuration, journal: job, operation: operation) { event, process, attempt in
                try checkExecution(operation)
                switch event.event {
                case "timing":
                    if event.timing?.kind == .attempt, event.timing?.replay == true { replayRun = attempt }
                case "stage":
                    if let value = event.stage, let stage = ShaderRequestStatus.Stage(rawValue: value) {
                        try await update(id, stage: stage, message: event.message ?? value, progress: true)
                    }
                case "preparePublication":
                    try await preparePublication(event, process: process, operation: operation, attempt: attempt, requestID: id)
                case "discardPublication":
                    if let preparedID { await catalog.discard(preparedID); self.preparedID = nil }
                case "clarification":
                    let clarification = ShaderClarification(question: event.question ?? "Please clarify the request", options: event.options ?? [])
                    let round = ClarificationHistory.Round(answer: "", clarification: clarification)
                    guard round.fitsBudget else { throw ShaderRequestError.invalidRequest }
                    _ = try await appliedRecord(id, .clarification(clarification), execution: operation)
                    try await persist()
                case "result":
                    if let result = event.result, let commit = result.commitSHA, deliveredCommits.contains(commit),
                       records[id]?.status.result?.commitSHA == commit, records[id]?.status.result?.shaderID == result.shaderID {
                        if let preparedID { await catalog.discard(preparedID); self.preparedID = nil }
                        return
                    }
                    guard let result = event.result, ShaderRequest.validID(result.shaderID), let preparedID, preparedAttemptID == attempt else {
                        throw ShaderRequestError.invalidRequest
                    }
                    if record.status.isLocal, result.outputKind != .new || !result.changed {
                        throw ShaderRequestError.invalidRequest
                    }
                    try await update(id, stage: .publishing, message: "Installing the updated library on your Mac")
                    let span = UUID()
                    timings.record(.stageBegan(id: span, run: attempt, stage: .catalogInstall, pass: nil), for: id)
                    let publication: CatalogReloadResult
                    do {
                        publication = try await catalog.install(preparedID)
                    } catch {
                        timings.record(.stageEnded(id: span, run: attempt, seconds: nil,
                                                  outcome: error is CancellationError ? .interrupted : .failed), for: id)
                        throw error
                    }
                    let installed = RequestTimingStamp.now()
                    let output = publication.catalog.shaders.first(where: { $0.id == result.shaderID })
                    let publicationReplay = replayRun == attempt
                    timings.record(.stageEnded(id: span, run: attempt, seconds: nil, outcome: .completed), for: id, at: installed)
                    timings.record(.installed(run: attempt, deliverable: output != nil && records[id]?.revoked != true && !record.status.isLocal,
                                              previouslyPublished: publicationReplay), for: id, at: installed)
                    self.preparedID = nil
                    published(publication)
                    if !record.status.isLocal {
                        _ = try await appliedRecord(id, .result(result), execution: operation)
                    }
                    if let commit = result.commitSHA { deliveredCommits.insert(commit) }
                    if records[id]?.revoked == true {
                        try await update(id, stage: .failed, message: "Pushed successfully; TV access was revoked")
                        return
                    }
                    guard let output else {
                        let repair = RequestActivationRepair(shaderID: result.shaderID,
                            diagnostic: "The committed output was removed before delivery. Recreate it under a fresh unused ID.")
                        try await writeFile(to: job.appendingPathComponent(RequestActivationRepair.filename)) { service in
                            try service.checkExecution(operation)
                            return try repair.encoded()
                        }
                        timings.record(.repair(repair.attemptID.lowercased()), for: id)
                        try await update(id, stage: .repairing, message: "Recreating the output removed before delivery")
                        return
                    }
                    if record.status.isLocal {
                        try await commitProposal("complete Mac shader request") { service in
                            try service.checkExecution(operation)
                            guard var completed = service.records[id], completed.executionID == operation else { throw CancellationError() }
                            completed.status.result = result
                            completed.status.result?.deliveredSourceHash = output.sourceHash
                            Self.setStatus(&completed, stage: .completed, message: result.summary)
                            return StorageProposal(records: [id: completed])
                        }
                        return
                    }
                    transitionRecord(id, .deliveredHash(output.sourceHash), execution: operation)
                    try await update(id, stage: records[id]?.revoked == true ? .failed : .awaitingActivation,
                               message: records[id]?.revoked == true ? "Pushed successfully; TV access was revoked" : "Waiting for the TV to play the result")
                default: break
                }
            }
            try checkExecution(operation)
        } catch {
            if Self.isMetadataBlocker(error), !(error is RequestPersistence.Fault) {
                transitionRecord(id, .metadataPause(operation), execution: operation)
            } else if error is RequestPersistence.Fault, records[id]?.dispatch?.launched != true {
                // No gate was opened: storage recovery owns this rejected dispatch.
            } else if Self.requiresCheckoutRecovery(error) || error is RequestPersistence.Fault {
                await holdForRecovery(journal: folder(id), configuration: record.configuration, error: error)
            } else if execution?.interrupted == false, records[id]?.detached != true {
                if !(error is RequestClarificationLimitError || error is RequestWorkerRetainedFailure) {
                    transitionRecord(id, .cleanupPending(error.localizedDescription), execution: operation)
                }
                if !(error is RequestWorkerRetainedFailure) || records[id]?.status.stage != .failed {
                    try? await update(id, stage: .failed, message: error.localizedDescription)
                }
            }
        }
        if records[id]?.revoked == true, records[id]?.status.stage.terminal == false, records[id]?.detached != true {
            transitionRecord(id, .cleanupPending("TV access was revoked; any pushed commit remains"), execution: operation)
            try? await update(id, stage: .failed, message: "TV access was revoked; checkout cleanup is pending")
        }
        if let preparedID { await catalog.discard(preparedID); self.preparedID = nil }
        finishWorker(id)
    }
    public func suspend() async {
        suspended = true; execution?.interrupted = true; activeProcess?.stop()
        if let id = activeID {
            transitionRecord(id, .interrupted)
            if records[id]?.status.stage.terminal == false {
                try? await update(id, stage: .repairing, message: "Waiting for the Mac to resume")
            } else { _ = try? await persist() }
        }
        activeProcess?.stop()
    }
    public func resume() { suspended = false; kick() }

    nonisolated private static func canonicalRepositories(_ repositories: [String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Set(repositories).map { ($0, $0.isEmpty ? "" : RequestPaths.canonical(URL(fileURLWithPath: $0))) })
    }
    nonisolated private static func savedConfiguration(in journal: URL) throws -> ShaderRequestConfiguration? {
        guard RequestProcessIdentity.evidenceExists(journal.appendingPathComponent("configuration.json")) else { return nil }
        return try JSONDecoder().decode(ShaderRequestConfiguration.self,
            from: BoundedCatalogReader(root: journal).read("configuration.json", limit: CatalogLimits.headBytes).bytes)
    }
    nonisolated private static func samePublicationCheckout(_ lhs: ShaderRequestConfiguration, _ rhs: ShaderRequestConfiguration, paths: [String: String] = [:]) -> Bool {
        sameCheckout(lhs, repository: rhs.repository, checkoutID: rhs.checkoutID, paths: paths)
    }
    nonisolated private static func matchesDetachedCheckout(_ configuration: ShaderRequestConfiguration,
        acknowledgement: DetachedCheckoutAcknowledgement, paths: [String: String] = [:]) -> Bool {
        sameCheckout(configuration, repository: acknowledgement.repository, checkoutID: acknowledgement.checkoutID, paths: paths)
    }
    nonisolated private static func sameCheckout(_ configuration: ShaderRequestConfiguration, repository: String, checkoutID: String?, paths: [String: String] = [:]) -> Bool {
        if configuration.repository.isEmpty || repository.isEmpty { return configuration.repository == repository }
        let candidate = paths[configuration.repository] ?? RequestPaths.canonical(URL(fileURLWithPath: configuration.repository))
        let expected = paths[repository] ?? RequestPaths.canonical(URL(fileURLWithPath: repository))
        guard candidate == expected else { return false }
        if let identity = configuration.checkoutID, let checkoutID { return identity == checkoutID }
        return true
    }
    nonisolated private static func acknowledgement(id: UUID, job: URL, configuration: ShaderRequestConfiguration) -> DetachedCheckoutAcknowledgement {
        DetachedCheckoutAcknowledgement(requestID: id, directory: RequestPaths.canonical(job),
            repository: RequestPaths.canonical(URL(fileURLWithPath: configuration.repository)), checkoutID: configuration.checkoutID)
    }
    nonisolated private static func detachedOwner(for configuration: ShaderRequestConfiguration, acknowledgements: [DetachedCheckoutAcknowledgement]) throws -> DetachedCheckoutAcknowledgement? {
        guard !acknowledgements.isEmpty else { return nil }
        let gitdir = try gitDirectory(configuration)
        guard let marker = try readOwner(in: gitdir) else { return nil }
        let identity = (try? String(contentsOf: gitdir.appendingPathComponent("holodeck-checkout-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let paths = canonicalRepositories([configuration.repository] + acknowledgements.map(\.repository))
        return acknowledgements.first {
            guard $0.requestID == marker.id, RequestPaths.canonical(URL(fileURLWithPath: $0.directory)) == marker.directory else { return false }
            var checkout = configuration; checkout.checkoutID = identity
            return matchesDetachedCheckout(checkout, acknowledgement: $0, paths: paths)
        }
    }

    nonisolated private struct OwnerMarker: Decodable {
        let id: UUID
        var directory: String
    }
    nonisolated private static func readOwner(in gitdir: URL) throws -> OwnerMarker? {
        guard FileManager.default.fileExists(atPath: gitdir.appendingPathComponent("holodeck-request-owner.json").path) else { return nil }
        do {
            var owner = try JSONDecoder().decode(OwnerMarker.self, from: BoundedCatalogReader(root: gitdir).read("holodeck-request-owner.json", limit: CatalogLimits.headBytes).bytes)
            guard owner.directory.hasPrefix("/") else { throw ShaderRequestError.invalidRequest }
            owner.directory = RequestPaths.canonical(URL(fileURLWithPath: owner.directory))
            return owner
        } catch { throw ShaderRequestError.unavailable("Checkout ownership marker is unreadable. Repair it or explicitly detach the checkout while retaining evidence.") }
    }
    nonisolated private static func ownerMarker(_ configuration: ShaderRequestConfiguration) throws -> OwnerMarker? {
        guard FileManager.default.fileExists(atPath: configuration.repository) else { return nil }
        return try readOwner(in: gitDirectory(configuration))
    }

    nonisolated private static func gitDirectory(_ configuration: ShaderRequestConfiguration) throws -> URL {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: configuration.git)
        process.arguments = ["rev-parse", "--absolute-git-dir"]
        process.currentDirectoryURL = URL(fileURLWithPath: configuration.repository)
        process.standardOutput = output; process.standardError = errors
        try process.run()
        let watchdog = DispatchWorkItem { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        defer { watchdog.cancel() }
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        let error = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ShaderRequestError.unavailable(String(decoding: error, as: UTF8.self)) }
        return URL(fileURLWithPath: String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    nonisolated private static func validateMaintenanceRecoveryCheckout(_ configuration: ShaderRequestConfiguration) throws {
        let gitdir = try gitDirectory(configuration)
        let identity = (try? String(contentsOf: gitdir.appendingPathComponent("holodeck-checkout-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard configuration.checkoutID == nil || configuration.checkoutID == identity else { throw RequestWorkerOwnershipError() }
        if let owner = try readOwner(in: gitdir) {
            guard let acknowledgement = configuration.detachedOwner,
                  acknowledgement.requestID == owner.id,
                  RequestPaths.canonical(URL(fileURLWithPath: acknowledgement.directory)) == owner.directory,
                  matchesDetachedCheckout(configuration, acknowledgement: acknowledgement),
                  acknowledgement.checkoutID == nil || acknowledgement.checkoutID == identity else { throw RequestWorkerOwnershipError() }
        }
    }

    nonisolated private static func validateRecoveryCheckout(_ configuration: ShaderRequestConfiguration, id: UUID, job: URL) throws {
        let gitdir = try gitDirectory(configuration)
        let owner = try readOwner(in: gitdir)
        let identity = (try? String(contentsOf: gitdir.appendingPathComponent("holodeck-checkout-id"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let owned = owner?.id == id && owner?.directory == RequestPaths.canonical(job)
        let sameCheckout = configuration.checkoutID != nil && identity == configuration.checkoutID
        guard owned || sameCheckout, owner == nil || owned else {
            throw ShaderRequestError.unavailable("Selected checkout does not belong to this request. Locate its owned checkout or detach it without deleting files.")
        }
    }

}
#endif
