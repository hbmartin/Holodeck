import Foundation
import Darwin
import HolodeckCatalog

public struct ShaderRequestTiming: Sendable {
    public struct Interval: Sendable {
        public enum Outcome: String, Codable, Sendable {
            case completed, failed, cancelled, interrupted, activated, skipped, repairRequested, endedEarly
        }

        var start: RequestTimingStamp?
        var end: RequestTimingStamp?
        var seconds: TimeInterval?
        public internal(set) var outcome: Outcome?

        public var elapsed: TimeInterval? { elapsed(at: .now()) }
        public var isApproximate: Bool {
            guard seconds == nil, let start else { return false }
            return start.session != (end?.session ?? RequestTimingStamp.sessionID)
        }

        func elapsed(at now: RequestTimingStamp) -> TimeInterval? {
            seconds ?? start?.duration(to: end ?? now)
        }
    }

    public struct Stage: Identifiable, Sendable {
        public enum Name: String, Codable, Sendable {
            case queue, workerStartup, checkout, baselineCompile, baselineGPU, baselineRender
            case implementation, repair, clarification, candidateCompile, candidateGPU, sampleRender, review
            case catalogPreparation, commit, push, pushConfirmation, remoteCommitProbe, catalogInstall, deliveryRefresh
        }

        public let id: UUID
        public let name: Name
        public let workerRun: Int?
        public let pass: Int?
        public internal(set) var interval: Interval
    }

    public struct Attempt: Identifiable, Sendable {
        public let id: String
        public internal(set) var publish = Interval()
        public internal(set) var activation = Interval()
        public internal(set) var stages: [Stage] = []
        public var isPartial: Bool { publish.start == nil }
    }

    public internal(set) var attempts: [Attempt] = []
    public internal(set) var hasMissingData = false
}

struct RequestTimingStamp: Codable, Sendable {
    static let sessionID = UUID()
    private static let origin = ContinuousClock.now
    let wall: Date
    let session: UUID
    let elapsed: TimeInterval

    static func now() -> Self {
        let components = origin.duration(to: .now).components
        return .init(wall: Date(), session: sessionID,
                     elapsed: Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }

    func duration(to end: Self) -> TimeInterval? {
        let value = session == end.session ? end.elapsed - elapsed : end.wall.timeIntervalSince(wall)
        return value.isFinite && value >= 0 ? value : nil
    }
}

struct RequestWorkerTiming: Decodable, Sendable {
    enum Kind: String, Decodable { case attempt, begin, end }
    var kind: Kind
    var attempt: String?
    var replay: Bool?
    var id: UUID?
    var stage: ShaderRequestTiming.Stage.Name?
    var pass: Int?
    var seconds: TimeInterval?
    var outcome: ShaderRequestTiming.Interval.Outcome?

    var attemptID: String? {
        guard let attempt, attempt == "initial" || UUID(uuidString: attempt) != nil ||
                (attempt.hasPrefix("legacy-repair-") && CatalogHash.isSHA(String(attempt.dropFirst(14)))) else { return nil }
        return attempt.lowercased()
    }
}

struct RequestTimingEntry: Codable, Sendable {
    typealias Outcome = ShaderRequestTiming.Interval.Outcome
    typealias Stage = ShaderRequestTiming.Stage.Name

    enum Change: Codable, Sendable {
        case accepted, dispatched, clarification, queued, deliveryRefresh
        case repair(String)
        case bind(run: UUID, attempt: String?)
        case stageBegan(id: UUID, run: UUID, stage: Stage, pass: Int?)
        case stageEnded(id: UUID, run: UUID, seconds: TimeInterval?, outcome: Outcome)
        case workerEnded(UUID)
        case installed(run: UUID, deliverable: Bool, previouslyPublished: Bool)
        case activated(Outcome)
        case revoked(workerActive: Bool)
        case ended(Outcome)
        case missingData
    }

    var version = 1
    let at: RequestTimingStamp
    let change: Change
}

struct RequestTimingHistory: Sendable {
    typealias Interval = ShaderRequestTiming.Interval
    typealias Stage = ShaderRequestTiming.Stage

    var value = ShaderRequestTiming()
    private var indexes: [String: Int] = [:]
    private var runs: [UUID: (attempt: Int, number: Int)] = [:]
    private var runCounts: [Int: Int] = [:]
    private var current: Int?

