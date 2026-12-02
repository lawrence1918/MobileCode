import Foundation

#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(CoreLocation)
import CoreLocation
#endif

public enum LocationAuthorizationState: String, Equatable, Sendable {
    case notDetermined
    case denied
    case whenInUse
    case always
    case unsupported

    public var isAuthorizedForBackground: Bool {
        self == .always || self == .whenInUse
    }
}

public struct KeepAliveStatus: Equatable, Sendable {
    public var isEnabled: Bool
    public var isAudioPrewarmed: Bool
    public var audioActive: Bool
    public var audioInterrupted: Bool
    public var locationFallbackActive: Bool
    public var locationAuth: LocationAuthorizationState
    public var lastAudioError: String?

    public var isProtected: Bool {
        audioActive || locationFallbackActive
    }

    public init(
        isEnabled: Bool = false,
        isAudioPrewarmed: Bool = false,
        audioActive: Bool = false,
        audioInterrupted: Bool = false,
        locationFallbackActive: Bool = false,
        locationAuth: LocationAuthorizationState = .notDetermined,
        lastAudioError: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.isAudioPrewarmed = isAudioPrewarmed
        self.audioActive = audioActive
        self.audioInterrupted = audioInterrupted
        self.locationFallbackActive = locationFallbackActive
        self.locationAuth = locationAuth
        self.lastAudioError = lastAudioError
    }
}

/// Injectable platform driver for audio + location channels (enables full unit tests on macOS).
public protocol BackgroundKeepAliveDriver: AnyObject, Sendable {
    func startSilentAudio(sampleRateHz: Double) throws
    func stopSilentAudio()
    func startLowPowerLocationFallback()
    func stopLowPowerLocationFallback()
    func requestLocationAuthorization()
    func currentLocationAuthorization() -> LocationAuthorizationState
    func isAudioRunning() -> Bool
    func setLocationAuthorizationChangeHandler(_ handler: (@Sendable (LocationAuthorizationState) -> Void)?)
}

public extension BackgroundKeepAliveDriver {
    func requestLocationAuthorization() {}
    func currentLocationAuthorization() -> LocationAuthorizationState { .always }
    func isAudioRunning() -> Bool { false }
    func setLocationAuthorizationChangeHandler(_ handler: (@Sendable (LocationAuthorizationState) -> Void)?) {}
}

