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
    /// Where the call sounds: the iPhone, its speaker, AirPods, the car.
    var audioRoute: AudioRoute { audio.route }
    var audioRoutes: [AudioRoute] { audio.routes }
    /// Our call on another device, which this one can take over.
    private(set) var callElsewhere: CallElsewhere?
    /// The team's rooms, with who's in them.
    private(set) var rooms: [Room] = []
    /// Teammates inviting us into their call, waiting for our answer.
    private(set) var invites: [Invite] = []
    /// Teammates we invited into our call, while it rings for them.
    private(set) var inviting: Set<String> = []
    /// What the next CallKit start is for.
    private var nextStart: Start = .call
    private enum Start {
        case call, takeOver, askToJoin
        case room(name: String)
        case invite(Invite)
    }
    /// A room's CallKit handle (a teammate's is their id): the Phone app's
    /// recents call it back.
    private static let roomHandle = "room:"
    /// The call state is (or just was) asking to join a call.
    private var asking = false
    /// People asking to join our call.
    private(set) var joinRequests: [JoinRequest] = []
    /// A message to show once, such as why a call didn't go through.
    var notice: String?
    /// A call back from the Phone app's recents (a teammate's id or a room's
    /// handle), placed once connected.
    private var pendingCallBack: String?
    /// Calls we didn't take on any of our devices, one per caller, the last
    /// first; kept on the server until we call them back or clear them. The
    /// app's badge counts them.
    private(set) var missedCalls: [MissedCall] = [] {
        didSet {
            UNUserNotificationCenter.current().setBadgeCount(missedCalls.reduce(0) { $0 + Int($1.count) })
            // Cleared, here or on another device: so are their notifications.
            let gone = Set(oldValue.map(\.callerId)).subtracting(missedCalls.map(\.callerId))
            if !gone.isEmpty {
                UNUserNotificationCenter.current().removeDeliveredNotifications(
                    withIdentifiers: gone.map(MissedCall.notificationID))
            }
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
    /// Callers' email addresses from their pushes, by id: what the Phone
    /// app knows them by before the teammates were fetched.
    private var pushedEmails: [String: String] = [:]
    /// The others' cameras that are on, and their screen shares.
    private(set) var videos: [RemoteVideo] = []
    /// The screen share we're watching.
    private(set) var watching: RemoteVideo?
    /// Our camera is on in the call (while the app is in the background it
    /// pauses, and goes on again when it's back).
    private(set) var cameraOn = false
    /// Our camera goes out to the call: on, and the app on screen.
    private var cameraLive = false
    let camera = CameraCapture()
    let frames = VideoFrames()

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
        MissedCall.forgetLocalList()
        callKit.model = self
        voip.onToken = { [weak self] token in
            self?.engine?.setPushToken(token: token, sandbox: Self.pushSandbox)
        }
        voip.onIncomingCall = { [weak self] callerId, name, email, completion in
            guard let self else { return completion() }
            incomingCallPushed(from: callerId, name: name, email: email, completion: completion)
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
        engine.setVideoSink(sink: frames)
        camera.onFrame = { [engine] buffer, timestampUs in
            // Retained for the engine, which releases it.
            let pointer = UInt(bitPattern: Unmanaged.passRetained(buffer).toOpaque())
            engine.cameraFrame(pixelBuffer: UInt64(pointer), timestampUs: timestampUs)
        }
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
        rooms = []
        invites = []
        missedCalls = []
    }

    func cameToForeground() {
        if cameraOn, !cameraLive { Task { await goLive() } }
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
            if case .idle = callState {
                callElsewhere = try await engine.callElsewhere()
            } else {
                callElsewhere = nil
            }
        } catch {
            print("refresh failed: \(error)")
        }
        do {
            rooms = try await engine.rooms().sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        } catch {
            print("listing rooms failed: \(error)")
        }
        if let handle = pendingCallBack, connected, placeCallBack(handle) {
            pendingCallBack = nil
        }
        await refreshMissedCalls()
    }

    func refreshMissedCalls() async {
        guard let engine else { return }
        do {
            missedCalls = try await engine.missedCalls()
        } catch {
            print("listing missed calls failed: \(error)")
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

    /// What the Phone app knows a teammate by: their email address, so it
    /// shows the call as theirs in the user's contacts; else their id.
    func callHandle(for userId: String) -> String {
        let email = teammate(userId)?.email ?? pushedEmails[userId] ?? ""
        return email.isEmpty ? userId : email
    }

    /// The teammate a CallKit handle names (an email address or an id): from
    /// the Phone app's recents, a contact, or our own calls.
    private func userId(forHandle handle: String) -> String? {
        guard handle.contains("@") else { return handle }
        return teammates.first { $0.email.caseInsensitiveCompare(handle) == .orderedSame }?.id
            ?? pushedEmails.first { $0.value.caseInsensitiveCompare(handle) == .orderedSame }?.key
    }

    /// The room a teammate is in, if it's one of the team's.
    func room(of teammate: Teammate) -> Room? {
        rooms.first { $0.participantIds.contains(teammate.id) }
            ?? teammate.callRoom.flatMap { name in rooms.first { $0.name == name } }
    }

    /// In our call: the one we're talking to, or in the room with us.
    func isInOurCall(_ teammate: Teammate) -> Bool {
        if case .active(let peerId, _) = callState, peerId == teammate.id { return true }
        return profile.map { teammate.callPeerIds.contains($0.id) } ?? false
    }

    // MARK: Rooms

    func joinRoom(_ room: Room) {
        guard connected else {
            notice = CallFailure.notConnected.message
            return
        }
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                return
            }
            nextStart = .room(name: room.name)
            let handle = Self.roomHandle + room.id
            if await callKit.startCall(to: handle, handle: handle, name: room.name) { return }
            nextStart = .call
            audio.activate()
            engine?.joinRoom(roomId: room.id, roomName: room.name)
        }
    }

    func createRoom(named name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let engine, !name.isEmpty else { return }
        do {
            _ = try await engine.createRoom(name: name)
            await refresh()
        } catch {
            notice = "Couldn't create the room: \(error)"
        }
    }

    func renameRoom(_ room: Room, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let engine, !name.isEmpty, name != room.name else { return }
        do {
            try await engine.renameRoom(roomId: room.id, name: name)
            await refresh()
        } catch {
            notice = "Couldn't rename the room: \(error)"
        }
    }

    /// The teammates in the room we're in.
    var roommates: [Teammate] {
        guard case .inRoom(let id, _, _) = callState, let room = rooms.first(where: { $0.id == id }) else { return [] }
        return room.participantIds.compactMap(teammate)
    }

    /// Disconnects someone from the room we're in. They can join it again.
    func removeFromRoom(_ teammate: Teammate) async {
        guard let engine, case .inRoom(let id, _, _) = callState else { return }
        do {
            try await engine.removeFromRoom(roomId: id, userId: teammate.id)
        } catch {
            notice = "Couldn't remove \(teammate.firstName) from the room: \(error)"
        }
    }

    func deleteRoom(_ room: Room) async {
        guard let engine else { return }
        do {
            try await engine.deleteRoom(roomId: room.id)
            await refresh()
        } catch {
            notice = "Couldn't delete the room: \(error)"
        }
    }

    // MARK: Invites

    /// Rings a teammate at their computer to join our call.
    func invite(_ teammate: Teammate) {
        guard connected else {
            notice = CallFailure.notConnected.message
            return
        }
        inviting.insert(teammate.id)
        engine?.invite(teammateId: teammate.id)
    }

    func cancelInvite(_ teammate: Teammate) {
        inviting.remove(teammate.id)
        engine?.cancelInvite(teammateId: teammate.id)
    }

    /// Joins the call we're invited to, or declines.
    func answer(_ invite: Invite, join: Bool) {
        invites.removeAll { $0 == invite }
        guard join, connected else {
            engine?.answerInvite(inviterId: invite.inviterID, inviteId: invite.inviteID, accept: false)
            if join { notice = CallFailure.notConnected.message }
            return
        }
        Task {
            guard await AudioSession.microphoneAllowed() else {
                notice = Self.microphoneNeeded
                engine?.answerInvite(inviterId: invite.inviterID, inviteId: invite.inviteID, accept: false)
                return
            }
            nextStart = .invite(invite)
            if await callKit.startCall(
                to: invite.inviterID, handle: callHandle(for: invite.inviterID), name: callerName(invite.inviterID)
            ) { return }
            nextStart = .call
            audio.activate()
            engine?.answerInvite(inviterId: invite.inviterID, inviteId: invite.inviteID, accept: true)
        }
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
            if await callKit.startCall(to: teammate.id, handle: callHandle(for: teammate.id), name: teammate.name) {
                return
            }
            audio.activate()
            engine?.call(teammateId: teammate.id)
        }
    }

    /// Calls a teammate (or a room) back from the Phone app's recents: at
    /// once if we're connected, else as soon as we are (the app may just be
    /// starting).
    func callBack(_ handle: String) {
        if connected, placeCallBack(handle) { return }
        pendingCallBack = handle
        engine?.reconnectIfNeeded()
        Task {
            try? await Task.sleep(for: .seconds(15))
            guard pendingCallBack == handle else { return }
            pendingCallBack = nil
            notice = CallFailure.notConnected.message
        }
    }

    /// Calls the teammate, or joins the room, a CallKit handle names, once
    /// they're known.
    private func placeCallBack(_ handle: String) -> Bool {
        if handle.hasPrefix(Self.roomHandle) {
            let id = String(handle.dropFirst(Self.roomHandle.count))
            guard let room = rooms.first(where: { $0.id == id }) else { return false }
            joinRoom(room)
        } else {
            guard let id = userId(forHandle: handle), let teammate = teammate(id) else { return false }
            call(teammate)
        }
        return true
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
            if await callKit.startCall(to: teammate.id, handle: callHandle(for: teammate.id), name: teammate.name) {
                return
            }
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
            let name = teammate(peerId)?.name ?? describe(call)
            if await callKit.startCall(to: peerId, handle: callHandle(for: peerId), name: name) { return }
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

    func chooseAudioRoute(_ route: AudioRoute) {
        audio.choose(route)
    }

    // MARK: CallKit asks

    /// CallKit starts a call: `handle` is a teammate's email address or id,
    /// or a room's handle.
    func performCall(handle: String) {
        audio.prepare()
        let start = nextStart
        nextStart = .call
        switch start {
        case .call:
            // From the Phone app's recents, or Siri: a room's handle joins it.
            if handle.hasPrefix(Self.roomHandle) {
                let id = String(handle.dropFirst(Self.roomHandle.count))
                let name = rooms.first { $0.id == id }?.name ?? "Room"
                engine?.joinRoom(roomId: id, roomName: name)
            } else if let id = userId(forHandle: handle) {
                engine?.call(teammateId: id)
            } else {
                notice = "\(handle) isn't on your Hopp team."
                callKit.ended(.failed)
            }
        case .takeOver: takeOver()
        case .askToJoin: engine?.askToJoin(teammateId: userId(forHandle: handle) ?? handle)
        case .room(let name):
            engine?.joinRoom(roomId: String(handle.dropFirst(Self.roomHandle.count)), roomName: name)
        case .invite(let invite):
            engine?.answerInvite(inviterId: invite.inviterID, inviteId: invite.inviteID, accept: true)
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

    // MARK: Video

    /// Turns our camera on in the call, or off.
    func toggleCamera() {
        if cameraOn {
            cameraOn = false
            stopCamera()
            return
        }
        switch callState {
        case .active, .inRoom: break
        default: return
        }
        Task {
            guard await CameraCapture.allowed() else {
                notice = "Hopp needs the camera to show it in the call. Allow it in Settings."
                return
            }
            cameraOn = true
            await goLive()
        }
    }

    /// Front camera to back, or back to front.
    func flipCamera() {
        Task {
            if await !camera.flip() { notice = "This iPhone has no other camera." }
        }
    }

    /// Our camera out to the call: publish it, then send frames.
    private func goLive() async {
        guard cameraOn, !cameraLive, let engine else { return }
        cameraLive = true
        do {
            try await engine.setCamera(on: true)
        } catch {
            notice = "Couldn't turn the camera on: \(error)"
            cameraOn = false
            cameraLive = false
            return
        }
        // Turned off, or the call ended, meanwhile.
        guard cameraOn, cameraLive else {
            try? await engine.setCamera(on: false)
            return
        }
        if await !camera.start(camera.position) {
            notice = "Couldn't start the camera."
            cameraOn = false
            stopCamera()
        }
    }

    private func stopCamera() {
        guard cameraLive else { return }
        cameraLive = false
        camera.stop()
        Task { try? await engine?.setCamera(on: false) }
    }

    /// iOS stops the camera in the background: the call shows none
    /// meanwhile, instead of a still frame.
    func wentToBackground() {
        stopCamera()
    }

    /// Watches a teammate's screen share (nil: stops).
    func watch(_ video: RemoteVideo?) {
        if let watching, watching != video {
            engine?.watchScreenShare(trackId: watching.trackId, watch: false)
        }
        watching = video
        if let video { engine?.watchScreenShare(trackId: video.trackId, watch: true) }
    }

    // MARK: Missed calls

    /// Clears the calls we missed from them, on all our devices.
    func clearMissedCall(from callerId: String) {
        guard missedCalls.contains(where: { $0.callerId == callerId }) else { return }
        missedCalls.removeAll { $0.callerId == callerId }
        clearOnServer(callerId)
    }

    /// Clears all missed calls, on all our devices.
    func clearMissedCalls() {
        missedCalls = []
        clearOnServer(nil)
    }

    private func clearOnServer(_ callerId: String?) {
        guard let engine else { return }
        Task {
            do {
                try await engine.clearMissedCalls(callerId: callerId)
            } catch {
                print("clearing missed calls failed: \(error)")
                await refreshMissedCalls()
            }
        }
    }

    /// A call rang here and nobody answered it: listed at once (the server's
    /// list follows), and told in a notification when the app isn't on
    /// screen.
    private func callMissed(from callerId: String) {
        missedCalls = MissedCall.adding(callerId, to: missedCalls)
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Missed call"
        content.body = "\(callerName(callerId)) tried to call you."
        content.sound = .default
        content.badge = NSNumber(value: missedCalls.reduce(0) { $0 + Int($1.count) })
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: MissedCall.notificationID(callerId), content: content, trigger: nil))
    }

    func audioActivated() {
        audio.activated()
    }

    func audioDeactivated() {
        audio.deactivated()
    }

    // MARK: Pushes

    /// A teammate rings while the app slept: shows the call at once, as iOS
    /// demands, and connects; the server then rings the engine with it
    /// (`callStateChanged`). If that doesn't happen soon after connecting,
    /// the call is over: they hung up, or another device took it.
    private func incomingCallPushed(
        from callerId: String, name: String, email: String, completion: @escaping () -> Void
    ) {
        pushedNames[callerId] = name
        if !email.isEmpty { pushedEmails[callerId] = email }
        let name = teammate(callerId)?.name ?? name
        callKit.reportPushed(from: callerId, handle: callHandle(for: callerId), name: name, completion: completion)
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
        case .removedFromCall:
            notice = "You were removed from the call."
        case .teammatesChanged:
            Task { await refresh() }
        case .missedCallsChanged:
            Task { await refreshMissedCalls() }
        case .videosChanged(let videos):
            self.videos = videos
            if let watching, !videos.contains(watching) { self.watching = nil }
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
        case .inviteReceived(let inviterId, let inviteId):
            let invite = Invite(inviterID: inviterId, inviteID: inviteId)
            guard !invites.contains(invite) else { return }
            invites.append(invite)
        case .inviteEnded(let inviteId):
            invites.removeAll { $0.inviteID == inviteId }
        case .outgoingInviteEnded(let inviteeId, let outcome):
            inviting.remove(inviteeId)
            if let message = outcome.message(name: teammate(inviteeId)?.firstName ?? "Your teammate") {
                notice = message
            }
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
            participants = []
            callStartedAt = nil
            joinRequests = []
            inviting = []
            // The call's tracks are gone with it.
            cameraOn = false
            cameraLive = false
            camera.stop()
            videos = []
            watching = nil
        case .outgoing:
            callElsewhere = nil
            invites = []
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
            callKit.reportIncoming(from: callerId, handle: callHandle(for: callerId), name: name)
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
