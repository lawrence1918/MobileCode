import Foundation
import Security

/// Stores harness API keys typed by the user. Keys never leave the device except as environment
/// variables of the guest harness process (or once via `$MC_API_KEY` for a CLI's own login command),
/// or inside the guest CLI's own mode-0600 config file when Relay mode is enabled.
public protocol HarnessCredentialStore: Sendable {
    func apiKey(for kind: AgentProviderKind) -> String?
    func setAPIKey(_ key: String?, for kind: AgentProviderKind)
    func relayAPIKey(for kind: AgentProviderKind) -> String?
    func setRelayAPIKey(_ key: String?, for kind: AgentProviderKind)
}

public extension HarnessCredentialStore {
    func relayAPIKey(for kind: AgentProviderKind) -> String? { nil }
    func setRelayAPIKey(_ key: String?, for kind: AgentProviderKind) {}
}

public struct KeychainHarnessCredentialStore: HarnessCredentialStore {
    public init() {}

    private func query(_ kind: AgentProviderKind, service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: kind.rawValue]
    }

    private func read(_ kind: AgentProviderKind, service: String) -> String? {
        var q = query(kind, service: service)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    private func write(_ key: String?, for kind: AgentProviderKind, service: String) {
        SecItemDelete(query(kind, service: service) as CFDictionary)
        guard let key, !key.isEmpty else { return }
        var q = query(kind, service: service)
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    public func apiKey(for kind: AgentProviderKind) -> String? {
        read(kind, service: "mobilecode.harness")
    }

    public func setAPIKey(_ key: String?, for kind: AgentProviderKind) {
        write(key, for: kind, service: "mobilecode.harness")
    }

    public func relayAPIKey(for kind: AgentProviderKind) -> String? {
        read(kind, service: "mobilecode.harness.relay")
    }

    public func setRelayAPIKey(_ key: String?, for kind: AgentProviderKind) {
        write(key, for: kind, service: "mobilecode.harness.relay")
    }
}

public final class InMemoryHarnessCredentialStore: HarnessCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var keys: [AgentProviderKind: String] = [:]
    private var relayKeys: [AgentProviderKind: String] = [:]
    public init() {}
    public func apiKey(for kind: AgentProviderKind) -> String? { lock.withLock { keys[kind] } }
    public func setAPIKey(_ key: String?, for kind: AgentProviderKind) {
        lock.withLock { keys[kind] = (key?.isEmpty ?? true) ? nil : key }
    }
    public func relayAPIKey(for kind: AgentProviderKind) -> String? { lock.withLock { relayKeys[kind] } }
    public func setRelayAPIKey(_ key: String?, for kind: AgentProviderKind) {
        lock.withLock { relayKeys[kind] = (key?.isEmpty ?? true) ? nil : key }
    }
}
