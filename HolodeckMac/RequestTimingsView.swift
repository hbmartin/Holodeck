import SwiftUI
import HolodeckCore

struct RequestTimingsView: View {
    let service: ShaderRequestService
    let job: ShaderRequestStatus

    @State private var timing: ShaderRequestTiming?
    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Timings").font(.headline)
            if let timing {
                if timing.attempts.isEmpty {
                    Text("Timing unavailable").foregroundStyle(.secondary)
                } else {
                    if timing.hasMissingData {
                        Text("Some timing data is unavailable.").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(Array(timing.attempts.enumerated().reversed()), id: \.element.id) { index, attempt in
                        let isRunning = index == timing.attempts.count - 1 && !job.stage.terminal
                        DisclosureGroup(isExpanded: expansion(for: attempt.id)) {
                            Group {
                                if isRunning {
                                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                                        attemptDetail(attempt, isRunning: true)
                                    }
                                } else {
                                    attemptDetail(attempt, isRunning: false)
                                }
                            }
                            .padding(.vertical, 6)
                        } label: {
                            Text(attempt.id == "initial" ? "Initial attempt" : "Repair attempt \(index + (timing.attempts.first?.id == "initial" ? 0 : 1))")
                        }
                        .accessibilityIdentifier("request-timing-attempt-\(index)")
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: job.id) {
            for await history in await service.requestTimings(for: job.id) {
                if history.attempts.last?.id != timing?.attempts.last?.id {
                    expanded = history.attempts.last.map { [$0.id] } ?? []
                }
                timing = history
            }
        }
    }

    private func expansion(for id: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(id) }, set: { value in
            if value { expanded.insert(id) } else { expanded.remove(id) }
        })
    }

    private func attemptDetail(_ attempt: ShaderRequestTiming.Attempt, isRunning: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Time to publish") {
                Text(publishText(attempt.publish, isRunning: isRunning)).monospacedDigit()
            }
            .accessibilityIdentifier("request-time-to-publish")
            if !job.isLocal {
                LabeledContent("TV activation wait") {
                    Text(activationText(attempt, isRunning: isRunning)).monospacedDigit()
                }
                .accessibilityIdentifier("request-tv-activation-wait")
            }
            if attempt.isPartial {
                Text("Partial timing history").font(.caption).foregroundStyle(.secondary)
            }
            if !attempt.stages.isEmpty {
                Divider()
                ForEach(attempt.stages) { stage in
                    LabeledContent {
                        let interval = stage.interval
                        if interval.outcome == nil {
                            Text(isRunning ? "In progress" : "Incomplete")
                        } else {
                            Text(intervalText(interval, fallback: "Timing unavailable"))
                                .monospacedDigit()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stage.name.title)
                            if let run = stage.workerRun, let pass = stage.pass {
                                Text("Worker run \(run), pass \(pass)").font(.caption2).foregroundStyle(.secondary)
                            } else if let run = stage.workerRun, run > 1 {
                                Text("Worker run \(run)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .font(.caption)
            }
        }
    }

    private func publishText(_ interval: ShaderRequestTiming.Interval, isRunning: Bool) -> String {
        switch interval.outcome {
        case .failed: return intervalText(interval, status: "Publication failed", fallback: "Publication failed")
        case .cancelled: return intervalText(interval, status: "Cancelled", fallback: "Cancelled")
        case .endedEarly: return intervalText(interval, status: "Ended early", fallback: "Ended early")
        case .completed: return intervalText(interval, status: "Published", fallback: "Timing unavailable")
        default: return isRunning ? intervalText(interval, fallback: "Timing unavailable") : "Timing unavailable"
        }
    }

    private func activationText(_ attempt: ShaderRequestTiming.Attempt, isRunning: Bool) -> String {
        let interval = attempt.activation
        if interval.outcome != nil { return intervalText(interval, fallback: "Timing unavailable") }
        guard isRunning else { return "Timing unavailable" }
        return intervalText(interval, fallback: attempt.publish.outcome == nil ? "Starts after publication" : "Timing unavailable")
    }

    private func intervalText(_ interval: ShaderRequestTiming.Interval, status: String? = nil, fallback: String) -> String {
        let outcome = status ?? interval.outcome?.title
        guard let value = interval.elapsed, value.isFinite, value >= 0, value < Double(Int64.max) else {
            if let outcome, outcome != fallback { return "\(outcome) · \(fallback)" }
            return outcome ?? fallback
        }
        let formatted: String
        if value < 1 {
            formatted = Measurement(value: value * 1_000, unit: UnitDuration.milliseconds)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0))))
        } else if value < 60 {
            formatted = Measurement(value: value, unit: UnitDuration.seconds)
                .formatted(.measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))))
        } else {
            formatted = Duration.seconds(value).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        }
        let duration = interval.isApproximate ? "≈ \(formatted)" : formatted
        return outcome.map { "\(duration) · \($0)" } ?? duration
    }
}

private extension ShaderRequestTiming.Stage.Name {
    var title: String {
        switch self {
        case .queue: "Queue wait"
        case .workerStartup: "Worker startup"
        case .checkout: "Git fetch and checkout"
        case .baselineCompile: "Baseline compile checks"
        case .baselineGPU: "Baseline GPU checks"
        case .baselineRender: "Baseline rendering"
        case .implementation: "Codex implementation"
        case .repair: "Codex repair"
        case .clarification: "Clarification wait"
        case .candidateCompile: "Candidate compile checks"
        case .candidateGPU: "Candidate GPU checks"
        case .sampleRender: "Render review samples"
        case .review: "Independent Codex review"
        case .catalogPreparation: "Prepare catalog"
        case .commit: "Git commit"
        case .push: "Git push"
        case .pushConfirmation: "Confirm remote commit"
        case .remoteCommitProbe: "Check if commit is on main"
        case .catalogInstall: "Install catalog"
        case .deliveryRefresh: "Refresh for TV delivery"
        }
    }
}

private extension ShaderRequestTiming.Interval.Outcome {
    var title: String? {
        switch self {
        case .completed: nil
        case .failed: "Failed"
        case .cancelled: "Cancelled"
        case .interrupted: "Interrupted"
        case .activated: "Activated"
        case .skipped: "Skipped"
        case .repairRequested: "Repair requested"
        case .endedEarly: "Ended early"
        }
    }
}
