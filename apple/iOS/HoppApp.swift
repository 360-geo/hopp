import Intents
import SwiftUI

@main
struct HoppApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                // A Hopp call in the Phone app's recents, tapped: call back.
                .onContinueUserActivity("INStartCallIntent") { activity in
                    let intent = activity.interaction?.intent as? INStartCallIntent
                    // A teammate's email address (or id, from older calls), or a room's.
                    if let handle = intent?.contacts?.first?.personHandle?.value {
                        model.callBack(handle)
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // The connection drops while the app is in the background.
            if phase == .active { model.cameToForeground() }
            if phase == .background { model.wentToBackground() }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.isSignedIn {
                TeammatesView()
            } else {
                SignInView()
            }
        }
        .fullScreenCover(isPresented: .constant(model.callState != .idle)) {
            CallView()
        }
    }
}
