import Foundation

/// A message between the app and hopp_core, the process that runs a call's
/// media (microphone, speakers, screen share, camera, remote control,
/// drawing, transcription) and its windows.
///
/// Mirrors `enum Message` in `core/socket_lib/src/lib.rs`, which serde
/// writes externally tagged: a variant without data is its name as a JSON
/// string (`"CallEnd"`), one with data an object with its name as the only
/// key (`{"MuteAudio":…}`). Only the variants the app uses are here; the
/// rest decode as `other`.
enum CoreMessage {
    // MARK: App → core

    case ping
    case livekitServerURL(String)
    case callStart(CallStart)
    case callEnd
    case muteAudio
    case unmuteAudio
    case toggleMic
    /// Opens hopp_core's screen picker, which starts the share.
    case getAvailableContent
    case stopScreenshare
    case controllerCursorEnabled(Bool)
    case listAudioDevices
    case listAudioOutputs
    case setAudioOutput(String?)
    case startAudioCapture(deviceName: String)
    case listCameras
    case startCamera(deviceName: String?)
    case stopCamera
    /// The answer to `queryPreferredCamera`.
    case preferredCamera(String?)
    case setNoiseSuppression(Bool)
    /// Whether hopp_core shows a Dock icon, and so is in Cmd-Tab, while a
    /// teammate's shared screen is shown.
    case setDockIconWhileViewing(Bool)
    case setWebcamPreview(Bool)
    case setShareSystemAudio(Bool)
    case setTranscription(TranscriptionSettings?)
    case setScreenShareResolution(ScreenShareResolution)
    case setScreenSharePickerMode(ScreenSharePickerMode)
    case setAppVeilBundleIDs([String])
    case sharerDrawPersistChanged(Bool)
    case controllerDrawPersistChanged(Bool)
    /// The interaction mode for screen shares, as hopp_core reported it last.
    case lastModeChanged(StoredMode)
    case drawingEnabled(permanent: Bool)
    case openScreenShareWindow
    case openStatsWindow
    case bringWindowsToFront

    // MARK: Core → app: answers

    case callStartResult(Result<Void, CoreError>)
    case audioDeviceList([AudioDevice])
    case audioOutputList([AudioDevice])
    case startAudioCaptureResult(Result<Void, CoreError>)
    case cameraList([CameraDevice])
    case startCameraResult(Result<Void, CoreError>)
    case bringWindowsToFrontResult(Bool)

    // MARK: Core → app: events

    case queryPreferredCamera
    case participantsSnapshot([CoreParticipant])
    /// The call ended in hopp_core: its own hang-up button, or the room closed.
    case callEnded
    /// Our other device joined the call and took it over. `callEnded` follows.
    case callMovedElsewhere
    /// A teammate removed us from the call. `callEnded` follows.
    case removedFromCall
    case roomConnectionFailed(String)
    case startScreenShareResult(Result<Void, CoreError>)
    case appVeilFailed(String)
    case cameraFailed(String)
    case activeMicChanged(String)
    case activeCameraChanged(String)
    case linkReceived(url: String, senderName: String)
    case drawingDisabled
    case drawingToggleRequested
    case screenShareWindowShown(Bool)
    case exitRequested
    case microphoneAudioLevel(Float)
    case other(String)

    /// The answer this request waits for, if it waits for one.
    var expectedResponse: String? {
        switch self {
        case .callStart: "CallStartResult"
        case .listAudioDevices: "AudioDeviceList"
        case .listAudioOutputs: "AudioOutputList"
        case .startAudioCapture: "StartAudioCaptureResult"
        case .listCameras: "CameraList"
        case .startCamera: "StartCameraResult"
        case .bringWindowsToFront: "BringWindowsToFrontResult"
        default: nil
        }
    }

    /// Answers to requests (`Message::is_response`), which go to whoever
    /// waits for them rather than to the event handler.
    static let responses: Set<String> = [
        "CallStartResult", "AudioDeviceList", "AudioOutputList", "StartAudioCaptureResult",
        "CameraList", "StartCameraResult", "BringWindowsToFrontResult", "PreferredCamera",
    ]
}

struct CoreError: Error, CustomStringConvertible {
    let description: String
}

struct CallStart {
    var audioToken: String
    var videoToken: String
    /// Empty follows the system's default input, also when it changes mid-call.
    var audioDeviceName: String
    var startMicOn: Bool
    var startCameraOn: Bool
}

struct TranscriptionSettings: Equatable {
    var modelPath: String
    var transcriptsDirectory: String
    /// A Whisper language code, or "auto".
    var language: String
}

