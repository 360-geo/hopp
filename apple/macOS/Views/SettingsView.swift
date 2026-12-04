import Carbon.HIToolbox
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            AudioSettings().tabItem { Label("Audio", systemImage: "waveform") }
            ScreenShareSettings().tabItem { Label("Screen Share", systemImage: "rectangle.inset.filled.on.rectangle") }
            AppVeilSettings().tabItem { Label("App Veil", systemImage: "eye.slash") }
            TranscriptionSettingsView().tabItem { Label("Transcription", systemImage: "text.quote") }
            ShortcutSettings().tabItem { Label("Shortcuts", systemImage: "keyboard") }
        }
        .frame(width: 520)
        .frame(minHeight: 380)
    }
}

private struct GeneralSettings: View {
    @Environment(MacModel.self) private var model
    @State private var loginItem = LoginItem.status

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Behavior") {
                Toggle("Open Hopp at login", isOn: Binding(
                    get: { loginItem == .enabled || loginItem == .requiresApproval },
                    set: { on in
                        do {
                            try LoginItem.set(on)
                        } catch {
                            model.notice = "Couldn't change opening at login: \(error.localizedDescription)"
                        }
                        loginItem = LoginItem.status
                    }
                ))
                if loginItem == .requiresApproval {
                    HStack {
                        Text("Allow Hopp in System Settings to open it at login.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
                Toggle("Notify me when I'm alone in a call", isOn: $settings.notifyWhenAlone)
                Toggle("Show the Dock icon while viewing a shared screen", isOn: $settings.showDockIconWhileViewing)
                LabeledContent("Permissions") {
                    Button("Check…") { (NSApp.delegate as? AppDelegate)?.showPermissions() }
                }
            }
            Section {
                Toggle("Update automatically", isOn: $settings.automaticUpdates)
                Picker("Channel", selection: $settings.betaUpdates) {
                    Text("Stable").tag(false)
                    Text("Beta").tag(true)
                }
                if model.updater.canCheck {
                    LabeledContent("Hopp \(AppDelegate.version)") {
                        Button("Check Now") { model.updater.checkForUpdates() }
                    }
                }
            } header: {
                Text("Updates")
            } footer: {
                Text("Automatic updates install when you're not in a call.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("Server", text: $settings.server, prompt: Text(defaultServer))
            } header: {
                Text("Advanced")
            } footer: {
                Text("Leave empty for the server this app was built for. Changing it signs you out.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { loginItem = LoginItem.status }
    }

    private var defaultServer: String {
        Bundle.main.object(forInfoDictionaryKey: "HoppServer") as? String ?? "hopp.example.com"
    }
}

private struct AudioSettings: View {
    @Environment(MacModel.self) private var model
    @State private var microphones: [AudioDevice] = []
    @State private var outputs: [AudioDevice] = []

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Microphone") {
                Picker("Input", selection: microphoneChoice) {
                    Text("System default").tag("system")
                    Text("Last used in a call").tag("last")
                    Divider()
                    ForEach(microphoneNames, id: \.self) { name in
                        Text(microphones.contains { $0.name == name } ? name : "\(name) (unavailable)").tag("device:\(name)")
                    }
                }
                Toggle("Adjust my microphone volume automatically", isOn: $settings.autoMicVolume)
                Toggle("Suppress my background noise", isOn: $settings.noiseSuppression)
                Toggle("Start calls muted", isOn: Binding(
                    get: { !settings.startMicOnCall },
                    set: { settings.startMicOnCall = !$0 }
                ))
            }
            Section("Speakers") {
                Picker("Output", selection: Binding(
                    get: { settings.audioOutput ?? "" },
                    set: { settings.audioOutput = $0.isEmpty ? nil : $0 }
                )) {
                    Text("System default").tag("")
                    ForEach(outputs, id: \.name) { Text($0.name).tag($0.name) }
                }
            }
            Section("Camera") {
                Toggle("Turn my camera on when a call starts", isOn: $settings.startCameraOnCall)
                Toggle("Show me a preview before sharing my camera", isOn: $settings.webcamPreview)
            }
        }
        .formStyle(.grouped)
        .task { await loadDevices() }
    }

    private var microphoneNames: [String] {
        var names = microphones.map(\.name)
        if let chosen = model.settings.microphone, !names.contains(chosen) { names.append(chosen) }
        return names
    }

    private var microphoneChoice: Binding<String> {
        Binding(
            get: {
                let s = model.settings
                if let name = s.microphone { return "device:\(name)" }
                return s.useLastUsedMicrophone ? "last" : "system"
            },
            set: { choice in
                let s = model.settings
                if choice.hasPrefix("device:") {
                    s.microphone = String(choice.dropFirst("device:".count))
                    s.useLastUsedMicrophone = false
                } else {
                    s.microphone = nil
                    s.useLastUsedMicrophone = choice == "last"
                }
            }
        )
    }

    private func loadDevices() async {
        if case .audioDeviceList(let list)? = try? await model.core.request(.listAudioDevices) {
            microphones = list
        }
        if case .audioOutputList(let list)? = try? await model.core.request(.listAudioOutputs) {
            outputs = list
        }
    }
}

private struct ScreenShareSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section("Sharing") {
                Picker("Resolution", selection: $settings.screenShareResolution) {
                    ForEach(ScreenShareResolution.allCases) { Text($0.label).tag($0) }
                }
                Picker("Pick by default", selection: $settings.screenSharePickerMode) {
                    Text("Entire display").tag(ScreenSharePickerMode.screen)
                    Text("Single window").tag(ScreenSharePickerMode.window)
                }
                Toggle("Share my Mac's audio when I use headphones", isOn: $settings.shareSystemAudio)
                Toggle("Let my pair control my screen", isOn: $settings.remoteControl)
            }
            Section("While pairing") {
                Toggle("Open links my pair sends me", isOn: $settings.openReceivedLinks)
                Toggle("Keep drawings until I right-click", isOn: $settings.sharerDrawPersist)
            }
        }
        .formStyle(.grouped)
    }
}

