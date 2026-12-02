import AuthenticationServices
import UIKit
import Security
import MobileCodeCore

/// Implements the two delegate protocols the engine requires from the front end.
final class FrontendBridge: NSObject, FrontendMemorySlimmingDelegate, WebAuthenticationPresenter, @unchecked Sendable {
    private weak var model: AppModel?
    @MainActor private var browserSession: ASWebAuthenticationSession?

    @MainActor init(model: AppModel) {
        self.model = model
    }

    // MARK: FrontendMemorySlimmingDelegate

    func releaseWebViewPreviews() async {
        await MainActor.run { model?.media.webViewsSuspended = true }
    }

    func pauseTerminalMetalRendering() async {
        // The text terminal re-renders only on new data; nothing to pause beyond web previews.
    }

    func resumeFrontendRendering() async {
        await MainActor.run { model?.media.webViewsSuspended = false }
    }

    // MARK: WebAuthenticationPresenter

    func authenticate(url: URL, callbackScheme: String?) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            Task { @MainActor in
                let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { callback, error in
                    if let callback { continuation.resume(returning: callback) }
                    else { continuation.resume(throwing: error ?? URLError(.userCancelledAuthentication)) }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                session.start()
            }
        }
    }
}

extension FrontendBridge {
    /// Shows `url` in the system authentication browser without waiting for a callback scheme:
    /// harness logins finish inside the guest (loopback redirect or pasted code), and the app
    /// closes the sheet once the CLI reports it is signed in.
    @MainActor func beginBrowserSession(_ url: URL) {
        browserSession?.cancel()
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, _ in
            Task { @MainActor in self?.browserSession = nil }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        browserSession = session
        if !session.start() {
            browserSession = nil
            UIApplication.shared.open(url)
        }
    }

    @MainActor func cancelBrowserSession() {
        browserSession?.cancel()
        browserSession = nil
    }
}

extension FrontendBridge: ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }
}

/// Native API settings: non-secret fields in UserDefaults, API key in the Keychain.
enum NativeConfigStore {
    private static let defaultsKey = "mc.native.config"
    private static let keychainAccount = "mobilecode.native.apikey"

    private struct Stored: Codable {
        var backend: NativeAPIBackendKind
        var endpoint: URL
        var model: String
        var maxIterations: Int
    }

    static func load() -> NativeAgentConfig? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        return NativeAgentConfig(backend: s.backend, endpointURL: s.endpoint, apiKey: readKey() ?? "",
                                 modelID: s.model, maxIterations: s.maxIterations)
    }

    static func save(_ cfg: NativeAgentConfig) {
        let s = Stored(backend: cfg.backend, endpoint: cfg.endpointURL, model: cfg.modelID, maxIterations: cfg.maxIterations)
        UserDefaults.standard.set(try? JSONEncoder().encode(s), forKey: defaultsKey)
        writeKey(cfg.apiKey)
    }

    private static func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: keychainAccount]
    }

    private static func readKey() -> String? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func writeKey(_ key: String) {
        SecItemDelete(baseQuery() as CFDictionary)
        guard !key.isEmpty else { return }
        var q = baseQuery()
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
