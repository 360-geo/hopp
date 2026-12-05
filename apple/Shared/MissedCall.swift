import Foundation

/// A call we didn't take.
struct MissedCall: Codable, Hashable, Identifiable {
    let callerID: String
    let at: Date
    var id: String { callerID }

    static func notificationID(_ callerID: String) -> String { "missed-\(callerID)" }

    /// Kept across restarts, like the desktop app's.
    static func saved() -> [MissedCall] {
        UserDefaults.standard.data(forKey: "missedCalls")
            .flatMap { try? JSONDecoder().decode([MissedCall].self, from: $0) } ?? []
    }

    static func save(_ calls: [MissedCall]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(calls), forKey: "missedCalls")
    }
}
