import HolodeckCore
import SwiftUI

struct RequestComposerView: View {
    let viewer: MacModel
    let requests: MacRequestsModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @FocusState private var promptFocused: Bool
    @State private var prompt = ""
    @State private var requestID = UUID()
    @State private var reference: ShaderRequestContext?
    @State private var captureAttempt: UUID?
    @State private var submitting = false
    @State private var captureError: String?
    @State private var submitError: String?

    private var canSubmit: Bool {
        requests.configuration.enabled && !requests.hasUnfinishedLocalJob && !submitting && captureAttempt == nil &&
            !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && prompt.utf8.count <= 16_384
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Request New Shader").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                Text("Describe the scene you want to create.")
                TextEditor(text: $prompt)
                    .font(.body)
                    .frame(minHeight: 100)
                    .border(.secondary.opacity(0.25))
                    .focused($promptFocused)
                    .disabled(submitting)
                    .accessibilityLabel("Shader description")
                    .accessibilityIdentifier("new-shader-prompt")
                if prompt.utf8.count > 16_384 {
                    Text("Shorten the description before submitting.").foregroundStyle(.red)
                }
            }
            HStack {
                if let reference {
                    Label(reference.name, systemImage: "photo")
                    Button("Remove Reference") { self.reference = nil }
                } else {
                    Button(captureError == nil ? "Use Current Scene as Reference" : "Retry Scene Capture") {
                        captureAttempt = UUID()
                    }
                    .disabled(captureAttempt != nil || viewer.session.activeShader == nil || viewer.renderer == nil)
                    .accessibilityIdentifier("capture-shader-reference")
                }
                if captureAttempt != nil {
                    ProgressView().controlSize(.small)
                    Button("Cancel Capture") { captureAttempt = nil }
                }
            }
            .disabled(submitting)
            if let captureError {
                Text(captureError + " You can still submit without a reference.")
                    .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if !requests.configuration.enabled {
                HStack {
                    Text("Enable Codex Shader Requests in Settings to submit.")
                    SettingsLink { Text("Open Settings") }
                }
            } else if requests.hasUnfinishedLocalJob && !submitting {
                Text("This Mac already has a request in progress.")
            }
            Text("Verified shaders are pushed to main in the configured shader repository.")
                .font(.caption).foregroundStyle(.secondary)
            if let submitError {
                Text(submitError).foregroundStyle(.red).textSelection(.enabled)
                    .accessibilityIdentifier("new-shader-submit-error")
            }
            HStack {
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }.disabled(submitting)
                Button("Submit Request", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("submit-new-shader")
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled(submitting)
        .onAppear { promptFocused = true }
        .task(id: captureAttempt) { [captureAttempt] in
            guard let attempt = captureAttempt else { return }
            await captureReference(attempt)
        }
    }

    private func captureReference(_ attempt: UUID) async {
        captureError = nil
        defer { if captureAttempt == attempt { captureAttempt = nil } }
        do {
            guard let renderer = viewer.renderer else {
                throw ShaderRequestError.unavailable("The shader viewer is unavailable.")
            }
            let captured = try await renderer.captureSnapshot()
            try Task.checkCancellation()
            guard captureAttempt == attempt else { return }
            try captured.validate()
            reference = captured
        } catch {
            if captureAttempt == attempt, !Task.isCancelled { captureError = error.localizedDescription }
        }
    }

    private func submit() {
        guard canSubmit else { return }
        submitting = true
        submitError = nil
        Task {
            defer { submitting = false }
            do {
                try await requests.submitCreation(id: requestID, prompt: prompt, reference: reference)
                dismiss()
                openWindow(id: "requests")
            } catch {
                submitError = error.localizedDescription
            }
        }
    }
}
