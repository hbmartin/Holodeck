import SwiftUI
import AppKit
import HolodeckCore

struct RequestsView: View {
    @Bindable var model: MacRequestsModel
    let viewer: MacModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            List(model.jobs, selection: $model.selectedJobID) { job in
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.request.prompt).lineLimit(2)
                    Text(job.stage.title).font(.caption).foregroundStyle(.secondary)
                    Text(job.isLocal ? "Mac request" : job.request.purpose == .creative ? "TV request" : job.request.origin == .manual ? "Performance retry" : "Automatic optimization")
                        .font(.caption2).foregroundStyle(.secondary)
                }.tag(job.id).accessibilityIdentifier("shader-request-\(job.id.uuidString)")
            }.navigationTitle("Requests").accessibilityIdentifier("shader-requests-list")
        } detail: {
            if let job = model.jobs.first(where: { $0.id == model.selectedJobID }) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(job.request.prompt).font(.title2).textSelection(.enabled)
                        Text(job.message).accessibilityIdentifier("shader-request-stage")
                        TimelineView(.periodic(from: .now, by: 1)) { timeline in
                            Text("\(job.stage.title) · \(Int((job.stage.terminal ? job.updatedAt : timeline.date).timeIntervalSince(job.createdAt))) seconds")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let context = job.request.context {
                            LabeledContent(job.isLocal ? "Reference" : "Context", value: "\(context.name) (\(context.shaderID))")
                                .textSelection(.enabled)
                        }
                        if let photo = model.photo(for: job) {
                            Image(nsImage: photo).resizable().scaledToFit().frame(maxWidth: 320, maxHeight: 320, alignment: .leading)
                                .accessibilityLabel("Reference photo")
                                .accessibilityIdentifier("shader-request-photo")
                        }
                        if let result = job.result {
                            Text(result.changed ? "\(result.outputKind == .new ? "Created" : "Edited") \(result.shaderID)" : "Already matches: \(result.shaderID)")
                            ForEach(result.approximations, id: \.self) { Text($0) }
                            if let commit = result.commitSHA { Text("Commit: \(commit)").font(.caption.monospaced()).textSelection(.enabled) }
                        }
                        if let clarification = job.clarification {
                            if job.isLocal, job.stage == .awaitingClarification {
                                LocalClarificationView(clarification: clarification) { text in
                                    try await model.answer(job, text: text)
                                } cancel: {
                                    try await model.cancelClarification(job)
                                }
                                .id(job.sequence)
                            } else {
                                Text(clarification.question).bold()
                            }
                        }
                        if job.isLocal, job.stage == .completed {
                            if let shader = viewer.publishedResult(for: job) {
                                HStack {
                                    Button("Play Result") {
                                        openWindow(id: "viewer")
                                        viewer.session.select(shader)
                                    }
                                    .accessibilityIdentifier("play-shader-result")
                                    Button("Export Shader Source…") { viewer.exportSource(shader) }
                                        .disabled(viewer.isExportingSource)
                                        .accessibilityIdentifier("export-shader-result")
                                }
                            } else if viewer.session.isRefreshing {
                                ProgressView("Loading the published shader…")
                            } else {
                                Text("This shader revision is no longer available in the library.").foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            Button("Open Logs and Evidence") { model.openArtifacts(job.id) }
                            if job.stage == .queued { Button("Cancel Queued Request") { model.cancel(job.id) } }
                            if job.stage.terminal { Button("Delete Record", role: .destructive) { model.delete(job.id) } }
                        }
                        RequestTimingsView(service: model.service, job: job)
                            .id(job.id)
                        TimelineView(.periodic(from: .now, by: 2)) { _ in
                            DisclosureGroup("Worker Log") {
                                ScrollView { Text(model.logs(job.id)).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                                    .frame(maxHeight: 240)
                            }
                        }
                        TimelineView(.periodic(from: .now, by: 2)) { _ in
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top) {
                                ForEach(model.frames(job.id), id: \.path) { file in
                                    VStack(alignment: .leading) {
                                        if let image = NSImage(contentsOf: file) { Image(nsImage: image).resizable().scaledToFit().frame(width: 320) }
                                        Text("\(file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent) / \(file.deletingLastPathComponent().lastPathComponent) / \(file.lastPathComponent)").font(.caption)
                                    }
                                }
                            }
                        }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
            } else { ContentUnavailableView("Shader Requests", systemImage: "sparkles", description: Text("Choose a request to inspect its progress, logs and visual evidence.")) }
        }
        .overlay(alignment: .bottom) { if let error = model.error { Text(error).foregroundStyle(.red).padding() } }
        .frame(minWidth: 900, minHeight: 600)
    }
}