    mutating func apply(_ entry: RequestTimingEntry) {
        let at = entry.at
        switch entry.change {
        case .accepted:
            let index = select("initial")
            guard value.attempts[index].publish.start == nil else { return }
            value.attempts[index].publish.start = at
            begin(.queue, at: at, in: index)
        case .dispatched:
            if let current { finish(.queue, at: at, in: current) }
        case .clarification:
            begin(.clarification, at: at, in: current ?? select("initial"))
        case .queued:
            let index = current ?? select("initial")
            finish(.clarification, at: at, in: index)
            if !value.attempts[index].stages.contains(where: { $0.name == .queue && $0.interval.outcome == nil }) {
                begin(.queue, at: at, in: index)
            }
        case .deliveryRefresh:
            if let current { begin(.deliveryRefresh, at: at, in: current) }
        case .repair(let id):
            guard indexes[id] == nil else { return }
            if let current {
                finishActivation(.repairRequested, at: at, in: current)
                finish(.deliveryRefresh, at: at, in: current, outcome: .endedEarly)
                finishPublish(.failed, at: at, in: current)
            }
            let index = select(id)
            guard value.attempts[index].publish.start == nil else { return }
            value.attempts[index].publish.start = at
            begin(.queue, at: at, in: index)
        case .bind(let run, let attempt):
            guard runs[run] == nil else { return }
            let index = attempt.map { select($0) } ?? current ?? select("initial")
            let number = runCounts[index, default: 0] + 1
            runCounts[index] = number
            runs[run] = (index, number)
        case .stageBegan(let id, let run, let stage, let pass):
            guard let run = runs[run] else { return }
            begin(stage, at: at, in: run.attempt, id: id, run: run.number, pass: pass)
        case .stageEnded(let id, let run, let seconds, let outcome):
            guard let run = runs[run], let index = value.attempts[run.attempt].stages.lastIndex(where: { $0.id == id }) else { return }
            closeStage(at: at, in: run.attempt, index: index, seconds: seconds, outcome: outcome)
        case .workerEnded(let run):
            guard let run = runs.removeValue(forKey: run) else { return }
            for index in value.attempts[run.attempt].stages.indices {
                let stage = value.attempts[run.attempt].stages[index]
                if stage.workerRun == run.number, stage.interval.outcome == nil {
                    closeStage(at: at, in: run.attempt, index: index, outcome: .interrupted)
                }
            }
        case .installed(let run, let deliverable, let previouslyPublished):
            guard let index = runs[run]?.attempt else { return }
            finish(.deliveryRefresh, at: at, in: index)
            let outcome = value.attempts[index].publish.outcome
            // Old sidecars may have ended publication as soon as TV access was revoked.
            guard outcome == nil || outcome == .endedEarly else { return }
            value.attempts[index].publish.outcome = nil
            if previouslyPublished {
                value.hasMissingData = true
                value.attempts[index].publish = .init(outcome: .completed)
            } else {
                finishPublish(.completed, at: at, in: index)
                if deliverable, value.attempts[index].activation.outcome == nil { value.attempts[index].activation.start = at }
            }
            if !deliverable { finishActivation(.endedEarly, at: at, in: index) }
        case .activated(let outcome):
            if let current { finishActivation(outcome, at: at, in: current) }
        case .revoked(let workerActive):
            guard let current else { return }
            finishActivation(.endedEarly, at: at, in: current)
            finish(.deliveryRefresh, at: at, in: current, outcome: .endedEarly)
            if !workerActive { endAttempt(.endedEarly, at: at, in: current) }
        case .ended(let outcome):
            if let current { endAttempt(outcome, at: at, in: current) }
        case .missingData:
            value.hasMissingData = true
        }
    }

    func snapshot() -> ShaderRequestTiming {
        var snapshot = value
        for attempt in snapshot.attempts.indices {
            for stage in snapshot.attempts[attempt].stages.indices {
                let row = snapshot.attempts[attempt].stages[stage]
                if row.workerRun != nil, row.interval.outcome == nil, row.interval.start?.session != RequestTimingStamp.sessionID {
                    snapshot.attempts[attempt].stages[stage].interval = .init(outcome: .interrupted)
                }
            }
        }
        return snapshot
    }

    private mutating func select(_ id: String) -> Int {
        let index = indexes[id] ?? value.attempts.count
        if index == value.attempts.count {
            indexes[id] = index
            value.attempts.append(.init(id: id))
        }
        current = index
        return index
    }

    private mutating func begin(_ name: Stage.Name, at: RequestTimingStamp, in attempt: Int,
                                id: UUID = UUID(), run: Int? = nil, pass: Int? = nil) {
        value.attempts[attempt].stages.append(.init(id: id, name: name, workerRun: run, pass: pass, interval: .init(start: at)))
    }

    private mutating func finish(_ name: Stage.Name, at: RequestTimingStamp, in attempt: Int, outcome: Interval.Outcome = .completed) {
        guard let index = value.attempts[attempt].stages.lastIndex(where: { $0.name == name && $0.interval.outcome == nil }) else { return }
        closeStage(at: at, in: attempt, index: index, outcome: outcome)
    }

