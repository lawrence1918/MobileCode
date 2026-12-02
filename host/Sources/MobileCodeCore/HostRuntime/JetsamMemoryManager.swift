import Foundation
import CQEMUBridge

public enum MemoryPressureLevel: String, Codable, Equatable, Sendable {
    case normal
    case elevated
    case critical
}

public struct MemoryStatusReport: Equatable, Sendable {
    public let hostFootprintMB: Int
    public let hostAvailableMB: Int
    public let guestUsedMB: Int
    public let guestTotalMB: Int
    public let guestZramUsedMB: Int
    public let guestZramCompressedMB: Int
    public let isHeadlessMode: Bool
    public let pressureLevel: MemoryPressureLevel

    public init(
        hostFootprintMB: Int,
        hostAvailableMB: Int,
        guestUsedMB: Int,
        guestTotalMB: Int,
        guestZramUsedMB: Int,
        guestZramCompressedMB: Int,
        isHeadlessMode: Bool,
        pressureLevel: MemoryPressureLevel
    ) {
        self.hostFootprintMB = hostFootprintMB
        self.hostAvailableMB = hostAvailableMB
        self.guestUsedMB = guestUsedMB
        self.guestTotalMB = guestTotalMB
        self.guestZramUsedMB = guestZramUsedMB
        self.guestZramCompressedMB = guestZramCompressedMB
        self.isHeadlessMode = isHeadlessMode
        self.pressureLevel = pressureLevel
    }
}

/// Callbacks implemented by the SwiftUI Frontend to release heavy UI memory upon entering background.
public protocol FrontendMemorySlimmingDelegate: AnyObject, Sendable {
    /// Immediately tear down active `WKWebView` localhost preview instances.
    func releaseWebViewPreviews() async
    /// Pause Metal/CoreAnimation terminal rendering pipeline to enter headless QEMU mode.
    func pauseTerminalMetalRendering() async
    /// Resume frontend rendering pipelines when returning to foreground.
    func resumeFrontendRendering() async
}

public protocol HostMemorySampler: Sendable {
    func physFootprintBytes() -> UInt64
    func availableMemoryBytes() -> UInt64
}

public struct MachHostMemorySampler: HostMemorySampler {
    public init() {}
    public func physFootprintBytes() -> UInt64 { mc_host_phys_footprint_bytes() }
    public func availableMemoryBytes() -> UInt64 { mc_host_available_memory_bytes() }
}

/// Layer 3 Jetsam Memory Steward:
/// - Tracks iOS host `phys_footprint` + `os_proc_available_memory` alongside Guest RAM/zram telemetry.
/// - Handles `sceneDidEnterBackground` / `sceneWillEnterForeground` to switch to Headless QEMU mode.
/// - Listens to Darwin memory pressure events and notifies scheduler/UI before Jetsam termination.
public actor JetsamMemoryManager {
    public private(set) var isHeadlessMode = false
    public private(set) var latestGuestTelemetry: GuestTelemetrySnapshot?

    private let sampler: HostMemorySampler
    private weak var slimmingDelegate: FrontendMemorySlimmingDelegate?
    private var pressureCallback: (@Sendable (MemoryPressureLevel) async -> Void)?
    private var continuations: [UUID: AsyncStream<MemoryStatusReport>.Continuation] = [:]
    private var pressureSource: DispatchSourceMemoryPressure?

    public init(sampler: HostMemorySampler = MachHostMemorySampler()) {
        self.sampler = sampler
    }

    public func setSlimmingDelegate(_ delegate: FrontendMemorySlimmingDelegate?) {
        self.slimmingDelegate = delegate
    }

    public func setMemoryPressureCallback(_ callback: @escaping @Sendable (MemoryPressureLevel) async -> Void) {
        self.pressureCallback = callback
    }

    public func startMonitoringSystemPressure() {
        guard pressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = source.data
            let level: MemoryPressureLevel = event.contains(.critical) ? .critical : .elevated
            Task {
                await self.handleSystemMemoryPressure(level)
            }
        }
        source.resume()
        self.pressureSource = source
    }

    public func stopMonitoringSystemPressure() {
        pressureSource?.cancel()
        pressureSource = nil
    }

    /// Call from SwiftUI `ScenePhase == .background` or `UIWindowSceneDelegate.sceneDidEnterBackground`.
    /// Immediately releases WKWebView previews and pauses Metal terminal rendering so only headless
    /// QEMU + background notifications remain resident.
    public func handleSceneDidEnterBackground() async -> MemoryStatusReport {
        isHeadlessMode = true
        if let delegate = slimmingDelegate {
            await delegate.releaseWebViewPreviews()
            await delegate.pauseTerminalMetalRendering()
        }
        let report = currentReport()
        broadcast(report)
        return report
    }

    /// Call from SwiftUI `ScenePhase == .active` or `sceneWillEnterForeground`.
    public func handleSceneWillEnterForeground() async -> MemoryStatusReport {
        isHeadlessMode = false
        if let delegate = slimmingDelegate {
            await delegate.resumeFrontendRendering()
        }
        let report = currentReport()
        broadcast(report)
        return report
    }

    /// Feed periodic `guest.telemetry` snapshots from Layer 1 PID 1.
    public func updateGuestTelemetry(_ snapshot: GuestTelemetrySnapshot) -> MemoryStatusReport {
        latestGuestTelemetry = snapshot
        let report = currentReport()
        broadcast(report)
        return report
    }

    public func currentReport() -> MemoryStatusReport {
        let hostFootprintMB = Int(sampler.physFootprintBytes() / (1024 * 1024))
        let hostAvailMB = Int(sampler.availableMemoryBytes() / (1024 * 1024))
        let guestUsedMB = Int((latestGuestTelemetry?.memUsedKB ?? 0) / 1024)
        let guestTotalMB = Int((latestGuestTelemetry?.memTotalKB ?? 0) / 1024)
        let zramUsedMB = Int((latestGuestTelemetry?.zramUsedKB ?? 0) / 1024)
        let zramCompMB = Int((latestGuestTelemetry?.zramCompKB ?? 0) / 1024)

        let level: MemoryPressureLevel
        if hostAvailMB > 0 && hostAvailMB < 180 {
            level = .critical
        } else if (hostAvailMB > 0 && hostAvailMB < 350) || (guestTotalMB > 0 && Double(guestUsedMB) / Double(guestTotalMB) > 0.88) {
            level = .elevated
        } else {
            level = .normal
        }

        return MemoryStatusReport(
            hostFootprintMB: hostFootprintMB,
            hostAvailableMB: hostAvailMB,
            guestUsedMB: guestUsedMB,
            guestTotalMB: guestTotalMB,
            guestZramUsedMB: zramUsedMB,
            guestZramCompressedMB: zramCompMB,
            isHeadlessMode: isHeadlessMode,
            pressureLevel: level
        )
    }

    public func reportStream() -> AsyncStream<MemoryStatusReport> {
        let id = UUID()
        let current = currentReport()
        return AsyncStream { continuation in
            continuation.yield(current)
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    private func handleSystemMemoryPressure(_ level: MemoryPressureLevel) async {
        if level == .critical, let delegate = slimmingDelegate {
            await delegate.releaseWebViewPreviews()
        }
        if let cb = pressureCallback {
            await cb(level)
        }
        broadcast(currentReport())
    }

    private func broadcast(_ report: MemoryStatusReport) {
        for cont in continuations.values {
            cont.yield(report)
        }
    }

    private func removeSubscriber(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}
