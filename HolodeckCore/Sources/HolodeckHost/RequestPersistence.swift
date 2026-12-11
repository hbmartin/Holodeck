#if os(macOS)
import Foundation
import Darwin
import HolodeckCatalog

/// One ordered disk owner. Before-images are deliberately retained only in this process.
nonisolated final class RequestPersistence: @unchecked Sendable {
    /// Shared with the service so readiness changes invalidate queued writes before
    /// their first mutation, without hopping through the writer's busy queue.
    final class MetadataAdmission: @unchecked Sendable {
        struct Permit: Sendable { fileprivate let revision: UInt64; fileprivate let recovery: UUID? }
        struct Unavailable: LocalizedError, Sendable {
            var errorDescription: String? { "Request metadata is unavailable or its write authority changed. Choose Retry Recovery." }
        }
        private let lock = NSLock()
        private var revision: UInt64 = 0
        private var baseline = false, inspected = false, blocked = true
        private var recovery: UUID?
        func inspectedStorage() { lock.withLock { inspected = true } }
        func establishBaseline(blocked: Bool) { lock.withLock { baseline = true; self.blocked = blocked; revision &+= 1 } }
        func block() { lock.withLock { blocked = true; revision &+= 1 } }
        func beginRecovery(_ id: UUID) { lock.withLock { recovery = id } }
        func endRecovery(_ id: UUID, accepted: Bool) {
            lock.withLock {
                guard recovery == id else { return }
                recovery = nil
                // Recovery authority expires independently of ordinary permits.
                // Only an effective readiness change invalidates those permits.
                if accepted && blocked { blocked = false; revision &+= 1 }
            }
        }
        func permit(recovery candidate: UUID?) throws -> Permit {
            try lock.withLock {
                guard baseline, inspected, candidate == nil || candidate == recovery,
                      !blocked || (candidate != nil && candidate == recovery) else { throw Unavailable() }
                return Permit(revision: revision, recovery: candidate)
            }
        }
        func check(_ permit: Permit?) throws { try claim(permit) {} }
        func claim(_ permit: Permit?, start: () throws -> Void) throws {
            try lock.withLock {
                guard let permit, baseline, inspected, permit.revision == revision,
                      permit.recovery == nil || permit.recovery == recovery,
                      !blocked || (permit.recovery != nil && permit.recovery == recovery) else { throw Unavailable() }
                // Readiness invalidation and entry into the noncancellable commit
                // have one ordering point; no filesystem I/O runs under this lock.
                try start()
            }
        }
    }
    private let metadataAdmission: MetadataAdmission?
    private func admit(_ permit: MetadataAdmission.Permit?) throws { try metadataAdmission?.check(permit) }
    private func enterMutation<T: Sendable>(_ permit: MetadataAdmission.Permit?, ticket: CommitTicket<T>?) throws {
        if let metadataAdmission { try metadataAdmission.claim(permit) { try ticket?.beginMutation() } }
        else { try ticket?.beginMutation() }
    }
    /// Cancellation wins until the first replacement, then the writer owns completion.
    final class CommitTicket<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?
        private var cancelled = false, committing = false, finished = false
        private var result: Result<Value, Error>?
        private let onCancellation: (@Sendable () -> Void)?
        init(onCancellation: (@Sendable () -> Void)? = nil) { self.onCancellation = onCancellation }
        func value(cancellable: Bool = true) async throws -> Value {
            if !cancellable { return try await withCheckedThrowingContinuation { attach($0) } }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { attach($0) }
            } onCancel: { self.cancel() }
        }
        func attach(_ c: CheckedContinuation<Value, Error>) {
            let ready: Result<Value, Error>? = lock.withLock {
                if cancelled { return .failure(CancellationError()) }
                if let result { return result }
                continuation = c; return nil
            }
            if let ready { c.resume(with: ready) }
        }
        func cancel() {
            let (cancelledNow, c) = lock.withLock { () -> (Bool, CheckedContinuation<Value, Error>?) in
                guard !committing, !finished, !cancelled else { return (false, nil) }
                cancelled = true; let value = continuation; continuation = nil; return (true, value)
            }
            c?.resume(throwing: CancellationError())
            if cancelledNow { onCancellation?() }
        }
        var hasStarted: Bool { lock.withLock { committing } }
        func check() throws { if lock.withLock({ cancelled }) { throw CancellationError() } }
        func beginMutation() throws {
            try lock.withLock { if cancelled { throw CancellationError() }; committing = true }
        }
        func complete(_ result: Result<Value, Error>) {
            let c = lock.withLock { self.result = result; let c = continuation; continuation = nil; finished = true; return c }
            c?.resume(with: result)
        }
    }
    struct ValidationError: LocalizedError, Sendable {
        let message: String
        var operation: String? = nil
        var paths: [String] = []
        var revision: UInt64? = nil
        var errorDescription: String? {
            message + (paths.isEmpty ? "" : " Affected files: " + paths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", "))
        }
    }
    struct ValidationBlocker: Codable, Sendable {
        let revision: UInt64
        let message: String
    }
    private var validationBlocker: ValidationBlocker?
    func recordValidation(_ value: ValidationBlocker, failed: @escaping @Sendable (Error) -> Void) {
        queue.async { [self] in
            guard validationBlocker == nil || value.revision > validationBlocker!.revision else { return }
            validationBlocker = value
            guard let directory else { return }
            do { try RequestJournalWriter.write(JSONEncoder().encode(value), to: directory.appendingPathComponent("metadata-validation.json")) }
            catch { failed(fail(error, operation: "retain metadata validation diagnostic", files: [directory.appendingPathComponent("metadata-validation.json")], before: [:], proposed: [:])) }
        }
    }
    func clearValidation(through revision: UInt64) async throws {
        try await perform { [self] in
            guard validationBlocker == nil || validationBlocker!.revision <= revision else { return }
            if let directory, RequestProcessIdentity.evidenceExists(directory.appendingPathComponent("metadata-validation.json")) {
                let file = directory.appendingPathComponent("metadata-validation.json")
                do { try RequestJournalWriter.remove(file) }
                catch { throw fail(error, operation: "clear metadata validation diagnostic", files: [file], before: [:], proposed: [:]) }
            }
            validationBlocker = nil
        }
    }
    struct NormalizedRecovery: Sendable { let store: RequestRecoveryStore; let generation: UInt64 }
    struct CommitReceipt: Sendable {
        let revision: UInt64
        var recovery: [URL: NormalizedRecovery] = [:]
        var includedFiles: Set<URL> = []
    }
    struct File: Sendable {
        let url: URL
        let encode: @Sendable () throws -> Data
        var recovery: NormalizedRecovery?
        init(url: URL, bytes: Data) { self.url = url; self.encode = { bytes } }
        init(url: URL, encode: @escaping @Sendable () throws -> Data) { self.url = url; self.encode = encode }
        init<T: Encodable & Sendable>(url: URL, value: T) {
            self.init(url: url) {
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                return try encoder.encode(value)
            }
        }
        init(url: URL, recovery: RequestRecoveryStore, generation: UInt64) {
            self.init(url: url, encode: { var copy = recovery; return try copy.encoded() })
            self.recovery = NormalizedRecovery(store: recovery, generation: generation)
        }
    }
    // A recovery value is normalized once on the writer, and returned with its captured generation.
    struct Snapshot: Sendable { let revision: UInt64; let files: [File]; var operation = "request metadata"; var metadataPermit: MetadataAdmission.Permit? = nil }
    struct RecoveryToken: Sendable, Equatable {
        let faultID: UUID
        let generation: UInt64
        let attemptID: UUID
        let reloadAccepted: Bool
    }
    struct RecoveryReceipt: Sendable { let clearedGeneration: UInt64 }
    struct Fault: Codable, Sendable, LocalizedError {
        let id: UUID
        let generation: UInt64
        let operation: String
        var paths: [String]
        let primary: String
        var secondary: [String] = []
        var manualRepairRequired: Bool?
        var expected: [String: String] = [:] // SHA-256, or "absent"; never contains rollback bytes.
        var errorDescription: String? {
            "Storage recovery required for " + operation + ": " + primary +
            (paths.isEmpty ? "" : " Affected files: " + paths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")) +
            (secondary.isEmpty ? "" : " Additional storage errors: " + secondary.joined(separator: "; "))
        }
    }
    /// Accessed only on the serial writer; digests are lazy and shared with retained images.
    private final class Metrics: @unchecked Sendable { var reads = 0; var hashes = 0; var presenceChecks = 0 }
    private final class Fingerprint: @unchecked Sendable {
        let bytes: Data
        let metrics: Metrics
        private var cached: String?
        init(_ bytes: Data, metrics: Metrics) { self.bytes = bytes; self.metrics = metrics }
        var value: String {
            if let cached { return cached }
            metrics.hashes += 1
            let value = CatalogHash.sha256(bytes); cached = value; return value
        }
    }
    private struct Image: Sendable {
        let bytes: Data?
        private let fingerprint: Fingerprint?
        static let absent = Image(bytes: nil, fingerprint: nil)
        init(_ bytes: Data, metrics: Metrics) { self.bytes = bytes; self.fingerprint = Fingerprint(bytes, metrics: metrics) }
        private init(bytes: Data?, fingerprint: Fingerprint?) { self.bytes = bytes; self.fingerprint = fingerprint }
        var hash: String { fingerprint?.value ?? "absent" }
    }
    private let metrics = Metrics()
    private func fileImage(_ bytes: Data) -> Image { Image(bytes, metrics: metrics) }
    private struct Transaction { let operation: String; var before: [URL: Image] = [:]; var candidates: [URL: Set<String>] = [:]; var revisions: [URL: UInt64] = [:] }
    private let queue = DispatchQueue(label: "Holodeck.request-persistence", qos: .utility)
    private let recoveryWriter: @Sendable (Data, URL) throws -> Void
    private let removeFile: @Sendable (URL) throws -> Void
    private let beforeReplacement: @Sendable (URL) throws -> Void
    private let directory: URL?
    private var committed: [URL: Data] = [:]
    private var failure: Fault?
    private var generation: UInt64 = 0
    private var undo: [URL: Image] = [:], candidates: [URL: Set<String>] = [:]
    private var transactions: [UUID: Transaction] = [:]
    private var recoveryAttempt: RecoveryToken?
    private func authorizes(_ token: RecoveryToken?) -> Bool {
        token != nil && token == recoveryAttempt && token?.faultID == failure?.id && token?.generation == failure?.generation
    }
    private var loadedFromDisk = false
    private var writes: [String: Int] = [:]
    private var applied: [URL: UInt64] = [:]
    private var encodings = 0
    private var metadataEncodings = 0
    private struct Pending { let revision: UInt64; let operation: String; let file: File; let metadataPermit: MetadataAdmission.Permit?; let completed: @Sendable (CommitReceipt) -> Void; let failed: @Sendable (Error) -> Void }
    private var progress: [URL: Pending] = [:]
    private var progressScheduled = false
    init(directory: URL? = nil, metadataAdmission: MetadataAdmission? = nil, recoveryWriter: @escaping @Sendable (Data, URL) throws -> Void = { try RequestJournalWriter.write($0, to: $1) }, beforeReplacement: @escaping @Sendable (URL) throws -> Void = { _ in }, removeFile: @escaping @Sendable (URL) throws -> Void = RequestJournalWriter.remove) {
        self.directory = directory; self.metadataAdmission = metadataAdmission; self.recoveryWriter = recoveryWriter; self.beforeReplacement = beforeReplacement; self.removeFile = removeFile
    }
    private var faultFile: URL? { directory?.appendingPathComponent("storage-recovery.json") }
    private func image(_ file: URL) throws -> Image {
        metrics.presenceChecks += 1
        guard RequestProcessIdentity.evidenceExists(file) else { return .absent }
        metrics.reads += 1
        return fileImage(try BoundedCatalogReader(root: file.deletingLastPathComponent()).read(file.lastPathComponent, limit: 128 * 1024 * 1024).bytes)
    }
    private func summarize() {
        guard var fault = failure else { return }
        fault.expected = Dictionary(uniqueKeysWithValues: undo.map { ($0.key.path, $0.value.hash) })
        failure = fault
        guard let file = faultFile else { return }
        do {
            var bytes = try JSONEncoder().encode(fault)
            if bytes.count > 65536 {
                fault.expected = [:]; fault.paths = Array(fault.paths.prefix(16)).map { RequestRecoveryStore.Entry.bounded($0, bytes: 2048) }
                fault.secondary = []; fault.manualRepairRequired = true
                bytes = try JSONEncoder().encode(fault)
            }
            guard bytes.count <= 65536 else { return }
            try RequestJournalWriter.write(bytes, to: file)
        }
        catch { /* Storage may be unavailable. RAM evidence and the blocking gate remain. */ }
    }
    private func fail(_ error: Error, operation: String, files: [URL], before: [URL: Image], proposed: [URL: Set<String>]) -> Fault {
        if let failure, error is Fault { return failure }
        // Capture every affected file before releasing any transaction, including
        // failures during rollback and a later recovery phase.
        for (file, image) in before where undo[file] == nil { undo[file] = image }
        for (file, hashes) in proposed { candidates[file, default: []].formUnion(hashes) }
        if let previous = failure {
            generation &+= 1
            var next = Fault(id: UUID(), generation: generation, operation: previous.operation,
                paths: Array(Set(previous.paths + files.map(\.path))).sorted(), primary: previous.primary)
            next.secondary = BoundedDiagnostics.appending(error.localizedDescription, primary: previous.primary, secondary: previous.secondary)
            next.manualRepairRequired = previous.manualRepairRequired
            failure = next; recoveryAttempt = nil; summarize(); return failure!
        }
        generation &+= 1
        failure = Fault(id: UUID(), generation: generation, operation: operation, paths: files.map(\.path).sorted(),
            primary: RequestRecoveryStore.Entry.bounded(error.localizedDescription, bytes: 8192))
        recoveryAttempt = nil
        summarize()
        return failure!
    }
    private func replace(_ bytes: Data, at file: URL) throws {
        if file.lastPathComponent == "recovery.json" { try recoveryWriter(bytes, file) }
        else { try RequestJournalWriter.write(bytes, to: file) }
        writes[file.lastPathComponent, default: 0] += 1
        if ["journal.json", "recovery.json", "detached-checkouts.json", "preferences.json"].contains(file.lastPathComponent) { committed[file] = bytes }
    }
    private func apply(_ snapshot: Snapshot, transaction: UUID? = nil, retainingEvidence: Bool = false, ticket: CommitTicket<CommitReceipt>? = nil, recovery token: RecoveryToken? = nil) throws -> CommitReceipt {
        try admit(snapshot.metadataPermit)
        if retainingEvidence, !snapshot.files.allSatisfy({ $0.url.lastPathComponent == "recovery.json" }) { throw RequestWorkerOwnershipError() }
        if let failure, !authorizes(token) && !retainingEvidence { throw failure }
        let files = snapshot.files.filter { snapshot.revision > applied[$0.url, default: 0] }
        var before: [URL: Image] = [:], proposed: [URL: Data] = [:], encoded: [URL: Data] = [:], attempted: [URL: Image] = [:]
        try ticket?.check()
        // Validation is completed before any filesystem mutation and is not an I/O fault.
        var receipt = CommitReceipt(revision: snapshot.revision, includedFiles: Set(files.map(\.url)))
        do {
            for file in files {
                encodings += 1
                if ["journal.json", "recovery.json", "detached-checkouts.json"].contains(file.url.lastPathComponent) { metadataEncodings += 1 }
                if let value = file.recovery {
                    var normalized = value.store; encoded[file.url] = try normalized.encoded()
                    receipt.recovery[file.url] = NormalizedRecovery(store: normalized, generation: value.generation)
                } else { encoded[file.url] = try file.encode() }
            }
        } catch { throw ValidationError(message: error.localizedDescription, operation: snapshot.operation, paths: files.map { $0.url.path }, revision: snapshot.revision) }
        do {
            for file in files {
                guard committed[file.url] != encoded[file.url] else { continue }
                before[file.url] = try committed[file.url].map(fileImage) ?? image(file.url)
                proposed[file.url] = encoded[file.url]
                if let transaction, transactions[transaction]?.before[file.url] == nil { transactions[transaction]?.before[file.url] = before[file.url] }
            }
            try enterMutation(snapshot.metadataPermit, ticket: ticket)
            for file in files {
                if let bytes = proposed[file.url] {
                    try beforeReplacement(file.url)
                    let candidate = fileImage(bytes); attempted[file.url] = candidate
                    if let transaction { transactions[transaction]?.candidates[file.url, default: []].insert(candidate.hash) }
                    try replace(bytes, at: file.url)
                }
                if let transaction { transactions[transaction]?.revisions[file.url] = snapshot.revision }
                else { applied[file.url] = snapshot.revision }
            }
            var acceptedImages = attempted
            func acceptedImage(_ file: URL, _ bytes: Data) -> Image {
                if let value = acceptedImages[file] { return value }
                let value = fileImage(bytes); acceptedImages[file] = value; return value
            }
            if authorizes(token), transaction == nil {
                for (file, bytes) in encoded { let accepted = acceptedImage(file, bytes); undo[file] = accepted; candidates[file] = [accepted.hash] }
                summarize()
            }
            if files.allSatisfy({ $0.url.lastPathComponent == "recovery.json" }) {
                // Durable recovery/Detach intent is independent of a caller's rejected mutation.
                for (url, bytes) in encoded {
                    let accepted = acceptedImage(url, bytes)
                    for id in transactions.keys {
                        transactions[id]?.before[url] = accepted; transactions[id]?.candidates[url] = [accepted.hash]; transactions[id]?.revisions[url] = snapshot.revision
                    }
                }
                if failure != nil {
                    for (url, bytes) in encoded { let accepted = acceptedImage(url, bytes); undo[url] = accepted; candidates[url] = [accepted.hash] }
                    summarize()
                }
            }
            return receipt
        } catch is CancellationError where ticket != nil && ticket?.hasStarted == false { throw CancellationError() }
        catch let error as MetadataAdmission.Unavailable { throw error }
        catch {
            committed.removeAll()
            let tx = transaction.flatMap { transactions[$0] }
            throw fail(error, operation: tx?.operation ?? snapshot.operation, files: files.map(\.url), before: tx?.before ?? before, proposed: tx?.candidates ?? attempted.mapValues { [$0.hash] })
        }
    }
    private func drainProgress() throws {
        let captured = progress; progress = [:]
        // A tentative successor cannot consume progress, but progress cannot
        // overwrite that successor while its caller is awaiting acceptance either.
        var pending: [URL: Pending] = [:]
        for (url, value) in captured {
            let tentative = transactions.values.contains { ($0.revisions[url] ?? 0) >= value.revision }
            if tentative { progress[url] = value } else { pending[url] = value }
        }
        for revision in Set(pending.values.map(\.revision)).sorted() {
            let batch = pending.values.filter { $0.revision == revision }
            guard let owner = batch.first else { continue }
            let files = batch.map(\.file).sorted {
                if $0.url.lastPathComponent == "recovery.json" { return true }
                if $1.url.lastPathComponent == "recovery.json" { return false }
                return $0.url.path < $1.url.path
            }
            do {
                let receipt = try apply(.init(revision: revision, files: files, operation: owner.operation, metadataPermit: owner.metadataPermit))
                owner.completed(receipt)
            } catch {
                for (url, value) in pending where value.revision >= revision && (progress[url]?.revision ?? 0) < value.revision { progress[url] = value }
                owner.failed(error)
                throw error
            }
        }
    }
    func begin(_ id: UUID, operation: String, cancellable: Bool = true) async throws {
        let ticket = CommitTicket<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                ticket.attach(c)
                queue.async { [self] in
                    do {
                        try ticket.beginMutation()
                        if let failure { throw failure }
                        transactions[id] = .init(operation: operation)
                        ticket.complete(.success(()))
                    } catch { ticket.complete(.failure(error)) }
                }
            }
        } onCancel: { if cancellable { ticket.cancel() } }
    }
    /// Only for cancellation certified by the ticket before filesystem mutation.
    /// Queuing release keeps cancellation responsive even while encoding is paused.
    func abandon(_ id: UUID) { queue.async { [self] in transactions[id] = nil } }
    func accept(_ id: UUID) async {
        await withCheckedContinuation { c in queue.async { [self] in
            if let tx = transactions.removeValue(forKey: id) {
                for (file, revision) in tx.revisions {
                    applied[file] = max(applied[file, default: 0], revision)
                    if progress[file].map({ $0.revision <= revision }) == true { progress[file] = nil }
                }
            }
            c.resume()
        } }
    }
    private func restore(_ images: [URL: Image], proposed: [URL: Set<String>]) throws {
        for (file, old) in images.sorted(by: { $0.key.path < $1.key.path }) {
            let current = try image(file)
            guard current.hash == old.hash || proposed[file]?.contains(current.hash) == true || current.bytes == nil else {
                throw RequestWorkerEvidenceError(cause: "Storage file changed outside the rejected operation: " + file.path)
            }
            // Matching bytes/absence may come from a restoration whose parent
            // fsync failed. Explicit recovery must finish that durability step.
            if let bytes = old.bytes { try replace(bytes, at: file) }
            else {
                try removeFile(file); committed[file] = nil
            }
        }
    }
    func reject(_ id: UUID) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in queue.async { [self] in
            guard let tx = transactions.removeValue(forKey: id) else { c.resume(); return }
            // Before-images collected during preparation do not authorize a
            // replacement when readiness was lost before the first attempt.
            let affected = tx.before.filter { tx.candidates[$0.key] != nil }
            do { try restore(affected, proposed: tx.candidates); c.resume() }
            catch {
                _ = fail(error, operation: tx.operation, files: Array(tx.before.keys), before: tx.before, proposed: tx.candidates)
                c.resume(throwing: failure!)
            }
        } }
    }
    /// Admission is synchronous. Awaiting (or cancelling) the receipt cannot reorder disk work.
    final class Submission: @unchecked Sendable {
        fileprivate let ticket: CommitTicket<CommitReceipt>
        fileprivate init(_ ticket: CommitTicket<CommitReceipt>) { self.ticket = ticket }
        func value(cancellable: Bool = true) async throws -> CommitReceipt {
            try await ticket.value(cancellable: cancellable)
        }
    }
    func submit(_ snapshot: Snapshot, retainingEvidence: Bool = false, transaction: UUID? = nil, recovery: RecoveryToken? = nil, cancellable: Bool = true) -> Submission {
        let ticket = CommitTicket<CommitReceipt>()
        if cancellable, Task.isCancelled { ticket.cancel() }
        queue.async { [self] in
            do {
                try ticket.check()
                let receipt = try apply(snapshot, transaction: transaction, retainingEvidence: retainingEvidence, ticket: ticket, recovery: recovery)
                if transaction == nil { supersedeProgress(snapshot) }
                ticket.complete(.success(receipt))
            } catch { ticket.complete(.failure(error)) }
        }
        return Submission(ticket)
    }
    private func supersedeProgress(_ snapshot: Snapshot) {
        for file in snapshot.files where progress[file.url].map({ $0.revision <= snapshot.revision }) == true { progress[file.url] = nil }
    }
    @discardableResult func commit(_ snapshot: Snapshot, retainingEvidence: Bool = false, transaction: UUID? = nil, recovery: RecoveryToken? = nil) async throws -> CommitReceipt {
        try await submit(snapshot, retainingEvidence: retainingEvidence, transaction: transaction, recovery: recovery).value()
    }
    func enqueueProgress(_ snapshot: Snapshot, failed: @escaping @Sendable (Error) -> Void) {
        enqueueProgress(snapshot, completed: { _ in }, failed: failed)
    }
    func enqueueProgress(_ snapshot: Snapshot, completed: @escaping @Sendable (CommitReceipt) -> Void, failed: @escaping @Sendable (Error) -> Void) {
        queue.async { [self] in
            if let failure { failed(failure); return }
            for file in snapshot.files where snapshot.revision > applied[file.url, default: 0] && snapshot.revision > (progress[file.url]?.revision ?? 0) {
                progress[file.url] = Pending(revision: snapshot.revision, operation: snapshot.operation, file: file, metadataPermit: snapshot.metadataPermit, completed: completed, failed: failed)
            }
            guard !progressScheduled else { return }; progressScheduled = true
            queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [self] in
                progressScheduled = false
                do { try drainProgress() } catch { /* The failed snapshot reports its own origin. */ }
            }
        }
    }
    func statistics() async -> [String: Int] {
        await withCheckedContinuation { c in queue.async { [self] in c.resume(returning: writes.merging(["encodings": encodings, "metadataEncodings": metadataEncodings, "reads": metrics.reads, "hashes": metrics.hashes, "presenceChecks": metrics.presenceChecks, "retainedBytes": committed.values.reduce(0) { $0 + $1.count }]) { _, value in value }) } }
    }
    func fault() async -> Fault? {
        await withCheckedContinuation { c in queue.async { [self] in c.resume(returning: failure) } }
    }
    func loadFault() async throws -> Fault? {
        try await perform { [self] in
            // Reinspection must never replace a newer in-session fault or its undo images.
            if let failure { return failure }
            if let file = faultFile, RequestProcessIdentity.evidenceExists(file) {
                do {
                    failure = try JSONDecoder().decode(Fault.self, from: BoundedCatalogReader(root: file.deletingLastPathComponent()).read(file.lastPathComponent, limit: 65536).bytes)
                } catch {
                    failure = Fault(id: UUID(), generation: generation + 1, operation: "read storage recovery evidence", paths: [file.path],
                        primary: "Storage recovery evidence is unreadable. Retain it and repair the journal manually: " + error.localizedDescription, manualRepairRequired: true)
                }
                generation = failure!.generation; loadedFromDisk = true
            }
            return failure
        }
    }
    func restoreForRecovery() async throws -> RecoveryToken? {
        try await perform { [self] in
            guard let fault = failure else { return nil }
            guard fault.manualRepairRequired != true else { throw RequestWorkerEvidenceError(cause: fault.localizedDescription) }
            if undo.isEmpty {
                for path in fault.paths {
                    guard let directory, RequestPaths.canonical(URL(fileURLWithPath: path)).hasPrefix(RequestPaths.canonical(directory) + "/") else { throw RequestWorkerOwnershipError() }
                    _ = try image(URL(fileURLWithPath: path))
                }
                for (path, expected) in fault.expected {
                    guard let directory, RequestPaths.canonical(URL(fileURLWithPath: path)).hasPrefix(RequestPaths.canonical(directory) + "/"), try image(URL(fileURLWithPath: path)).hash == expected else {
                        throw RequestWorkerEvidenceError(cause: "In-session rollback data is unavailable. Restore the accepted journal files manually before retrying storage recovery: " + path)
                    }
                }
            } else {
                do { try restore(undo, proposed: candidates) }
                catch { throw fail(error, operation: fault.operation, files: undo.keys.sorted { $0.path < $1.path }, before: undo, proposed: candidates) }
            }
            let token = RecoveryToken(faultID: fault.id, generation: fault.generation, attemptID: UUID(), reloadAccepted: loadedFromDisk)
            recoveryAttempt = token; committed.removeAll(); progress = [:]
            return token
        }
    }
    @discardableResult func finishRecovery(_ expected: RecoveryToken?) async throws -> RecoveryReceipt {
        try await perform { [self] in
            guard let expected else {
                guard failure == nil else { throw failure! }
                return RecoveryReceipt(clearedGeneration: generation)
            }
            guard authorizes(expected) else {
                throw RequestWorkerEvidenceError(cause: "Storage recovery was superseded by a newer fault.")
            }
            if let file = faultFile {
                do { try removeFile(file) }
                catch { throw fail(error, operation: failure?.operation ?? "finish storage recovery", files: [file], before: [:], proposed: [:]) }
            }
            let receipt = RecoveryReceipt(clearedGeneration: generation)
            failure = nil; undo = [:]; candidates = [:]; recoveryAttempt = nil; loadedFromDisk = false
            return receipt
        }
    }
    func abortRecovery(_ token: RecoveryToken?) async {
        try? await perform { [self] in if token != nil, recoveryAttempt == token { recoveryAttempt = nil } }
    }
    func resumeAfterExplicitRecovery() async throws {
        let id = try await restoreForRecovery(); try await finishRecovery(id)
    }
    func write(_ bytes: Data, to file: URL, transaction: UUID? = nil, recovery token: RecoveryToken? = nil, metadataPermit: MetadataAdmission.Permit? = nil) async throws {
        let ticket = CommitTicket<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                ticket.attach(c)
                queue.async { [self] in
                    // Rejection is not an attempted write and contributes no ownership evidence.
                    if let failure, !authorizes(token) { ticket.complete(.failure(failure)); return }
                    do {
                        try admit(metadataPermit); try ticket.check()
                        // Explicit recovery replaces pending snapshots from current
                        // accepted facts; old, invalidated permits cannot block it.
                        if metadataPermit?.recovery == nil && !authorizes(token) { try drainProgress() }
                    }
                    catch { ticket.complete(.failure(error)); return }
                    var before: [URL: Image] = [:], attempted: [URL: Image] = [:]
                    do {
                        if committed[file] == bytes { try ticket.beginMutation(); ticket.complete(.success(())); return }
                        before[file] = try committed[file].map(fileImage) ?? image(file)
                        if let transaction, transactions[transaction]?.before[file] == nil { transactions[transaction]?.before[file] = before[file] }
                        try enterMutation(metadataPermit, ticket: ticket)
                        try beforeReplacement(file)
                        let candidate = fileImage(bytes); attempted[file] = candidate
                        if let transaction { transactions[transaction]?.candidates[file, default: []].insert(candidate.hash) }
                        try replace(bytes, at: file)
                        if authorizes(token), transaction == nil { undo[file] = candidate; candidates[file] = [candidate.hash]; summarize() }
                        ticket.complete(.success(()))
                    } catch is CancellationError where !ticket.hasStarted { ticket.complete(.failure(CancellationError())) }
                    catch let error as MetadataAdmission.Unavailable { ticket.complete(.failure(error)) }
                    catch {
                        let tx = transaction.flatMap { transactions[$0] }
                        ticket.complete(.failure(fail(error, operation: tx?.operation ?? "write " + file.lastPathComponent, files: [file], before: tx?.before ?? before, proposed: tx?.candidates ?? attempted.mapValues { [$0.hash] })))
                    }
                }
            }
        } onCancel: { ticket.cancel() }
    }
    /// Binding/archival coordinators retain their own durable intent; never roll those
    /// ownership transitions back as a side effect of rejecting caller preferences.
    func journal<T: Sendable>(_ operation: String, files: [URL], metadataPermit: MetadataAdmission.Permit? = nil, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await perform { [self] in
            do { try admit(metadataPermit); return try body() }
            catch {
                let value = error as NSError
                guard error is POSIXError || value.domain == NSCocoaErrorDomain else { throw error }
                throw fail(error, operation: operation, files: files, before: [:], proposed: [:])
            }
        }
    }
    func mutate<T: Sendable>(metadataPermit: MetadataAdmission.Permit, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await perform { [self] in try admit(metadataPermit); return try body() }
    }
    func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.async {
            do { c.resume(returning: try operation()) } catch { c.resume(throwing: error) }
        } }
    }
}
#endif
