import CorvusCore
import SwiftUI
import WebKit

/// Signal answered a send with "proof required": the user solves Signal's captcha here, its answer goes to
/// the server, and the messages that waited for it are sent again.
struct CaptchaSheet: View {
    @Environment(AppModel.self) private var model
    let challenge: String
    @State private var error: String?
    @State private var submitting = false
    @State private var reload = 0

    static let url = URL(string: "https://signalcaptchas.org/challenge/generate.html")!

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Solve the captcha to keep sending").font(TypeScale.headline)
                Spacer()
                if submitting { ProgressView().controlSize(.small) }
            }
            .padding(14)
            Divider()
            CaptchaWebView(url: Self.url) { captcha in submit(captcha) }
                .id(reload)
                .frame(width: 480, height: 560)
            Divider()
            HStack {
                if let error { Text(error).foregroundStyle(.red).lineLimit(2) }
                Spacer()
                Button("Cancel") { model.captchaChallenge = nil }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
    }

    private func submit(_ captcha: String) {
        guard !submitting else { return }
        submitting = true
        error = nil
        Task {
            let e = await model.submitCaptcha(captcha, challenge: challenge)
            submitting = false
            if let e {
                error = "Signal did not accept it: \(e)"
                reload += 1 // a fresh captcha
            }
        }
    }
}

/// The captcha page. Once solved it navigates to `signalcaptcha://…`: that address is the answer.
private struct CaptchaWebView: NSViewRepresentable {
    let url: URL
    let solved: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(solved: solved) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.solved = solved }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var solved: (String) -> Void
        init(solved: @escaping (String) -> Void) { self.solved = solved }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if let url = action.request.url, url.scheme == "signalcaptcha" {
                decisionHandler(.cancel)
                solved(url.absoluteString)
                return
            }
            decisionHandler(.allow)
        }
    }
}
