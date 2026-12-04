import AVFoundation

/// The desktop app's sounds, from `tauri/src-tauri/resources/sounds`.
@MainActor
final class Sounds {
    enum Sound: String {
        /// We're calling and their apps ring.
        case ringing = "ring1"
        /// A teammate calls us.
        case incomingCall = "incoming-call"
        /// The other side picked up, or someone joined.
        case callAccepted = "bubble-pop"
        /// Declined, offline or busy.
        case unavailable = "rejected"
        case participantLeft = "participant-left"
        /// Our call or ringing is over.
        case callEnded = "call-ended"
    }

    private var players: [Sound: AVAudioPlayer] = [:]

    /// Plays `sound` once, or over and over until `stop`.
    func play(_ sound: Sound, looping: Bool = false) {
        guard let player = player(sound) else { return }
        player.numberOfLoops = looping ? -1 : 0
        player.currentTime = 0
        player.play()
    }

    func stop(_ sound: Sound) {
        players[sound]?.stop()
    }

    private func player(_ sound: Sound) -> AVAudioPlayer? {
        if let player = players[sound] { return player }
        guard let url = Bundle.main.url(forResource: sound.rawValue, withExtension: "mp3"),
              let player = try? AVAudioPlayer(contentsOf: url)
        else {
            print("sounds: no \(sound.rawValue)")
            return nil
        }
        player.prepareToPlay()
        players[sound] = player
        return player
    }
}
