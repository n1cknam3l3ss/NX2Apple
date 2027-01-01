import Foundation
import SwiftUI
#if os(iOS)
@preconcurrency import WebKit
#endif

/// Discord Rich Presence account settings of the shell. The token and the cached username live in the
/// standard defaults, which the game framework's DiscordGateway reads when the host starts a game.
struct DiscordSettingsSection: View {
    @State private var token = UserDefaults.standard.string(forKey: "discord_token") ?? ""
    @State private var username = UserDefaults.standard.string(forKey: "discord_username") ?? ""
    @State private var showLogin = false
    @State private var showManualAlert = false
    @State private var manualToken = ""
    var onLoginPresentedChange: (Bool) -> Void = { _ in }

    private var isConnected: Bool { !token.isEmpty }

    var body: some View {
        Section {
            if isConnected {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: username.isEmpty ? ShellStrings.text("Connected") : "@\(username)")
                        Text(ShellStrings.text("Rich Presence is active while you play."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("shellSettings.discord.connected")

                Button(role: .destructive) {
                    logOut()
                } label: {
                    Label(ShellStrings.text("Log out"), systemImage: "rectangle.portrait.and.arrow.right")
                        .labelStyle(SettingsRowLabelStyle())
                }
                .accessibilityIdentifier("shellSettings.discord.logout")
                .shellTarget("shs.discord.logout", action: logOut)
            } else {
                #if os(iOS)
                Button {
                    showLogin = true
                } label: {
                    Label(ShellStrings.text("Log in to Discord…"), systemImage: "bubble.left.and.bubble.right.fill")
                        .labelStyle(SettingsRowLabelStyle())
                }
                .accessibilityIdentifier("shellSettings.discord.login")
                .shellTarget("shs.discord.login") { showLogin = true }
                #endif
                Button {
                    manualToken = ""
                    showManualAlert = true
                } label: {
                    Label(ShellStrings.text("Enter Discord token…"), systemImage: "key")
                        .labelStyle(SettingsRowLabelStyle())
                }
                .accessibilityIdentifier("shellSettings.discord.manual")
                .shellTarget("shs.discord.manual") {
                    manualToken = ""
                    showManualAlert = true
                }
            }
        } header: {
            Text(ShellStrings.text("Discord"))
        } footer: {
            Text(isConnected
                 ? ShellStrings.text("Rich Presence shows your game, original cover art and in-game location on Discord.")
                 : ShellStrings.text("Log in to show your game, original cover art and in-game location on Discord while you play."))
        }
        #if os(iOS)
        .sheet(isPresented: $showLogin) {
            DiscordLoginSheet(isPresented: $showLogin) { newToken, newUsername in
                store(token: newToken, username: newUsername)
            }
        }
        #endif
        .alert(ShellStrings.text("Discord token"), isPresented: $showManualAlert) {
            TextField(ShellStrings.text("User token"), text: $manualToken)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            Button(ShellStrings.text("Save")) {
                let clean = manualToken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { return }
                store(token: clean, username: "")
                Task { @MainActor in
                    if let name = await DiscordAccount.fetchUsername(token: clean) {
                        store(token: clean, username: name)
                    }
                }
            }
            Button(ShellStrings.text("Cancel"), role: .cancel) {}
        }
        .onChange(of: showLogin) { _, presented in
            onLoginPresentedChange(presented)
        }
        .onAppear {
            token = UserDefaults.standard.string(forKey: "discord_token") ?? ""
            username = UserDefaults.standard.string(forKey: "discord_username") ?? ""
        }
    }

    private func store(token newToken: String, username newUsername: String) {
        UserDefaults.standard.set(newToken, forKey: "discord_token")
        if !newUsername.isEmpty {
            UserDefaults.standard.set(newUsername, forKey: "discord_username")
        } else {
            UserDefaults.standard.removeObject(forKey: "discord_username")
        }
        token = newToken
        username = newUsername
    }

    private func logOut() {
        UserDefaults.standard.removeObject(forKey: "discord_token")
        UserDefaults.standard.removeObject(forKey: "discord_username")
        token = ""
        username = ""
    }
}

enum DiscordAccount {
    /// Reads the display name of the account a user token belongs to, or nil when Discord is unreachable.
    static func fetchUsername(token: String) async -> String? {
        guard let url = URL(string: "https://discord.com/api/v9/users/@me") else { return nil }
        var request = URLRequest(url: url)
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.setValue("Discord iOS", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (json["global_name"] as? String) ?? (json["username"] as? String)
    }
}

#if os(iOS)
/// Opens the Discord web login and hands the extracted user token to the shell.
struct DiscordLoginSheet: View {
    @Binding var isPresented: Bool
    let onLoggedIn: (String, String) -> Void
    @State private var loading = true

