import AppKit
import Foundation
import Observation
import os

/// The Mac app's state. The shared engine signals (who's online, ringing,
/// accepting, hanging up); hopp_core runs the call itself, as it did under
/// the Tauri app: the engine asks the app to join (`joinCall`), the app has
/// hopp_core do it and reports back.
@MainActor
@Observable
final class MacModel {
    let settings = MacSettings()

    private(set) var isSignedIn = false
    private(set) var connection: ConnectionState = .signedOut
    var connected: Bool {
        if case .connected = connection { return true }
        return false
    }
    private(set) var profile: Profile?
    private(set) var teammates: [Teammate] = []
    private(set) var callState: CallState = .idle {
        didSet { updateTrayDot() }
    }
    /// Calls we didn't take on any of our devices, one per caller, the last
    /// first; kept on the server until we call them back or clear them.
    private(set) var missedCalls: [MissedCall] = [] {
        didSet {
            // Cleared, here or on another device: so are their notifications.
            let gone = Set(oldValue.map(\.callerId)).subtracting(missedCalls.map(\.callerId))
            if !gone.isEmpty { notifier.remove(ids: gone.map(MissedCall.notificationID)) }
            updateTrayDot()
        }
    }
    /// Our call on another device, which this Mac can take over.
    private(set) var callElsewhere: CallElsewhere?
    /// The team's rooms, with who's in them.
    private(set) var rooms: [Room] = []
    /// Teammates inviting us into their call, waiting for our answer.
    private(set) var invites: [Invite] = [] {
        didSet {
            onInvitesChanged?(invites)
            if invites.isEmpty, !isRinging { sounds.stop(.incomingCall) }
        }
    }
    /// Teammates we invited into our call, while it rings for them.
    private(set) var inviting: Set<String> = []

    /// In a call or a room, past connecting.
    var inCall: Bool {
        switch callState {
        case .active, .inRoom: true
        default: false
        }
    }

    private var isRinging: Bool {
        if case .incoming = callState { return true }
        return false
    }

    // The call as hopp_core sees it.
    /// The others in the call, by what hopp_core reports.
    private(set) var others: [CoreParticipant] = []
    /// Our own connection to the call is bad, so the others' can't be judged.
    private(set) var connectionBad = false
    private(set) var micMuted = false
    private(set) var cameraOn = false
    private(set) var sharingScreen = false
    private(set) var callStartedAt: Date?
    /// The microphone's loudness, 0 to 1, as hopp_core measures it.
    private(set) var micLevel: Float = 0
    private(set) var microphones: [AudioDevice] = []
    private(set) var cameras: [CameraDevice] = []
    /// While sharing: whether the others may control this Mac.
    private(set) var remoteControlOn = false

    /// Someone else shares their screen, which we can view.
    var othersSharing: Bool { others.contains(where: \.isScreensharing) }

    /// The room we're in, if the call is in one.
    var roomID: String? {
        if case .inRoom(let id, _, _) = callState { return id }
        return nil
    }

    /// hopp_core isn't running, and why; calls can't work meanwhile.
    private(set) var coreProblem: String?
    /// A message to show once, such as why a call didn't go through.
    var notice: String?
    /// People asking to join our call.
    private(set) var joinRequests: [JoinRequest] = [] {
        didSet { onJoinRequestsChanged?(joinRequests) }
    }
    /// The call state is (or just was) asking to join a call.
    private var asking = false

    private let log = Logger(subsystem: "nl.360geo.hopp", category: "app")
    private var engine: HoppEngine?
    private var engineServer: String?
    let core = CoreProcess()
    private let sounds = Sounds()
    let notifier = Notifier()
    @ObservationIgnored private(set) lazy var updater: Updater = {
        let updater = Updater(settings: settings)
        updater.canRestart = { [weak self] in
            guard let self else { return true }
            if case .idle = self.callState { return true }
            return false
        }
        return updater
    }()
    private var aloneReminder: Task<Void, Never>?
    /// hopp_core is in a call we asked it to join.
    private var coreInCall = false
    /// Who we played the sound of joining for, by user id.
    private var announced: Set<String> = []
    /// Those of them who are gone now: they left, unless they're back soon.
    private var departures: [String: Task<Void, Never>] = [:]
    /// How long a connection that's made again takes at most.
    private static let reconnectGrace: Duration = .seconds(2)
    private var livekitURLSent: String?
    private var lastCoreSettings: CoreSettings?
    private var lastCoreRestart: Date?
    private var callActivity: NSObjectProtocol?
    private var refreshTimer: Timer?
    private var idleTimer: Timer?
    private let hotKeys = HotKeys()

