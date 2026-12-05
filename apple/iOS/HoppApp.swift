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
                    if let userId = intent?.contacts?.first?.personHandle?.value {
                        model.callBack(userId)
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // The connection drops while the app is in the background.
            if phase == .active { model.cameToForeground() }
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
