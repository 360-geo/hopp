import AVFoundation

/// The audio session for calls: voice chat (echo cancellation), Bluetooth
/// headsets and car kits allowed, earpiece unless the speaker is switched on.
/// Also plays the ringing: ours while we call (where the call will sound, so
/// the speaker switch works from the start), theirs on the speaker when a
/// teammate calls (quiet with the ring/silent switch, like a ringtone).
@MainActor
final class AudioSession {
    private(set) var speakerOn = false
    private var state = State.off
    private var player: AVAudioPlayer?
    private var playing: Sound?

    private enum State { case off, ringtone, call }

    enum Sound: String {
        /// We're calling: the desktop app's ringing.
        case ringback = "ring1"
        /// A teammate is calling us.
        case incoming = "incoming-call"
    }

    init() {
        // Setting the category again (as the call's audio does when it
        // starts) can drop the speaker, though the switch still says on.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard raw.flatMap(AVAudioSession.RouteChangeReason.init) == .categoryChange else { return }
            MainActor.assumeIsolated { self?.keepSpeaker() }
        }
    }

    /// The call's session, for calling out and for talking.
    func activate() {
        guard state != .call else { return }
        stopSound() // their ringing, when we pick up
        configure(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        state = .call
        if speakerOn { setSpeaker(true) }
    }

    /// A teammate is calling: their ringing on the speaker.
    func ring() {
        guard state == .off else { return }
        configure(.soloAmbient, mode: .default, options: [])
        state = .ringtone
        play(.incoming)
    }

    func deactivate() {
        stopSound()
        guard state != .off else { return }
        state = .off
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

    /// Plays `sound` over and over until `stopSound`.
    func play(_ sound: Sound) {
        guard playing != sound else { return }
        stopSound()
        guard let url = Bundle.main.url(forResource: sound.rawValue, withExtension: "mp3") else {
            print("audio session: no sound \(sound.rawValue)")
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.play()
            self.player = player
            playing = sound
        } catch {
            print("audio session: playing \(sound.rawValue) failed: \(error)")
        }
    }

    func stopSound() {
        player?.stop()
        player = nil
        playing = nil
    }

    private func configure(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(category, mode: mode, options: options)
            try session.setActive(true)
        } catch {
            print("audio session: activating failed: \(error)")
        }
    }

    private func keepSpeaker() {
        guard state == .call, speakerOn else { return }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if !outputs.contains(where: { $0.portType == .builtInSpeaker }) {
            setSpeaker(true)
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
