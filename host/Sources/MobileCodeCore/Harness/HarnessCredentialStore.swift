import Foundation
import Security

/// Stores harness API keys typed by the user. Keys never leave the device except as environment
/// variables of the guest harness process (or once via `$MC_API_KEY` for a CLI's own login command).
public protocol HarnessCredentialStore: Sendable {
    func apiKey(for kind: AgentProviderKind) -> String?
    func setAPIKey(_ key: String?, for kind: AgentProviderKind)
}

public struct KeychainHarnessCredentialStore: HarnessCredentialStore {
    public init() {}

    private func query(_ kind: AgentProviderKind) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "mobilecode.harness",
         kSecAttrAccount as String: kind.rawValue]
    }

    public func apiKey(for kind: AgentProviderKind) -> String? {
        var q = query(kind)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    public func setAPIKey(_ key: String?, for kind: AgentProviderKind) {
        SecItemDelete(query(kind) as CFDictionary)
        guard let key, !key.isEmpty else { return }
        var q = query(kind)
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

public final class InMemoryHarnessCredentialStore: HarnessCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [AgentProviderKind: String] = [:]
    public init() {}
    public func apiKey(for kind: AgentProviderKind) -> String? { lock.withLock { keys[kind] } }
    public func setAPIKey(_ key: String?, for kind: AgentProviderKind) {
        lock.withLock { keys[kind] = (key?.isEmpty ?? true) ? nil : key }
    }
}
