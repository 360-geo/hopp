import Foundation
import PushKit

/// The VoIP pushes the server sends for an incoming call. iOS hands them to
/// the app even when it's suspended or not running, and launches it for
/// them; the app must then show the call through CallKit, before
/// `completion`, or iOS stops delivering them.
@MainActor
final class VoIPPush: NSObject {
    /// The device's push token, in hex; nil once iOS took it back.
    var onToken: ((String?) -> Void)?
    /// A teammate rings: show it, then call the completion. `email` is
    /// empty from servers before 1.4.0-beta.8.
    var onIncomingCall: ((_ callerId: String, _ name: String, _ email: String, _ completion: @escaping () -> Void) -> Void)?

    private let registry = PKPushRegistry(queue: .main)

    override init() {
        super.init()
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
    }

    /// The token iOS gave last, if any.
    var token: String? {
        registry.pushToken(for: .voIP).map(Self.hex)
    }

    private nonisolated static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

extension VoIPPush: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate credentials: PKPushCredentials, for type: PKPushType) {
        let token = Self.hex(credentials.token)
        MainActor.assumeIsolated { onToken?(token) }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        MainActor.assumeIsolated { onToken?(nil) }
    }

    nonisolated func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        let callerId = payload.dictionaryPayload["caller_id"] as? String ?? ""
        let name = payload.dictionaryPayload["caller_name"] as? String ?? ""
        let email = payload.dictionaryPayload["caller_email"] as? String ?? ""
        MainActor.assumeIsolated {
            guard let onIncomingCall else { return completion() }
            onIncomingCall(callerId, name.isEmpty ? "Teammate" : name, email, completion)
        }
    }
}
