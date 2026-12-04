import AuthenticationServices
import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @State private var pastedToken = ""
    @State private var signingIn = false

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    TextField("hopp.example.com", text: $model.server)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Server")
                } footer: {
                    Text("The same server as in the desktop app's settings.")
                }

                Section {
                    Button {
                        Task { await signIn() }
                    } label: {
                        HStack {
                            Text("Sign in")
                            if signingIn { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(model.server.isEmpty || signingIn)
                }

                Section {
                    SecureField("Token", text: $pastedToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Use token") { model.signIn(token: pastedToken) }
                        .disabled(model.server.isEmpty || pastedToken.isEmpty)
                } header: {
                    Text("Or paste a token")
                } footer: {
                    Text("From the web app's Settings page, as for the desktop app.")
                }
            }
            .navigationTitle("Hopp")
            .noticeAlert()
        }
    }

    private func signIn() async {
        signingIn = true
        defer { signingIn = false }
        do {
            let callback = try await webAuthenticationSession.authenticate(
                using: model.loginURL(),
                callbackURLScheme: "hopp",
                preferredBrowserSession: .shared
            )
            model.signIn(callbackURL: callback)
        } catch ASWebAuthenticationSessionError.canceledLogin {
            // The user closed the sign-in sheet.
        } catch {
            model.notice = "Signing in failed: \(error.localizedDescription)"
        }
    }
}

extension View {
    /// Shows the model's notice, once, as an alert.
    func noticeAlert() -> some View {
        modifier(NoticeAlert())
    }
}

private struct NoticeAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(
            model.notice ?? "",
            isPresented: Binding(
                get: { model.notice != nil },
                set: { if !$0 { model.notice = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        }
    }
}
