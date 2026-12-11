import Foundation
import XCTest
import MetalShaderRuntime
@testable import HolodeckHost

@MainActor
final class RequestTimingsTests: XCTestCase {
    private func stamp(_ time: TimeInterval, session: UUID = RequestTimingStamp.sessionID, wall: TimeInterval? = nil) -> RequestTimingStamp {
        .init(wall: Date(timeIntervalSinceReferenceDate: wall ?? time), session: session, elapsed: time)
    }

    func testPublishIncludesClarificationAndActivationIncludesDeliveryRefresh() throws {
        let firstRun = UUID(), secondRun = UUID(), deliveryRun = UUID(), compile = UUID(), retry = UUID()
        var history = RequestTimingHistory()
        func record(_ change: RequestTimingEntry.Change, _ time: TimeInterval) {
            history.apply(.init(at: stamp(time), change: change))
        }
        record(.accepted, 0)
        record(.dispatched, 2)
        record(.bind(run: firstRun, attempt: "initial"), 2)
        record(.clarification, 5)
        record(.workerEnded(firstRun), 6)
        record(.queued, 15)
        record(.dispatched, 18)
        record(.bind(run: secondRun, attempt: "initial"), 18)
        record(.stageBegan(id: compile, run: secondRun, stage: .candidateCompile, pass: 1), 19)
        record(.stageEnded(id: compile, run: secondRun, seconds: 1.5, outcome: .failed), 21)
        record(.stageBegan(id: retry, run: secondRun, stage: .candidateCompile, pass: 2), 23)
        record(.stageEnded(id: retry, run: secondRun, seconds: 2.5, outcome: .completed), 26)
        record(.installed(run: secondRun, deliverable: true, previouslyPublished: false), 30)
        record(.workerEnded(secondRun), 31)
        record(.deliveryRefresh, 32)
        record(.bind(run: deliveryRun, attempt: "initial"), 33)
        record(.installed(run: deliveryRun, deliverable: true, previouslyPublished: true), 35)
        record(.workerEnded(deliveryRun), 36)
        record(.activated(.activated), 41)
        record(.activated(.skipped), 44)

        let attempt = try XCTUnwrap(history.snapshot().attempts.first)
        XCTAssertEqual(history.value.attempts.count, 1)
        XCTAssertEqual(attempt.publish.elapsed(at: stamp(50)), 30)
        XCTAssertEqual(attempt.activation.elapsed(at: stamp(50)), 11)
        XCTAssertEqual(attempt.activation.outcome, .activated)
        XCTAssertEqual(attempt.stages.map(\.name), [.queue, .clarification, .queue, .candidateCompile, .candidateCompile, .deliveryRefresh])
        XCTAssertEqual(attempt.stages.compactMap { $0.interval.elapsed(at: stamp(50)) }, [2, 10, 3, 1.5, 2.5, 3])
        XCTAssertEqual(attempt.stages.compactMap(\.pass), [1, 2])
    }

    func testRepairPreservesEarlierAttemptAndInterruptedStageHasNoDuration() throws {
        let initial = UUID(), repair = UUID(), span = UUID(), resumed = UUID()
        var history = RequestTimingHistory()
        func record(_ change: RequestTimingEntry.Change, _ time: TimeInterval) {
            history.apply(.init(at: stamp(time), change: change))
        }
        record(.accepted, 0)
        record(.dispatched, 1)
        record(.bind(run: initial, attempt: "initial"), 1)
        record(.installed(run: initial, deliverable: true, previouslyPublished: false), 5)
        record(.repair("repair"), 8)
        record(.workerEnded(initial), 9)
        record(.dispatched, 10)
        record(.bind(run: repair, attempt: "repair"), 10)
        record(.stageBegan(id: span, run: repair, stage: .repair, pass: 1), 11)
        record(.workerEnded(repair), 12)
        record(.bind(run: resumed, attempt: "repair"), 22)
        record(.installed(run: resumed, deliverable: true, previouslyPublished: false), 30)
        record(.activated(.skipped), 33)

        let attempts = history.snapshot().attempts
        XCTAssertEqual(attempts.map(\.id), ["initial", "repair"])
        XCTAssertEqual(attempts.map(\.publish.elapsed), [5, 22])
        XCTAssertEqual(attempts.map(\.activation.elapsed), [3, 3])
        XCTAssertEqual(attempts.map(\.activation.outcome), [.repairRequested, .skipped])
        let interrupted = try XCTUnwrap(attempts.last?.stages.last?.interval)
        XCTAssertNil(interrupted.elapsed)
        XCTAssertEqual(interrupted.outcome, .interrupted)
    }

    func testRecorderRecoversValidRecordsAroundMalformedDataAndFallsBackToWallTime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let request = UUID(), job = directory.appendingPathComponent(request.uuidString)
        let file = job.appendingPathComponent("timings.jsonl")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorder = RequestTimingRecorder(directory: directory)
        let run = UUID(), earlierSession = UUID()
        try Data("{truncated".utf8).write(to: file)
        recorder.record(.accepted, for: request, at: stamp(40, session: earlierSession, wall: 100))
        recorder.record(.bind(run: run, attempt: "initial"), for: request, at: stamp(1, wall: 101))
        recorder.record(.installed(run: run, deliverable: true, previouslyPublished: false), for: request, at: stamp(4, wall: 104))
        var iterator = recorder.updates(for: request).makeAsyncIterator()
        _ = await iterator.next()

