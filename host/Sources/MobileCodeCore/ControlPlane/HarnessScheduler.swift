import Foundation

public enum MemoryBudgetWarningLevel: String, Codable, Equatable, Sendable {
    case safe
    case caution
    case danger
}

/// Explicit memory forecast exposed to the SwiftUI frontend whenever the user configures
/// `maxActiveHarnesses` or launches a new CLI session.
public struct MemoryBudgetAssessment: Equatable, Sendable {
    public let maxActiveHarnesses: Int
    public let currentActiveCount: Int
    public let currentFrozenCount: Int
    public let vmMemoryLimitMB: Int
    public let zramCapacityMB: Int
    public let estimatedBaseOSMB: Int
    public let estimatedActiveHarnessesMB: Int
    public let estimatedPeakTotalMB: Int
    public let warningLevel: MemoryBudgetWarningLevel
    public let warningMessage: String?

    public var isUnrestricted: Bool {
        HarnessScheduler.isUnrestricted(maxActiveHarnesses)
    }

    public init(
        maxActiveHarnesses: Int,
        currentActiveCount: Int,
        currentFrozenCount: Int,
        vmMemoryLimitMB: Int,
        zramCapacityMB: Int,
        estimatedBaseOSMB: Int,
        estimatedActiveHarnessesMB: Int,
        estimatedPeakTotalMB: Int,
        warningLevel: MemoryBudgetWarningLevel,
        warningMessage: String?
    ) {
        self.maxActiveHarnesses = maxActiveHarnesses
        self.currentActiveCount = currentActiveCount
        self.currentFrozenCount = currentFrozenCount
        self.vmMemoryLimitMB = vmMemoryLimitMB
        self.zramCapacityMB = zramCapacityMB
        self.estimatedBaseOSMB = estimatedBaseOSMB
        self.estimatedActiveHarnessesMB = estimatedActiveHarnessesMB
        self.estimatedPeakTotalMB = estimatedPeakTotalMB
        self.warningLevel = warningLevel
        self.warningMessage = warningMessage
    }
}

public enum EvictionPolicy: String, Codable, Sendable {
    /// Freeze oldest active process group with SIGSTOP (fast resume, keeps memory pages in zram).
    case freezeSIGSTOP
    /// Gracefully terminate oldest active process with SIGTERM (frees RAM immediately; resumes via transcript).
    case gracefulRecycle
}

public struct HarnessSlot: Equatable, Sendable {
    public let sessionID: String
    public let provider: AgentProviderKind
    public var state: HarnessRuntimeState
    public var pid: Int?
    public var isACP: Bool
    public var lastActivatedAt: Date

    public init(
        sessionID: String,
        provider: AgentProviderKind,
        state: HarnessRuntimeState,
        pid: Int? = nil,
        isACP: Bool = false,
        lastActivatedAt: Date = Date()
    ) {
        self.sessionID = sessionID
        self.provider = provider
        self.state = state
        self.pid = pid
        self.isACP = isACP
        self.lastActivatedAt = lastActivatedAt
    }
}