/// Dual-Insurance Anti-Interruption Background & Screen-Off Keep-Alive Manager:
/// 1. Primary: `AVAudioSession(.playback, options: [.mixWithOthers])` + `AVAudioPlayer` looping a
///    hardware-offloaded 44.1 kHz sub-audible (-90 dBFS) WAV buffer, **pre-warmed while in foreground**
///    so iOS holds a continuous `MediaPlayback` assertion across screen lock and app switches.
/// 2. Fallback: iOS 17+ `CLBackgroundActivitySession` + `CLLocationManager` (3 km cell-tower accuracy)
///    so `runningboardd` continues granting CPU time slices even when phone calls / video apps interrupt audio.
public actor BackgroundKeepAliveManager {
    public private(set) var status = KeepAliveStatus()
    private let driver: BackgroundKeepAliveDriver
    private let diagnostics: DiagnosticLog?
    private var continuations: [UUID: AsyncStream<KeepAliveStatus>.Continuation] = [:]
    private var heartbeatTask: Task<Void, Never>?
    private var backgroundEnteredAt: Date?

    public init(driver: BackgroundKeepAliveDriver? = nil, diagnostics: DiagnosticLog? = nil) {
        self.driver = driver ?? PlatformKeepAliveDriver()
        self.diagnostics = diagnostics
        self.status.locationAuth = self.driver.currentLocationAuthorization()
    }

    public func statusStream() -> AsyncStream<KeepAliveStatus> {
        let id = UUID()
        status.locationAuth = driver.currentLocationAuthorization()
        let current = status
        return AsyncStream { continuation in
            continuation.yield(current)
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id: id) }
            }
        }
    }

    /// Starts monitoring CoreLocation authorization changes so status updates live in Settings.
    public func attachDriverCallbacks() {
        status.locationAuth = driver.currentLocationAuthorization()
        driver.setLocationAuthorizationChangeHandler { [weak self] newAuth in
            Task { await self?.handleLocationAuthorizationChanged(newAuth) }
        }
        broadcast()
    }

    /// Prompts the user for iOS background location authorization (When-In-Use / Always).
    public func requestLocationAuthorization() {
        attachDriverCallbacks()
        driver.requestLocationAuthorization()
        status.locationAuth = driver.currentLocationAuthorization()
        let auth = status.locationAuth.rawValue
        Task { await diagnostics?.note("keepalive: requested location auth (current=\(auth))") }
        broadcast()
    }

    /// Pre-warms the `.playback + .mixWithOthers` looping `AVAudioPlayer` while the app is still in foreground.
    public func prewarmAudio() {
        attachDriverCallbacks()
        do {
            try driver.startSilentAudio(sampleRateHz: 8_000)
            status.isAudioPrewarmed = true
            status.audioActive = true
            status.audioInterrupted = false
            status.lastAudioError = nil
            let auth = status.locationAuth.rawValue
            Task { await diagnostics?.note("keepalive: audio prewarmed ok (playing=\(self.driver.isAudioRunning()), locAuth=\(auth))") }
        } catch {
            status.isAudioPrewarmed = false
            status.audioActive = false
            status.lastAudioError = error.localizedDescription
            let msg = error.localizedDescription
            Task { await diagnostics?.note("keepalive: audio prewarm FAILED: \(msg)") }
        }
        broadcast()
    }

    /// Engage both silent audio and 3km cell-tower location + `CLBackgroundActivitySession` fallback.
    /// Safe to call eagerly on `willResignActive` / `.inactive` AND again on `.background` (idempotent).
    public func engage() {
        attachDriverCallbacks()
        let alreadyEnabled = status.isEnabled
        status.isEnabled = true
        if backgroundEnteredAt == nil {
            backgroundEnteredAt = Date()
        }

        let auth = driver.currentLocationAuthorization()
        status.locationAuth = auth
        if auth.isAuthorizedForBackground {
            driver.startLowPowerLocationFallback()
            status.locationFallbackActive = true
        } else {
            status.locationFallbackActive = false
        }

        do {
            try driver.startSilentAudio(sampleRateHz: 8_000)
            status.isAudioPrewarmed = true
            status.audioActive = true
            status.audioInterrupted = false
            status.lastAudioError = nil
        } catch {
            status.audioActive = false
            status.lastAudioError = error.localizedDescription
        }

        if !alreadyEnabled {
            let s = status
            Task {
                await diagnostics?.note(
                    "keepalive: engaged bg (audio=\(s.audioActive) playing=\(self.driver.isAudioRunning()) loc=\(s.locationFallbackActive) auth=\(s.locationAuth.rawValue) err=\(s.lastAudioError ?? "none"))"
                )
            }
        }
        startHeartbeatIfNeeded()
        broadcast()
    }

    /// Called when returning to foreground: stops background location updates & heartbeat while optionally
    /// keeping the `.mixWithOthers` looping audio pre-warmed so the next screen lock transitions seamlessly.
    public func enterForeground(keepAudioPrewarmed: Bool) {
        let elapsed = backgroundEnteredAt.map { Int(Date().timeIntervalSince($0)) }
        stopHeartbeat()
        backgroundEnteredAt = nil

        driver.stopLowPowerLocationFallback()
        status.isEnabled = false
        status.locationFallbackActive = false
        status.locationAuth = driver.currentLocationAuthorization()
        if keepAudioPrewarmed {
            do {
                try driver.startSilentAudio(sampleRateHz: 8_000)
                status.isAudioPrewarmed = true
                status.audioActive = true
                status.audioInterrupted = false
                status.lastAudioError = nil
            } catch {
                status.isAudioPrewarmed = false
                status.audioActive = false
                status.lastAudioError = error.localizedDescription
            }
        } else {
            driver.stopSilentAudio()
            status.isAudioPrewarmed = false
            status.audioActive = false
            status.audioInterrupted = false
        }
        if let elapsed {
            let playing = driver.isAudioRunning()
            Task { await diagnostics?.note("keepalive: returned foreground after \(elapsed)s (audioPrewarmed=\(keepAudioPrewarmed) playing=\(playing))") }
        }
        broadcast()
    }

    /// Fully disengage all keep-alive channels (called on VM shutdown or full stop).
    public func disengage() {
        stopHeartbeat()
        backgroundEnteredAt = nil
        guard status.isEnabled || status.isAudioPrewarmed || status.audioActive || status.locationFallbackActive else {
            return
        }
        driver.stopSilentAudio()
        driver.stopLowPowerLocationFallback()
        let auth = driver.currentLocationAuthorization()
        status = KeepAliveStatus(locationAuth: auth)
        Task { await diagnostics?.note("keepalive: disengaged all channels") }
        broadcast()
    }

    /// Called when `AVAudioSession.interruptionNotification` fires `.began` (phone call / video app).
    /// Location fallback remains active so QEMU threads are NOT suspended.
    public func handleAudioInterruptionBegan() {
        guard status.isEnabled || status.isAudioPrewarmed else { return }
        driver.stopSilentAudio()
        status.audioActive = false
        status.audioInterrupted = true
        let auth = driver.currentLocationAuthorization()
        status.locationAuth = auth
        if status.isEnabled && !status.locationFallbackActive && auth.isAuthorizedForBackground {
            driver.startLowPowerLocationFallback()
            status.locationFallbackActive = true
        }
        let loc = status.locationFallbackActive
        Task { await diagnostics?.note("keepalive: audio interruption BEGAN (locFallback=\(loc))") }
        broadcast()
    }

    /// Called when `AVAudioSession.interruptionNotification` fires `.ended`.
    /// Automatically restores silent playback.
    public func handleAudioInterruptionEnded() {
        guard status.isEnabled || status.isAudioPrewarmed else { return }
        status.audioInterrupted = false
        do {
            try driver.startSilentAudio(sampleRateHz: 8_000)
            status.audioActive = true
            status.lastAudioError = nil
            Task { await diagnostics?.note("keepalive: audio interruption ENDED -> resumed ok") }
        } catch {
            status.audioActive = false
            status.lastAudioError = error.localizedDescription
            let msg = error.localizedDescription
            Task { await diagnostics?.note("keepalive: audio interruption ENDED -> resume FAILED: \(msg)") }
        }
        broadcast()
    }

    /// Called on `AVAudioSession.routeChangeNotification` (e.g. AirPods disconnect or lock-screen route change).
    public func handleAudioRouteChanged() {
        guard (status.isEnabled || status.isAudioPrewarmed), !status.audioInterrupted else { return }
        guard !driver.isAudioRunning() else { return }
        do {
            try driver.startSilentAudio(sampleRateHz: 8_000)
            status.audioActive = true
            status.lastAudioError = nil
            Task { await diagnostics?.note("keepalive: audio route changed -> restarted player ok") }
        } catch {
            status.audioActive = false
            status.lastAudioError = error.localizedDescription
            let msg = error.localizedDescription
            Task { await diagnostics?.note("keepalive: audio route changed -> restart FAILED: \(msg)") }
        }
        broadcast()
    }

    /// Called on `AVAudioSession.mediaServicesWereResetNotification`.
    public func handleMediaServicesReset() {
        guard status.isEnabled || status.isAudioPrewarmed else { return }
        driver.stopSilentAudio()
        do {
            try driver.startSilentAudio(sampleRateHz: 8_000)
            status.audioActive = true
            status.audioInterrupted = false
            status.lastAudioError = nil
            Task { await diagnostics?.note("keepalive: media services reset -> restarted player ok") }
        } catch {
            status.audioActive = false
            status.lastAudioError = error.localizedDescription
            let msg = error.localizedDescription
            Task { await diagnostics?.note("keepalive: media services reset -> restart FAILED: \(msg)") }
        }
        broadcast()
    }

    private func startHeartbeatIfNeeded() {
        guard heartbeatTask == nil, diagnostics != nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled, let self else { break }
                await self.logBackgroundHeartbeat()
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    private func logBackgroundHeartbeat() async {
        guard status.isEnabled else { return }
        // Self-heal if iOS silently paused the player while locked.
        if !status.audioInterrupted && !driver.isAudioRunning() {
            try? driver.startSilentAudio(sampleRateHz: 8_000)
        }
        let elapsed = backgroundEnteredAt.map { Int(Date().timeIntervalSince($0)) } ?? 0
        let playing = driver.isAudioRunning()
        status.audioActive = playing
        await diagnostics?.note(
            "keepalive: bg heartbeat (+\(elapsed)s, audioPlaying=\(playing), loc=\(status.locationFallbackActive), auth=\(status.locationAuth.rawValue))"
        )
    }

    private func handleLocationAuthorizationChanged(_ auth: LocationAuthorizationState) {
        status.locationAuth = auth
        if status.isEnabled && auth.isAuthorizedForBackground && !status.locationFallbackActive {
            driver.startLowPowerLocationFallback()
            status.locationFallbackActive = true
        } else if !auth.isAuthorizedForBackground && status.locationFallbackActive {
            driver.stopLowPowerLocationFallback()
            status.locationFallbackActive = false
        }
        Task { await diagnostics?.note("keepalive: location auth changed -> \(auth.rawValue) (fallbackActive=\(self.status.locationFallbackActive))") }
        broadcast()
    }

    private func broadcast() {
        for cont in continuations.values {
            cont.yield(status)
        }
    }

    private func removeSubscriber(id: UUID) {
        continuations.removeValue(forKey: id)
    }
}