    /// Shows or hides the incoming-call panel.
    var onIncomingCall: ((_ caller: Teammate?, _ callerID: String?) -> Void)?
    /// Shows the people asking to join our call, or hides them (empty).
    var onJoinRequestsChanged: (([JoinRequest]) -> Void)?
    /// Shows the invites into teammates' calls, or hides them (empty).
    var onInvitesChanged: (([Invite]) -> Void)?
    /// The dot on the menu bar icon.
    var onTrayDotChanged: ((TrayDot?) -> Void)? {
        didSet { onTrayDotChanged?(trayDot) }
    }

    init() {
        MissedCall.forgetLocalList()
        core.onEvent = { [weak self] message in self?.handle(message) }
        core.onExit = { [weak self] status in self?.coreExited(status) }
        watchCoreSettings()
        watchUpdateSettings()
        _ = updater
        Task { await startCore() }
        if let token = Keychain.token, !server.isEmpty {
            signIn(token: token)
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isSignedIn else { return }
                Task { await self.refresh() }
            }
        }
        // Away after five minutes without keyboard or mouse; the team sees it.
        idleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let inCall = if case .idle = self.callState { false } else { true }
                let quiet = IdleClock.secondsSinceInput
                self.engine?.setIdle(idle: !inCall && quiet > IdleClock.limit, idleSeconds: UInt64(max(0, quiet)))
            }
        }
    }

    /// The backend: the one in Settings, or the one the app was built for.
    var server: String {
        let chosen = settings.server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !chosen.isEmpty { return chosen }
        return (Bundle.main.object(forInfoDictionaryKey: "HoppServer") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Signing in

    private func currentEngine() throws -> HoppEngine {
        let server = server
        if let engine, engineServer == server { return engine }
        let listener = EngineEvents { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        let engine = try HoppEngine.withExternalMedia(server: server, listener: listener)
        self.engine = engine
        engineServer = server
        return engine
    }

    func loginURL() throws -> URL {
        guard let url = URL(string: try currentEngine().loginUrl()) else { throw URLError(.badURL) }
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
        missedCalls = []
        callElsewhere = nil
    }

    /// After sleep, or when the panel opens: reconnect without waiting.
    func wake() {
        engine?.reconnectIfNeeded()
        if isSignedIn { Task { await refresh() } }
        if inCall { Task { await loadDevices() } }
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
            log.error("refresh failed: \(error, privacy: .public)")
        }
        do {
            rooms = try await engine.rooms().sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        } catch {
            log.error("listing rooms failed: \(error, privacy: .public)")
        }
        await refreshMissedCalls()
    }

    func refreshMissedCalls() async {
        guard let engine else { return }
        do {
            missedCalls = try await engine.missedCalls()
        } catch {
            log.error("listing missed calls failed: \(error, privacy: .public)")
        }
    }

    func teammate(_ id: String) -> Teammate? {
        teammates.first { $0.id == id }
    }

    /// "In a call with Jan", "In Watercooler with you & Kees", "Away".
    func status(of teammate: Teammate) -> String {
        teammate.status(connected: connected, me: profile?.id, others: teammates)
    }

    /// "With Jan", "In Watercooler": who our call elsewhere is with.
    func describe(_ call: CallElsewhere) -> String {
        if let room = call.roomName { return "In \(room)" }
        let names = call.peerIds.compactMap { teammate($0)?.firstName }
        return names.isEmpty ? "In a call" : "With \(names.formatted(.list(type: .and)))"
    }

    // MARK: Rooms

    /// The room a teammate is in, if they're in one of the team's.
    func room(of teammate: Teammate) -> Room? {
        rooms.first { $0.participantIds.contains(teammate.id) }
            ?? teammate.callRoom.flatMap { name in rooms.first { $0.name == name } }
    }

    func joinRoom(_ room: Room) {
        guard readyToCall() else { return }
        engine?.joinRoom(roomId: room.id, roomName: room.name)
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

    func deleteRoom(_ room: Room) async {
        guard let engine else { return }
        do {
            try await engine.deleteRoom(roomId: room.id)
            await refresh()
        } catch {
            notice = "Couldn't delete the room: \(error)"
        }
    }

    /// Disconnects someone from the room we're in. They can join it again.
    func removeFromRoom(_ participant: CoreParticipant) async {
        guard let engine, let roomID, let userID = participant.userID else { return }
        do {
            try await engine.removeFromRoom(roomId: roomID, userId: userID)
        } catch {
            notice = "Couldn't remove \(participant.name) from the room: \(error)"
        }
    }

    // MARK: Calls

    /// Whether a call can start: connected, with hopp_core running. Says why not.
    private func readyToCall() -> Bool {
        guard connected else {
            notice = CallFailure.notConnected.message
            return false
        }
        guard core.isRunning else {
            notice = coreProblem ?? "Hopp's call engine isn't running."
            return false
        }
        return true
    }

    func call(_ teammate: Teammate) {
        guard readyToCall() else { return }
        clearMissedCall(from: teammate.id)
        engine?.call(teammateId: teammate.id)
    }

    /// Asks to join the call a teammate is in; whoever's in it lets us in.
    func askToJoin(_ teammate: Teammate) {
        guard readyToCall() else { return }
        clearMissedCall(from: teammate.id)
        engine?.askToJoin(teammateId: teammate.id)
    }

    // MARK: Missed calls

    /// Clears the calls we missed from them, on all our devices.
    func clearMissedCall(from callerID: String) {
        guard missedCalls.contains(where: { $0.callerId == callerID }) else { return }
        missedCalls.removeAll { $0.callerId == callerID }
        clearOnServer(callerID)
    }

    /// Clears all missed calls, on all our devices.
    func clearMissedCalls() {
        missedCalls = []
        clearOnServer(nil)
    }

    private func clearOnServer(_ callerID: String?) {
        guard let engine else { return }
        Task {
            do {
                try await engine.clearMissedCalls(callerId: callerID)
            } catch {
                log.error("clearing missed calls failed: \(error, privacy: .public)")
                await refreshMissedCalls()
            }
        }
    }

    #if DEBUG
    /// Snapshots only (HOPP_SNAPSHOTS): missed calls from the first
    /// teammates, to see the card; `false` clears them again.
    func showSampleMissedCalls(_ show: Bool) {
        missedCalls = show
            ? teammates.prefix(2).enumerated().map { index, teammate in
                MissedCall(
                    callerId: teammate.id,
                    at: Int64(Date().addingTimeInterval(-600 * Double(index + 1)).timeIntervalSince1970),
                    count: UInt32(index + 1)
                )
            }
            : []
    }
    #endif

    #if DEBUG
    /// Snapshots only (HOPP_SNAPSHOTS): a room with the first teammates, one
    /// of them on a bad connection.
    func showSampleRoom() {
        callState = .inRoom(roomId: "sample", roomName: "Watercooler", muted: false)
        callStartedAt = Date().addingTimeInterval(-600)
        others = teammates.prefix(2).enumerated().map { index, teammate in
            CoreParticipant(identity: "room:sample:\(teammate.id):audio", name: teammate.name,
                            connected: true, muted: index == 0, hasCamera: false, isScreensharing: false,
                            badConnection: index == 1)
        }
    }

    /// Snapshots only (HOPP_SNAPSHOTS): a call with the first teammate, who
    /// shares their screen, or with us sharing ours; nil ends it again.
    func showSampleCall(weShare: Bool?) {
        guard let weShare, let teammate = teammates.first else {
            callState = .idle
            others = []
            sharingScreen = false
            remoteControlOn = false
            callStartedAt = nil
            return
        }
        callState = .active(peerId: teammate.id, muted: false)
        callStartedAt = Date().addingTimeInterval(-600)
        others = [CoreParticipant(identity: "room:sample:\(teammate.id):audio", name: teammate.name,
                                  connected: true, muted: false, hasCamera: false, isScreensharing: !weShare,
                                  badConnection: false)]
        sharingScreen = weShare
        remoteControlOn = weShare
    }
    #endif

    /// A call rang out on this Mac: show it now; the server's list follows.
    private func callMissed(from callerID: String) {
        missedCalls = MissedCall.adding(callerID, to: missedCalls)
        notifier.post(
            id: MissedCall.notificationID(callerID),
            title: "Missed call",
            body: "\(teammate(callerID)?.name ?? "A teammate") tried to call you."
        )
    }

    /// Green in a call, red after a missed one.
    var trayDot: TrayDot? {
        switch callState {
        case .connecting, .active, .joiningRoom, .inRoom: .call
        default: missedCalls.isEmpty ? nil : .missed
        }
    }

    private var lastTrayDot: TrayDot??

    private func updateTrayDot() {
        let dot = trayDot
        guard lastTrayDot != .some(dot) else { return }
        lastTrayDot = dot
        onTrayDotChanged?(dot)
    }

    // MARK: Alone in a call

    /// A reminder a minute after the others left (or never came), then every
    /// five minutes, so a forgotten call doesn't keep the microphone open.
    private func watchAlone() {
        let alone = inCall && others.isEmpty
        guard alone != (aloneReminder != nil) else { return }
        aloneReminder?.cancel()
        aloneReminder = nil
        guard alone else {
            notifier.remove(ids: ["alone"])
            return
        }
        aloneReminder = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            while !Task.isCancelled {
                self?.remindAlone()
                try? await Task.sleep(for: .seconds(300))
            }
        }
    }

    private func remindAlone() {
        guard settings.notifyWhenAlone else { return }
        let place = if case .inRoom(_, let room, _) = callState { room } else { "your call" }
        notifier.post(id: "alone", title: "You're alone in the call", body: "Nobody else is in \(place).")
    }

    /// Invites a teammate into our call; it rings for them for a minute.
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
        let join = join && readyToCall()
        engine?.answerInvite(inviterId: invite.inviterID, inviteId: invite.inviteID, accept: join)
    }

    /// Lets someone into our call, or not.
    func answer(_ request: JoinRequest, letIn: Bool) {
        joinRequests.removeAll { $0 == request }
        engine?.answerJoinRequest(requesterId: request.requesterID, requestId: request.requestID, accept: letIn)
    }

    func accept() { engine?.accept() }
    func reject() { engine?.reject() }
    func hangUp() { engine?.hangUp() }

    func takeOverCall() {
        guard connected, callElsewhere != nil else { return }
        callElsewhere = nil
        Task {
            do {
                try await engine?.takeOverCall()
            } catch {
                notice = "Couldn't take over the call: \(error)"
                await refresh()
            }
        }
    }

    func toggleMute() {
        core.send(micMuted ? .unmuteAudio : .muteAudio)
    }

    func toggleScreenShare() {
        if sharingScreen {
            core.send(.stopScreenshare)
        } else {
            remoteControlOn = settings.remoteControl && Permission.accessibility.granted
            core.send(.controllerCursorEnabled(remoteControlOn))
            core.send(.getAvailableContent)
        }
    }

    /// Picks another screen or window to share.
    func changeSharedContent() {
        core.send(.getAvailableContent)
    }

    /// Lets the others control this Mac while we share, or stops them.
    func toggleRemoteControl() {
        guard remoteControlOn || Permission.accessibility.granted else {
            AppDelegate.shared?.showPermissions()
            return
        }
        remoteControlOn.toggle()
        core.send(.controllerCursorEnabled(remoteControlOn))
    }

    /// hopp_core's windows (a shared screen, the camera) to the front; false
    /// if it has none.
    func bringCoreWindowsToFront() async -> Bool {
        // macOS lets hopp_core take the focus only from the active app.
        if NSApp.isActive, let coreApp = core.runningApplication { NSApp.yieldActivation(to: coreApp) }
        guard core.isRunning,
              case .bringWindowsToFrontResult(let any)? = try? await core.request(.bringWindowsToFront)
        else { return false }
        return any
    }

    /// Shows the screen a teammate shares, after its window was closed.
    func openSharedScreen() {
        core.send(.openScreenShareWindow)
    }

    func copyRoomLink() {
        guard let roomID, let link = engine?.roomLink(roomId: roomID) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        notice = "Room link copied: teammates without the app can join in their browser."
    }

    /// The microphones and cameras to pick from during a call.
    func loadDevices() async {
        guard core.isRunning else { return }
        if case .audioDeviceList(let list)? = try? await core.request(.listAudioDevices) {
            microphones = list
        }
        if case .cameraList(let list)? = try? await core.request(.listCameras) {
            cameras = list
        }
    }

    func selectMicrophone(_ name: String) {
        Task {
            do {
                let answer = try await core.request(.startAudioCapture(deviceName: name))
                if case .startAudioCaptureResult(.failure(let error)) = answer { throw error }
            } catch {
                notice = "Couldn't switch to \(name): \(error)"
            }
        }
    }

    func selectCamera(_ name: String) {
        settings.lastUsedCamera = name
        guard cameraOn else { return }
        Task {
            do {
                let answer = try await core.request(.startCamera(deviceName: name))
                if case .startCameraResult(.failure(let error)) = answer { throw error }
            } catch {
                notice = "Couldn't switch to \(name): \(error)"
            }
        }
    }

    /// The shortcuts changed in Settings: in a call they apply right away.
    func shortcutsChanged() {
        if case .idle = callState { return }
        registerShortcuts()
    }

    func toggleCamera() {
        if cameraOn {
            core.send(.stopCamera)
            return
        }
        Task {
            do {
                let answer = try await core.request(.startCamera(deviceName: settings.lastUsedCamera))
                if case .startCameraResult(.failure(let error)) = answer {
                    notice = "The camera didn't start: \(error)"
                }
            } catch {
                notice = "The camera didn't start: \(error)"
            }
        }
    }

    // MARK: Engine events

    private func handle(_ event: EngineEvent) {
        switch event {
        case .connectionChanged(let state):
            let wasConnected = connected
            connection = state
            if connected, !wasConnected { Task { await refresh() } }
        case .callStateChanged(let state):
            callStateChanged(to: state)
        case .callFailed(let failure):
            sounds.play(.unavailable)
            notice = asking ? failure.messageAfterAsking : failure.message
            asking = false
        case .callEnded:
            sounds.play(.callEnded)
        case .callMovedElsewhere:
            notice = "Your call continues on your other device."
            Task { await refresh() }
        case .removedFromCall:
            break // hopp_core says so, as it's the one in the call
        case .teammatesChanged:
            Task { await refresh() }
        case .missedCallsChanged:
            Task { await refreshMissedCalls() }
        case .videosChanged:
            break // hopp_core shows the call's video
        case .participantsChanged:
            break // hopp_core reports the call's participants
        case .sessionExpired:
            signOut()
            notice = "Your session expired. Sign in again."
        case .serverError(let message):
            notice = message
        case .pushStateChanged:
            break // only the iPhone app has a push token
        case .joinCall(let livekitURL, let audioToken, let videoToken):
            join(livekitURL: livekitURL, audioToken: audioToken, videoToken: videoToken)
        case .joinRequested(let requesterId, let requestId):
            let request = JoinRequest(requesterID: requesterId, requestID: requestId)
            guard !joinRequests.contains(request) else { return }
            sounds.play(.callAccepted)
            joinRequests.append(request)
            Task {
                try? await Task.sleep(for: JoinRequest.lifetime)
                joinRequests.removeAll { $0 == request }
            }
        case .joinRequestEnded(let requestId):
            joinRequests.removeAll { $0.requestID == requestId }
        case .callMissed(let callerId):
            callMissed(from: callerId)
        case .inviteReceived(let inviterId, let inviteId):
            let invite = Invite(inviterID: inviterId, inviteID: inviteId)
            guard !invites.contains(invite) else { return }
            invites.append(invite)
            sounds.play(.incomingCall, looping: true)
        case .inviteEnded(let inviteId):
            invites.removeAll { $0.inviteID == inviteId }
        case .outgoingInviteEnded(let inviteeId, let outcome):
            inviting.remove(inviteeId)
            if let message = outcome.message(name: teammate(inviteeId)?.firstName ?? "Your teammate") {
                notice = message
            }
        }
    }

    private func callStateChanged(to state: CallState) {
        let before = callState
        callState = state
        // Kept through Idle: the failure that ends the asking comes after it.
        switch state {
        case .asking: asking = true
        case .idle: break
        default: asking = false
        }
        // Busy now: the invites can't be taken any more.
        if state != .idle, !invites.isEmpty {
            for invite in invites {
                engine?.answerInvite(inviterId: invite.inviterID, inviteId: invite.inviteID, accept: false)
            }
            invites = []
        }
        switch state {
        case .idle:
            sounds.stop(.ringing)
            sounds.stop(.incomingCall)
            if coreInCall {
                coreInCall = false
                core.send(.callEnd)
            }
            others = []
            connectionBad = false
            announced = []
            departures.values.forEach { $0.cancel() }
            departures = [:]
            micMuted = false
            cameraOn = false
            sharingScreen = false
            remoteControlOn = false
            micLevel = 0
            callStartedAt = nil
            joinRequests = []
            inviting = []
            endCallActivity()
            hotKeys.unregisterAll()
            Task { await refresh() }
            if before != .idle { updater.callEnded() }
        case .outgoing(_, let ringing):
            callElsewhere = nil
            // Ring only once their apps do (`call_ringing`).
            if ringing { sounds.play(.ringing, looping: true) }
        case .asking:
            callElsewhere = nil
            sounds.play(.ringing, looping: true)
        case .incoming:
            sounds.play(.incomingCall, looping: true)
        case .connecting, .joiningRoom:
            sounds.stop(.ringing)
            sounds.stop(.incomingCall)
            callElsewhere = nil
            beginCallActivity()
            registerShortcuts()
        case .active(let peer, _):
            sounds.stop(.ringing)
            if callStartedAt == nil { callStartedAt = Date() }
            clearMissedCall(from: peer)
            Task { await loadDevices() }
        case .inRoom:
            sounds.stop(.ringing)
            if callStartedAt == nil { callStartedAt = Date() }
            Task { await loadDevices() }
        }
        watchAlone()
        let wasIncoming = if case .incoming = before { true } else { false }
        if case .incoming(let callerID) = state {
            onIncomingCall?(teammate(callerID), callerID)
        } else if wasIncoming {
            onIncomingCall?(nil, nil)
        }
    }

    /// The engine asks us to join: hopp_core does, and we report back.
    private func join(livekitURL: String, audioToken: String, videoToken: String) {
        Task {
            if !core.isRunning { await startCore() }
            guard core.isRunning else {
                engine?.mediaFailed(message: coreProblem ?? "Hopp's call engine isn't running")
                return
            }
            if livekitURLSent != livekitURL {
                core.send(.livekitServerURL(livekitURL))
                livekitURLSent = livekitURL
            }
            let microphone = await microphoneForCall()
            let start = CallStart(
                audioToken: audioToken,
                videoToken: videoToken,
                audioDeviceName: microphone,
                startMicOn: settings.startMicOnCall,
                startCameraOn: settings.startCameraOnCall
            )
            coreInCall = true
            do {
                let answer = try await core.request(.callStart(start), timeout: .seconds(30))
                guard case .callStartResult(let result) = answer else {
                    throw CoreError(description: "unexpected answer")
                }
                try result.get()
                micMuted = !settings.startMicOnCall
                engine?.mediaJoined(muted: micMuted)
            } catch {
                log.error("joining the call failed: \(error, privacy: .public)")
                if coreInCall {
                    coreInCall = false
                    core.send(.callEnd)
                }
                engine?.mediaFailed(message: "\(error)")
            }
        }
    }

    /// The microphone to join with; "" follows the system default.
    private func microphoneForCall() async -> String {
        if settings.microphone == nil, !settings.useLastUsedMicrophone { return "" }
        guard case .audioDeviceList(let devices)? = try? await core.request(.listAudioDevices) else { return "" }
        return settings.microphoneForCall(available: devices)
    }

    /// The call's shortcuts, as in Settings; only while in a call.
    private func registerShortcuts() {
        hotKeys.register([
            (settings.shortcutMic, { [weak self] in self?.toggleMute() }),
            (settings.shortcutCamera, { [weak self] in self?.toggleCamera() }),
            (settings.shortcutScreenShare, { [weak self] in self?.toggleScreenShare() }),
            (settings.shortcutHangUp, { [weak self] in self?.hangUp() }),
        ])
    }

    /// Keeps the Mac awake during a call.
    private func beginCallActivity() {
        guard callActivity == nil else { return }
        callActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled, .userInitiated],
            reason: "In a Hopp call"
        )
    }

    private func endCallActivity() {
        if let callActivity { ProcessInfo.processInfo.endActivity(callActivity) }
        callActivity = nil
    }

    // MARK: hopp_core

    private func startCore() async {
        guard !core.isRunning else { return }
        do {
            try await core.start()
            coreProblem = nil
            livekitURLSent = nil
            lastCoreSettings = nil
            syncCoreSettings()
        } catch {
            coreProblem = "Hopp's call engine didn't start: \(error)"
            log.error("starting hopp_core failed: \(error, privacy: .public)")
        }
    }

    private func coreExited(_ status: Int32) {
        if coreInCall {
            coreInCall = false
            engine?.mediaEnded()
        }
        switch status {
        case 1:
            coreProblem = "Hopp's call engine stopped. Quit and reopen Hopp."
        case 4:
            // It couldn't leave a call, and quit to be out of it.
            Task { await startCore() }
        default:
            // A crash (101) or a capture that broke (2): start it again, once a minute at most.
            if let last = lastCoreRestart, Date().timeIntervalSince(last) < 60 {
                coreProblem = "Hopp's call engine keeps stopping. Quit and reopen Hopp."
                return
            }
            lastCoreRestart = Date()
            if status == 2 { notice = "Screen sharing stopped. Share your screen again." }
            Task { await startCore() }
        }
    }

    private func handle(_ message: CoreMessage) {
        switch message {
        case .participantsSnapshot(let participants):
            snapshot(participants)
        case .callEnded:
            if coreInCall {
                coreInCall = false
                engine?.mediaEnded()
            }
        case .callMovedElsewhere:
            if coreInCall {
                coreInCall = false
                engine?.mediaMovedElsewhere()
            }
        case .removedFromCall:
            notice = "You were removed from the call."
        case .roomConnectionFailed(let reason):
            notice = "The call's connection failed: \(reason)"
        case .startScreenShareResult(.failure(let error)):
            notice = "Screen sharing didn't start: \(error)"
        case .appVeilFailed(let reason):
            notice = "Hiding apps from your screen share failed, so they may show: \(reason)"
        case .cameraFailed(let reason):
            notice = "The camera stopped: \(reason)"
        case .queryPreferredCamera:
            core.send(.preferredCamera(settings.lastUsedCamera))
        case .activeMicChanged(let name):
            settings.lastUsedMicrophone = name
        case .activeCameraChanged(let name):
            settings.lastUsedCamera = name
        case .controllerDrawPersistChanged(let on):
            settings.controllerDrawPersist = on
        case .lastModeChanged(let mode):
            settings.lastMode = mode
        case .linkReceived(let url, let sender):
            linkReceived(url, from: sender)
        case .drawingToggleRequested:
            core.send(.drawingEnabled(permanent: settings.sharerDrawPersist))
        case .microphoneAudioLevel(let level):
            micLevel = level
        case .exitRequested:
            // Cmd-Q in hopp_core's window; quitting hangs up.
            NSApp.terminate(nil)
        default:
            break
        }
    }

    private func snapshot(_ participants: [CoreParticipant]) {
        if let local = participants.first(where: \.isLocal) {
            if local.muted != micMuted {
                micMuted = local.muted
                engine?.setMuted(muted: local.muted)
            }
            cameraOn = local.hasCamera
            sharingScreen = local.isScreensharing
            connectionBad = local.badConnection
        }
        let now = participants.filter { !$0.isLocal && $0.connected }
        announce(Set(now.compactMap(\.userID)))
        others = now
        watchAlone()
    }

    /// Plays who joined and left. A connection that's made again, theirs or
    /// ours, takes people out of the call and puts them back: no sound.
    private func announce(_ present: Set<String>) {
        for id in present { departures.removeValue(forKey: id)?.cancel() }
        if !present.isSubset(of: announced) {
            sounds.play(.callAccepted)
            announced.formUnion(present)
        }
        for id in announced.subtracting(present) where departures[id] == nil {
            departures[id] = Task { [weak self] in
                try? await Task.sleep(for: Self.reconnectGrace)
                guard !Task.isCancelled, let self else { return }
                departures[id] = nil
                announced.remove(id)
                sounds.play(.participantLeft)
            }
        }
    }

    private func linkReceived(_ link: String, from sender: String) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
        if settings.openReceivedLinks {
            NSWorkspace.shared.open(url)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link, forType: .string)
            notice = "\(sender) sent you a link; it's on your clipboard."
            notifier.post(title: "\(sender) sent you a link", body: "Copied to your clipboard: \(link)")
        }
    }

    // MARK: Settings hopp_core needs

    private struct CoreSettings: Equatable {
        var noiseSuppression: Bool
        var transcription: TranscriptionSettings?
        var shareSystemAudio: Bool
        var webcamPreview: Bool
        var audioOutput: String?
        var resolution: ScreenShareResolution
        var pickerMode: ScreenSharePickerMode
        var appVeil: [String]
        var controllerDrawPersist: Bool
        var sharerDrawPersist: Bool
        var lastMode: StoredMode?
        var dockIconWhileViewing: Bool
    }

    nonisolated static var transcriptionModel: URL {
        MacSettings.supportDirectory.appendingPathComponent("models/ggml-large-v3-turbo-q5_0.bin")
    }

    nonisolated static var transcriptsDirectory: URL {
        MacSettings.supportDirectory.appendingPathComponent("transcripts", isDirectory: true)
    }

    private func coreSettings() -> CoreSettings {
        let s = settings
        let model = Self.transcriptionModel
        let transcription = s.transcribe && FileManager.default.fileExists(atPath: model.path)
            ? TranscriptionSettings(
                modelPath: model.path,
                transcriptsDirectory: Self.transcriptsDirectory.path,
                language: s.transcriptionLanguage
            )
            : nil
        return CoreSettings(
            noiseSuppression: s.noiseSuppression,
            transcription: transcription,
            shareSystemAudio: s.shareSystemAudio,
            webcamPreview: s.webcamPreview,
            audioOutput: s.audioOutput,
            resolution: s.screenShareResolution,
            pickerMode: s.screenSharePickerMode,
            appVeil: s.appVeil.filter(\.enabled).map(\.bundleID),
            controllerDrawPersist: s.controllerDrawPersist,
            sharerDrawPersist: s.sharerDrawPersist,
            lastMode: s.lastMode,
            dockIconWhileViewing: s.showDockIconWhileViewing
        )
    }

    /// Sends hopp_core the settings that changed since it last heard them;
    /// all of them after it (re)started.
    func syncCoreSettings() {
        guard core.isRunning else { return }
        let now = coreSettings()
        let old = lastCoreSettings
        func changed<T: Equatable>(_ path: KeyPath<CoreSettings, T>) -> Bool {
            old.map { $0[keyPath: path] != now[keyPath: path] } ?? true
        }
        if changed(\.noiseSuppression) { core.send(.setNoiseSuppression(now.noiseSuppression)) }
        if changed(\.transcription) { core.send(.setTranscription(now.transcription)) }
        if changed(\.shareSystemAudio) { core.send(.setShareSystemAudio(now.shareSystemAudio)) }
        if changed(\.webcamPreview) { core.send(.setWebcamPreview(now.webcamPreview)) }
        if changed(\.audioOutput) { core.send(.setAudioOutput(now.audioOutput)) }
        if changed(\.resolution) { core.send(.setScreenShareResolution(now.resolution)) }
        if changed(\.pickerMode) { core.send(.setScreenSharePickerMode(now.pickerMode)) }
        if changed(\.appVeil) { core.send(.setAppVeilBundleIDs(now.appVeil)) }
        if changed(\.controllerDrawPersist) { core.send(.controllerDrawPersistChanged(now.controllerDrawPersist)) }
        if changed(\.sharerDrawPersist), old != nil { core.send(.sharerDrawPersistChanged(now.sharerDrawPersist)) }
        if changed(\.lastMode), let mode = now.lastMode { core.send(.lastModeChanged(mode)) }
        if changed(\.dockIconWhileViewing) { core.send(.setDockIconWhileViewing(now.dockIconWhileViewing)) }
        lastCoreSettings = now
    }

    /// Follows the update settings, and tells the updater.
    private func watchUpdateSettings() {
        withObservationTracking {
            _ = (settings.automaticUpdates, settings.betaUpdates)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updater.settingsChanged()
                self?.watchUpdateSettings()
            }
        }
    }

    /// Follows the settings, and passes hopp_core what changed.
    private func watchCoreSettings() {
        withObservationTracking {
            _ = coreSettings()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.syncCoreSettings()
                self?.watchCoreSettings()
            }
        }
    }
}

/// The dot on the menu bar icon.
enum TrayDot {
    /// In a call: green.
    case call
    /// A call we missed: red.
    case missed
}
