import SwiftUI

/// Hands the engine's events (which arrive on its own threads) to the app.
final class EngineEvents: EngineListener, @unchecked Sendable {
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

extension Profile {
    var name: String { "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces) }
}

extension CallFailure {
    /// Why the call didn't go through, for the user.
    var message: String {
        switch self {
        case .notConnected: "No connection to the Hopp server, so the call can't go through."
        case .offline: "They're offline."
        case .rejected: "They declined the call."
        case .busy: "They're in another call."
        case .alreadyCalling: "Already calling them."
        case .trialEnded: "The trial has ended."
        case .noAnswer: "No answer."
        case .media(let message): "The call failed: \(message)"
        }
    }
}

/// What the app says while the connection to the server is down.
struct ConnectionProblem {
    let title: String
    let reason: String?
    let systemImage: String
    let tint: Color

    init?(_ state: ConnectionState) {
        switch state {
        case .connected, .signedOut:
            return nil
        case .connecting:
            title = "Connecting to Hopp…"
            reason = nil
            systemImage = "arrow.triangle.2.circlepath"
            tint = .secondary
        case .reconnecting(let reason):
            title = "Connection lost. Reconnecting…"
            self.reason = reason
            systemImage = "arrow.triangle.2.circlepath"
            tint = .orange
        case .offline(let reason):
            title = "Offline: can't reach the Hopp server. Retrying…"
            self.reason = reason
            systemImage = "wifi.exclamationmark"
            tint = .red
        }
    }
}

struct Avatar: View {
    let name: String
    var size: CGFloat = 40

    var body: some View {
        Circle()
            .fill(Color.accentColor.opacity(0.15))
            .frame(width: size, height: size)
            .overlay {
                Text(initials)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
    }

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
    }
}
