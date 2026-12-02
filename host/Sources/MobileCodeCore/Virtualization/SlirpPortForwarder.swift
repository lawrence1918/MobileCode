import Foundation
import CQEMUBridge

public enum PortForwardPurpose: String, Codable, Sendable {
    case devServer
    case oauthCallback
    case manual
    case acpBridge
}

public struct PortForwardRule: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let bindAddress: String
    public let hostPort: UInt16
    public let guestPort: UInt16
    public let purpose: PortForwardPurpose
    public let createdAt: Date

    public var localURL: URL? {
        URL(string: "http://\(bindAddress):\(hostPort)")
    }

    public init(
        id: UUID = UUID(),
        bindAddress: String = "127.0.0.1",
        hostPort: UInt16,
        guestPort: UInt16,
        purpose: PortForwardPurpose,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.bindAddress = bindAddress
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.purpose = purpose
        self.createdAt = createdAt
    }
}

public protocol SlirpForwardingBackend: Sendable {
    func addHostForward(bindAddress: String, hostPort: UInt16, guestPort: UInt16) async throws
    func removeHostForward(bindAddress: String, hostPort: UInt16) async throws
}

public enum SlirpForwardError: Error, Equatable, Sendable {
    case backendFailure(Int32)
    case noAvailablePort
}

/// Manages dynamic QEMU Slirp `hostfwd` mappings for localhost dev servers (e.g. :3000) and OAuth callbacks.
public actor SlirpPortForwarder {
    private var rulesByGuestPort: [UInt16: PortForwardRule] = [:]
    private var backend: SlirpForwardingBackend?

    public init(backend: SlirpForwardingBackend? = nil) {
        self.backend = backend
    }

    public func setBackend(_ backend: SlirpForwardingBackend?) {
        self.backend = backend
    }

    /// Forward a guest localhost port to `127.0.0.1:<preferredHostPort>` (or an ephemeral free port if occupied).
    public func forward(
        guestPort: UInt16,
        preferredHostPort: UInt16? = nil,
        purpose: PortForwardPurpose = .devServer
    ) async throws -> PortForwardRule {
        if let existing = rulesByGuestPort[guestPort] {
            return existing
        }

        let hostPort = try selectAvailablePort(preferred: preferredHostPort ?? guestPort)
        if let backend {
            try await backend.addHostForward(bindAddress: "127.0.0.1", hostPort: hostPort, guestPort: guestPort)
        }

        let rule = PortForwardRule(
            bindAddress: "127.0.0.1",
            hostPort: hostPort,
            guestPort: guestPort,
            purpose: purpose
        )
        rulesByGuestPort[guestPort] = rule
        return rule
    }

    /// Remove a port forward rule for `guestPort`.
    public func remove(guestPort: UInt16) async {
        guard let rule = rulesByGuestPort.removeValue(forKey: guestPort) else { return }
        if let backend {
            try? await backend.removeHostForward(bindAddress: rule.bindAddress, hostPort: rule.hostPort)
        }
    }

    /// Synchronize active dev server forwards against listening ports reported by Guest PID 1.
    /// Automatically forwards newly opened dev server ports and removes stale devServer forwards.
    public func syncGuestListeningPorts(_ ports: [ListeningPort]) async -> [PortForwardRule] {
        let activeGuestPorts = Set(ports.map(\.port))

        // Clean up closed dev servers (keep manual & oauth rules untouched until explicitly removed)
        for (guestPort, rule) in rulesByGuestPort where rule.purpose == .devServer {
            if !activeGuestPorts.contains(guestPort) {
                await remove(guestPort: guestPort)
            }
        }

        // Auto-forward newly opened ports (skip privileged system ports < 1024)
        for p in ports where p.port >= 1024 {
            if rulesByGuestPort[p.port] == nil {
                _ = try? await forward(guestPort: p.port, preferredHostPort: p.port, purpose: .devServer)
            }
        }

        return activeRules()
    }

    public func activeRules() -> [PortForwardRule] {
        rulesByGuestPort.values.sorted { $0.guestPort < $1.guestPort }
    }

    public func rule(forGuestPort guestPort: UInt16) -> PortForwardRule? {
        rulesByGuestPort[guestPort]
    }

    public func removeAll() async {
        let ports = Array(rulesByGuestPort.keys)
        for port in ports {
            await remove(guestPort: port)
        }
    }

    private func selectAvailablePort(preferred: UInt16) throws -> UInt16 {
        let usedHostPorts = Set(rulesByGuestPort.values.map(\.hostPort))
        if preferred >= 1024 && !usedHostPorts.contains(preferred) && isLocalPortAvailable(preferred) {
            return preferred
        }
        for candidate in UInt16(18000)..<UInt16(19000) {
            if !usedHostPorts.contains(candidate) && isLocalPortAvailable(candidate) {
                return candidate
            }
        }
        throw SlirpForwardError.noAvailablePort
    }

    private func isLocalPortAvailable(_ port: UInt16) -> Bool {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { close(sock) }

        var opt: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}
