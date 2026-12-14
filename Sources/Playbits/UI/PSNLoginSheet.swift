import SwiftUI
import WebKit

struct PSNLoginSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var clientDuid: String = ""
    @State private var authURL: URL?
    @State private var manualRedirectURL = ""
    @State private var isExchanging = false
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Image(systemName: "playstation.logo")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign in to PlayStation Network")
                        .font(.system(size: 18, weight: .bold))
                    Text("Enables automatic PS5/PS4 discovery & Remote Play over the Internet")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open in Browser") {
                    if let authURL {
                        openURL(authURL)
                    }
                }
                .buttonStyle(.bordered)
            }

            if let authURL {
                PSNWebView(url: authURL) { redirectURL in
                    completeLogin(with: redirectURL)
                }
                .frame(minHeight: 420)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(0.12), lineWidth: 1))
            }

            HStack(spacing: 8) {
                TextField("Or paste redirect URL (https://remoteplay.dl.playstation.net/remoteplay/redirect?code=...)", text: $manualRedirectURL)
                    .textFieldStyle(.roundedBorder)
                Button("Submit URL") {
                    completeLogin(with: manualRedirectURL)
                }
                .disabled(isExchanging || manualRedirectURL.isEmpty)
            }

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                if appState.isPSNSignedIn {
                    Button("Sign Out of PSN", role: .destructive) {
                        Task {
                            await appState.signOutPSN()
                            dismiss()
                        }
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if isExchanging {
                    ProgressView().controlSize(.small)
                    Text("Completing sign-in…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 620, height: 600)
        #endif
        .onAppear {
            let duid = appState.generatePSNClientDuid()
            clientDuid = duid
            authURL = appState.makePSNAuthorizeURL(clientDuid: duid)
        }
    }

    private func completeLogin(with redirectURL: String) {
        guard !isExchanging else { return }
        isExchanging = true
        errorText = nil
        Task {
            do {
                try await appState.completePSNLogin(redirectURL: redirectURL, clientDuid: clientDuid)
                isExchanging = false
                dismiss()
            } catch {
                isExchanging = false
                errorText = error.localizedDescription
            }
        }
    }
}

#if os(macOS)
private struct PSNWebView: NSViewRepresentable {
    let url: URL
    let onRedirect: (String) -> Void

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onRedirect: onRedirect)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onRedirect: (String) -> Void
        private var didCapture = false

        init(onRedirect: @escaping (String) -> Void) {
            self.onRedirect = onRedirect
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let urlStr = navigationAction.request.url?.absoluteString,
               urlStr.hasPrefix(PSNAuthManager.redirectURI),
               urlStr.contains("code=") {
                if !didCapture {
                    didCapture = true
                    onRedirect(urlStr)
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
#elseif os(iOS)
private struct PSNWebView: UIViewRepresentable {
    let url: URL
    let onRedirect: (String) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onRedirect: onRedirect)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let onRedirect: (String) -> Void
        private var didCapture = false

        init(onRedirect: @escaping (String) -> Void) {
            self.onRedirect = onRedirect
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if let urlStr = navigationAction.request.url?.absoluteString,
               urlStr.hasPrefix(PSNAuthManager.redirectURI),
               urlStr.contains("code=") {
                if !didCapture {
                    didCapture = true
                    onRedirect(urlStr)
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
#endif
