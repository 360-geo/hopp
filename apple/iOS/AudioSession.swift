import AVFoundation
import Observation

/// Where a call sounds, with the microphone that goes with it: the iPhone
/// (or wired headphones), its speaker, or a device such as AirPods or a car.
struct AudioRoute: Hashable, Identifiable {
    enum Kind: Hashable {
        /// No override: the earpiece and the iPhone's microphone, or wired
        /// headphones while they're in.
        case builtIn
        case speaker
        /// A microphone the iPhone can use, with its output: AirPods,
        /// Bluetooth hands-free, CarPlay, a headset.
        case device
    }

    let kind: Kind
    /// The device's input port, for a device.
    let uid: String
    /// What the menu shows: the device's own name.
    let name: String
    /// Under the call's button: short.
    let caption: String
    let systemImage: String
    var id: String { uid }

    static let iPhone = AudioRoute(kind: .builtIn, uid: "builtIn", name: "iPhone", caption: "iPhone", systemImage: "iphone")
    static let speaker = AudioRoute(
        kind: .speaker, uid: "speaker", name: "Speaker", caption: "Speaker", systemImage: "speaker.wave.2.fill"
    )

    /// Wired headphones without a microphone: in place of the iPhone.
    static func headphones(_ output: AVAudioSessionPortDescription) -> AudioRoute {
        AudioRoute(kind: .builtIn, uid: "builtIn", name: output.portName, caption: "Headphones", systemImage: "headphones")
    }

    static func device(_ port: AVAudioSessionPortDescription) -> AudioRoute {
        let name = port.portName
        let (caption, image): (String, String) = switch port.portType {
        case .carAudio: ("CarPlay", "car.fill")
        case .headsetMic: ("Headset", "headphones")
        case .usbAudio: ("USB audio", "cable.connector")
        default:
            if name.contains("AirPods Max") { ("AirPods", "airpodsmax") }
            else if name.contains("AirPods Pro") { ("AirPods", "airpodspro") }
            else if name.contains("AirPods") { ("AirPods", "airpods") }
            else { ("Bluetooth", "headphones") }
        }
        return AudioRoute(kind: .device, uid: port.uid, name: name, caption: caption, systemImage: image)
    }
}

/// The audio session for calls: voice chat (echo cancellation), Bluetooth
/// headsets and car kits allowed. The call sounds where `route` says: iOS
/// picks a device that connects, and the user can pick another (`choose`).
///
/// CallKit activates the session for a call (`activated`, `deactivated`);
/// only when it refused the call does the app activate it itself
/// (`activate`). Also plays our ringing while we call, where the call will
/// sound, so the speaker switch works from the start. A teammate's call rings
/// with the system's ringtone, through CallKit.
@MainActor
@Observable
final class AudioSession {
    /// Where the call sounds now.
    private(set) var route: AudioRoute = .iPhone
    /// Where it can: the iPhone, its speaker, and the devices connected.
    private(set) var routes: [AudioRoute] = [.iPhone, .speaker]
    /// The user's pick, until a device connects: set again when the session
    /// becomes active, and the speaker after a category change.
    private var chosen: AudioRoute?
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
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated { self?.routeChanged(reason) }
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
        refresh()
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

    /// The session is live: play what waits, sound where the user chose.
    func activated() {
        active = true
        if let chosen { apply(chosen) } else { refresh() }
        if let wanted { start(wanted) }
    }

    /// CallKit deactivated the session (the call is over).
    func deactivated() {
        active = false
        stopSound()
        forgetChoice()
    }

    /// The call is over: stop sounds, and give the session back if it's ours.
    func callEnded() {
        stopSound()
        forgetChoice()
        guard ownSession else { return }
        ownSession = false
        active = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Sounds the call through `route`, now or once the session is active.
    func choose(_ route: AudioRoute) {
        chosen = route
        if active {
            apply(route)
        } else {
            self.route = route
        }
    }

    private func apply(_ route: AudioRoute) {
        let session = AVAudioSession.sharedInstance()
        do {
            switch route.kind {
            case .speaker:
                try session.overrideOutputAudioPort(.speaker)
            case .builtIn:
                try session.overrideOutputAudioPort(.none)
                try session.setPreferredInput(session.availableInputs?.first { $0.portType == .builtInMic })
            case .device:
                try session.overrideOutputAudioPort(.none)
                try session.setPreferredInput(session.availableInputs?.first { $0.uid == route.uid })
            }
        } catch {
            print("audio session: switching to \(route.name) failed: \(error)")
        }
        refresh()
    }

    /// The next call starts where iOS puts it.
    private func forgetChoice() {
        chosen = nil
        try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        refresh()
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason?) {
        switch reason {
        case .newDeviceAvailable?, .oldDeviceUnavailable?:
            // AirPods in or out, the car on or off: iOS moved the call, as
            // the user expects.
            chosen = nil
        case .categoryChange?:
            // Setting the category again (as the call's audio does when it
            // starts) drops the speaker.
            if active, chosen?.kind == .speaker,
               !AVAudioSession.sharedInstance().currentRoute.outputs.contains(where: { $0.portType == .builtInSpeaker }) {
                apply(.speaker)
                return
            }
        default:
            break
        }
        refresh()
    }

    /// Reads where the call sounds, and where it can.
    private func refresh() {
        let session = AVAudioSession.sharedInstance()
        let devices = (session.availableInputs ?? [])
            .filter { $0.portType != .builtInMic }
            .map(AudioRoute.device)
        let current = session.currentRoute
        let output = current.outputs.first
        var builtIn = AudioRoute.iPhone
        var now: AudioRoute
        switch output?.portType {
        case .builtInSpeaker?:
            now = .speaker
        case .builtInReceiver?, nil:
            now = .iPhone
        case .headphones?:
            // A headset's microphone makes it a device; without one, the
            // headphones stand in for the earpiece.
            if let headset = devices.first(where: { $0.uid == current.inputs.first?.uid }) {
                now = headset
            } else {
                builtIn = output.map(AudioRoute.headphones) ?? .iPhone
                now = builtIn
            }
        default:
            now = devices.first { $0.uid == current.inputs.first?.uid }
                ?? devices.first { $0.name == output?.portName }
                ?? .iPhone
        }
        routes = [builtIn, .speaker] + devices
        // Before the session is active, the pick shows as made.
        route = !active ? (chosen ?? now) : now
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

    /// Asks for the microphone the first time; false if the user said no.
    static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
    }
}