    private mutating func closeStage(at: RequestTimingStamp, in attempt: Int, index: Int,
                                     seconds: TimeInterval? = nil, outcome: Interval.Outcome) {
        guard value.attempts[attempt].stages[index].interval.outcome == nil else { return }
        if outcome == .interrupted, seconds == nil {
            value.attempts[attempt].stages[index].interval = .init(outcome: outcome)
        } else {
            value.attempts[attempt].stages[index].interval.end = at
            value.attempts[attempt].stages[index].interval.seconds = seconds
            value.attempts[attempt].stages[index].interval.outcome = outcome
        }
    }

    private mutating func endAttempt(_ outcome: Interval.Outcome, at: RequestTimingStamp, in index: Int) {
        finishPublish(outcome, at: at, in: index)
        if value.attempts[index].publish.outcome == .completed { finishActivation(.endedEarly, at: at, in: index) }
        for name: Stage.Name in [.queue, .clarification, .deliveryRefresh] {
            finish(name, at: at, in: index, outcome: outcome)
        }
    }

    private mutating func finishPublish(_ outcome: Interval.Outcome, at: RequestTimingStamp, in index: Int) {
        guard value.attempts[index].publish.outcome == nil else { return }
        value.attempts[index].publish.end = at
        value.attempts[index].publish.outcome = outcome
    }

    private mutating func finishActivation(_ outcome: Interval.Outcome, at: RequestTimingStamp, in index: Int) {
        guard value.attempts[index].activation.outcome == nil else { return }
        value.attempts[index].activation.end = at
        value.attempts[index].activation.outcome = outcome
    }
}

/// Timing writes are independent of request journals and never create a request directory.
final class RequestTimingRecorder: @unchecked Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "Holodeck.request-timings", qos: .utility)
    private struct Observation {
        var history: RequestTimingHistory
        var listeners: [UUID: AsyncStream<ShaderRequestTiming>.Continuation] = [:]
    }
    private var observations: [UUID: Observation] = [:]
    private var pendingGaps: Set<UUID> = []

    init(directory: URL) { self.directory = directory }

    func record(_ change: RequestTimingEntry.Change, for request: UUID, at: RequestTimingStamp = .now()) {
        let entry = RequestTimingEntry(at: at, change: change)
        queue.async { [self] in
            if pendingGaps.contains(request), append(.init(at: at, change: .missingData), for: request) {
                pendingGaps.remove(request)
            }
            if !append(entry, for: request) { pendingGaps.insert(request) }
            guard observations[request] != nil else { return }
            observations[request]?.history.apply(entry)
            if pendingGaps.contains(request) { observations[request]?.history.value.hasMissingData = true }
            if let observation = observations[request] {
                let snapshot = observation.history.snapshot()
                for listener in observation.listeners.values { listener.yield(snapshot) }
            }
        }
    }

    func updates(for request: UUID) -> AsyncStream<ShaderRequestTiming> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            queue.async { [self] in
                if observations[request] == nil {
                    var history = load(request)
                    if pendingGaps.contains(request) { history.value.hasMissingData = true }
                    observations[request] = .init(history: history)
                }
                observations[request]?.listeners[id] = continuation
                if let history = observations[request]?.history { continuation.yield(history.snapshot()) }
            }
            continuation.onTermination = { [weak self] _ in self?.removeObserver(id, request: request) }
        }
    }

    func forget(_ request: UUID) {
        queue.async { [self] in pendingGaps.remove(request) }
    }

    private func removeObserver(_ id: UUID, request: UUID) {
        queue.async { [self] in
            observations[request]?.listeners.removeValue(forKey: id)
            if observations[request]?.listeners.isEmpty == true { observations[request] = nil }
        }
    }

    private func file(_ request: UUID) -> URL {
        directory.appendingPathComponent(request.uuidString).appendingPathComponent("timings.jsonl")
    }

    private func append(_ entry: RequestTimingEntry, for request: UUID) -> Bool {
        guard var line = try? JSONEncoder().encode(entry) else { return false }
        // A delimiter before each record lets a later write survive a truncated tail.
        line.insert(10, at: line.startIndex)
        line.append(10)
        let fd = Darwin.open(file(request).path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var status = stat()
            guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return false }
            try handle.write(contentsOf: line)
            return true
        } catch { return false }
    }

    private func load(_ request: UUID) -> RequestTimingHistory {
        var history = RequestTimingHistory()
        let fd = Darwin.open(file(request).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return history }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return history }
        let decoder = JSONDecoder()
        if let data = try? handle.readToEnd() {
            for line in data.split(separator: 10) {
                if let entry = try? decoder.decode(RequestTimingEntry.self, from: Data(line)), entry.version == 1 {
                    history.apply(entry)
                } else { history.value.hasMissingData = true }
            }
        }
        return history
    }
}