/// Real iOS `AVAudioPlayer` (44.1 kHz looping sub-audible WAV) + `CLBackgroundActivitySession` + `CLLocationManager`
/// implementation (safe no-op fallback on macOS).
public final class PlatformKeepAliveDriver: NSObject, BackgroundKeepAliveDriver, @unchecked Sendable {
    private let lock = NSLock()
    private var authChangeHandler: (@Sendable (LocationAuthorizationState) -> Void)?
    private var cachedAuth: LocationAuthorizationState = .notDetermined
#if os(iOS) && canImport(AVFoundation)
    private var audioPlayer: AVAudioPlayer?
    private lazy var silentWavData: Data = Self.buildSubAudibleWAV(sampleRate: 44_100, durationSeconds: 1)
#endif
#if os(iOS) && canImport(CoreLocation)
    private var locationManager: CLLocationManager?
    private var backgroundActivitySession: AnyObject?
#endif

    public override init() {
        super.init()
#if os(iOS) && canImport(CoreLocation)
        if Thread.isMainThread {
            let mgr = ensureLocationManagerOnMain()
            cachedAuth = Self.mapAuthorizationStatus(mgr.authorizationStatus)
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let mgr = self.ensureLocationManagerOnMain()
                self.updateCachedAuth(Self.mapAuthorizationStatus(mgr.authorizationStatus))
            }
        }
#else
        cachedAuth = .unsupported
#endif
    }

    public func setLocationAuthorizationChangeHandler(_ handler: (@Sendable (LocationAuthorizationState) -> Void)?) {
        lock.lock()
        authChangeHandler = handler
        lock.unlock()
#if os(iOS) && canImport(CoreLocation)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let mgr = self.ensureLocationManagerOnMain()
            self.updateCachedAuth(Self.mapAuthorizationStatus(mgr.authorizationStatus))
        }
