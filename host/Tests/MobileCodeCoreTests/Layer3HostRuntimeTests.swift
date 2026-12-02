import XCTest
@testable import MobileCodeCore

private final class MockJITProbe: JITSystemProbe, @unchecked Sendable {
    var debugged = false
    var traced = true
    var needsAttachedDebugger = false
    var txmOK = true
    var releaseCount = 0

    func isCSDebugged() -> Bool { debugged }
    func isTraced() -> Bool { traced }
    func requiresAttachedDebugger() -> Bool { needsAttachedDebugger }
    func prepareTXMRegion(sizeBytes: Int) -> (ok: Bool, errorCode: Int32) {
        (txmOK, txmOK ? 0 : EPERM)
    }
    func releaseTXMRegion() { releaseCount += 1 }
}

final class JITDetachedDebuggerTests: XCTestCase {
    func testDetachedDebuggerFailsFastOnTXM() async {
        let probe = MockJITProbe()
        probe.debugged = true
        probe.traced = false
        probe.needsAttachedDebugger = true
        let manager = JITActivationManager(probe: probe)
        let state = await manager.checkAndPrepareJIT()
        XCTAssertEqual(state, .failed(JITActivationManager.detachedDebuggerMessage))
    }

    func testAttachedDebuggerProceedsOnTXM() async {
        let probe = MockJITProbe()
        probe.debugged = true
        probe.traced = true
        probe.needsAttachedDebugger = true
        let manager = JITActivationManager(probe: probe, txmRegionBytes: 1 << 20)
        let state = await manager.checkAndPrepareJIT()
        XCTAssertEqual(state, .ready(regionSizeBytes: 1 << 20))
    }
}

private final class MockKeepAliveDriver: BackgroundKeepAliveDriver, @unchecked Sendable {
    var audioRunning = false
    var locationRunning = false
    var lastSampleRate: Double = 0
    var locationAuth: LocationAuthorizationState = .always
    var authRequested = 0

    func startSilentAudio(sampleRateHz: Double) throws {
        audioRunning = true
        lastSampleRate = sampleRateHz
    }
    func stopSilentAudio() { audioRunning = false }
    func startLowPowerLocationFallback() { locationRunning = true }
    func stopLowPowerLocationFallback() { locationRunning = false }
    func requestLocationAuthorization() { authRequested += 1 }
    func currentLocationAuthorization() -> LocationAuthorizationState { locationAuth }
    func isAudioRunning() -> Bool { audioRunning }
}

private final class MockMemorySlimmingDelegate: FrontendMemorySlimmingDelegate, @unchecked Sendable {
    var webViewReleased = 0
    var metalPaused = 0
    var resumed = 0

    func releaseWebViewPreviews() async { webViewReleased += 1 }
    func pauseTerminalMetalRendering() async { metalPaused += 1 }
    func resumeFrontendRendering() async { resumed += 1 }
}

private struct MockMemorySampler: HostMemorySampler {
    let footprintMB: UInt64
    let availableMB: UInt64
    func physFootprintBytes() -> UInt64 { footprintMB * 1024 * 1024 }
    func availableMemoryBytes() -> UInt64 { availableMB * 1024 * 1024 }
}

private struct MockWebAuthPresenter: WebAuthenticationPresenter {
    let callbackToReturn: URL
    func authenticate(url: URL, callbackScheme: String?) async throws -> URL {
        return callbackToReturn
    }
}

private final class MockOAuthHTTPForwarder: OAuthCallbackHTTPForwarder, @unchecked Sendable {
    var forwardedURLs: [URL] = []
    func forwardCallback(to localURL: URL) async throws -> Int {
        forwardedURLs.append(localURL)
        return 200
    }
}

final class Layer3HostRuntimeTests: XCTestCase {
    func testJITActivationStateMachine() async {
        let probe = MockJITProbe()
        let jit = JITActivationManager(probe: probe, bundleIdentifier: "com.test.mobilecode", txmRegionBytes: 32 * 1024 * 1024)

        // Step 1: CS_DEBUGGED not set -> guide to StikDebug
        let s1 = await jit.checkAndPrepareJIT()
        guard case .needsStikDebugActivation(let url) = s1 else {
            return XCTFail("Expected needsStikDebugActivation, got \(s1)")
        }
        XCTAssertEqual(url.scheme, "stikdebug")
        XCTAssertTrue(url.absoluteString.contains("com.test.mobilecode"))
        XCTAssertTrue(url.absoluteString.contains("txm=1"))

        // Step 2: Launch StikDebug
        await jit.markStikDebugLaunched()
        let s2 = await jit.state
        XCTAssertEqual(s2, .awaitingHandshakeReturn)

        // Step 3: Return with CS_DEBUGGED enabled -> TXM region prepared -> ready
        probe.debugged = true
        let s3 = await jit.handleReturnFromStikDebug()
        XCTAssertEqual(s3, .ready(regionSizeBytes: 32 * 1024 * 1024))
    }