private struct AppVeilSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                ForEach($settings.appVeil) { $entry in
                    HStack {
                        Image(nsImage: icon(entry.bundleID))
                            .resizable()
                            .frame(width: 20, height: 20)
                        Toggle(name(entry.bundleID), isOn: $entry.enabled)
                        Button {
                            settings.appVeil.removeAll { $0.bundleID == entry.bundleID }
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                Button("Add an app…") { addApp() }
            } header: {
                Text("Hide these apps when you share your screen")
            } footer: {
                Text("Your pair sees an empty spot where these apps' windows are.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let id = Bundle(url: url)?.bundleIdentifier,
                  !model.settings.appVeil.contains(where: { $0.bundleID == id })
            else { continue }
            model.settings.appVeil.append(.init(bundleID: id, enabled: true))
        }
    }

    private func appURL(_ bundleID: String) -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    private func name(_ bundleID: String) -> String {
        if bundleID == MacSettings.notificationCenter { return "Notifications" }
        guard let url = appURL(bundleID) else { return bundleID }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private func icon(_ bundleID: String) -> NSImage {
        guard let url = appURL(bundleID) else { return NSImage(systemSymbolName: "app", accessibilityDescription: nil)! }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}

private struct TranscriptionSettingsView: View {
    @Environment(MacModel.self) private var model
    @State private var download = ModelDownload()

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                Toggle("Transcribe my calls", isOn: $settings.transcribe)
                    .disabled(!download.isDownloaded)
                Picker("Language", selection: $settings.transcriptionLanguage) {
                    Text("Detect automatically").tag("auto")
                    Text("Nederlands").tag("nl")
                    Text("English").tag("en")
                }
            } footer: {
                Text("Runs on this Mac; nothing leaves it. Both sides of the call are transcribed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Model") {
                LabeledContent("Whisper Turbo") {
                    if download.isDownloaded {
                        Text("Downloaded").foregroundStyle(.secondary)
                    } else if let progress = download.progress {
                        ProgressView(value: progress).frame(width: 140)
                    } else {
                        Button("Download (≈550 MB)") { download.start() }
                    }
                }
                if let error = download.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            Section("Transcripts") {
                LabeledContent("Saved as Markdown, one file per call") {
                    Button("Show in Finder") {
                        let folder = MacModel.transcriptsDirectory
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: download.isDownloaded) { model.syncCoreSettings() }
    }
}

/// Downloads the Whisper model next to where the Tauri app kept it.
@MainActor
@Observable
final class ModelDownload: NSObject, URLSessionDownloadDelegate {
    private(set) var isDownloaded = FileManager.default.fileExists(atPath: MacModel.transcriptionModel.path)
    private(set) var progress: Double?
    private(set) var error: String?
    private static let source = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!

    func start() {
        guard progress == nil else { return }
        error = nil
        progress = 0
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        session.downloadTask(with: Self.source).resume()
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        MainActor.assumeIsolated { progress = fraction }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let target = MacModel.transcriptionModel
        let result: String?
        do {
            let size = (try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int) ?? 0
            guard size > 100_000_000 else { throw CoreError(description: "the download was incomplete") }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)
            result = nil
        } catch {
            result = "Downloading failed: \(error)"
        }
        MainActor.assumeIsolated {
            progress = nil
            self.error = result
            isDownloaded = result == nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        MainActor.assumeIsolated {
            progress = nil
            self.error = "Downloading failed: \(error.localizedDescription)"
        }
    }
}

/// The call's shortcuts, which work in any app during a call.
private struct ShortcutSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        Form {
            Section {
                LabeledContent("Mute or unmute") { ShortcutRecorder(shortcut: $settings.shortcutMic, changed: changed) }
                LabeledContent("Camera on or off") { ShortcutRecorder(shortcut: $settings.shortcutCamera, changed: changed) }
                LabeledContent("Share your screen") {
                    ShortcutRecorder(shortcut: $settings.shortcutScreenShare, changed: changed)
                }
                LabeledContent("Hang up") { ShortcutRecorder(shortcut: $settings.shortcutHangUp, changed: changed) }
            } footer: {
                Text("They work in any app, only during a call. Click one, then press the keys; Esc stops.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func changed() { model.shortcutsChanged() }
}

/// Click, then press the keys: they become the shortcut.
private struct ShortcutRecorder: View {
    @Binding var shortcut: String
    let changed: () -> Void
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                recording ? stop() : start()
            } label: {
                Text(recording ? "Press keys…" : shortcut.isEmpty ? "None" : HotKeys.display(shortcut))
                    .frame(minWidth: 90)
            }
            if !shortcut.isEmpty, !recording {
                Button {
                    shortcut = ""
                    changed()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("No shortcut")
            }
        }
        .onDisappear(perform: stop)
    }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if Int(event.keyCode) == kVK_Escape {
                stop()
            } else if let text = HotKeys.describe(event) {
                shortcut = text
                changed()
                stop()
            }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recording = false
    }
}
