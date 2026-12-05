import Foundation
import Observation
import UIKit
import UserNotifications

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
    /// What the next CallKit start is for.
    private var nextStart: Start = .call
    private enum Start { case call, takeOver, askToJoin }
    /// The call state is (or just was) asking to join a call.
    private var asking = false
    /// People asking to join our call.
    private(set) var joinRequests: [JoinRequest] = []
    /// A message to show once, such as why a call didn't go through.
    var notice: String?
    /// A call back from the Phone app's recents, placed once connected.
    private var pendingCallBack: String?
    /// Calls that rang here and nowhere were answered, newest last. Kept
    /// across restarts; the app's badge counts them.
    private(set) var missedCalls: [MissedCall] = MissedCall.saved() {
        didSet {
            MissedCall.save(missedCalls)
            UNUserNotificationCenter.current().setBadgeCount(missedCalls.count)
        }
    }
    /// Muted while the call rings or connects: it starts that way.
    private(set) var startMuted = false
    /// Whether a call reaches this iPhone while the app is closed.
    private(set) var pushState: PushState = .notRegistered
    /// An incoming call just ended: missed (`callMissed` follows at once)
    /// or taken elsewhere, which the Phone app's recents show differently.
    private var incomingEnding = false
    /// Callers' names from their pushes, for a missed call from before the
    /// teammates were fetched.
    private var pushedNames: [String: String] = [:]

    private var engine: HoppEngine?
    private var engineServer: String?
    private let audio = AudioSession()
    private let callKit = CallKitBridge()
    private let voip = VoIPPush()
    /// A call a push woke us for, until the engine rings with it too: then
    /// what the user did on the system's call screen meanwhile is done.
    private var pushedCall: PushedCall?
    private struct PushedCall {
        let callerId: String
        /// Answered (true) or declined (false) before the engine rang.
        var answer: Bool?
    }
    #if DEBUG
    /// Development builds' push tokens are for APNs' sandbox.
    private static let pushSandbox = true
    #else
    private static let pushSandbox = false
    #endif

    init() {
        // The one typed in Settings, else the one this build was made for.
        let typed = UserDefaults.standard.string(forKey: "server").flatMap { $0.isEmpty ? nil : $0 }
        server = typed ?? Bundle.main.object(forInfoDictionaryKey: "HoppServer") as? String ?? ""
        callKit.model = self
        voip.onToken = { [weak self] token in
            self?.engine?.setPushToken(token: token, sandbox: Self.pushSandbox)
        }
        voip.onIncomingCall = { [weak self] callerId, name, completion in
            guard let self else { return completion() }
            incomingCallPushed(from: callerId, name: name, completion: completion)
        }
        if let token = Keychain.token, !server.isEmpty {
            signIn(token: token)
        }
    }

    // MARK: Signing in

    /// The engine for the current server, made when first needed.
    private func currentEngine() throws -> HoppEngine {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if let engine, engineServer == server { return engine }
        let listener = EngineEvents { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        let engine = try HoppEngine(server: server, listener: listener)
        engine.setPushToken(token: voip.token, sandbox: Self.pushSandbox)
        pushState = engine.pushState()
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
        if isSignedIn {
            Task { await refresh() }
            // For missed calls; asked once, while the app is on screen.
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }

    // MARK: Teammates

    func refresh() async {
        guard let engine else { return }
        do {
            if profile == nil { profile = try await engine.profile() }
            teammates = try await engine.teammates().sortedForList()
            if let id = pendingCallBack, connected, let teammate = teammate(id) {
                pendingCallBack = nil
                call(teammate)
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

    /// A caller's name, also before the teammates are fetched.
    func callerName(_ id: String) -> String {
        teammate(id)?.name ?? pushedNames[id] ?? "A teammate"
    }

    // MARK: Calls
    // The buttons go through CallKit, which then asks for the `perform…`
    // below, as it does for its own screen and the car. Without a CallKit
    // call (iOS refused it), they act directly.

    private static let microphoneNeeded = "Hopp needs the microphone for calls. Allow it in Settings."

    func call(_ teammate: Teammate) {
        guard connected else {
            notice = CallFailure.notConnected.message
            return
        }
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                return
            }
            clearMissedCall(from: teammate.id)
            if await callKit.startCall(to: teammate.id, name: teammate.name) { return }
            audio.activate()
            engine?.call(teammateId: teammate.id)
        }
    }

    /// Calls a teammate back from the Phone app's recents: at once if we're
    /// connected, else as soon as we are (the app may just be starting).
    func callBack(_ userId: String) {
        if connected, let teammate = teammate(userId) {
            call(teammate)
            return
        }
        pendingCallBack = userId
        engine?.reconnectIfNeeded()
        Task {
            try? await Task.sleep(for: .seconds(15))
            guard pendingCallBack == userId else { return }
            pendingCallBack = nil
            notice = CallFailure.notConnected.message
        }
    }

    /// Asks to join the call a teammate is in; whoever's in it lets us in.
    func askToJoin(_ teammate: Teammate) {
        guard connected else {
            notice = CallFailure.notConnected.message
            return
        }
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                return
            }
            nextStart = .askToJoin
            if await callKit.startCall(to: teammate.id, name: teammate.name) { return }
            nextStart = .call
            audio.activate()
            engine?.askToJoin(teammateId: teammate.id)
        }
    }

    /// Lets someone into our call, or not.
    func answer(_ request: JoinRequest, letIn: Bool) {
        joinRequests.removeAll { $0 == request }
        engine?.answerJoinRequest(requesterId: request.requesterID, requestId: request.requestID, accept: letIn)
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
            nextStart = .takeOver
            if await callKit.startCall(to: peerId, name: teammate(peerId)?.name ?? describe(call)) { return }
            nextStart = .call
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

    /// Mutes, or not; before the call is on, it starts that way.
    func setMuted(_ muted: Bool) {
        if !callKit.setMuted(muted) { performSetMuted(muted) }
    }

    func setSpeaker(_ on: Bool) {
        audio.setSpeaker(on)
        speakerOn = audio.speakerOn
    }

    // MARK: CallKit asks

    func performCall(teammateId: String) {
        audio.prepare()
        let start = nextStart
        nextStart = .call
        switch start {
        case .call: engine?.call(teammateId: teammateId)
        case .takeOver: takeOver()
        case .askToJoin: engine?.askToJoin(teammateId: teammateId)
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

    /// Picks up, if the microphone may be used; `done(false)` declines. A
    /// call a push brought is picked up once the engine rings with it.
    func performAccept(_ done: @escaping (Bool) -> Void) {
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                if pushedCall != nil {
                    pushedCall?.answer = false
                } else {
                    engine?.reject()
                }
                done(false)
                return
            }
            audio.prepare()
            if pushedCall != nil {
                pushedCall?.answer = true
            } else {
                engine?.accept()
            }
            done(true)
        }
    }

    func performHangUp() {
        if pushedCall != nil, case .idle = callState {
            pushedCall?.answer = false
        } else {
            engine?.hangUp()
        }
    }

    func performSetMuted(_ muted: Bool) {
        switch callState {
        case .active, .inRoom: break
        default: startMuted = muted
        }
        engine?.setMuted(muted: muted)
    }

    // MARK: Missed calls

    func clearMissedCall(from callerId: String) {
        guard missedCalls.contains(where: { $0.callerID == callerId }) else { return }
        missedCalls.removeAll { $0.callerID == callerId }
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: [MissedCall.notificationID(callerId)])
    }

    func clearMissedCalls() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(
            withIdentifiers: missedCalls.map { MissedCall.notificationID($0.callerID) })
        missedCalls = []
    }

    /// A call rang here and nowhere was it answered: listed, and told in a
    /// notification when the app isn't on screen.
    private func callMissed(from callerId: String) {
        missedCalls.removeAll { $0.callerID == callerId }
        missedCalls.append(MissedCall(callerID: callerId, at: Date()))
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Missed call"
        content.body = "\(callerName(callerId)) tried to call you."
        content.sound = .default
        content.badge = NSNumber(value: missedCalls.count)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: MissedCall.notificationID(callerId), content: content, trigger: nil))
    }

    func audioActivated() {
        audio.activated()
        speakerOn = audio.speakerOn
    }

    func audioDeactivated() {
        audio.deactivated()
        speakerOn = false
    }

    // MARK: Pushes

    /// A teammate rings while the app slept: shows the call at once, as iOS
    /// demands, and connects; the server then rings the engine with it
    /// (`callStateChanged`). If that doesn't happen soon after connecting,
    /// the call is over: they hung up, or another device took it.
    private func incomingCallPushed(from callerId: String, name: String, completion: @escaping () -> Void) {
        pushedNames[callerId] = name
        let name = teammate(callerId)?.name ?? name
        callKit.reportPushed(from: callerId, name: name, completion: completion)
        guard isSignedIn, let engine else {
            callKit.ended(.failed)
            return
        }
        // The engine rings with it already, or we're in another call.
        guard case .idle = callState else { return }
        // A second push for the same call.
        if pushedCall?.callerId == callerId { return }
        pushedCall = PushedCall(callerId: callerId)
        engine.wokenByPush()
        lapsePushedCall(from: callerId, after: .seconds(20))
    }

    /// Ends the pushed call if the engine hasn't rung with it by then.
    private func lapsePushedCall(from callerId: String, after delay: Duration) {
        Task {
            try? await Task.sleep(for: delay)
            guard pushedCall?.callerId == callerId, case .idle = callState else { return }
            print("push: \(callerId)'s call is over")
            pushedCall = nil
            callKit.ended()
            audio.callEnded()
        }
    }

    // MARK: Engine events

    private func handle(_ event: EngineEvent) {
        switch event {
        case .connectionChanged(let state):
            let wasConnected = connected
            connection = state
            // Presence changed unseen while the connection was down.
            if connected, !wasConnected { Task { await refresh() } }
            // The server rings a device that connects right away.
            if connected, !wasConnected, let pushedCall {
                lapsePushedCall(from: pushedCall.callerId, after: .seconds(5))
            }
        case .callStateChanged(let state):
            callStateChanged(to: state)
        case .callFailed(let failure):
            notice = asking ? failure.messageAfterAsking : failure.message
            asking = false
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
        case .pushStateChanged(let state):
            pushState = state
        case .joinCall:
            break // only with external media, as on the Mac
        case .joinRequested(let requesterId, let requestId):
            let request = JoinRequest(requesterID: requesterId, requestID: requestId)
            guard !joinRequests.contains(request) else { return }
            joinRequests.append(request)
            Task {
                try? await Task.sleep(for: JoinRequest.lifetime)
                joinRequests.removeAll { $0 == request }
            }
        case .joinRequestEnded(let requestId):
            joinRequests.removeAll { $0.requestID == requestId }
        case .inviteReceived, .inviteEnded, .outgoingInviteEnded:
            break // invites are the Mac app's for now
        case .callMissed(let callerId):
            callMissed(from: callerId)
            if incomingEnding {
                incomingEnding = false
                callKit.ended(.unanswered)
            }
        }
    }

    private func callStateChanged(to state: CallState) {
        let previous = callState
        callState = state
        // Kept through Idle: the failure that ends the asking comes after it.
        switch state {
        case .asking: asking = true
        case .idle: break
        default: asking = false
        }
        switch state {
        case .idle:
            if case .incoming = previous {
                // Missed, if `callMissed` follows; else taken on another device.
                incomingEnding = true
                Task {
                    await Task.yield()
                    try? await Task.sleep(for: .milliseconds(200))
                    guard incomingEnding else { return }
                    incomingEnding = false
                    callKit.ended(.answeredElsewhere)
                }
            } else {
                callKit.ended()
            }
            startMuted = false
            audio.callEnded()
            speakerOn = false
            participants = []
            callStartedAt = nil
            joinRequests = []
        case .outgoing:
            callElsewhere = nil
            audio.play(.ringback)
        case .asking:
            callElsewhere = nil
            audio.play(.ringback)
        case .incoming(let callerId):
            if let pushed = pushedCall, pushed.callerId == callerId {
                pushedCall = nil
                switch pushed.answer {
                case true?:
                    engine?.accept()
                    return
                case false?:
                    engine?.reject()
                    return
                case nil:
                    break // still ringing on the system's call screen
                }
            }
            let name = teammate(callerId)?.name ?? "Teammate"
            callKit.reportIncoming(from: callerId, name: name)
        case .connecting, .joiningRoom:
            audio.stopSound()
            callKit.connecting()
        case .active(let peerId, _):
            clearMissedCall(from: peerId)
            audio.stopSound()
            callKit.connected()
            if callStartedAt == nil { callStartedAt = Date() }
        case .inRoom:
            audio.stopSound()
            callKit.connected()
            if callStartedAt == nil { callStartedAt = Date() }
        }
    }
}
