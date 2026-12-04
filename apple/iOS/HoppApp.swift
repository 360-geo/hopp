import SwiftUI

@main
struct HoppApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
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
