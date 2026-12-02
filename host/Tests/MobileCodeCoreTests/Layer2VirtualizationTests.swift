import XCTest
import CQEMUBridge
@testable import MobileCodeCore

final class Layer2VirtualizationTests: XCTestCase {
    private func writeMinimalBaseQCOW2(to url: URL, virtualSizeBytes: UInt64 = 1024 * 1024 * 1024) throws {
        var hdr = Data(count: 104)
        func putBE32(_ offset: Int, _ val: UInt32) {
            var be = val.bigEndian
            withUnsafeBytes(of: &be) { hdr.replaceSubrange(offset..<(offset + 4), with: $0) }
        }
        func putBE64(_ offset: Int, _ val: UInt64) {
            var be = val.bigEndian
            withUnsafeBytes(of: &be) { hdr.replaceSubrange(offset..<(offset + 8), with: $0) }
        }
        putBE32(0, 0x514649FB) // QFI\xfb
        putBE32(4, 3)          // version 3
        putBE32(20, 16)        // cluster_bits = 16 (64 KiB)
        putBE64(24, virtualSizeBytes)
        putBE32(96, 4)         // refcount_order = 4
        putBE32(100, 104)      // header_length = 104
        try hdr.write(to: url)
    }

    func testNativeQCOW2OverlayCreationAndResetPreservesWorkspaces() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mc-l2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let baseURL = tmp.appendingPathComponent("base-debian-arm64.qcow2")
        let overlayURL = tmp.appendingPathComponent("user-overlay.qcow2")
        let kernelURL = tmp.appendingPathComponent("Image")
        let wsURL = tmp.appendingPathComponent("Documents/Workspaces")

        try writeMinimalBaseQCOW2(to: baseURL, virtualSizeBytes: 512 * 1024 * 1024)
        try Data("fake-kernel".utf8).write(to: kernelURL)

        let cfg = VMConfiguration(
            baseImageURL: baseURL,
            overlayImageURL: overlayURL,
            kernelURL: kernelURL,
            workspaceDirectoryURL: wsURL,
            memoryMB: 512
        )
        let vm = QEMUVMManager(config: cfg)
        try await vm.prepareStorage()

        XCTAssertTrue(FileManager.default.fileExists(atPath: overlayURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wsURL.path))

        // Verify valid QCOW2 v3 overlay header
        var info = mc_qcow2_info_t()
        let rc = overlayURL.path.withCString { mc_qcow2_inspect($0, &info) }
        XCTAssertEqual(rc, 0)
        XCTAssertEqual(info.version, 3)
        XCTAssertEqual(info.cluster_bits, 16)
        XCTAssertEqual(info.virtual_size_bytes, 512 * 1024 * 1024)
        XCTAssertTrue(info.has_backing_file)

        // Create a user code file in Documents/Workspaces and ensure overlay reset does NOT touch it
        let userFile = wsURL.appendingPathComponent("main.swift")
        try "print(\"keep me\")".write(to: userFile, atomically: true, encoding: .utf8)

