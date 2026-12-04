import Foundation
import Observation

/// The app's state, fed by the shared Rust engine (`HoppEngine`).
@MainActor
@Observable
final class AppModel {
    /// The backend's host, as in the desktop app's settings.
    var server: String {
        didSet { UserDefaults.standard.set(server, forKey: "server") }
    }
    private(set) var isSignedIn = false
    /// The connection to the server. Calls need it; while it's down the
    /// teammates' presence is unknown.
    private(set) var connection: ConnectionState = .signedOut
    var connected: Bool {
        if case .connected = connection { return true }
        return false
    }
    private(set) var profile: Profile?
    private(set) var teammates: [Teammate] = []
    private(set) var callState: CallState = .idle
    /// The others in the call, by name.
    private(set) var participants: [String] = []
    private(set) var callStartedAt: Date?
    private(set) var speakerOn = false
    /// Our call on another device, which this one can take over.
    private(set) var callElsewhere: CallElsewhere?
    /// The next CallKit start is a take-over, not a call.
    private var takingOver = false
    /// A message to show once, such as why a call didn't go through.
    var notice: String?

    private var engine: HoppEngine?
    private var engineServer: String?
    private let audio = AudioSession()
    private let callKit = CallKitBridge()

    init() {
        server = UserDefaults.standard.string(forKey: "server") ?? ""
        callKit.model = self
        if let token = Keychain.token, !server.isEmpty {
            signIn(token: token)
        }
    }

    // MARK: Signing in

    /// The engine for the current server, made when first needed.
    private func currentEngine() throws -> HoppEngine {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if let engine, engineServer == server { return engine }
        let listener = Listener { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        let engine = try HoppEngine(server: server, listener: listener)
        self.engine = engine
        engineServer = server
        return engine
    }

    func loginURL() throws -> URL {
        let url = try currentEngine().loginUrl()
        guard let url = URL(string: url) else { throw URLError(.badURL) }
        return url
    }

    func signIn(callbackURL: URL) {
        guard let token = tokenFromCallbackUrl(url: callbackURL.absoluteString) else {
            notice = "The sign-in didn't return a token."
            return
        }
        signIn(token: token)
    }

    func signIn(token: String) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        do {
            let engine = try currentEngine()
            Keychain.token = token
            engine.setToken(token: token)
            isSignedIn = true
            Task { await refresh() }
        } catch {
            notice = "Can't use this server: \(error)"
        }
    }

    func signOut() {
        engine?.setToken(token: nil)
        Keychain.token = nil
        isSignedIn = false
        profile = nil
        teammates = []
    }

    func cameToForeground() {
        engine?.reconnectIfNeeded()
        if isSignedIn { Task { await refresh() } }
    }

    // MARK: Teammates

    func refresh() async {
        guard let engine else { return }
        do {
            if profile == nil { profile = try await engine.profile() }
            teammates = try await engine.teammates().sorted { a, b in
                if a.isActive != b.isActive { return a.isActive }
                return a.firstName.localizedCaseInsensitiveCompare(b.firstName) == .orderedAscending
            }
            if case .idle = callState {
                callElsewhere = try await engine.callElsewhere()
            } else {
                callElsewhere = nil
            }
        } catch {
            print("refresh failed: \(error)")
        }
    }

    /// "With Jan", "In Watercooler": who our call elsewhere is with.
    func describe(_ call: CallElsewhere) -> String {
        if let room = call.roomName { return "In \(room)" }
        let names = call.peerIds.compactMap { teammate($0)?.firstName }
        return names.isEmpty ? "In a call" : "With \(names.formatted(.list(type: .and)))"
    }

    func teammate(_ id: String) -> Teammate? {
        teammates.first { $0.id == id }
    }

    // MARK: Calls
    // The buttons go through CallKit, which then asks for the `perform…`
    // below, as it does for its own screen and the car. Without a CallKit
    // call (iOS refused it), they act directly.

    private static let microphoneNeeded = "Hopp needs the microphone for calls. Allow it in Settings."