    func testDualInsuranceKeepAliveSurvivesAudioInterruption() async {
        let driver = MockKeepAliveDriver()
        let mgr = BackgroundKeepAliveManager(driver: driver)

        await mgr.engage()
        var status = await mgr.status
        XCTAssertTrue(status.audioActive)
        XCTAssertTrue(status.locationFallbackActive)
        XCTAssertTrue(status.isProtected)
        XCTAssertEqual(driver.lastSampleRate, 8_000)

        // Phone call / video app interrupts audio -> location fallback MUST remain active
        await mgr.handleAudioInterruptionBegan()
        status = await mgr.status
        XCTAssertFalse(status.audioActive)
        XCTAssertTrue(status.audioInterrupted)
        XCTAssertTrue(status.locationFallbackActive)
        XCTAssertTrue(status.isProtected)

        // Interruption ends -> silent audio auto-recovers
        await mgr.handleAudioInterruptionEnded()
        status = await mgr.status
        XCTAssertTrue(status.audioActive)
        XCTAssertFalse(status.audioInterrupted)
        XCTAssertTrue(status.locationFallbackActive)

        await mgr.disengage()
        status = await mgr.status
        XCTAssertFalse(status.isEnabled)
        XCTAssertFalse(driver.audioRunning)
        XCTAssertFalse(driver.locationRunning)
    }

    func testKeepAlivePrewarmRouteChangeRecoveryAndUnauthLocationHonesty() async {
        let driver = MockKeepAliveDriver()
        driver.locationAuth = .notDetermined
        let mgr = BackgroundKeepAliveManager(driver: driver)

        // Foreground pre-warm starts audio ahead of screen lock without starting location.
        await mgr.prewarmAudio()
        var status = await mgr.status
        XCTAssertTrue(status.isAudioPrewarmed)
        XCTAssertTrue(status.audioActive)
        XCTAssertFalse(status.locationFallbackActive)

        // Screen lock engage with ungranted location does NOT lie about locationFallbackActive.
        await mgr.engage()
        status = await mgr.status
        XCTAssertTrue(status.isEnabled)
        XCTAssertTrue(status.audioActive)
        XCTAssertFalse(status.locationFallbackActive)
        XCTAssertFalse(driver.locationRunning)

        // Simulate headphone unplug / route change halting AVAudioEngine -> auto-recovers.
        driver.audioRunning = false
        await mgr.handleAudioRouteChanged()
        XCTAssertTrue(driver.audioRunning)

        // Returning to foreground with VM still running stops location but keeps audio prewarmed.
        driver.locationAuth = .always
        await mgr.engage()
        XCTAssertTrue(driver.locationRunning)
        await mgr.enterForeground(keepAudioPrewarmed: true)
        status = await mgr.status
        XCTAssertFalse(status.isEnabled)
        XCTAssertFalse(status.locationFallbackActive)
        XCTAssertFalse(driver.locationRunning)
        XCTAssertTrue(status.isAudioPrewarmed)
        XCTAssertTrue(driver.audioRunning)
    }

    func testJetsamBackgroundSlimmingAndTelemetry() async {
        let delegate = MockMemorySlimmingDelegate()
        let mgr = JetsamMemoryManager(sampler: MockMemorySampler(footprintMB: 310, availableMB: 620))
        await mgr.setSlimmingDelegate(delegate)

        let bgReport = await mgr.handleSceneDidEnterBackground()
        XCTAssertTrue(bgReport.isHeadlessMode)
        XCTAssertEqual(delegate.webViewReleased, 1)
        XCTAssertEqual(delegate.metalPaused, 1)

        let snap = GuestTelemetrySnapshot(
            timestampUnix: 1_700_000_000,
            memTotalKB: 512 * 1024,
            memAvailKB: 120 * 1024,
            memUsedKB: 392 * 1024,
            zramTotalKB: 256 * 1024,
            zramUsedKB: 64 * 1024,
            zramCompKB: 20 * 1024,
            load1: 0.75,
            processes: []
        )
        let telReport = await mgr.updateGuestTelemetry(snap)
        XCTAssertEqual(telReport.guestUsedMB, 392)
        XCTAssertEqual(telReport.guestZramUsedMB, 64)
        XCTAssertEqual(telReport.guestZramCompressedMB, 20)

        let fgReport = await mgr.handleSceneWillEnterForeground()
        XCTAssertFalse(fgReport.isHeadlessMode)
        XCTAssertEqual(delegate.resumed, 1)
    }

    func testOAuthInterceptorHandlesANSIChunksAndForwardsCallback() async throws {
        let forwarder = SlirpPortForwarder()
        let httpForwarder = MockOAuthHTTPForwarder()
        let callback = URL(string: "http://localhost:1455/auth/callback?code=abc123&state=xyz")!
        let presenter = MockWebAuthPresenter(callbackToReturn: callback)
        let interceptor = OAuthInterceptor(
            portForwarder: forwarder,
            httpForwarder: httpForwarder,
            presenter: presenter
        )

        // Split ANSI-colored Codex OAuth login URL across 2 chunks
        let chunk1 = Data("\u{1B}[32mOpen browser:\u{1B}[0m https://auth.openai.com/oauth/authorize?client_id=codex&redirect_uri=".utf8)
        let chunk2 = Data("http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=xyz\r\n".utf8)

        let first = await interceptor.ingestPTYChunk(chunk1)
        XCTAssertTrue(first.isEmpty)

        let second = await interceptor.ingestPTYChunk(chunk2)
        XCTAssertEqual(second.count, 1)
        let flow = try XCTUnwrap(second.first)
        XCTAssertEqual(flow.callbackPort, 1455)
        XCTAssertEqual(flow.providerHint, "openai")

        try await interceptor.performOAuthBridge(for: flow)
        XCTAssertEqual(httpForwarder.forwardedURLs.count, 1)
        let forwarded = try XCTUnwrap(httpForwarder.forwardedURLs.first)
        XCTAssertEqual(forwarded.host, "127.0.0.1")
        XCTAssertEqual(forwarded.path, "/auth/callback")
        XCTAssertTrue(forwarded.query?.contains("code=abc123") == true)
    }
}
