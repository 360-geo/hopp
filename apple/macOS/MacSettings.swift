import Foundation
import Observation

/// The user's settings, kept in UserDefaults. The first launch takes them
/// over from the Tauri app's `app_state.json`, sign-in token included.
@MainActor
@Observable
final class MacSettings {
    private let defaults = UserDefaults.standard

    /// The backend's host; empty uses the one the app was built for.
    var server: String { didSet { save(server, "server") } }

    // Calls
    var startMicOnCall: Bool { didSet { save(startMicOnCall, "startMicOnCall") } }
    var startCameraOnCall: Bool { didSet { save(startCameraOnCall, "startCameraOnCall") } }
    var notifyWhenAlone: Bool { didSet { save(notifyWhenAlone, "notifyWhenAlone") } }
    var showDockIconWhileViewing: Bool { didSet { save(showDockIconWhileViewing, "showDockIconWhileViewing") } }

    // Audio
    /// The microphone for calls; nil follows the system default (also mid-call),
    /// unless `useLastUsedMicrophone`.
    var microphone: String? { didSet { save(microphone, "microphone") } }
    var useLastUsedMicrophone: Bool { didSet { save(useLastUsedMicrophone, "useLastUsedMicrophone") } }
    var lastUsedMicrophone: String? { didSet { save(lastUsedMicrophone, "lastUsedMicrophone") } }
    /// The speakers or headphones; nil follows the system default.
    var audioOutput: String? { didSet { save(audioOutput, "audioOutput") } }
    var autoMicVolume: Bool { didSet { save(autoMicVolume, "autoMicVolume") } }
    var noiseSuppression: Bool { didSet { save(noiseSuppression, "noiseSuppression") } }

    // Camera
    var webcamPreview: Bool { didSet { save(webcamPreview, "webcamPreview") } }
    var lastUsedCamera: String? { didSet { save(lastUsedCamera, "lastUsedCamera") } }

    // Screen share
    var screenShareResolution: ScreenShareResolution {
        didSet { save(screenShareResolution.rawValue, "screenShareResolution") }
    }
    var screenSharePickerMode: ScreenSharePickerMode {
        didSet { save(screenSharePickerMode.rawValue, "screenSharePickerMode") }
    }
    var shareSystemAudio: Bool { didSet { save(shareSystemAudio, "shareSystemAudio") } }
    var remoteControl: Bool { didSet { save(remoteControl, "remoteControl") } }
    var openReceivedLinks: Bool { didSet { save(openReceivedLinks, "openReceivedLinks") } }
    var sharerDrawPersist: Bool { didSet { save(sharerDrawPersist, "sharerDrawPersist") } }
    var controllerDrawPersist: Bool { didSet { save(controllerDrawPersist, "controllerDrawPersist") } }
    var lastMode: StoredMode? {
        didSet {
            let data = lastMode.flatMap { try? JSONSerialization.data(withJSONObject: $0.json) }
            defaults.set(data, forKey: "lastMode")
        }
    }

    /// Apps hidden from the screen share, by bundle id.
    var appVeil: [AppVeilEntry] {
        didSet { defaults.set(appVeil.map { ["bundleID": $0.bundleID, "enabled": $0.enabled] }, forKey: "appVeil") }
    }

    // Transcription
    var transcribe: Bool { didSet { save(transcribe, "transcribe") } }
    /// A Whisper language code, or "auto".
    var transcriptionLanguage: String { didSet { save(transcriptionLanguage, "transcriptionLanguage") } }

    // Updates
    var automaticUpdates: Bool { didSet { save(automaticUpdates, "automaticUpdates") } }
    var betaUpdates: Bool { didSet { save(betaUpdates, "betaUpdates") } }

    // Shortcuts, as "Cmd+Shift+A"; registered during calls.
    var shortcutMic: String { didSet { save(shortcutMic, "shortcutMic") } }
    var shortcutCamera: String { didSet { save(shortcutCamera, "shortcutCamera") } }
    var shortcutScreenShare: String { didSet { save(shortcutScreenShare, "shortcutScreenShare") } }
    var shortcutHangUp: String { didSet { save(shortcutHangUp, "shortcutHangUp") } }

    struct AppVeilEntry: Hashable, Identifiable {
        var bundleID: String
        var enabled: Bool
        var id: String { bundleID }
    }

    static let notificationCenter = "com.apple.notificationcenterui"