    func call(_ teammate: Teammate) {
        guard connected else {
            notice = Self.describe(.notConnected)
            return
        }
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                return
            }
            if await callKit.startCall(to: teammate.id, name: teammate.name) { return }
            audio.activate()
            engine?.call(teammateId: teammate.id)
        }
    }

    /// Moves our call from another device (the computer) to this phone.
    func takeOverCall() {
        guard connected, let call = callElsewhere else { return }
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                return
            }
            let peerId = call.peerIds.first ?? ""
            takingOver = true
            if await callKit.startCall(to: peerId, name: teammate(peerId)?.name ?? describe(call)) { return }
            takingOver = false
            audio.activate()
            takeOver()
        }
    }

    func accept() {
        if callKit.answer() { return }
        performAccept { [weak self] picked in
            if picked { self?.audio.activate() }
        }
    }

    func reject() {
        if !callKit.end() { engine?.reject() }
    }

    func hangUp() {
        if !callKit.end() { engine?.hangUp() }
    }

    func setMuted(_ muted: Bool) {
        if !callKit.setMuted(muted) { engine?.setMuted(muted: muted) }
    }

    func setSpeaker(_ on: Bool) {
        audio.setSpeaker(on)
        speakerOn = audio.speakerOn
    }

    // MARK: CallKit asks

    func performCall(teammateId: String) {
        audio.prepare()
        if takingOver {
            takingOver = false
            takeOver()
        } else {
            engine?.call(teammateId: teammateId)
        }
    }

    private func takeOver() {
        callElsewhere = nil
        Task {
            do {
                try await engine?.takeOverCall()
            } catch {
                notice = "Couldn't take over the call: \(error)"
                callKit.ended()
                audio.callEnded()
                await refresh()
            }
        }
    }

    /// Picks up, if the microphone may be used; `done(false)` declines.
    func performAccept(_ done: @escaping (Bool) -> Void) {
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                engine?.reject()
                done(false)
                return
            }
            audio.prepare()
            engine?.accept()
            done(true)
        }
    }

    func performHangUp() { engine?.hangUp() }

    func performSetMuted(_ muted: Bool) { engine?.setMuted(muted: muted) }

    func audioActivated() {
        audio.activated()
        speakerOn = audio.speakerOn
    }

    func audioDeactivated() {
        audio.deactivated()
        speakerOn = false
    }

    // MARK: Engine events

    private func handle(_ event: EngineEvent) {
        switch event {
        case .connectionChanged(let state):
            let wasConnected = connected
            connection = state
            // Presence changed unseen while the connection was down.
            if connected, !wasConnected { Task { await refresh() } }
        case .callStateChanged(let state):
            callStateChanged(to: state)
        case .callFailed(let failure):
            notice = Self.describe(failure)
            // A call refused on the spot never left idle.
            if case .idle = callState {
                callKit.ended()
                audio.callEnded()
            }
        case .callEnded:
            break
        case .callMovedElsewhere:
            notice = "The call continues on your other device."
            Task { await refresh() }
        case .teammatesChanged:
            Task { await refresh() }
        case .participantsChanged(let names):
            participants = names
        case .sessionExpired:
            signOut()
            notice = "Your session expired. Sign in again."
        case .serverError(let message):
            notice = message
        }
    }

    private func callStateChanged(to state: CallState) {
        callState = state
        switch state {
        case .idle:
            callKit.ended()
            audio.callEnded()
            speakerOn = false
            participants = []
            callStartedAt = nil
        case .outgoing:
            callElsewhere = nil
            audio.play(.ringback)
        case .incoming(let callerId):
            let name = teammate(callerId)?.name ?? "Teammate"
            callKit.reportIncoming(from: callerId, name: name)
        case .connecting:
            audio.stopSound()
            callKit.connecting()
        case .active:
            audio.stopSound()
            callKit.connected()
            if callStartedAt == nil { callStartedAt = Date() }
        }
    }

    private static func describe(_ failure: CallFailure) -> String {
        switch failure {
        case .notConnected: return "No connection to the Hopp server, so the call can't go through."
        case .offline: return "They're offline."
        case .rejected: return "They declined the call."
        case .busy: return "They're in another call."
        case .alreadyCalling: return "Already calling them."
        case .trialEnded: return "The trial has ended."
        case .noAnswer: return "No answer."
        case .media(let message): return "The call failed: \(message)"
        }
    }
}

/// Hands the engine's events (which arrive on its own threads) to the model.
private final class Listener: EngineListener, @unchecked Sendable {
    private let handler: @Sendable (EngineEvent) -> Void

    init(_ handler: @escaping @Sendable (EngineEvent) -> Void) {
        self.handler = handler
    }

    func onEvent(event: EngineEvent) {
        handler(event)
    }
}

extension Teammate {
    var name: String { "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces) }
}