enum ScreenShareResolution: String, CaseIterable, Identifiable {
    case p1080 = "P1080"
    case p1440 = "P1440"
    case p4K = "P4K"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .p1080: "1080p"
        case .p1440: "1440p"
        case .p4K: "4K"
        }
    }
}

enum ScreenSharePickerMode: String, CaseIterable, Identifiable {
    case screen = "Screen"
    case window = "Window"

    var id: String { rawValue }
}

/// How the user last worked in someone's shared screen; hopp_core restores it.
/// Kept as the JSON hopp_core sent (`{"type":"Draw","permanent":true}`).
struct StoredMode: Equatable {
    var json: [String: Any]

    static func == (a: StoredMode, b: StoredMode) -> Bool {
        NSDictionary(dictionary: a.json).isEqual(to: b.json)
    }
}

struct AudioDevice: Hashable {
    var name: String
    var isDefault: Bool
}

struct CameraDevice: Hashable {
    var name: String
    var id: String
    var isDefault: Bool
}

struct CoreParticipant: Equatable {
    /// `room:<room>:<user>:audio`; our own participant's contains "local".
    var identity: String
    var name: String
    var connected: Bool
    var muted: Bool
    var hasCamera: Bool
    var isScreensharing: Bool
    /// Little or nothing comes through, from them or (our own) from us.
    var badConnection: Bool

    var isLocal: Bool { identity.contains("local") }
    /// The user id in a LiveKit identity (`room:<room>:<user>:<kind>`).
    var userID: String? {
        let parts = identity.split(separator: ":")
        return parts.count > 2 ? String(parts[2]) : nil
    }
}

// MARK: - JSON

extension CoreMessage {
    /// The message as serde writes it.
    func encoded() throws -> Data {
        let value: Any
        switch self {
        case .ping: value = "Ping"
        case .livekitServerURL(let url): value = ["LivekitServerUrl": url]
        case .callStart(let start):
            value = ["CallStart": [
                "audio_token": start.audioToken,
                "video_token": start.videoToken,
                "audio_device_name": start.audioDeviceName,
                "start_mic_on_call": start.startMicOn,
                "start_camera_on_call": start.startCameraOn,
            ]]
        case .callEnd: value = "CallEnd"
        case .muteAudio: value = "MuteAudio"
        case .unmuteAudio: value = "UnmuteAudio"
        case .toggleMic: value = "ToggleMic"
        case .getAvailableContent: value = "GetAvailableContent"
        case .stopScreenshare: value = "StopScreenshare"
        case .controllerCursorEnabled(let on): value = ["ControllerCursorEnabled": on]
        case .listAudioDevices: value = "ListAudioDevices"
        case .listAudioOutputs: value = "ListAudioOutputs"
        case .setAudioOutput(let name): value = ["SetAudioOutput": Self.nullable(name)]
        case .startAudioCapture(let name): value = ["StartAudioCapture": ["device_name": name]]
        case .listCameras: value = "ListCameras"
        case .startCamera(let name): value = ["StartCamera": ["device_name": Self.nullable(name)]]
        case .stopCamera: value = "StopCamera"
        case .preferredCamera(let name): value = ["PreferredCamera": Self.nullable(name)]
        case .setNoiseSuppression(let on): value = ["SetNoiseSuppression": on]
        case .setDockIconWhileViewing(let on): value = ["SetDockIconWhileViewing": on]
        case .setWebcamPreview(let on): value = ["SetWebcamPreview": on]
        case .setShareSystemAudio(let on): value = ["SetShareSystemAudio": on]
        case .setTranscription(let settings):
            value = ["SetTranscription": settings.map { [
                "model_path": $0.modelPath,
                "transcripts_dir": $0.transcriptsDirectory,
                "language": $0.language,
            ] as Any } ?? NSNull()]
        case .setScreenShareResolution(let resolution): value = ["SetScreenShareResolution": resolution.rawValue]
        case .setScreenSharePickerMode(let mode): value = ["SetScreenSharePickerMode": mode.rawValue]
        case .setAppVeilBundleIDs(let ids): value = ["SetAppVeilBundleIds": ids]
        case .sharerDrawPersistChanged(let on): value = ["SharerDrawPersistChanged": on]
        case .controllerDrawPersistChanged(let on): value = ["ControllerDrawPersistChanged": on]
        case .lastModeChanged(let mode): value = ["LastModeChanged": mode.json]
        case .drawingEnabled(let permanent): value = ["DrawingEnabled": ["permanent": permanent]]
        case .openScreenShareWindow: value = "OpenScreenShareWindow"
        case .openStatsWindow: value = "OpenStatsWindow"
        case .bringWindowsToFront: value = "BringWindowsToFront"
        default:
            throw CoreError(description: "the app doesn't send \(self)")
        }
        return try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
    }

