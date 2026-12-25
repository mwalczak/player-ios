import BunnyCore
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var app

    private struct CatalogKey: Equatable {
        let loadedAt: Date?
        let library: [AnyHashable]
    }

    var body: some View {
        @Bindable var app = app
        let lib = app.library.library
        Group {
            if app.settings.credentials == nil { LoginView() } else { MainView() }
        }
        .task(id: app.settings.credentials) { await app.loadCatalog() }
        .task(id: CatalogKey(loadedAt: app.catalog.catalog?.loadedAt, library: [lib.hiddenCategories])) { await app.refreshBrowsable() }
        // The provider renumbers its catalog now and then: favorites and pins follow their names.
        .task(id: CatalogKey(loadedAt: app.catalog.catalog?.loadedAt, library: [lib.pinnedCategories, lib.pinnedNames, lib.favorites])) {
            if let catalog = app.catalog.catalog { await app.library.fit(to: catalog) }
        }
        .fullScreenCover(item: $app.queue) { queue in
            if let creds = app.settings.credentials { PlayerScreen(queue: queue, creds: creds, app: app) }
        }
    }
}

struct LoginView: View {
    @Environment(AppModel.self) private var app
    @State private var server = ""
    @State private var username = ""
    @State private var password = ""
    @State private var link = ""
    @State private var usingLink = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "play.tv.fill").font(.system(size: 52)).foregroundStyle(Color.accentColor)
                Text("Bunny Player").font(.largeTitle.bold())
                Text("Sign in with the Xtream Codes details from your provider (e.g. the mybunny.tv account page or welcome email). Your favorites and lists from other devices come along.")
                    .foregroundStyle(.secondary)

                VStack(spacing: 12) {
                    if usingLink {
                        field("M3U playlist link", text: $link).keyboardType(.URL)
                            .onChange(of: link) { _, link in
                                guard let creds = ServerUrls.parseM3uLink(link) else { return }
                                (server, username, password) = (creds.server, creds.username, creds.password)
                            }
                    }
                    field("Server URL", text: $server).keyboardType(.URL).textContentType(.URL)
                    field("Username", text: $username).textContentType(.username)
                    SecureField("Password", text: $password).textContentType(.password).fieldStyle()
                }
                .onSubmit(signIn)

                if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("login-error") }
                Button(action: signIn) {
                    HStack {
                        if busy { ProgressView().tint(.black) }
                        Text("Sign in").bold()
                    }
                    .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(.black)
                .disabled(busy)
                Button(usingLink ? "Type the details instead" : "I have an M3U link") { usingLink.toggle() }
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: 480)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.background)
        .onAppear { if server.isEmpty { server = app.settings.lastServer } }
    }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text).textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle()
    }

    private func signIn() {
        let creds = Credentials(server: ServerUrls.normalizeServer(server), username: username.trimmingCharacters(in: .whitespaces), password: password)
        if creds.server.isEmpty || creds.username.isEmpty || creds.password.isEmpty {
            error = "Fill in the server URL, username and password."
            return
        }
        busy = true
        error = nil
        Task {
            do { try await app.signIn(creds) } catch { self.error = error.localizedDescription }
            busy = false
        }
    }
}

private extension View {
    func fieldStyle() -> some View {
        padding(14).background(Color.card, in: RoundedRectangle(cornerRadius: 12))
    }
}
