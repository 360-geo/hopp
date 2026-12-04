import AVFoundation

/// The audio session for calls: voice chat (echo cancellation), Bluetooth
/// headsets and car kits allowed, earpiece unless the speaker is switched on.
@MainActor
final class AudioSession {
    private(set) var speakerOn = false
    private var active = false

    func activate() {
        guard !active else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
            try session.setActive(true)
            active = true
        } catch {
            print("audio session: activating failed: \(error)")
        }
    }

    func deactivate() {
        guard active else { return }
        active = false
        speakerOn = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func setSpeaker(_ on: Bool) {
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
            speakerOn = on
        } catch {
            print("audio session: switching the speaker failed: \(error)")
        }
    }

    /// Asks for the microphone the first time; false if the user said no.
    static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }
}