        try await vm.resetSandboxOverlay()
        XCTAssertTrue(FileManager.default.fileExists(atPath: userFile.path))
        XCTAssertEqual(try String(contentsOf: userFile), "print(\"keep me\")")
    }

    func testQEMULaunchArgumentsAndMemoryClamping() {
        let tmp = URL(fileURLWithPath: "/tmp/mc-test")
        let cfg = VMConfiguration(
            baseImageURL: tmp.appendingPathComponent("base.qcow2"),
            overlayImageURL: tmp.appendingPathComponent("overlay.qcow2"),
            kernelURL: tmp.appendingPathComponent("Image"),
            workspaceDirectoryURL: tmp.appendingPathComponent("Workspaces"),
            qmpSocketURL: tmp.appendingPathComponent("qmp.sock"),
            memoryMB: 8192, // Must clamp to 4096 MB ceiling
            vcpuCount: 4,
            tcgTBSizeMB: 64
        )
        XCTAssertEqual(cfg.memoryMB, 4096)

        // Above 3072 MB uses `virt` (highmem enabled); <= 3072 MB keeps `virt,highmem=off`.
        let highArgs = QEMUVMManager.previewLaunchArguments(for: cfg)
        XCTAssertTrue(highArgs.contains("virt"))
        XCTAssertTrue(highArgs.contains("4096"))

        let midCfg = VMConfiguration(
            baseImageURL: tmp.appendingPathComponent("base.qcow2"),
            overlayImageURL: tmp.appendingPathComponent("overlay.qcow2"),
            kernelURL: tmp.appendingPathComponent("Image"),
            workspaceDirectoryURL: tmp.appendingPathComponent("Workspaces"),
            qmpSocketURL: tmp.appendingPathComponent("qmp.sock"),
            memoryMB: 2688,
            vcpuCount: 2,
            tcgTBSizeMB: 64
        )
        let args = QEMUVMManager.previewLaunchArguments(for: midCfg)
        XCTAssertTrue(args.contains("virt,highmem=off"))
        XCTAssertTrue(args.contains("tcg,thread=multi,tb-size=64,split-wx=on"))
        XCTAssertTrue(args.contains("max"))
        XCTAssertTrue(args.contains("2688"))
        XCTAssertTrue(args.contains("virtio-9p-pci,fsdev=ws0,mount_tag=workspace"))
        XCTAssertTrue(args.contains("virtio-serial-pci,id=vserial0"))
        XCTAssertTrue(args.contains("user,id=net0"))

        // Dynamic formula: (processLimitMB - 500) * 0.6, aligned down to 64 MB, clamped to 384...4096 MB.
        XCTAssertEqual(VMConfiguration.recommendedMemoryMB(processLimitMB: 0), 512)
        XCTAssertEqual(VMConfiguration.recommendedMemoryMB(processLimitMB: 900), 384)
        XCTAssertEqual(VMConfiguration.recommendedMemoryMB(processLimitMB: 1400), 512)
        XCTAssertEqual(VMConfiguration.recommendedMemoryMB(processLimitMB: 3000), 1472)
        XCTAssertEqual(VMConfiguration.recommendedMemoryMB(processLimitMB: 5000), 2688)
        XCTAssertEqual(VMConfiguration.recommendedMemoryMB(processLimitMB: 9000), 4096)
    }

    func testGuestDataDiskSparseLifecycleQEMUArgvAndScripts() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mc-datadisk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let diskURL = tmp.appendingPathComponent("user-data.img")
        try GuestDataDisk.ensureSparseDisk(at: diskURL, sizeGB: 8)

        let usage8 = try XCTUnwrap(GuestDataDisk.hostUsage(at: diskURL))
        XCTAssertEqual(usage8.logicalBytes, 8 * 1024 * 1024 * 1024)
        XCTAssertLessThan(usage8.allocatedBytes, 2 * 1024 * 1024, "Sparse raw disk should allocate ~0 physical bytes initially")

        // Growing from 8 GB -> 16 GB increases logical size cleanly without inflating physical allocation.
        try GuestDataDisk.ensureSparseDisk(at: diskURL, sizeGB: 16)
        let usage16 = try XCTUnwrap(GuestDataDisk.hostUsage(at: diskURL))
        XCTAssertEqual(usage16.logicalBytes, 16 * 1024 * 1024 * 1024)

        // QEMU argv includes the second virtio block device with id=datadisk & discard=unmap.
        let cfg = VMConfiguration(
            baseImageURL: tmp.appendingPathComponent("base.qcow2"),
            overlayImageURL: tmp.appendingPathComponent("overlay.qcow2"),
            kernelURL: tmp.appendingPathComponent("Image"),
            workspaceDirectoryURL: tmp.appendingPathComponent("Workspaces"),
            dataDiskURL: diskURL,
            dataDiskSizeGB: 16,
            memoryMB: 1024
        )
        let argv = QEMUVMManager.previewLaunchArguments(for: cfg)
        XCTAssertTrue(
            argv.contains("id=datadisk,file=\(diskURL.path),format=raw,if=virtio,cache=writeback,discard=unmap"),
            "Expected /dev/vdb datadisk drive argument in \(argv)"
        )

        // Verify status parsing.
        let parsed = GuestDataDisk.parseStatus(
            stdout: "mounted=1\ntotal_mb=16000\nused_mb=1200\navail_mb=14800\ncli_mb=900\ncache_mb=150\n",
            hostDiskURL: diskURL
        )
        XCTAssertTrue(parsed.mounted)
        XCTAssertEqual(parsed.guestTotalMB, 16000)
        XCTAssertEqual(parsed.guestUsedMB, 1200)
        XCTAssertEqual(parsed.cliUsedMB, 900)
        XCTAssertEqual(parsed.cacheUsedMB, 150)
        XCTAssertEqual(parsed.hostLogicalMB, 16384)

        // Syntax-check all guest data disk bash scripts with `bash -n`.
        for (name, script) in [
            ("bootstrap", GuestDataDisk.bootstrapScript),
            ("inspect", GuestDataDisk.inspectScript),
            ("resize", GuestDataDisk.resizeGuestScript),
            ("clean", GuestDataDisk.cleanCachesAndTrimScript),
        ] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-n"]
            let inp = Pipe()
            let err = Pipe()
            p.standardInput = inp
            p.standardError = err
            try p.run()
            inp.fileHandleForWriting.write(Data(script.utf8))
            inp.fileHandleForWriting.closeFile()
            p.waitUntilExit()
            XCTAssertEqual(
                p.terminationStatus, 0,
                "GuestDataDisk.\(name) bash syntax error: \(String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))"
            )
        }
    }

    func testChannel1FrameCodecPartialChunksAndCoalescing() throws {
        let m1 = RPCMessage(id: "1", method: ACPMethod.guestPing)
        let m2 = RPCMessage(id: "2", method: ACPMethod.processList)
        let combined = try Channel1FrameCodec.encode(m1) + Channel1FrameCodec.encode(m2)

        var codec = Channel1FrameCodec()
        // Feed 1 byte at a time to stress streaming framing boundaries
        var decoded: [RPCMessage] = []
        for byte in combined {
            decoded += try codec.feed(Data([byte]))
        }
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].id, "1")
        XCTAssertEqual(decoded[1].method, ACPMethod.processList)
    }

    func testVirtioSerialBusOverSocketPairs() async throws {
        var ch0: [Int32] = [-1, -1]
        var ch1: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ch0), 0)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ch1), 0)
        defer {
            close(ch0[0]); close(ch0[1])
            close(ch1[0]); close(ch1[1])
        }

        let bus = VirtioSerialBus()
        await bus.attach(ch0HostFD: ch0[0], ch1HostFD: ch1[0])

        // 1. Test Channel 0 PTY duplex bytes
        let ptyStream = await bus.ptyOutputStream()
        let guestGreeting = Data("debian@mobilecode:~# ".utf8)
        _ = guestGreeting.withUnsafeBytes { write(ch0[1], $0.baseAddress!, guestGreeting.count) }

        var iter = ptyStream.makeAsyncIterator()
        let receivedPTY = await iter.next()
        XCTAssertEqual(receivedPTY, guestGreeting)

        // 2. Test Channel 1 RPC round-trip (Host -> Guest -> Host)
        let guestResponder = Task.detached {
            var buf = [UInt8](repeating: 0, count: 4096)
            var codec = Channel1FrameCodec()
            let n = read(ch1[1], &buf, buf.count)
            guard n > 0 else { return }
            let msgs = try codec.feed(Data(bytes: buf, count: n))
            if let req = msgs.first, let id = req.id {
                let res = ProcessSpawnResult(sessionID: "s1", pid: 4242, state: "running")
                let reply = RPCMessage(id: id, result: try JSONValue.from(res))
                let frame = try Channel1FrameCodec.encode(reply)
                _ = frame.withUnsafeBytes { write(ch1[1], $0.baseAddress!, frame.count) }
            }
        }

        let spawned: ProcessSpawnResult = try await bus.call(
            method: ACPMethod.processSpawn,
            params: ProcessSpawnParams(sessionID: "s1", harness: "claude-code", command: "claude"),
            timeoutSeconds: 5
        )
        XCTAssertEqual(spawned.pid, 4242)
        XCTAssertEqual(spawned.sessionID, "s1")
        _ = await guestResponder.result
        await bus.detach()
    }

    func testSlirpPortForwarderSyncAndCleanup() async throws {
        let forwarder = SlirpPortForwarder()
        let rules = await forwarder.syncGuestListeningPorts([
            ListeningPort(port: 22, address: "0.0.0.0"),     // < 1024 skipped
            ListeningPort(port: 3000, address: "127.0.0.1"), // forwarded
            ListeningPort(port: 5173, address: "0.0.0.0"),   // forwarded
        ])
        XCTAssertEqual(rules.map(\.guestPort), [3000, 5173])

        // Simulate 5173 closing
        let updated = await forwarder.syncGuestListeningPorts([
            ListeningPort(port: 3000, address: "127.0.0.1"),
        ])
        XCTAssertEqual(updated.map(\.guestPort), [3000])
    }
}