    private static func nullable(_ value: String?) -> Any {
        value.map { $0 as Any } ?? NSNull()
    }

    /// The variant's name, as serde tags it.
    static func name(of data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else { return nil }
        if let name = json as? String { return name }
        return (json as? [String: Any])?.keys.first
    }

    init(json data: Data) throws {
        let json = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        if let name = json as? String {
            self = Self.unit(name)
            return
        }
        guard let object = json as? [String: Any], object.count == 1, let (name, payload) = object.first else {
            throw CoreError(description: "not a core message")
        }
        self = Self.with(name, payload)
    }

    private static func unit(_ name: String) -> CoreMessage {
        switch name {
        case "QueryPreferredCamera": .queryPreferredCamera
        case "CallEnded": .callEnded
        case "CallMovedElsewhere": .callMovedElsewhere
        case "RemovedFromCall": .removedFromCall
        case "DrawingDisabled": .drawingDisabled
        case "DrawingToggleRequested": .drawingToggleRequested
        case "ExitRequested": .exitRequested
        default: .other(name)
        }
    }

    private static func with(_ name: String, _ payload: Any) -> CoreMessage {
        switch name {
        case "CallStartResult": return .callStartResult(result(payload))
        case "StartAudioCaptureResult": return .startAudioCaptureResult(result(payload))
        case "StartCameraResult": return .startCameraResult(result(payload))
        case "StartScreenShareResult": return .startScreenShareResult(result(payload))
        case "AudioDeviceList": return .audioDeviceList(audioDevices(payload))
        case "AudioOutputList": return .audioOutputList(audioDevices(payload))
        case "CameraList":
            let cameras = (payload as? [[String: Any]] ?? []).map {
                CameraDevice(
                    name: $0["name"] as? String ?? "",
                    id: $0["id"] as? String ?? "",
                    isDefault: $0["default"] as? Bool ?? false
                )
            }
            return .cameraList(cameras)
        case "BringWindowsToFrontResult": return .bringWindowsToFrontResult(payload as? Bool ?? false)
        case "ParticipantsSnapshot":
            let participants = (payload as? [[String: Any]] ?? []).map {
                CoreParticipant(
                    identity: $0["identity"] as? String ?? "",
                    name: $0["name"] as? String ?? "",
                    connected: $0["connected"] as? Bool ?? false,
                    muted: $0["muted"] as? Bool ?? false,
                    hasCamera: $0["has_camera"] as? Bool ?? false,
                    isScreensharing: $0["is_screensharing"] as? Bool ?? false,
                    badConnection: $0["bad_connection"] as? Bool ?? false
                )
            }
            return .participantsSnapshot(participants)
        case "RoomConnectionFailed": return .roomConnectionFailed(payload as? String ?? "")
        case "AppVeilFailed": return .appVeilFailed(payload as? String ?? "")
        case "CameraFailed": return .cameraFailed(payload as? String ?? "")
        case "ActiveMicChanged": return .activeMicChanged(payload as? String ?? "")
        case "ActiveCameraChanged": return .activeCameraChanged(payload as? String ?? "")
        case "LinkReceived":
            let link = payload as? [String: Any] ?? [:]
            return .linkReceived(url: link["url"] as? String ?? "", senderName: link["sender_name"] as? String ?? "")
        case "ScreenShareWindowShown": return .screenShareWindowShown(payload as? Bool ?? false)
        case "MicrophoneAudioLevel": return .microphoneAudioLevel((payload as? NSNumber)?.floatValue ?? 0)
        case "ControllerDrawPersistChanged": return .controllerDrawPersistChanged(payload as? Bool ?? false)
        case "SharerDrawPersistChanged": return .sharerDrawPersistChanged(payload as? Bool ?? false)
        case "LastModeChanged":
            guard let json = payload as? [String: Any] else { return .other(name) }
            return .lastModeChanged(StoredMode(json: json))
        default: return .other(name)
        }
    }

    /// serde's `Result<(), String>`: `{"Ok":null}` or `{"Err":"…"}`.
    private static func result(_ payload: Any) -> Result<Void, CoreError> {
        if let object = payload as? [String: Any], let message = object["Err"] {
            return .failure(CoreError(description: message as? String ?? "\(message)"))
        }
        return .success(())
    }

    private static func audioDevices(_ payload: Any) -> [AudioDevice] {
        (payload as? [[String: Any]] ?? []).map {
            AudioDevice(name: $0["name"] as? String ?? "", isDefault: $0["default"] as? Bool ?? false)
        }
    }
}