#endif
    }

    public func currentLocationAuthorization() -> LocationAuthorizationState {
#if os(iOS) && canImport(CoreLocation)
        if Thread.isMainThread {
            let mgr = ensureLocationManagerOnMain()
            let mapped = Self.mapAuthorizationStatus(mgr.authorizationStatus)
            lock.lock()
            cachedAuth = mapped
            lock.unlock()
            return mapped
        }
        lock.lock()
        let auth = cachedAuth
        lock.unlock()
        return auth
#else
        return .unsupported
#endif
    }

    public func requestLocationAuthorization() {
#if os(iOS) && canImport(CoreLocation)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let mgr = self.ensureLocationManagerOnMain()
            switch mgr.authorizationStatus {
            case .notDetermined:
                // iOS requires requesting WhenInUse first (or Always directly); requestWhenInUseAuthorization
                // reliably presents the system prompt immediately, after which we can upgrade to Always.
                mgr.requestWhenInUseAuthorization()
            case .authorizedWhenInUse:
                mgr.requestAlwaysAuthorization()
            default:
                break
            }
        }
#endif
    }

    public func isAudioRunning() -> Bool {
#if os(iOS) && canImport(AVFoundation)
        lock.lock()
        defer { lock.unlock() }
        return audioPlayer?.isPlaying == true
#else
        return false
#endif
    }

    public func startSilentAudio(sampleRateHz: Double) throws {
#if os(iOS) && canImport(AVFoundation)
        _ = sampleRateHz
        lock.lock()
        defer { lock.unlock() }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)

        if let existing = audioPlayer, existing.isPlaying {
            return
        }

        let player: AVAudioPlayer
        if let existing = audioPlayer {
            player = existing
        } else {
            player = try AVAudioPlayer(data: silentWavData, fileTypeHint: AVFileType.wav.rawValue)
            player.numberOfLoops = -1
            player.volume = 0.05
            self.audioPlayer = player
        }
        player.prepareToPlay()
        guard player.play() else {
            throw NSError(
                domain: "MobileCode.KeepAlive",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "AVAudioPlayer.play() returned false"]
            )
        }
