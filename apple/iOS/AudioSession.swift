import AVFoundation

/// The audio session for calls: voice chat (echo cancellation), Bluetooth
/// headsets and car kits allowed, earpiece unless the speaker is switched on.
///
/// CallKit activates the session for a call (`activated`, `deactivated`);
/// only when it refused the call does the app activate it itself
/// (`activate`). Also plays our ringing while we call, where the call will
/// sound, so the speaker switch works from the start. A teammate's call rings
/// with the system's ringtone, through CallKit.
@MainActor
final class AudioSession {
    private(set) var speakerOn = false
    private var active = false
    /// Activated by the app, not CallKit, so the app deactivates it too.
    private var ownSession = false
    private var player: AVAudioPlayer?
    private var playing: Sound?
    /// What plays once the session is active.
    private var wanted: Sound?

    enum Sound: String {
        /// We're calling: the desktop app's ringing.
        case ringback = "ring1"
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

    /// Sets the session up for a call, before CallKit activates it.
    func prepare() {
        do {
            try AVAudioSession.sharedInstance()
                .setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        } catch {
            print("audio session: setting up failed: \(error)")
        }
    }

    /// Without CallKit: the app activates the session itself.
    func activate() {
        guard !active else { return }
        prepare()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            ownSession = true
            activated()
        } catch {
            print("audio session: activating failed: \(error)")
        }
    }

    /// The session is live: play what waits, keep the speaker as chosen.
    func activated() {
        active = true
        if speakerOn { setSpeaker(true) }
        if let wanted { start(wanted) }
    }

    /// CallKit deactivated the session (the call is over).
    func deactivated() {
        active = false
        stopSound()
        speakerOn = false
    }

    /// The call is over: stop sounds, and give the session back if it's ours.
    func callEnded() {
        stopSound()
        speakerOn = false
        guard ownSession else { return }
        ownSession = false
        active = false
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

    /// Plays `sound` over and over until `stopSound`, once the session is active.
    func play(_ sound: Sound) {
        wanted = sound
        if active { start(sound) }
    }

    func stopSound() {
        wanted = nil
        player?.stop()
        player = nil
        playing = nil
    }

    private func start(_ sound: Sound) {
        guard playing != sound else { return }
        player?.stop()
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

    private func keepSpeaker() {
        guard active, speakerOn else { return }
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