        let restarted = RequestTimingRecorder(directory: directory)
        var reopened = restarted.updates(for: request).makeAsyncIterator()
        let snapshot = await reopened.next()
        let timing = try XCTUnwrap(snapshot)
        let first = try XCTUnwrap(timing.attempts.first)
        XCTAssertTrue(timing.hasMissingData)
        XCTAssertTrue(first.publish.isApproximate)
        XCTAssertEqual(first.publish.elapsed, 4)

        let oldID = UUID()
        restarted.record(.accepted, for: oldID)
        var missing = restarted.updates(for: oldID).makeAsyncIterator()
        let unavailable = await missing.next()
        XCTAssertEqual(unavailable?.attempts.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(oldID.uuidString).path))
    }

    func testRevocationStillAllowsAnActiveWorkerToFinishPublishing() throws {
        for revokedBeforeInstall in [true, false] {
            var history = RequestTimingHistory()
            let run = UUID()
            history.apply(.init(at: stamp(1), change: .accepted))
            history.apply(.init(at: stamp(2), change: .bind(run: run, attempt: "initial")))
            if revokedBeforeInstall {
                history.apply(.init(at: stamp(3), change: .revoked(workerActive: true)))
                XCTAssertNil(history.value.attempts[0].publish.outcome)
            }
            history.apply(.init(at: stamp(4), change: .installed(run: run, deliverable: !revokedBeforeInstall, previouslyPublished: false)))
            if !revokedBeforeInstall {
                history.apply(.init(at: stamp(6), change: .revoked(workerActive: false)))
            }
            history.apply(.init(at: stamp(8), change: .ended(.endedEarly)))
            let attempt = try XCTUnwrap(history.value.attempts.first)
            XCTAssertEqual(attempt.publish.outcome, .completed)
            XCTAssertEqual(attempt.publish.elapsed, 3)
            XCTAssertEqual(attempt.activation.outcome, .endedEarly)
            XCTAssertEqual(attempt.activation.elapsed, revokedBeforeInstall ? nil : 2)
        }
    }

    func testRepairReplayWithoutAnOriginalInstallationHasNoHeadlineDurations() throws {
        for session in [RequestTimingStamp.sessionID, UUID()] {
            var history = RequestTimingHistory()
            let repair = UUID().uuidString.lowercased(), run = UUID()
            history.apply(.init(at: stamp(1), change: .accepted))
            history.apply(.init(at: stamp(3), change: .repair(repair)))
            history.apply(.init(at: stamp(10, session: session), change: .bind(run: run, attempt: repair)))
            history.apply(.init(at: stamp(12, session: session), change: .installed(run: run, deliverable: true, previouslyPublished: true)))
            history.apply(.init(at: stamp(14, session: session), change: .activated(.activated)))
            let attempt = try XCTUnwrap(history.value.attempts.last)
            XCTAssertTrue(history.value.hasMissingData)
            XCTAssertEqual(attempt.publish.outcome, .completed)
            XCTAssertNil(attempt.publish.elapsed)
            XCTAssertEqual(attempt.activation.outcome, .activated)
            XCTAssertNil(attempt.activation.elapsed)
        }
    }

    func testRequeueOpensOneNewStageAndPreservesThePublishStart() throws {
        let run = UUID()
        var history = RequestTimingHistory()
        history.apply(.init(at: stamp(1), change: .accepted))
        history.apply(.init(at: stamp(2), change: .dispatched))
        history.apply(.init(at: stamp(3), change: .queued))
        history.apply(.init(at: stamp(4), change: .queued))
        history.apply(.init(at: stamp(7), change: .dispatched))
        history.apply(.init(at: stamp(8), change: .bind(run: run, attempt: "initial")))
        history.apply(.init(at: stamp(10), change: .installed(run: run, deliverable: false, previouslyPublished: false)))
        let attempt = try XCTUnwrap(history.value.attempts.first)
        XCTAssertEqual(attempt.stages.map(\.name), [.queue, .queue])
        XCTAssertEqual(attempt.stages.map(\.interval.elapsed), [1, 4])
        XCTAssertEqual(attempt.publish.elapsed, 9)
    }

    func testWriteLossBeforeSubscriptionIsRetainedAfterTheNextWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let request = UUID()
        let file = root.appendingPathComponent(request.uuidString).appendingPathComponent("timings.jsonl")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = RequestTimingRecorder(directory: root)
        recorder.record(.accepted, for: request)
        var first = recorder.updates(for: request).makeAsyncIterator()
        let failed = await first.next()
        XCTAssertTrue(failed?.hasMissingData == true)

        try FileManager.default.removeItem(at: file)
        recorder.record(.accepted, for: request)
        let recovered = await first.next()
        XCTAssertTrue(recovered?.hasMissingData == true)
        let restarted = RequestTimingRecorder(directory: root)
        var reopened = restarted.updates(for: request).makeAsyncIterator()
        let history = await reopened.next()
        XCTAssertTrue(history?.hasMissingData == true)
        XCTAssertEqual(history?.attempts.map(\.id), ["initial"])
    }

    func testLegacyPublicationReplayKeepsTimingPartial() throws {
        let run = UUID()
        var history = RequestTimingHistory()
        history.apply(.init(at: stamp(1), change: .bind(run: run, attempt: "initial")))
        history.apply(.init(at: stamp(3), change: .installed(run: run, deliverable: true, previouslyPublished: true)))
        history.apply(.init(at: stamp(5), change: .activated(.activated)))
        let attempt = try XCTUnwrap(history.snapshot().attempts.first)
        XCTAssertTrue(attempt.isPartial)
        XCTAssertEqual(attempt.publish.outcome, .completed)
        XCTAssertEqual(attempt.activation.outcome, .activated)
        XCTAssertNil(attempt.publish.elapsed)
        XCTAssertNil(attempt.activation.elapsed)
    }
}