#else
        _ = sampleRateHz
#endif
    }

    public func stopSilentAudio() {
#if os(iOS) && canImport(AVFoundation)
        lock.lock()
        defer { lock.unlock() }
        audioPlayer?.stop()
        audioPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
#endif
    }

    public func startLowPowerLocationFallback() {
#if os(iOS) && canImport(CoreLocation)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let mgr = self.ensureLocationManagerOnMain()
            let auth = mgr.authorizationStatus
            guard auth == .authorizedAlways || auth == .authorizedWhenInUse else { return }
            if #available(iOS 17.0, *), self.backgroundActivitySession == nil {
                self.backgroundActivitySession = CLBackgroundActivitySession()
            }
            mgr.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            mgr.distanceFilter = 500
            mgr.allowsBackgroundLocationUpdates = true
            mgr.pausesLocationUpdatesAutomatically = false
            mgr.showsBackgroundLocationIndicator = (auth == .authorizedWhenInUse)
            mgr.startUpdatingLocation()
        }
#endif
    }

    public func stopLowPowerLocationFallback() {
#if os(iOS) && canImport(CoreLocation)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.locationManager?.stopUpdatingLocation()
            if #available(iOS 17.0, *), let session = self.backgroundActivitySession as? CLBackgroundActivitySession {
                session.invalidate()
            }
            self.backgroundActivitySession = nil
        }
#endif
    }

#if os(iOS) && canImport(AVFoundation)
    /// Synthesizes a valid 1-second 44.1 kHz 16-bit mono WAV containing alternating ±1 LSB (-90.3 dBFS)
    /// sub-audible dither: completely silent to human ears while keeping CoreAudio's hardware render loop active.
    private static func buildSubAudibleWAV(sampleRate: UInt32, durationSeconds: UInt32) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let numSamples = Int(sampleRate * durationSeconds)
        let dataSize = UInt32(numSamples * Int(numChannels) * Int(bitsPerSample / 8))
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let riffChunkSize = 36 + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffChunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))       // PCM subchunk size
        appendLE(UInt16(1))        // PCM format
        appendLE(numChannels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for i in 0..<numSamples {
            let sample: Int16 = (i & 1) == 0 ? 1 : -1
            appendLE(sample)
        }
        return data
    }
#endif

#if os(iOS) && canImport(CoreLocation)
    private func ensureLocationManagerOnMain() -> CLLocationManager {
        if let existing = locationManager {
            return existing
        }
        let mgr = CLLocationManager()
        mgr.delegate = self
        locationManager = mgr
        return mgr
    }

    private func updateCachedAuth(_ auth: LocationAuthorizationState) {
        lock.lock()
        let changed = (cachedAuth != auth)
        cachedAuth = auth
        let handler = authChangeHandler
        lock.unlock()
        if changed {
            handler?(auth)
        }
    }

    private static func mapAuthorizationStatus(_ status: CLAuthorizationStatus) -> LocationAuthorizationState {
        switch status {
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        case .authorizedWhenInUse: return .whenInUse
        case .authorizedAlways: return .always
        @unknown default: return .notDetermined
        }
    }
#endif
}

#if os(iOS) && canImport(CoreLocation)
extension PlatformKeepAliveDriver: CLLocationManagerDelegate {
    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let mapped = Self.mapAuthorizationStatus(manager.authorizationStatus)
        lock.lock()
        cachedAuth = mapped
        let handler = authChangeHandler
        lock.unlock()
        handler?(mapped)
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Intentionally ignored — 3km cell-tower updates + CLBackgroundActivitySession keep runningboardd alive.
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Non-fatal: AVAudioPlayer remains the primary keep-alive channel.
    }
}
#endif