/// Layer 4 Restricted-Active Harness Scheduler:
/// Limits concurrently active heavy CLI harnesses (default `maxActiveHarnesses = 4`, `1...8` finite,
/// or `unrestricted` (`0` / any value `> 8`)) inside the dynamically sized Debian VM (`384...4096 MB`).
/// When launching/activating beyond a finite cap, automatically sends `SIGSTOP`
/// (or graceful recycle under high memory pressure) to the least-recently-used active harness.
/// Computes explicit memory usage estimates and UI warnings based on actual VM memory budget.
public actor HarnessScheduler {
    public static let defaultMaxActiveHarnesses: Int = 4
    public static let maxFiniteActiveHarnesses: Int = 8
    /// Sentinel value (`0`) meaning no concurrency cap (never evicts active sessions on launch).
    public static let unrestricted: Int = 0

    public static func isUnrestricted(_ limit: Int) -> Bool {
        limit <= 0 || limit > maxFiniteActiveHarnesses
    }

    /// Normalizes a user-configured limit: `1...8` stays finite; `<= 0` or `> 8` becomes `unrestricted` (`0`).
    public static func normalizeLimit(_ raw: Int) -> Int {
        isUnrestricted(raw) ? unrestricted : raw
    }

    public private(set) var maxActiveHarnesses: Int
    public private(set) var evictionPolicy: EvictionPolicy
    public let vmMemoryLimitMB: Int

    private let bus: GuestBusProtocol
    private var acpManager: ACPSessionManager?
    private var slots: [String: HarnessSlot] = [:]

    public var isUnrestricted: Bool {
        Self.isUnrestricted(maxActiveHarnesses)
    }

    public init(
        bus: GuestBusProtocol,
        maxActiveHarnesses: Int = HarnessScheduler.defaultMaxActiveHarnesses,
        vmMemoryLimitMB: Int = 512,
        evictionPolicy: EvictionPolicy = .freezeSIGSTOP,
        acpManager: ACPSessionManager? = nil
    ) {
        self.bus = bus
        self.maxActiveHarnesses = Self.normalizeLimit(maxActiveHarnesses)
        self.vmMemoryLimitMB = vmMemoryLimitMB
        self.evictionPolicy = evictionPolicy
        self.acpManager = acpManager
    }

    public func setACPManager(_ manager: ACPSessionManager?) {
        self.acpManager = manager
    }

    /// Update the user-configured concurrent active harness limit (`1...8`, or `<= 0` / `> 8` for unrestricted)
    /// and return an immediate memory assessment.
    @discardableResult
    public func updateMaxActiveHarnesses(_ newLimit: Int) async -> MemoryBudgetAssessment {
        let normalized = Self.normalizeLimit(newLimit)
        self.maxActiveHarnesses = normalized
        await enforceCapIfNeeded(excluding: nil)
        return assessMemoryBudget(forLimit: normalized)
    }

    public func updateEvictionPolicy(_ policy: EvictionPolicy) {
        self.evictionPolicy = policy
    }

    /// Compute estimated VM memory usage & warning level for a proposed or current concurrency cap.
    /// Frontend settings UI should display this directly when the user adjusts the concurrency stepper.
    public func assessMemoryBudget(forLimit limit: Int? = nil) -> MemoryBudgetAssessment {
        let cap = Self.normalizeLimit(limit ?? maxActiveHarnesses)
        let unrestrictedMode = Self.isUnrestricted(cap)
        let baseOSMB = 45
        let zramMB = vmMemoryLimitMB / 2

        let activeSlots = slots.values.filter { $0.state == .active && $0.provider.requiresGuestHarnessProcess }
        let frozenSlots = slots.values.filter { $0.state == .frozen && $0.provider.requiresGuestHarnessProcess }

        let currentActiveMB = activeSlots.reduce(0) { $0 + $1.provider.estimatedMemoryMB }
        let frozenCompressedMB = frozenSlots.reduce(0) { $0 + ($1.provider.estimatedMemoryMB / 3) }
        // For finite limits, forecast worst-case peak if all `cap` slots run heavy CLIs simultaneously;
        // for unrestricted mode, forecast current active footprint (with at least 1 heavy CLI baseline).
        let projectedHarnessesMB = unrestrictedMode
            ? max(currentActiveMB, AgentProviderKind.claudeCode.estimatedMemoryMB)
            : max(currentActiveMB, cap * AgentProviderKind.claudeCode.estimatedMemoryMB)
        let estimatedPeakMB = baseOSMB + projectedHarnessesMB + frozenCompressedMB

        let warningLevel: MemoryBudgetWarningLevel
        let message: String?

        if unrestrictedMode {
            if estimatedPeakMB > vmMemoryLimitMB {
                warningLevel = .danger
                message = "不限制模式且当前活跃占用较高（约 \(estimatedPeakMB) MB > VM \(vmMemoryLimitMB) MB + \(zramMB) MB zram），建议关闭空闲会话以防触发 OOM。"
            } else {
                warningLevel = .caution
                message = "不限制模式（Unrestricted）：不再自动冻结旧会话，并发数由当前 \(vmMemoryLimitMB) MB VM + \(zramMB) MB zram 自行承载。"
            }
        } else if estimatedPeakMB > vmMemoryLimitMB {
            warningLevel = .danger
            message = "内存紧张：\(cap) 个并发重型 CLI 峰值预计约 \(estimatedPeakMB) MB，超出当前 \(vmMemoryLimitMB) MB VM RAM（+\(zramMB) MB zram），高负载时可能触发 OOM/Jetsam。"
        } else if estimatedPeakMB > Int(Double(vmMemoryLimitMB) * 0.75) {
            warningLevel = .caution
            message = "内存占用偏高：峰值预计约 \(estimatedPeakMB) MB（VM \(vmMemoryLimitMB) MB + \(zramMB) MB zram），后台构建可能溢入 zram。"
        } else {
            warningLevel = .safe
            message = nil
        }

        return MemoryBudgetAssessment(
            maxActiveHarnesses: cap,
            currentActiveCount: activeSlots.count,
            currentFrozenCount: frozenSlots.count,
            vmMemoryLimitMB: vmMemoryLimitMB,
            zramCapacityMB: zramMB,
            estimatedBaseOSMB: baseOSMB,
            estimatedActiveHarnessesMB: currentActiveMB,
            estimatedPeakTotalMB: estimatedPeakMB,
            warningLevel: warningLevel,
            warningMessage: message
        )
    }

    /// Spawn or resume a guest CLI harness for `sessionID`, enforcing the active concurrency cap.
    /// Returns the list of evicted (frozen or recycled) session IDs along with the active slot.
    @discardableResult
    public func activateHarness(
        sessionID: String,
        provider: AgentProviderKind,
        args: [String] = [],
        guestCwd: String,
        env: [String: String] = [:],
        rows: UInt16 = 32,
        cols: UInt16 = 100
    ) async throws -> (slot: HarnessSlot, evictedSessionIDs: [String]) {
        guard provider.requiresGuestHarnessProcess || provider == .interactiveShell else {
            let slot = HarnessSlot(sessionID: sessionID, provider: provider, state: .active)
            slots[sessionID] = slot
            return (slot, [])
        }

        // Enforce cap BEFORE spawning/resuming a heavy CLI process so we never momentarily double-spike RAM.
        var evicted: [String] = []
        if provider.requiresGuestHarnessProcess {
            evicted = await enforceCapIfNeeded(excluding: sessionID, reservingSlotForNew: !isAlreadyActive(sessionID))
        }

        if var existing = slots[sessionID], existing.state == .frozen {
            let _: JSONValue = try await bus.call(
                method: ACPMethod.processResume,
                params: ProcessControlParams(sessionID: sessionID)
            )
            let _: JSONValue = try await bus.call(
                method: ACPMethod.processSwitchPTY,
                params: ProcessControlParams(sessionID: sessionID)
            )
            existing.state = .active
            existing.lastActivatedAt = Date()
            slots[sessionID] = existing
            return (existing, evicted)
        }

        if var existing = slots[sessionID], existing.state == .active {
            let _: JSONValue = try await bus.call(
                method: ACPMethod.processSwitchPTY,
                params: ProcessControlParams(sessionID: sessionID)
            )
            existing.lastActivatedAt = Date()
            slots[sessionID] = existing
            return (existing, evicted)
        }

        // Fresh spawn via Virtio-Serial Channel 1
        let launch = provider.launchCommand(extraArgs: args)
        let spawnParams = ProcessSpawnParams(
            sessionID: sessionID,
            harness: provider.rawValue,
            command: launch.command,
            args: launch.args,
            cwd: guestCwd,
            env: env,
            rows: rows,
            cols: cols,
            attachPTY: true
        )
        let spawned: ProcessSpawnResult = try await bus.call(
            method: ACPMethod.processSpawn,
            params: spawnParams
        )

        let slot = HarnessSlot(
            sessionID: sessionID,
            provider: provider,
            state: .active,
            pid: spawned.pid,
            lastActivatedAt: Date()
        )
        slots[sessionID] = slot
        return (slot, evicted)
    }

    /// Reserve capacity for an ACP-driven session (evicting older harnesses first) before launching or resuming it.
    public func prepareACPSlot(sessionID: String, provider: AgentProviderKind) async -> (wasFrozen: Bool, evictedSessionIDs: [String]) {
        let evicted = provider.requiresGuestHarnessProcess
            ? await enforceCapIfNeeded(excluding: sessionID, reservingSlotForNew: !isAlreadyActive(sessionID))
            : []
        let wasFrozen = slots[sessionID]?.state == .frozen
        return (wasFrozen, evicted)
    }

    /// Record an active ACP-driven session slot once `ACPSessionManager.startSession` or `resumeSession` succeeds.
    @discardableResult
    public func markACPActive(sessionID: String, provider: AgentProviderKind, pid: Int?) -> HarnessSlot {
        let slot = HarnessSlot(
            sessionID: sessionID,
            provider: provider,
            state: .active,
            pid: pid,
            isACP: true,
            lastActivatedAt: Date()
        )
        slots[sessionID] = slot
        return slot
    }

    /// Explicitly freeze a session's guest process group via `SIGSTOP`.
    public func freezeSession(_ sessionID: String) async throws {
        guard var slot = slots[sessionID], slot.state == .active else { return }
        if slot.isACP, let acpManager {
            try await acpManager.freezeSession(sessionID)
        } else {
            let _: JSONValue = try await bus.call(
                method: ACPMethod.processFreeze,
                params: ProcessControlParams(sessionID: sessionID)
            )
        }
        slot.state = .frozen
        slots[sessionID] = slot
    }

    /// Gracefully terminate a session's guest process (`SIGTERM`) to reclaim memory.
    public func recycleSession(_ sessionID: String, forceKill: Bool = false) async throws {
        guard var slot = slots[sessionID], slot.state == .active || slot.state == .frozen else { return }
        if slot.isACP, let acpManager {
            await acpManager.stopSession(sessionID, forceKill: forceKill)
        } else {
            let _: JSONValue = try await bus.call(
                method: ACPMethod.processKill,
                params: ProcessControlParams(sessionID: sessionID, signal: forceKill ? "SIGKILL" : "SIGTERM")
            )
        }
        slot.state = .recycled
        slot.pid = nil
        slots[sessionID] = slot
    }

    /// React to iOS Jetsam critical memory pressure by aggressively recycling frozen harnesses first,
    /// then freezing non-focused active harnesses.
    public func handleMemoryPressure(_ level: MemoryPressureLevel, focusedSessionID: String?) async {
        guard level == .critical else { return }
        for (sid, slot) in slots where slot.state == .frozen && slot.provider.requiresGuestHarnessProcess {
            try? await recycleSession(sid)
        }
        for (sid, slot) in slots where slot.state == .active && sid != focusedSessionID && slot.provider.requiresGuestHarnessProcess {
            try? await recycleSession(sid)
        }
    }

    /// Update slot state when Guest PID 1 emits `process.exited`.
    public func markProcessExited(sessionID: String) {
        if var slot = slots[sessionID] {
            slot.state = .exited
            slot.pid = nil
            slots[sessionID] = slot
        }
    }

    public func slot(for sessionID: String) -> HarnessSlot? {
        slots[sessionID]
    }

    public func allSlots() -> [HarnessSlot] {
        Array(slots.values).sorted { $0.lastActivatedAt > $1.lastActivatedAt }
    }

    // MARK: - Private

    private func isAlreadyActive(_ sessionID: String) -> Bool {
        slots[sessionID]?.state == .active
    }

    @discardableResult
    private func enforceCapIfNeeded(excluding protectedSessionID: String?, reservingSlotForNew: Bool = false) async -> [String] {
        guard !Self.isUnrestricted(maxActiveHarnesses) else { return [] }
        let allowedExisting = max(0, maxActiveHarnesses - (reservingSlotForNew ? 1 : 0))
        let candidates = slots.values
            .filter {
                $0.state == .active &&
                $0.provider.requiresGuestHarnessProcess &&
                $0.sessionID != protectedSessionID
            }
            .sorted { $0.lastActivatedAt < $1.lastActivatedAt } // LRU first

        guard candidates.count > allowedExisting else { return [] }
        let overflowCount = candidates.count - allowedExisting
        var evicted: [String] = []

        for victim in candidates.prefix(overflowCount) {
            do {
                switch evictionPolicy {
                case .freezeSIGSTOP:
                    try await freezeSession(victim.sessionID)
                case .gracefulRecycle:
                    try await recycleSession(victim.sessionID)
                }
                evicted.append(victim.sessionID)
            } catch {
                // Best effort; if process already died, mark exited.
                markProcessExited(sessionID: victim.sessionID)
            }
        }
        return evicted
    }
}
