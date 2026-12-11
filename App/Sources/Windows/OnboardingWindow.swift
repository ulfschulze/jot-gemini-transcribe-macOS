// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import ApplicationServices
import AVFoundation
import Combine
import CoreAudio
import SwiftUI
import JotCore

/// Compact one-page setup checklist shown until API key + Microphone +
/// Accessibility are configured (or reopened via `jot://onboarding`).
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let onClosed: () -> Void

    init(onFinished: @escaping () -> Void, onClosed: @escaping () -> Void) {
        self.onClosed = onClosed
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 500),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Jot Setup"
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.center()
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: SetupChecklistView(onFinished: onFinished))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        onClosed()
    }
}

private struct SetupChecklistView: View {
    let onFinished: () -> Void

    @State private var apiKey = ""
    @State private var keyStored = KeychainStore.loadAPIKey() != nil
    @State private var keyNote: String?
    @State private var validating = false
    @State private var micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var axGranted = AXIsProcessTrusted()
    @State private var inputs: [AudioInputDevices.Device] = AudioInputDevices.list()
    @State private var selectedInput: AudioDeviceID? = AudioInputDevices.currentDefaultID()

    private let poll = Timer.publish(every: 0.75, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: JotUI.Spacing.m) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Set up Jot")
                    .font(JotUI.TypeScale.headline())
                Text("Hold fn to dictate, tap Space while holding for hands-free, Esc to cancel.")
                    .font(JotUI.TypeScale.body())
                    .foregroundStyle(JotUI.Colors.onSurfaceVariant)
            }

            Form {
                Section("1. Gemini API key") {
                    HStack {
                        SecureField("Paste your Gemini API key", text: $apiKey,
                                    prompt: Text(keyStored ? "•••••••• (stored in Keychain)" : "AIza…"))
                            .font(JotUI.TypeScale.code)
                        Button(validating ? "Checking…" : "Save") { saveKey() }
                            .disabled(validating || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let keyNote {
                        Text(keyNote)
                            .font(JotUI.TypeScale.labelSmall())
                            .foregroundStyle(keyStored ? JotUI.Colors.success : JotUI.Colors.error)
                    }
                    Link("Get a key in Google AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
                        .font(JotUI.TypeScale.labelSmall())
                }

                Section("2. Permissions") {
                    HStack {
                        Label("Microphone", systemImage: micGranted ? "checkmark.circle.fill" : "mic.fill")
                            .foregroundStyle(micGranted ? JotUI.Colors.success : .primary)
                        Spacer()
                        if !micGranted {
                            Button("Allow") { requestMic() }
                        }
                    }
                    if micGranted, !inputs.isEmpty {
                        Picker("Input device", selection: Binding(
                            get: { selectedInput ?? inputs.first?.id ?? 0 },
                            set: { newID in
                                selectedInput = newID
                                AudioInputDevices.setDefault(id: newID)
                            }
                        )) {
                            ForEach(inputs) { device in
                                Text(device.name).tag(device.id)
                            }
                        }
                    }
                    HStack {
                        Label("Accessibility", systemImage: axGranted ? "checkmark.circle.fill" : "accessibility")
                            .foregroundStyle(axGranted ? JotUI.Colors.success : .primary)
                        Spacer()
                        if !axGranted {
                            Button("Open Settings") { openAccessibility() }
                        }
                    }
                }

                Section("3. macOS Keyboard tip") {
                    HStack {
                        Text("Set Press 🌐 key to → Do Nothing so fn doesn't open Emoji.")
                            .font(JotUI.TypeScale.label())
                            .foregroundStyle(JotUI.Colors.onSurfaceVariant)
                        Spacer()
                        Button("Keyboard…") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(micGranted && axGranted ? "Done" : "Continue later") {
                    onFinished()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(JotUI.Spacing.l)
        .onReceive(poll) { _ in refreshStatus() }
        .onReceive(NotificationCenter.default.publisher(for: .jotDefaultInputChanged).receive(on: RunLoop.main)) { _ in
            inputs = AudioInputDevices.list()
            selectedInput = AudioInputDevices.currentDefaultID()
        }
    }

    private func refreshStatus() {
        let wasAx = axGranted
        micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        axGranted = AXIsProcessTrusted()
        keyStored = KeychainStore.loadAPIKey() != nil
        if axGranted, !wasAx {
            NotificationCenter.default.post(name: .gtSettingDidChange, object: "accessibility")
        }
    }

    private func requestMic() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in
                    micGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                    inputs = AudioInputDevices.list()
                    selectedInput = AudioInputDevices.currentDefaultID()
                }
            }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func saveKey() {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        validating = true
        keyNote = nil
        Task {
            let client = GeminiClient(apiKey: { trimmed })
            let check = await client.validateKey(endpoint: SettingsStore().geminiConfig.endpoint)
            validating = false
            switch check {
            case .valid, .unreachable:
                if KeychainStore.saveAPIKey(trimmed) {
                    apiKey = ""
                    keyStored = true
                    keyNote = check == .valid ? "Key verified and saved." : "Saved offline — will verify on first dictation."
                } else {
                    keyNote = "Couldn't save key to Keychain."
                }
            case .rejected(let detail):
                keyNote = detail ?? "API key was rejected by Gemini."
            }
        }
    }
}
