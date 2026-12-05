import AVFoundation
import CallKit

/// Hopp calls as phone calls, to iOS: the system's call screen (also on the
/// lock screen), CarPlay and Bluetooth car kits, and the audio session that
/// the system activates for a call.
///
/// The app's own buttons go through here too (`startCall`, `answer`, `end`,
/// `setMuted`), so the system's and the app's screens agree; the system then
/// asks the model to do it (`performCall` and so on). Each returns false when
/// there's no CallKit call to act on, and the model acts directly.
@MainActor
final class CallKitBridge: NSObject {
    weak var model: AppModel?

    private let provider: CXProvider
    private let controller = CXCallController()
    /// The call iOS knows about, with whom; nil once it ended (or iOS ended it).
    private var current: (uuid: UUID, outgoing: Bool, peerId: String)?

    override init() {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        // A teammate by their email address, which the Phone app finds in
        // the user's contacts; a room (or a teammate without one) by its id.
        configuration.supportedHandleTypes = [.emailAddress, .generic]
        // In the Phone app's recents; tapping one calls back (HoppApp).
        configuration.includesCallsInRecents = true
        provider = CXProvider(configuration: configuration)
        super.init()
        provider.setDelegate(self, queue: nil) // the main queue
    }

    // MARK: The app asks

    /// Starts an outgoing call (or a take-over) with `peerId`, known to iOS
    /// by `handle`; iOS then calls `performCall`.
    func startCall(to peerId: String, handle: String, name: String) async -> Bool {
        let uuid = UUID()
        let handle = Self.handle(handle)
        current = (uuid, true, peerId)
        do {
            try await controller.request(CXTransaction(action: CXStartCallAction(call: uuid, handle: handle)))
        } catch {
            print("callkit: starting the call failed: \(error)")
            if current?.uuid == uuid { current = nil }
            return false
        }
        provider.reportCall(with: uuid, updated: update(handle: handle, name: name))
        return true
    }

    /// Shows a teammate's call on the system's call screen; it rings there.
    /// Known at once, so a call that ends before iOS answers still ends there.
    /// Once only: the push and the connection may both bring the same call.
    func reportIncoming(from callerId: String, handle: String, name: String) {
        if isRinging(from: callerId) { return }
        report(from: callerId, handle: handle, name: name, completion: {})
    }

    /// The same for a VoIP push, which iOS wants a call reported for every
    /// time, before `completion`: one that's ringing already is reported
    /// again (iOS just says it knows it), and one that comes in another
    /// call is reported and ended at once.
    func reportPushed(from callerId: String, handle value: String, name: String, completion: @escaping () -> Void) {
        let handle = Self.handle(value)
        if let current, isRinging(from: callerId) {
            provider.reportNewIncomingCall(with: current.uuid, update: update(handle: handle, name: name)) { _ in
                completion()
            }
        } else if current != nil {
            let uuid = UUID()
            provider.reportNewIncomingCall(with: uuid, update: update(handle: handle, name: name)) { _ in
                Task { @MainActor in
                    self.provider.reportCall(with: uuid, endedAt: nil, reason: .unanswered)
                    completion()
                }
            }
        } else {
            report(from: callerId, handle: value, name: name, completion: completion)
        }
    }

    /// `callerId`'s call is the one ringing.
    func isRinging(from callerId: String) -> Bool {
        guard let current else { return false }
        return !current.outgoing && current.peerId == callerId
    }

    private func report(from callerId: String, handle: String, name: String, completion: @escaping () -> Void) {
        let uuid = UUID()
        current = (uuid, false, callerId)
        let handle = Self.handle(handle)
        provider.reportNewIncomingCall(with: uuid, update: update(handle: handle, name: name)) { error in
            Task { @MainActor in
                if let error {
                    // Focus or Do Not Disturb, for one: the app's own screen still shows it.
                    print("callkit: reporting the incoming call failed: \(error)")
                    if self.current?.uuid == uuid { self.current = nil }
                }
                completion()
            }
        }
    }

    func answer() -> Bool {
        guard let current, !current.outgoing else { return false }
        request(CXAnswerCallAction(call: current.uuid))
        return true
    }

    func end() -> Bool {
        guard let current else { return false }
        request(CXEndCallAction(call: current.uuid))
        return true
    }

    func setMuted(_ muted: Bool) -> Bool {
        guard let current else { return false }
        request(CXSetMutedCallAction(call: current.uuid, muted: muted))
        return true
    }

    // MARK: The engine tells

    func connecting() {
        guard let current, current.outgoing else { return }
        provider.reportOutgoingCall(with: current.uuid, startedConnectingAt: nil)
    }

    func connected() {
        guard let current, current.outgoing else { return }
        provider.reportOutgoingCall(with: current.uuid, connectedAt: nil)
    }

    /// The call ended other than through iOS: the other side, a failure.
    func ended(_ reason: CXCallEndedReason = .remoteEnded) {
        guard let current else { return }
        provider.reportCall(with: current.uuid, endedAt: nil, reason: reason)
        self.current = nil
    }

    // MARK: Helpers

    /// An email address, or else an id.
    private static func handle(_ value: String) -> CXHandle {
        CXHandle(type: value.contains("@") ? .emailAddress : .generic, value: value)
    }

    private func update(handle: CXHandle, name: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = handle
        update.localizedCallerName = name
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        return update
    }

    private func request(_ action: CXCallAction) {
        controller.request(CXTransaction(action: action)) { error in
            if let error { print("callkit: \(type(of: action)) failed: \(error)") }
        }
    }
}

extension CallKitBridge: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            current = nil
            model?.performHangUp()
            model?.audioDeactivated()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated {
            model?.performCall(handle: action.handle.value)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        MainActor.assumeIsolated {
            guard let model else { return action.fail() }
            model.performAccept { picked in picked ? action.fulfill() : action.fail() }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            if current?.uuid == action.callUUID { current = nil }
            model?.performHangUp()
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            model?.performSetMuted(action.isMuted)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated { model?.audioActivated() }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated { model?.audioDeactivated() }
    }
}
