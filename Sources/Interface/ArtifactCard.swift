import SwiftUI
import WebKit

struct ArtifactCard: View {
    @EnvironmentObject private var app: ApplicationController
    let card: Artifact
    let expanded: Bool
    @State private var unavailable = false

    var body: some View {
        VStack(spacing: 0) {
            if !expanded {
                HStack {
                    Text(card.title).font(.headline)
                    Spacer()
                    RoundButton("arrow.up.left.and.arrow.down.right", "Открыть в отдельном окне") { app.present(card) }
                }.padding(.horizontal, 12).padding(.vertical, 4)
                Divider()
            }
            if let seed = card.qr {
                QRForm(seed: seed, photo: photo)
            } else if unavailable {
                ContentUnavailableView("Не удалось открыть карточку", systemImage: "doc")
            } else {
                LocalArtifactPage(artifact: card) { unavailable = true }
                    .frame(height: expanded ? nil : min(510, max(180, card.height)))
                    .frame(maxWidth: .infinity, maxHeight: expanded ? .infinity : nil)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : 17))
        .overlay {
            if !expanded { RoundedRectangle(cornerRadius: 17).strokeBorder(.primary.opacity(0.10)) }
        }
    }

    private var photo: Data? {
        let items = app.workspace.chat.items
        guard let index = items.firstIndex(where: { $0.artifacts.contains(where: { $0.id == card.id }) }),
              index > 0, items[index - 1].localQR == true else { return nil }
        return items[index - 1].attachments.compactMap(\.jpeg).first
    }
}

private struct LocalArtifactPage: NSViewRepresentable {
    let artifact: Artifact
    let onError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Peer connections can bypass the page's subresource loader.
        let disablePeerConnections = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
            Object.defineProperty(window, name, { value: undefined, configurable: false, writable: false });
        }
        """
        config.userContentController.addUserScript(WKUserScript(
            source: disablePeerConnections, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.underPageBackgroundColor = .clear
        webView.allowsLinkPreview = false
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.load(artifact, in: webView, onError: onError)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.loading?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            completionHandler(nil)
        }

        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.deny)
        }

        private var artifactID: UUID?
        private var authorizedLoad: WKNavigation?
        private var expectsDocument = false
        private var onError: (() -> Void)?
        var loading: Task<Void, Never>?

        private static let resourceRule = """
        [
                {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
                {"trigger":{"url-filter":"^about:blank$"},"action":{"type":"ignore-previous-rules"}},
                {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
            ]
        """

        private static let ruleList = Task<WKContentRuleList, Error> {
            guard let list = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "supergem-desktop-local-artifact-v1", encodedContentRuleList: resourceRule
            ) else {
                throw SuperGemError("Не удалось изолировать карточку.")
            }
            return list
        }

        func load(_ artifact: Artifact, in webView: WKWebView, onError: @escaping () -> Void) {
            self.onError = onError
            guard artifactID != artifact.id else { return }
            artifactID = artifact.id
            loading?.cancel()
            loading = Task { [weak self, weak webView] in
                do {
                    let ruleList = try await Self.ruleList.value
                    guard !Task.isCancelled, let self, let webView else { return }
                    webView.configuration.userContentController.removeAllContentRuleLists()
                    webView.configuration.userContentController.add(ruleList)
                    self.expectsDocument = true
                    self.authorizedLoad = webView.loadHTMLString(artifact.html, baseURL: nil)
                } catch {
                    if !Task.isCancelled { self?.onError?() }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard expectsDocument, action.targetFrame?.isMainFrame == true,
                  action.navigationType == .other, action.request.url?.absoluteString == "about:blank" else {
                return .cancel
            }
            expectsDocument = false
            return .allow
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            if navigation === authorizedLoad { onError?() }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if navigation === authorizedLoad { onError?() }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            onError?()
        }
    }
}
