import Foundation

/// A teammate whose calls we missed (the engine's `MissedCall`). The list is
/// the server's: the same on all our devices, and cleared on all at once.
extension MissedCall: Identifiable {
    public var id: String { callerId }

    /// Their last missed call.
    var date: Date { Date(timeIntervalSince1970: TimeInterval(at)) }

    /// "Jan" or "Jan (3)".
    func title(_ name: String) -> String {
        count > 1 ? "\(name) (\(count))" : name
    }

    static func notificationID(_ callerID: String) -> String { "missed-\(callerID)" }

    /// One more missed call from `callerID`, before the server's list
    /// confirms it.
    static func adding(_ callerID: String, to calls: [MissedCall]) -> [MissedCall] {
        let earlier = calls.first { $0.callerId == callerID }
        let call = MissedCall(
            callerId: callerID,
            at: Int64(Date().timeIntervalSince1970),
            count: (earlier?.count ?? 0) + 1
        )
        return [call] + calls.filter { $0.callerId != callerID }
    }

    /// Up to 1.4.0-beta.6 each device kept its own list.
    static func forgetLocalList() {
        UserDefaults.standard.removeObject(forKey: "missedCalls")
    }
}