    var body: some View {
        NavigationStack {
            ZStack {
                DiscordWebView(onTokenExtracted: { token in
                    Task { @MainActor in
                        let username = await DiscordAccount.fetchUsername(token: token) ?? "User"
                        onLoggedIn(token, username)
                        isPresented = false
                    }
                }, onLoadingChanged: { isLoading in
                    loading = isLoading
                })
                if loading {
                    ProgressView(ShellStrings.text("Connecting to Discord…"))
                        .padding()
                        .background(.ultraThinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .navigationTitle(ShellStrings.text("Discord Login"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ShellStrings.text("Cancel")) { isPresented = false }
                }
            }
        }
    }
}

@MainActor
struct DiscordWebView: UIViewRepresentable {
    let onTokenExtracted: (String) -> Void
    let onLoadingChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTokenExtracted: onTokenExtracted, onLoadingChanged: onLoadingChanged)
    }

    func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "discordAuth")

        // Intercept XMLHttpRequest, fetch, and webpackChunkdiscord_app
        let scriptSource = """
        (function() {
            function checkToken(val) {
                if (typeof val === 'string' && val.length > 30 && !val.startsWith('Bot ') && val.indexOf('.') !== -1) {
                    window.webkit.messageHandlers.discordAuth.postMessage(val);
                }
            }
            var origSetHeader = XMLHttpRequest.prototype.setRequestHeader;
            XMLHttpRequest.prototype.setRequestHeader = function(h, v) {
                if (h && h.toLowerCase() === 'authorization') checkToken(v);
                return origSetHeader.apply(this, arguments);
            };
            var origFetch = window.fetch;
            window.fetch = function() {
                var args = arguments;
                if (args[1] && args[1].headers) {
                    var h = args[1].headers;
                    var auth = h['Authorization'] || h['authorization'];
                    if (auth) checkToken(auth);
                }
                return origFetch.apply(this, args).then(function(res) {
                    if (res && res.url) {
                        if (res.url.indexOf('/api/v9/auth/login') !== -1 || res.url.indexOf('/api/v9/auth/mfa') !== -1) {
                            try {
                                res.clone().json().then(function(data) {
                                    if (data && data.token) checkToken(data.token);
                                });
                            } catch(e) {}
                        }
                    }
                    return res;
                });
            };
            var tokenFound = false;
            function pollWebpack() {
                if (tokenFound) return;
                try {
                    if (window.webpackChunkdiscord_app) {
                        var m = [];
                        window.webpackChunkdiscord_app.push([['__probe__'], {}, function(e) {
                            for (var c in e.c) m.push(e.c[c]);
                        }]);
                        for (var i = 0; i < m.length; i++) {
                            var exp = m[i] && m[i].exports;
                            if (exp && exp.default && typeof exp.default.getToken === 'function') {
                                var t = exp.default.getToken();
                                if (t) {
                                    tokenFound = true;
                                    checkToken(t);
                                    return;
                                }
                            }
                        }
                    }
                } catch(e) {}
                setTimeout(pollWebpack, 1000);
            }
            setTimeout(pollWebpack, 1500);
        })();
        """
        let userScript = WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        contentController.addUserScript(userScript)

        let config = WKWebViewConfiguration()
        config.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

        if let url = URL(string: "https://discord.com/login") {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let onTokenExtracted: (String) -> Void
        let onLoadingChanged: (Bool) -> Void
        private var handled = false

        init(onTokenExtracted: @escaping (String) -> Void, onLoadingChanged: @escaping (Bool) -> Void) {
            self.onTokenExtracted = onTokenExtracted
            self.onLoadingChanged = onLoadingChanged
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "discordAuth",
                  let token = message.body as? String,
                  !handled else { return }
            let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanToken.count > 30 {
                handled = true
                onTokenExtracted(cleanToken)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoadingChanged(false)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onLoadingChanged(false)
        }
    }
}
#endif