private struct LocalClarificationView: View {
    let clarification: ShaderClarification
    let send: (String) async throws -> Void
    let cancel: () async throws -> Void
    @State private var answer = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(clarification.question).bold()
            ForEach(Array(clarification.options.enumerated()), id: \.offset) { _, option in
                Button(option) { submit(option) }
            }
            HStack {
                TextField("Your answer", text: $answer)
                    .accessibilityIdentifier("shader-clarification-answer")
                    .onSubmit { submit(answer) }
                Button("Send Answer") { submit(answer) }
                    .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              answer.utf8.count > ShaderClarification.answerByteLimit)
                    .accessibilityIdentifier("send-shader-clarification")
            }
            if answer.utf8.count > ShaderClarification.answerByteLimit {
                Text(ShaderClarification.answerLengthMessage).foregroundStyle(.red)
            }
            Button("Cancel Request", role: .destructive) { perform(cancel) }
                .accessibilityIdentifier("cancel-shader-clarification")
            if working { ProgressView().controlSize(.small) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
        .disabled(working)
    }

    private func submit(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= ShaderClarification.answerByteLimit else { return }
        perform { try await send(text) }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct RequestSettingsView: View {
    @Bindable var model: MacRequestsModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Section("Codex Shader Requests") {
            Text("The app manages the selected checkout. Use a clean repository. This Mac and all paired TVs can submit requests after setup.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Codex executable", text: $model.configuration.codex).accessibilityIdentifier("request-codex-path")
            TextField("Python executable", text: $model.configuration.python)
            TextField("Model", text: $model.configuration.model).accessibilityIdentifier("request-model")
            Picker("Reasoning", selection: $model.configuration.reasoning) {
                ForEach(["low", "medium", "high", "xhigh"], id: \.self) { Text($0.capitalized).tag($0) }
            }
            Toggle("Use Codex Fast mode for the whole request", isOn: $model.configuration.fastMode)
                .toggleStyle(.checkbox)
                .disabled(model.checking)
                .accessibilityIdentifier("request-fast-mode")
            Text("Includes generation and reviews for this Mac and paired TVs. Fast mode may cost more. Verify setup to apply changes.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("Verify Setup and Enable") { model.verify() }.disabled(model.checking || model.hasUnfinishedJobs || model.configuration.repository.isEmpty || model.configuration.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("enable-shader-requests")
                if model.configuration.enabled { Button("Disable Requests") { model.disable() }.disabled(model.checking || !model.canDisableRequests) }
                Button("Open Requests") { openWindow(id: "requests") }
                if model.checking { ProgressView().controlSize(.small) }
            }
            ForEach(model.recoveries) { recovery in
                CheckoutRecoveryView(model: model, recovery: recovery)
            }
            #if DEBUG
            if model.isStartupSelectionHeld {
                Button("Finish Startup Selection", action: model.finishStartupSelection).accessibilityIdentifier("finish-startup-selection")
            }
            #endif
            Text(model.configuration.enabled ? "Requests enabled" : model.message).accessibilityIdentifier("request-setup-status")
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            Text("Requires Codex login, Git credentials and identity, Python 3.9 or later, and Xcode Metal compilers. Implementation and independent image review share this model setting. Verify setup again to apply changed settings.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct CheckoutRecoveryView: View {
    let model: MacRequestsModel
    let recovery: ShaderRequestRecoveryStatus
    @State private var repository: String
    @State private var python: String
    @State private var git: String
    @State private var confirmsDetach = false
    init(model: MacRequestsModel, recovery: ShaderRequestRecoveryStatus) {
        self.model = model; self.recovery = recovery
        _repository = State(initialValue: recovery.repairConfiguration?.repository ?? recovery.repository)
        _python = State(initialValue: recovery.repairConfiguration?.python ?? recovery.python)
        _git = State(initialValue: recovery.repairConfiguration?.git ?? recovery.git)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(recovery.kind == .persistence ? "Storage Recovery" : (recovery.isRetrying ? "Retrying Preserved Work" : "Checkout Recovery")).bold()
            Text(recovery.message).textSelection(.enabled)
            if recovery.kind == .cleanup || recovery.repairConfiguration != nil {
                TextField("Owned checkout folder", text: $repository).accessibilityIdentifier("recovery-repository")
                TextField("Python executable", text: $python).accessibilityIdentifier("recovery-python")
                TextField("Git executable", text: $git).accessibilityIdentifier("recovery-git")
            }
            HStack {
                Button(recovery.kind == .cleanup ? "Retry Cleanup" : "Retry Recovery") {
                    if recovery.kind == .cleanup { model.retryCleanup(recovery.id, repository: repository, python: python, git: git) }
                    else { model.retryReconciliation() }
                }
                    .disabled(model.checking || recovery.isRunning).accessibilityIdentifier("retry-checkout-cleanup")
                if let proposal = recovery.repairConfiguration {
                    Button("Repair Configuration") {
                        var candidate = proposal
                        candidate.repository = repository; candidate.python = python; candidate.git = git
                        model.repairMaintenance(recovery.id, configuration: candidate)
                    }.disabled(model.checking || recovery.isRunning).accessibilityIdentifier("repair-recovery-configuration")
                }
                if recovery.checkout == nil, let journal = recovery.journal {
                    Button("Open Recovery Journal") { NSWorkspace.shared.open(journal) }
                }
                Button("Detach Checkout…", role: .destructive) { confirmsDetach = true }
                    .disabled(model.checking || (recovery.kind != .cleanup && recovery.checkout == nil)).accessibilityIdentifier("detach-checkout")
            }
        }.confirmationDialog("Detach this checkout and disable shader requests?", isPresented: $confirmsDetach) {
            Button("Detach and Keep Files", role: .destructive) { model.detach(recovery.kind == .cleanup ? .request(recovery.id) : .recovery(recovery.id)) }
        } message: { Text("Unpublished checkout files, patches, and logs will be retained. Verify setup before managing a checkout again.") }
    }
}