    init() {
        Self.takeOverDesktopSettings()
        let d = UserDefaults.standard
        server = d.string(forKey: "server") ?? ""
        startMicOnCall = d.object(forKey: "startMicOnCall") as? Bool ?? true
        startCameraOnCall = d.object(forKey: "startCameraOnCall") as? Bool ?? false
        notifyWhenAlone = d.object(forKey: "notifyWhenAlone") as? Bool ?? true
        showDockIconWhileViewing = d.object(forKey: "showDockIconWhileViewing") as? Bool ?? true
        microphone = d.string(forKey: "microphone")
        useLastUsedMicrophone = d.bool(forKey: "useLastUsedMicrophone")
        lastUsedMicrophone = d.string(forKey: "lastUsedMicrophone")
        audioOutput = d.string(forKey: "audioOutput")
        autoMicVolume = d.object(forKey: "autoMicVolume") as? Bool ?? true
        noiseSuppression = d.object(forKey: "noiseSuppression") as? Bool ?? true
        webcamPreview = d.object(forKey: "webcamPreview") as? Bool ?? true
        lastUsedCamera = d.string(forKey: "lastUsedCamera")
        screenShareResolution = d.string(forKey: "screenShareResolution")
            .flatMap(ScreenShareResolution.init(rawValue:)) ?? .p4K
        screenSharePickerMode = d.string(forKey: "screenSharePickerMode")
            .flatMap(ScreenSharePickerMode.init(rawValue:)) ?? .screen
        shareSystemAudio = d.bool(forKey: "shareSystemAudio")
        remoteControl = d.object(forKey: "remoteControl") as? Bool ?? true
        openReceivedLinks = d.object(forKey: "openReceivedLinks") as? Bool ?? true
        sharerDrawPersist = d.bool(forKey: "sharerDrawPersist")
        controllerDrawPersist = d.bool(forKey: "controllerDrawPersist")
        lastMode = (d.data(forKey: "lastMode"))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .map(StoredMode.init(json:))
        appVeil = (d.array(forKey: "appVeil") as? [[String: Any]])?.compactMap { entry in
            guard let id = entry["bundleID"] as? String else { return nil }
            return AppVeilEntry(bundleID: id, enabled: entry["enabled"] as? Bool ?? true)
        } ?? [AppVeilEntry(bundleID: Self.notificationCenter, enabled: false)]
        transcribe = d.bool(forKey: "transcribe")
        transcriptionLanguage = d.string(forKey: "transcriptionLanguage") ?? "auto"
        automaticUpdates = d.object(forKey: "automaticUpdates") as? Bool ?? true
        betaUpdates = d.bool(forKey: "betaUpdates")
        shortcutMic = d.string(forKey: "shortcutMic") ?? "Cmd+Shift+A"
        shortcutCamera = d.string(forKey: "shortcutCamera") ?? "Cmd+Shift+V"
        shortcutScreenShare = d.string(forKey: "shortcutScreenShare") ?? "Cmd+Shift+S"
        shortcutHangUp = d.string(forKey: "shortcutHangUp") ?? "Cmd+Shift+W"
    }

    /// The microphone to start a call with; "" follows the system default.
    func microphoneForCall(available: [AudioDevice]) -> String {
        let names = Set(available.map(\.name))
        if let microphone, names.contains(microphone) { return microphone }
        if microphone == nil, useLastUsedMicrophone, let last = lastUsedMicrophone, names.contains(last) {
            return last
        }
        return ""
    }

    private func save(_ value: Any?, _ key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    // MARK: Taking over from the Tauri app

    /// The Tauri app's state, next to which the new app keeps its own data.
    nonisolated static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nl.360geo.hopp", isDirectory: true)
    }

    /// Once: the Tauri app's settings and token, so updating keeps the user
    /// signed in and their choices. The file stays, unchanged.
    private static func takeOverDesktopSettings() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "tookOverDesktopSettings") else { return }
        d.set(true, forKey: "tookOverDesktopSettings")
        let file = supportDirectory.appendingPathComponent("app_state.json")
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }

        if Keychain.token == nil, let token = state["user_jwt"] as? String, !token.isEmpty {
            Keychain.token = token
        }
        func copy(_ value: Any?, to key: String) {
            guard let value, !(value is NSNull) else { return }
            d.set(value, forKey: key)
        }
        copy(state["last_used_mic"], to: "lastUsedMicrophone")
        copy(state["last_used_camera"], to: "lastUsedCamera")
        copy(state["sharer_draw_persist"] ?? state["drawing_permanent"], to: "sharerDrawPersist")
        copy(state["controller_draw_persist"], to: "controllerDrawPersist")
        if let mode = state["last_mode"] as? [String: Any],
           let modeData = try? JSONSerialization.data(withJSONObject: mode) {
            d.set(modeData, forKey: "lastMode")
        }
        guard let settings = state["user_settings"] as? [String: Any] else { return }
        copy(settings["hopp_server_url"], to: "server")
        copy(settings["start_mic_on_call"], to: "startMicOnCall")
        copy(settings["start_camera_on_call"], to: "startCameraOnCall")
        copy(settings["notify_when_alone"], to: "notifyWhenAlone")
        copy(settings["show_dock_icon_in_call"], to: "showDockIconWhileViewing")
        copy(settings["default_mic"], to: "microphone")
        copy(settings["use_last_used_mic"], to: "useLastUsedMicrophone")
        copy(settings["audio_output"], to: "audioOutput")
        copy(settings["auto_mic_volume"], to: "autoMicVolume")
        copy(settings["noise_cancellation_enabled"], to: "noiseSuppression")
        copy(settings["webcam_preview"], to: "webcamPreview")
        copy(settings["screen_share_resolution"], to: "screenShareResolution")
        copy(settings["screen_share_picker_mode"], to: "screenSharePickerMode")
        copy(settings["share_system_audio"], to: "shareSystemAudio")
        copy(settings["remote_control_enabled"], to: "remoteControl")
        copy(settings["open_received_links"], to: "openReceivedLinks")
        copy(settings["transcription_enabled"], to: "transcribe")
        copy(settings["transcription_language"], to: "transcriptionLanguage")
        copy(settings["auto_update_enabled"], to: "automaticUpdates")
        if let channel = settings["update_channel"] as? String { d.set(channel == "beta", forKey: "betaUpdates") }
        copy(settings["shortcut_toggle_mic"], to: "shortcutMic")
        copy(settings["shortcut_toggle_camera"], to: "shortcutCamera")
        copy(settings["shortcut_toggle_screenshare"], to: "shortcutScreenShare")
        copy(settings["shortcut_end_call"], to: "shortcutHangUp")
        if let apps = settings["app_veil_applications"] as? [[String: Any]] {
            d.set(apps.compactMap { app -> [String: Any]? in
                guard let id = app["bundle_id"] as? String else { return nil }
                return ["bundleID": id, "enabled": app["enabled"] as? Bool ?? true]
            }, forKey: "appVeil")
        }
    }
}
