import Foundation

/// Bidirectional newline-delimited JSON transport between `ACPSessionClient` and an ACP agent.
public protocol ACPTransport: Sendable {
    func sendLine(_ data: Data) async throws
    func incomingLines() -> AsyncThrowingStream<Data, Error>
    func close() async
}

/// POSIX TCP NDJSON transport connecting to the guest ACP bridge over QEMU Slirp `hostfwd` (`127.0.0.1:<port>`).
public final class POSIXTCPACPTransport: ACPTransport, @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var closed = false

    public init(host: String = "127.0.0.1", port: UInt16, connectTimeoutSeconds: TimeInterval = 10) throws {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw ACPClientError.connectionFailed("socket() failed: errno \(errno)")
        }

        var one: Int32 = 1
        _ = setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        #if os(iOS) || os(macOS)
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        // Non-blocking connect with poll() timeout so stalled sockets never hang the UI.
        let origFlags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, origFlags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr(host))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 && errno != EINPROGRESS {
            let err = errno
            Darwin.close(sock)
            throw ACPClientError.connectionFailed("connect(\(host):\(port)) failed: errno \(err)")
        }

        if rc != 0 {
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let timeoutMs = Int32(max(100, connectTimeoutSeconds * 1000))
            let pr = poll(&pfd, 1, timeoutMs)
            if pr <= 0 {
                Darwin.close(sock)
                throw ACPClientError.connectionFailed(pr == 0 ? "connect(\(host):\(port)) timed out" : "poll() failed: errno \(errno)")
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
            if soErr != 0 {
                Darwin.close(sock)
                throw ACPClientError.connectionFailed("connect(\(host):\(port)) error: errno \(soErr)")
            }
        }

        // Restore blocking mode for clean background read loop.
        _ = fcntl(sock, F_SETFL, origFlags)
        self.fd = sock
    }

    deinit {
        closeSync()
    }

    public func sendLine(_ data: Data) async throws {
        var payload = data
        if payload.last != 0x0A { payload.append(0x0A) }
        try writeAll(payload)
    }

    public func incomingLines() -> AsyncThrowingStream<Data, Error> {
        let socketFD = self.fd
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                var buf = [UInt8](repeating: 0, count: 16_384)
                var pending = Data()
                let maxLineBytes = 16 * 1024 * 1024
                while !Task.isCancelled {
                    let n = Darwin.read(socketFD, &buf, buf.count)
                    if n > 0 {
                        pending.append(contentsOf: buf[0..<n])
                        if pending.count > maxLineBytes {
                            continuation.finish(throwing: ACPClientError.protocolError("ACP 响应行超过 16MB 限制"))
                            return
                        }
                        while let nl = pending.firstIndex(of: 0x0A) {
                            var line = pending.subdata(in: 0..<nl)
                            pending.removeSubrange(0...nl)
                            if line.last == 0x0D { line.removeLast() }
                            if !line.isEmpty {
                                continuation.yield(line)
                            }
                        }
                    } else if n == 0 {
                        if !pending.isEmpty {
                            continuation.yield(pending)
                        }
                        continuation.finish()
                        return
                    } else if errno == EINTR {
                        continue
                    } else {
                        let wasClosed = self?.isClosed() ?? true
                        if wasClosed {
                            continuation.finish()
                        } else {
                            continuation.finish(throwing: ACPClientError.disconnected("read errno \(errno)"))
                        }
                        return
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func close() async {
        closeSync()
    }

    private func isClosed() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closed
    }

    private func closeSync() {
        stateLock.lock()
        guard !closed else {
            stateLock.unlock()
            return
        }
        closed = true
        stateLock.unlock()
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        _ = Darwin.close(fd)
    }

    private func writeAll(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !isClosed() else { throw ACPClientError.disconnected("socket closed") }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw ACPClientError.disconnected("write errno \(errno)")
                }
            }
        }
    }
}

/// Manages the zero-dependency Node.js ACP bridge daemon running inside the Debian ARM64 guest.
///
/// Why a guest-side bridge instead of pushing ACP JSON-RPC over Channel 0 PTY?
/// - Zero base-image rebuild required (uses Node.js 22 already baked into `base-debian-arm64.qcow2`),
///   so existing user overlays (installed CLIs & OAuth logins) stay intact.
/// - Clean stdin/stdout/stderr pipe separation (no PTY echo, CRLF mangling, or 4KB canonical limits).
/// - Multiplexes multiple ACP agent sessions independently from Channel 0 terminal / install / login PTYs.
/// - Unifies native ACP CLIs (`agy acp`, `opencode acp`, `dsh --profile acp`, `claude-agent-acp`,
///   `codex-acp`) and built-in adapters (`claude -p stream-json`, `codex app-server`) under one ACP wire protocol.
public actor ACPGuestBridge {
    public static let defaultGuestPort: UInt16 = 47200
    public static let bridgeScriptPath = "/run/mobilecode-acp-bridge.mjs"
    public static let bridgeLogPath = "/run/mobilecode-acp-bridge.log"

    private let bus: GuestBusProtocol
    private let portForwarder: SlirpPortForwarder
    private let guestPort: UInt16
    private let authToken: String
    private var hostPort: UInt16?
    private var diagnostics: DiagnosticLog?

    public init(
        bus: GuestBusProtocol,
        portForwarder: SlirpPortForwarder,
        guestPort: UInt16 = ACPGuestBridge.defaultGuestPort,
        diagnostics: DiagnosticLog? = nil
    ) {
        self.bus = bus
        self.portForwarder = portForwarder
        self.guestPort = guestPort
        self.authToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        self.diagnostics = diagnostics
    }

    public func setDiagnostics(_ log: DiagnosticLog?) {
        self.diagnostics = log
    }

    public func token() -> String { authToken }

    /// Ensures the guest bridge daemon is deployed & listening, and Slirp `hostfwd` points at it.
    /// Returns the local iOS loopback port (`127.0.0.1:<port>`) to connect to.
    public func ensureReady() async throws -> UInt16 {
        if let port = hostPort, probeLocalPort(port) {
            return port
        }

        await diagnostics?.note("acp-bridge: ensuring guest daemon on port \(guestPort)")

        let scriptB64 = Data(Self.bridgeScriptSource.utf8).base64EncodedString()
        let startCmd = """
        set -e
        export PATH=/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        if ! command -v node >/dev/null 2>&1; then
          echo "node not found in guest" >&2
          exit 127
        fi
        printf '%s' "$MC_BRIDGE_B64" | base64 -d > \(Self.bridgeScriptPath).tmp
        mv \(Self.bridgeScriptPath).tmp \(Self.bridgeScriptPath)
        # Kill any previous bridge bound to the same port with a stale token
        if [ -f /run/mobilecode-acp-bridge.pid ]; then
          oldpid=$(cat /run/mobilecode-acp-bridge.pid 2>/dev/null || true)
          if [ -n "$oldpid" ] && [ -d "/proc/$oldpid" ]; then
            curtok=$(cat /run/mobilecode-acp-bridge.token 2>/dev/null || true)
            if [ "$curtok" = "$MOBILECODE_ACP_TOKEN" ]; then
              echo "already_running:$oldpid"
              exit 0
            fi
            kill "$oldpid" 2>/dev/null || true
            sleep 0.2
          fi
        fi
        printf '%s' "$MOBILECODE_ACP_TOKEN" > /run/mobilecode-acp-bridge.token
        nohup node \(Self.bridgeScriptPath) >\(Self.bridgeLogPath) 2>&1 </dev/null &
        bpid=$!
        echo "$bpid" > /run/mobilecode-acp-bridge.pid
        for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          if grep -q "READY:" \(Self.bridgeLogPath) 2>/dev/null; then
            echo "started:$bpid"
            exit 0
          fi
          if [ ! -d "/proc/$bpid" ]; then
            cat \(Self.bridgeLogPath) >&2
            exit 1
          fi
          sleep 0.15
        done
        cat \(Self.bridgeLogPath) >&2
        exit 2
        """

        let res: ExecRunResult
        do {
            res = try await bus.call(
                method: ACPMethod.execRun,
                params: ExecRunParams(
                    command: startCmd,
                    shell: true,
                    cwd: "/root",
                    env: [
                        "HOME": "/root",
                        "MC_BRIDGE_B64": scriptB64,
                        "MOBILECODE_ACP_PORT": String(guestPort),
                        "MOBILECODE_ACP_TOKEN": authToken,
                    ],
                    timeoutMs: 25_000
                ),
                timeoutSeconds: 30
            )
        } catch {
            await diagnostics?.note("acp-bridge: exec.run failed: \(error.localizedDescription)")
            throw ACPClientError.bridgeUnavailable(error.localizedDescription)
        }

        guard res.exitCode == 0 else {
            let errText = (res.stderr.isEmpty ? res.stdout : res.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            await diagnostics?.note("acp-bridge: start failed (exit \(res.exitCode)): \(errText)")
            throw ACPClientError.bridgeUnavailable(errText.isEmpty ? "exit \(res.exitCode)" : String(errText.suffix(400)))
        }

        let rule = try await portForwarder.forward(
            guestPort: guestPort,
            preferredHostPort: guestPort,
            purpose: .acpBridge
        )
        self.hostPort = rule.hostPort
        await diagnostics?.note("acp-bridge: ready on 127.0.0.1:\(rule.hostPort) -> guest:\(guestPort)")
        return rule.hostPort
    }

    /// Opens a fresh TCP transport to the guest ACP bridge.
    public func openTransport() async throws -> ACPTransport {
        let port = try await ensureReady()
        return try POSIXTCPACPTransport(host: "127.0.0.1", port: port, connectTimeoutSeconds: 10)
    }

    /// Sends a POSIX signal (`SIGSTOP`, `SIGCONT`, `SIGTERM`, `SIGKILL`) to an ACP agent process group.
    public func signalSession(_ sessionID: String, signal: String) async throws {
        let port = try await ensureReady()
        let transport = try POSIXTCPACPTransport(host: "127.0.0.1", port: port, connectTimeoutSeconds: 5)
        defer { Task { await transport.close() } }
        let payload: [String: JSONValue] = [
            "type": .string("signal"),
            "token": .string(authToken),
            "session_id": .string(sessionID),
            "signal": .string(signal),
        ]
        let data = try JSONEncoder().encode(JSONValue.object(payload))
        try await transport.sendLine(data)
        var iter = transport.incomingLines().makeAsyncIterator()
        _ = try? await iter.next()
    }

    private func probeLocalPort(_ port: UInt16) -> Bool {
        guard let t = try? POSIXTCPACPTransport(host: "127.0.0.1", port: port, connectTimeoutSeconds: 0.5) else {
            return false
        }
        Task { await t.close() }
        return true
    }

    // MARK: - Embedded Guest Node.js ACP Bridge (zero npm dependencies, Node 22 ESM)

    /// Complete zero-dependency Node.js bridge deployed to `/run/mobilecode-acp-bridge.mjs` in the guest.
    /// Exposed as `public static` so unit tests can syntax-check and execute it directly with `node`!
    public static let bridgeScriptSource: String = #"""
import net from 'node:net';
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import readline from 'node:readline';

const PORT = Number(process.env.MOBILECODE_ACP_PORT || 47200);
const TOKEN = process.env.MOBILECODE_ACP_TOKEN || '';
const DEFAULT_PATH = '/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';
const AGY_AUTH_PREFIX = 'Open the following link to authenticate the ACP server: ';

// Active child processes keyed by MobileCode session_id (for SIGSTOP/SIGCONT/SIGTERM/SIGKILL).
const activeProcs = new Map();

function resolveExecutable(cmd, envPath) {
  if (!cmd) return null;
  if (cmd.includes('/')) {
    try { fs.accessSync(cmd, fs.constants.X_OK); return cmd; } catch { return null; }
  }
  const dirs = (envPath || DEFAULT_PATH).split(':').filter(Boolean);
  for (const dir of dirs) {
    const full = path.join(dir, cmd);
    try {
      const st = fs.statSync(full);
      if (st.isFile()) {
        fs.accessSync(full, fs.constants.X_OK);
        return full;
      }
    } catch {}
  }
  return null;
}

function writeJSON(socket, obj) {
  if (socket.destroyed || !socket.writable) return;
  try { socket.write(JSON.stringify(obj) + '\n'); } catch {}
}

function sendNotif(socket, method, params) {
  writeJSON(socket, { jsonrpc: '2.0', method, params });
}

function collectDescendantPids(rootPid) {
  const result = [];
  if (!rootPid) return result;
  try {
    const entries = fs.readdirSync('/proc');
    const childrenByPpid = new Map();
    for (const name of entries) {
      if (!/^\d+$/.test(name)) continue;
      try {
        const stat = fs.readFileSync(`/proc/${name}/stat`, 'utf8');
        const rparen = stat.lastIndexOf(')');
        if (rparen < 0) continue;
        const fields = stat.slice(rparen + 2).split(' ');
        const ppid = Number(fields[1]);
        const pid = Number(name);
        if (!Number.isFinite(ppid) || !Number.isFinite(pid)) continue;
        let list = childrenByPpid.get(ppid);
        if (!list) { list = []; childrenByPpid.set(ppid, list); }
        list.push(pid);
      } catch {}
    }
    const queue = [rootPid];
    const seen = new Set([rootPid]);
    while (queue.length > 0) {
      const cur = queue.shift();
      const kids = childrenByPpid.get(cur) || [];
      for (const kid of kids) {
        if (!seen.has(kid)) {
          seen.add(kid);
          result.push(kid);
          queue.push(kid);
        }
      }
    }
  } catch {}
  return result;
}

function signalProcGroup(pid, sig) {
  if (!pid) return false;
  let signaled = false;
  const isTerminating = sig === 'SIGTERM' || sig === 'SIGKILL' || sig === 'SIGINT';
  const descendants = collectDescendantPids(pid);
  // Wake stopped processes before SIGTERM/SIGINT so Linux actually delivers the signal.
  if (sig === 'SIGTERM' || sig === 'SIGINT') {
    for (let i = descendants.length - 1; i >= 0; i--) {
      try { process.kill(descendants[i], 'SIGCONT'); } catch {}
    }
    try { process.kill(-pid, 'SIGCONT'); } catch {}
    try { process.kill(pid, 'SIGCONT'); } catch {}
  }
  // Signal deepest descendants first (covers setsid/node-pty grandchildren in separate process groups).
  for (let i = descendants.length - 1; i >= 0; i--) {
    const dpid = descendants[i];
    try { process.kill(-dpid, sig); signaled = true; } catch {}
    try { process.kill(dpid, sig); signaled = true; } catch {}
  }
  try { process.kill(-pid, sig); signaled = true; } catch {}
  try { process.kill(pid, sig); signaled = true; } catch {}
  if (isTerminating && sig !== 'SIGKILL') {
    setTimeout(() => {
      const stillAlive = collectDescendantPids(pid);
      for (let i = stillAlive.length - 1; i >= 0; i--) {
        try { process.kill(-stillAlive[i], 'SIGKILL'); } catch {}
        try { process.kill(stillAlive[i], 'SIGKILL'); } catch {}
      }
      try { process.kill(-pid, 'SIGKILL'); } catch {}
      try { process.kill(pid, 'SIGKILL'); } catch {}
    }, 800).unref();
  }
  return signaled;
}

function buildChildEnv(extraEnv) {
  const merged = {
    ...process.env,
    HOME: '/root',
    LANG: 'C.UTF-8',
    BROWSER: '/usr/local/bin/mobilecode-open',
    PYTHONUNBUFFERED: '1',
    ...extraEnv,
  };
  const p = merged.PATH || '';
  if (!p.includes('/root/.local/bin')) {
    merged.PATH = p ? `/root/.local/bin:${p}` : DEFAULT_PATH;
  }
  return merged;
}

// MARK: - Mode 1: Native ACP (agy acp, opencode acp, dsh --profile acp, claude-agent-acp, codex-acp)

function attachNativeACP(socket, openMsg, exePath, childArgs, childEnv) {
  let stderrTail = '';
  const child = spawn(exePath, childArgs, {
    cwd: openMsg.cwd || '/workspace',
    env: childEnv,
    stdio: ['pipe', 'pipe', 'pipe'],
    detached: true,
  });

  let opened = false;
  child.on('error', (err) => {
    if (!opened) {
      opened = true;
      writeJSON(socket, { type: 'error', message: `spawn ${exePath}: ${err.message}` });
      socket.end();
    } else {
      sendNotif(socket, '_mobilecode/process_exited', { exit_code: -1, signal: '', error: err.message, stderr_tail: stderrTail });
      socket.end();
    }
  });

  child.on('spawn', () => {
    opened = true;
    activeProcs.set(openMsg.session_id, child);
    writeJSON(socket, { type: 'opened', pid: child.pid, mode: 'native-acp', executable: exePath });
  });

  const outRL = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  outRL.on('line', (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    if (trimmed.startsWith(AGY_AUTH_PREFIX)) {
      sendNotif(socket, '_mobilecode/auth_url', { url: trimmed.slice(AGY_AUTH_PREFIX.length).trim() });
      return;
    }
    if (trimmed.startsWith('{')) {
      if (!socket.destroyed && socket.writable) socket.write(trimmed + '\n');
    } else {
      sendNotif(socket, '_mobilecode/stderr', { text: trimmed });
    }
  });

  const errRL = readline.createInterface({ input: child.stderr, crlfDelay: Infinity });
  errRL.on('line', (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    stderrTail = (stderrTail + '\n' + trimmed).slice(-4096);
    if (trimmed.startsWith(AGY_AUTH_PREFIX)) {
      sendNotif(socket, '_mobilecode/auth_url', { url: trimmed.slice(AGY_AUTH_PREFIX.length).trim() });
    } else {
      sendNotif(socket, '_mobilecode/stderr', { text: trimmed });
    }
  });

  child.on('exit', (code, signal) => {
    if (activeProcs.get(openMsg.session_id) === child) activeProcs.delete(openMsg.session_id);
    if (!opened) {
      opened = true;
      writeJSON(socket, { type: 'error', message: `${exePath} exited early (code=${code}, signal=${signal}): ${stderrTail.trim()}` });
    } else {
      sendNotif(socket, '_mobilecode/process_exited', { exit_code: code ?? -1, signal: signal || '', stderr_tail: stderrTail.trim() });
    }
    socket.end();
  });

  return {
    onClientLine(line) {
      if (child.stdin && !child.stdin.destroyed && child.stdin.writable) {
        child.stdin.write(line + '\n');
      }
    },
    onSocketClose() {
      if (activeProcs.get(openMsg.session_id) === child) activeProcs.delete(openMsg.session_id);
      if (child.pid && child.exitCode === null) {
        signalProcGroup(child.pid, 'SIGTERM');
        setTimeout(() => { if (child.exitCode === null) signalProcGroup(child.pid, 'SIGKILL'); }, 1500);
      }
    },
  };
}

// MARK: - Mode 2: Claude Code stream-json -> ACP adapter (when claude-agent-acp is not installed)

function attachClaudeACPShim(socket, openMsg, exePath, extraArgs, childEnv) {
  let stderrTail = '';
  const args = [
    '-p',
    '--output-format', 'stream-json',
    '--input-format', 'stream-json',
    '--verbose',
    '--include-partial-messages',
    '--permission-prompt-tool', 'stdio',
    ...extraArgs,
  ];
  const child = spawn(exePath, args, {
    cwd: openMsg.cwd || '/workspace',
    env: childEnv,
    stdio: ['pipe', 'pipe', 'pipe'],
    detached: true,
  });

  let opened = false;
  let acpSessionId = openMsg.session_id || `claude-${Date.now()}`;
  let pendingPromptReqId = null;
  let sawDeltaThisTurn = false;
  let nextBridgeReqId = 1;
  const pendingPermRequests = new Map();

  child.on('error', (err) => {
    if (!opened) {
      opened = true;
      writeJSON(socket, { type: 'error', message: `spawn ${exePath}: ${err.message}` });
      socket.end();
    }
  });

  child.on('spawn', () => {
    opened = true;
    activeProcs.set(openMsg.session_id, child);
    writeJSON(socket, { type: 'opened', pid: child.pid, mode: 'claude-stream-json', executable: exePath });
  });

  const outRL = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  outRL.on('line', (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let ev;
    try { ev = JSON.parse(trimmed); } catch {
      sendNotif(socket, '_mobilecode/stderr', { text: trimmed });
      return;
    }

    if (ev.type === 'system' && ev.session_id) {
      acpSessionId = ev.session_id;
      return;
    }

    if (ev.type === 'stream_event' && ev.event) {
      const inner = ev.event;
      if (inner.type === 'content_block_delta' && inner.delta) {
        if (inner.delta.type === 'text_delta' && inner.delta.text) {
          sawDeltaThisTurn = true;
          sendNotif(socket, 'session/update', {
            sessionId: acpSessionId,
            update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: inner.delta.text } },
          });
        } else if (inner.delta.type === 'thinking_delta' && inner.delta.thinking) {
          sendNotif(socket, 'session/update', {
            sessionId: acpSessionId,
            update: { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: inner.delta.thinking } },
          });
        }
      }
      return;
    }

    if (ev.type === 'assistant' && ev.message && Array.isArray(ev.message.content)) {
      for (const block of ev.message.content) {
        if (block.type === 'tool_use') {
          const name = block.name || 'tool';
          const kind = /bash|exec|shell/i.test(name) ? 'execute' : /edit|write|patch/i.test(name) ? 'edit' : /read|view|glob|grep/i.test(name) ? 'read' : 'other';
          sendNotif(socket, 'session/update', {
            sessionId: acpSessionId,
            update: {
              sessionUpdate: 'tool_call',
              toolCallId: block.id || `tc-${Date.now()}`,
              title: name,
              kind,
              status: 'in_progress',
              rawInput: block.input || {},
            },
          });
        } else if (block.type === 'text' && block.text && !sawDeltaThisTurn) {
          sendNotif(socket, 'session/update', {
            sessionId: acpSessionId,
            update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: block.text } },
          });
        }
      }
      return;
    }

    if (ev.type === 'user' && ev.message && Array.isArray(ev.message.content)) {
      for (const block of ev.message.content) {
        if (block.type === 'tool_result' && block.tool_use_id) {
          const outText = typeof block.content === 'string'
            ? block.content
            : Array.isArray(block.content)
              ? block.content.map((c) => c.text || '').filter(Boolean).join('\n')
              : '';
          sendNotif(socket, 'session/update', {
            sessionId: acpSessionId,
            update: {
              sessionUpdate: 'tool_call_update',
              toolCallId: block.tool_use_id,
              status: block.is_error ? 'failed' : 'completed',
              rawOutput: outText,
            },
          });
        }
      }
      return;
    }

    if (ev.type === 'control_request' && ev.request && ev.request.subtype === 'can_use_tool') {
      const rpcId = `perm-${nextBridgeReqId++}`;
      const toolName = ev.request.tool_name || 'tool';
      const input = ev.request.input || {};
      const kind = /bash|exec|shell/i.test(toolName) ? 'execute' : /edit|write/i.test(toolName) ? 'edit' : 'other';
      pendingPermRequests.set(rpcId, { claudeReqId: ev.request_id, input });
      writeJSON(socket, {
        jsonrpc: '2.0',
        id: rpcId,
        method: 'session/request_permission',
        params: {
          sessionId: acpSessionId,
          toolCall: {
            toolCallId: ev.request.tool_use_id || rpcId,
            title: toolName,
            kind,
            rawInput: input,
          },
          options: [
            { optionId: 'allow_once', name: 'Allow once', kind: 'allow_once' },
            { optionId: 'reject_once', name: 'Deny', kind: 'reject_once' },
          ],
        },
      });
      return;
    }

    if (ev.type === 'result') {
      if (pendingPromptReqId !== null) {
        const rid = pendingPromptReqId;
        pendingPromptReqId = null;
        if (!sawDeltaThisTurn && typeof ev.result === 'string' && ev.result.length > 0 && !ev.is_error) {
          sendNotif(socket, 'session/update', {
            sessionId: acpSessionId,
            update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: ev.result } },
          });
        }
        sawDeltaThisTurn = false;
        if (ev.is_error) {
          writeJSON(socket, { jsonrpc: '2.0', id: rid, error: { code: -32000, message: ev.result || 'Claude execution failed' } });
        } else {
          writeJSON(socket, { jsonrpc: '2.0', id: rid, result: { stopReason: ev.subtype === 'interrupted' ? 'cancelled' : 'end_turn' } });
        }
      }
    }
  });

  const errRL = readline.createInterface({ input: child.stderr, crlfDelay: Infinity });
  errRL.on('line', (line) => {
    const t = line.trim();
    if (!t) return;
    stderrTail = (stderrTail + '\n' + t).slice(-4096);
    sendNotif(socket, '_mobilecode/stderr', { text: t });
  });

  child.on('exit', (code, signal) => {
    if (activeProcs.get(openMsg.session_id) === child) activeProcs.delete(openMsg.session_id);
    if (pendingPromptReqId !== null) {
      const rid = pendingPromptReqId;
      pendingPromptReqId = null;
      writeJSON(socket, { jsonrpc: '2.0', id: rid, error: { code: -32000, message: `claude exited (${code}): ${stderrTail.trim()}` } });
    }
    sendNotif(socket, '_mobilecode/process_exited', { exit_code: code ?? -1, signal: signal || '', stderr_tail: stderrTail.trim() });
    socket.end();
  });

  return {
    onClientLine(line) {
      let msg;
      try { msg = JSON.parse(line); } catch { return; }

      // Host response to our permission request
      if (!msg.method && msg.id !== undefined && pendingPermRequests.has(String(msg.id))) {
        const ctx = pendingPermRequests.get(String(msg.id));
        pendingPermRequests.delete(String(msg.id));
        const selected = msg.result?.outcome?.optionId;
        const allow = selected === 'allow_once' || selected === 'allow_always';
        const resp = allow
          ? { type: 'control_response', response: { subtype: 'success', request_id: ctx.claudeReqId, response: { behavior: 'allow', updatedInput: ctx.input } } }
          : { type: 'control_response', response: { subtype: 'success', request_id: ctx.claudeReqId, response: { behavior: 'deny', message: 'Denied by user' } } };
        if (child.stdin && !child.stdin.destroyed) child.stdin.write(JSON.stringify(resp) + '\n');
        return;
      }

      if (msg.method === 'initialize') {
        writeJSON(socket, {
          jsonrpc: '2.0',
          id: msg.id,
          result: {
            protocolVersion: 1,
            agentInfo: { name: 'claude-code', title: 'Claude Code', version: 'stream-json' },
            agentCapabilities: {},
          },
        });
      } else if (msg.method === 'authenticate') {
        writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: {} });
      } else if (msg.method === 'session/new') {
        writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: { sessionId: acpSessionId } });
      } else if (msg.method === 'session/prompt') {
        const blocks = Array.isArray(msg.params?.prompt) ? msg.params.prompt : [];
        const text = blocks.map((b) => (b && b.type === 'text' ? b.text : '')).filter(Boolean).join('\n');
        pendingPromptReqId = msg.id;
        sawDeltaThisTurn = false;
        const payload = { type: 'user', message: { role: 'user', content: [{ type: 'text', text }] } };
        if (child.stdin && !child.stdin.destroyed) {
          child.stdin.write(JSON.stringify(payload) + '\n');
        } else {
          pendingPromptReqId = null;
          writeJSON(socket, { jsonrpc: '2.0', id: msg.id, error: { code: -32000, message: 'claude stdin closed' } });
        }
      } else if (msg.method === 'session/cancel') {
        const ctrl = { type: 'control_request', request_id: `cancel-${Date.now()}`, request: { subtype: 'interrupt' } };
        if (child.stdin && !child.stdin.destroyed) child.stdin.write(JSON.stringify(ctrl) + '\n');
        else if (child.pid) signalProcGroup(child.pid, 'SIGINT');
      } else if (msg.id !== undefined) {
        writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: {} });
      }
    },
    onSocketClose() {
      if (activeProcs.get(openMsg.session_id) === child) activeProcs.delete(openMsg.session_id);
      if (child.pid && child.exitCode === null) {
        signalProcGroup(child.pid, 'SIGTERM');
        setTimeout(() => { if (child.exitCode === null) signalProcGroup(child.pid, 'SIGKILL'); }, 1500);
      }
    },
  };
}

// MARK: - Mode 3: Codex app-server -> ACP adapter (when codex-acp is not installed)

function parseCodexExtraArgs(extraArgs) {
  const globalArgs = [];
  let selectedModel = null;
  let selectedEffort = null;
  for (let i = 0; i < extraArgs.length; i++) {
    const a = extraArgs[i];
    if ((a === '-m' || a === '--model') && i + 1 < extraArgs.length) {
      selectedModel = String(extraArgs[++i] || '').trim() || null;
      if (selectedModel) {
        globalArgs.push('-c', `model=${JSON.stringify(selectedModel)}`);
      }
    } else if (a.startsWith('--model=')) {
      selectedModel = a.slice('--model='.length).trim() || null;
      if (selectedModel) {
        globalArgs.push('-c', `model=${JSON.stringify(selectedModel)}`);
      }
    } else if ((a === '-c' || a === '--config') && i + 1 < extraArgs.length) {
      const kv = String(extraArgs[++i] || '');
      globalArgs.push('-c', kv);
      const effMatch = kv.match(/^model_reasoning_effort\s*=\s*"?([^"\s]+)"?$/);
      if (effMatch) selectedEffort = effMatch[1];
      const modMatch = kv.match(/^model\s*=\s*"?([^"\s]+)"?$/);
      if (modMatch && !selectedModel) selectedModel = modMatch[1];
    } else if (a.startsWith('--config=')) {
      const kv = a.slice('--config='.length);
      globalArgs.push('-c', kv);
    }
  }
  return { globalArgs, selectedModel, selectedEffort };
}

function attachCodexACPShim(socket, openMsg, exePath, extraArgs, childEnv) {
  let stderrTail = '';
  const parsedArgs = parseCodexExtraArgs(extraArgs);
  let selectedModel = parsedArgs.selectedModel;
  let selectedEffort = parsedArgs.selectedEffort;
  let advertisedModels = [];

  // Global `-c key=value` overrides MUST precede `app-server` (`codex app-server` rejects `-m`).
  const child = spawn(exePath, [...parsedArgs.globalArgs, 'app-server'], {
    cwd: openMsg.cwd || '/workspace',
    env: childEnv,
    stdio: ['pipe', 'pipe', 'pipe'],
    detached: true,
  });

  function buildCodexConfigOptions() {
    const effortOptions = ['minimal', 'low', 'medium', 'high', 'xhigh'].map((v) => ({ value: v, name: v }));
    const modelOptions = [];
    const seen = new Set();
    if (selectedModel && !seen.has(selectedModel)) {
      seen.add(selectedModel);
      modelOptions.push({ value: selectedModel, name: selectedModel });
    }
    for (const m of advertisedModels) {
      if (m && m.value && !seen.has(m.value)) {
        seen.add(m.value);
        modelOptions.push(m);
      }
    }
    return [
      {
        id: 'model',
        name: 'Model',
        category: 'model',
        type: 'select',
        currentValue: selectedModel || (modelOptions[0]?.value ?? ''),
        options: modelOptions,
      },
      {
        id: 'reasoning_effort',
        name: 'Reasoning Effort',
        category: 'reasoning_effort',
        type: 'select',
        currentValue: selectedEffort || '',
        options: effortOptions,
      },
    ];
  }

  let opened = false;
  let threadId = null;
  let activeTurnId = null;
  let pendingPromptReqId = null;
  let nextCodexId = 1;
  const pendingCodexCalls = new Map();
  const pendingPermMap = new Map();

  function callCodex(method, params) {
    return new Promise((resolve, reject) => {
      const id = nextCodexId++;
      pendingCodexCalls.set(id, { resolve, reject });
      if (child.stdin && !child.stdin.destroyed) {
        child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
      } else {
        pendingCodexCalls.delete(id);
        reject(new Error('codex stdin closed'));
      }
    });
  }

  child.on('error', (err) => {
    if (!opened) {
      opened = true;
      writeJSON(socket, { type: 'error', message: `spawn ${exePath}: ${err.message}` });
      socket.end();
    }
  });

  child.on('spawn', () => {
    opened = true;
    activeProcs.set(openMsg.session_id, child);
    writeJSON(socket, { type: 'opened', pid: child.pid, mode: 'codex-app-server', executable: exePath });
  });

  const outRL = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  outRL.on('line', (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let msg;
    try { msg = JSON.parse(trimmed); } catch {
      sendNotif(socket, '_mobilecode/stderr', { text: trimmed });
      return;
    }

    if (!msg.method && msg.id !== undefined) {
      const pending = pendingCodexCalls.get(msg.id);
      if (pending) {
        pendingCodexCalls.delete(msg.id);
        if (msg.error) pending.reject(new Error(msg.error.message || JSON.stringify(msg.error)));
        else pending.resolve(msg.result);
      }
      return;
    }

    if (msg.method && msg.id !== undefined) {
      // Server request from Codex (approval)
      if (msg.method === 'item/commandExecution/requestApproval' || msg.method === 'item/fileChange/requestApproval') {
        const permId = `codex-perm-${msg.id}`;
        pendingPermMap.set(permId, msg.id);
        const isCmd = msg.method.includes('commandExecution');
        const p = msg.params || {};
        writeJSON(socket, {
          jsonrpc: '2.0',
          id: permId,
          method: 'session/request_permission',
          params: {
            sessionId: threadId || openMsg.session_id,
            toolCall: {
              toolCallId: p.itemId || permId,
              title: isCmd ? 'Run command' : 'Edit files',
              kind: isCmd ? 'execute' : 'edit',
              rawInput: p,
            },
            options: [
              { optionId: 'allow_once', name: 'Allow once', kind: 'allow_once' },
              { optionId: 'reject_once', name: 'Deny', kind: 'reject_once' },
            ],
          },
        });
      } else {
        if (child.stdin && !child.stdin.destroyed) {
          child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: msg.id, error: { code: -32601, message: 'Unsupported' } }) + '\n');
        }
      }
      return;
    }

    // Notifications from Codex app-server
    const p = msg.params || {};
    const sid = threadId || openMsg.session_id;
    if (msg.method === 'item/agentMessage/delta' && p.delta) {
      sendNotif(socket, 'session/update', {
        sessionId: sid,
        update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: p.delta } },
      });
    } else if ((msg.method === 'item/reasoning/summaryTextDelta' || msg.method === 'item/reasoning/textDelta') && p.delta) {
      sendNotif(socket, 'session/update', {
        sessionId: sid,
        update: { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: p.delta } },
      });
    } else if (msg.method === 'item/started' && p.item) {
      const it = p.item;
      if (it.type === 'commandExecution' || it.type === 'fileChange' || it.type === 'mcpToolCall') {
        sendNotif(socket, 'session/update', {
          sessionId: sid,
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: it.id || `codex-${Date.now()}`,
            title: it.type === 'commandExecution' ? 'Shell' : it.type === 'fileChange' ? 'Edit' : (it.tool || 'Tool'),
            kind: it.type === 'commandExecution' ? 'execute' : it.type === 'fileChange' ? 'edit' : 'other',
            status: 'in_progress',
            rawInput: it,
          },
        });
      }
    } else if (msg.method === 'item/completed' && p.item) {
      const it = p.item;
      if (it.type === 'commandExecution' || it.type === 'fileChange' || it.type === 'mcpToolCall') {
        sendNotif(socket, 'session/update', {
          sessionId: sid,
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: it.id || `codex-${Date.now()}`,
            status: it.status === 'failed' || it.status === 'declined' ? 'failed' : 'completed',
            rawOutput: it.aggregatedOutput || it.output || '',
          },
        });
      }
    } else if (msg.method === 'turn/completed') {
      activeTurnId = null;
      if (pendingPromptReqId !== null) {
        const rid = pendingPromptReqId;
        pendingPromptReqId = null;
        const status = p.turn?.status || p.status;
        if (status === 'failed') {
          writeJSON(socket, { jsonrpc: '2.0', id: rid, error: { code: -32000, message: p.turn?.error?.message || 'Codex turn failed' } });
        } else {
          writeJSON(socket, { jsonrpc: '2.0', id: rid, result: { stopReason: status === 'interrupted' ? 'cancelled' : 'end_turn' } });
        }
      }
    }
  });

  const errRL = readline.createInterface({ input: child.stderr, crlfDelay: Infinity });
  errRL.on('line', (line) => {
    const t = line.trim();
    if (!t) return;
    stderrTail = (stderrTail + '\n' + t).slice(-4096);
    sendNotif(socket, '_mobilecode/stderr', { text: t });
  });

  child.on('exit', (code, signal) => {
    if (activeProcs.get(openMsg.session_id) === child) activeProcs.delete(openMsg.session_id);
    for (const [, p] of pendingCodexCalls) p.reject(new Error(`codex exited (${code})`));
    pendingCodexCalls.clear();
    if (pendingPromptReqId !== null) {
      const rid = pendingPromptReqId;
      pendingPromptReqId = null;
      writeJSON(socket, { jsonrpc: '2.0', id: rid, error: { code: -32000, message: `codex exited (${code}): ${stderrTail.trim()}` } });
    }
    sendNotif(socket, '_mobilecode/process_exited', { exit_code: code ?? -1, signal: signal || '', stderr_tail: stderrTail.trim() });
    socket.end();
  });

  return {
    async onClientLine(line) {
      let msg;
      try { msg = JSON.parse(line); } catch { return; }

      if (!msg.method && msg.id !== undefined && pendingPermMap.has(String(msg.id))) {
        const codexReqId = pendingPermMap.get(String(msg.id));
        pendingPermMap.delete(String(msg.id));
        const opt = msg.result?.outcome?.optionId;
        const decision = (opt === 'allow_once' || opt === 'allow_always') ? 'accept' : 'decline';
        if (child.stdin && !child.stdin.destroyed) {
          child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id: codexReqId, result: { decision } }) + '\n');
        }
        return;
      }

      try {
        if (msg.method === 'initialize') {
          const r = await callCodex('initialize', { clientInfo: { name: 'mobilecode', title: 'MobileCode', version: '1.0.0' } });
          if (child.stdin && !child.stdin.destroyed) {
            child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'initialized', params: {} }) + '\n');
          }
          writeJSON(socket, {
            jsonrpc: '2.0',
            id: msg.id,
            result: { protocolVersion: 1, agentInfo: { name: 'codex', title: 'Codex', version: r?.userAgent || 'app-server' }, agentCapabilities: {} },
          });
        } else if (msg.method === 'authenticate') {
          writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: {} });
        } else if (msg.method === 'session/new') {
          const startParams = { cwd: msg.params?.cwd || openMsg.cwd || '/workspace' };
          if (selectedModel) startParams.model = selectedModel;
          const r = await callCodex('thread/start', startParams);
          threadId = r?.thread?.id || r?.threadId || openMsg.session_id;
          if (!selectedModel && typeof r?.model === 'string' && r.model) {
            selectedModel = r.model;
          }
          try {
            const ml = await callCodex('model/list', {});
            const rawList = Array.isArray(ml?.data) ? ml.data : (Array.isArray(ml?.models) ? ml.models : []);
            advertisedModels = rawList
              .map((it) => {
                const id = typeof it === 'string' ? it : (it?.model || it?.id || it?.slug || '');
                const name = typeof it === 'string' ? it : (it?.displayName || it?.display_name || id);
                return id ? { value: String(id), name: String(name || id) } : null;
              })
              .filter(Boolean);
          } catch {}
          writeJSON(socket, {
            jsonrpc: '2.0',
            id: msg.id,
            result: {
              sessionId: threadId,
              configOptions: buildCodexConfigOptions(),
              models: advertisedModels.length > 0 ? {
                currentModelId: selectedModel || advertisedModels[0].value,
                availableModels: advertisedModels.map((m) => ({ modelId: m.value, name: m.name })),
              } : undefined,
            },
          });
        } else if (msg.method === 'session/set_config_option') {
          const cid = msg.params?.configId;
          const val = typeof msg.params?.value === 'string' ? msg.params.value.trim() : '';
          if (cid === 'model') {
            selectedModel = val || null;
          } else if (cid === 'reasoning_effort') {
            selectedEffort = val || null;
          }
          writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: { configOptions: buildCodexConfigOptions() } });
        } else if (msg.method === 'session/set_model') {
          const val = typeof msg.params?.modelId === 'string' ? msg.params.modelId.trim() : '';
          selectedModel = val || null;
          writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: { configOptions: buildCodexConfigOptions() } });
        } else if (msg.method === 'session/prompt') {
          const blocks = Array.isArray(msg.params?.prompt) ? msg.params.prompt : [];
          const text = blocks.map((b) => (b && b.type === 'text' ? b.text : '')).filter(Boolean).join('\n');
          pendingPromptReqId = msg.id;
          const turnParams = { threadId, input: [{ type: 'text', text }] };
          if (selectedModel) turnParams.model = selectedModel;
          if (selectedEffort) turnParams.effort = selectedEffort;
          const r = await callCodex('turn/start', turnParams);
          activeTurnId = r?.turn?.id || r?.turnId || null;
        } else if (msg.method === 'session/cancel') {
          if (threadId && activeTurnId) {
            callCodex('turn/interrupt', { threadId, turnId: activeTurnId }).catch(() => {});
          }
        } else if (msg.id !== undefined) {
          writeJSON(socket, { jsonrpc: '2.0', id: msg.id, result: {} });
        }
      } catch (err) {
        if (msg.id !== undefined) {
          if (pendingPromptReqId === msg.id) pendingPromptReqId = null;
          writeJSON(socket, { jsonrpc: '2.0', id: msg.id, error: { code: -32000, message: err.message } });
        }
      }
    },
    onSocketClose() {
      if (activeProcs.get(openMsg.session_id) === child) activeProcs.delete(openMsg.session_id);
      if (child.pid && child.exitCode === null) {
        signalProcGroup(child.pid, 'SIGTERM');
        setTimeout(() => { if (child.exitCode === null) signalProcGroup(child.pid, 'SIGKILL'); }, 1500);
      }
    },
  };
}

// MARK: - TCP Server

const server = net.createServer((socket) => {
  socket.setNoDelay(true);
  let handler = null;
  let initialized = false;

  const rl = readline.createInterface({ input: socket, crlfDelay: Infinity });
  rl.on('line', (line) => {
    if (!initialized) {
      initialized = true;
      let openMsg;
      try { openMsg = JSON.parse(line); } catch (e) {
        writeJSON(socket, { type: 'error', message: 'invalid handshake JSON' });
        socket.end();
        return;
      }
      if (TOKEN && openMsg.token !== TOKEN) {
        writeJSON(socket, { type: 'error', message: 'unauthorized' });
        socket.end();
        return;
      }
      if (openMsg.type === 'signal') {
        const sig = openMsg.signal || 'SIGTERM';
        const proc = activeProcs.get(openMsg.session_id);
        if (proc && (sig === 'SIGTERM' || sig === 'SIGKILL')) {
          activeProcs.delete(openMsg.session_id);
          try { if (proc.stdin && !proc.stdin.destroyed) proc.stdin.end(); } catch {}
        }
        const ok = proc ? signalProcGroup(proc.pid, sig) : false;
        writeJSON(socket, { type: 'signaled', ok });
        socket.end();
        return;
      }
      if (openMsg.type !== 'open') {
        writeJSON(socket, { type: 'error', message: `unknown command type: ${openMsg.type}` });
        socket.end();
        return;
      }

      const childEnv = buildChildEnv(openMsg.env || {});
      const mode = openMsg.mode || 'native-acp';
      const args = Array.isArray(openMsg.args) ? openMsg.args : [];

      // Prefer official ACP adapter binaries when present for claude / codex!
      if (mode === 'claude-auto') {
        const acpExe = resolveExecutable('claude-agent-acp', childEnv.PATH);
        if (acpExe) {
          handler = attachNativeACP(socket, openMsg, acpExe, [], childEnv);
          return;
        }
        const claudeExe = resolveExecutable(openMsg.command || 'claude', childEnv.PATH);
        if (!claudeExe) {
          writeJSON(socket, { type: 'error', message: '未找到 claude 可执行文件，请在 设置 → Agent Harness 安装' });
          socket.end();
          return;
        }
        handler = attachClaudeACPShim(socket, openMsg, claudeExe, args, childEnv);
        return;
      }

      if (mode === 'codex-auto') {
        const acpExe = resolveExecutable('codex-acp', childEnv.PATH);
        if (acpExe) {
          handler = attachNativeACP(socket, openMsg, acpExe, [], childEnv);
          return;
        }
        const codexExe = resolveExecutable(openMsg.command || 'codex', childEnv.PATH);
        if (!codexExe) {
          writeJSON(socket, { type: 'error', message: '未找到 codex 可执行文件，请在 设置 → Agent Harness 安装' });
          socket.end();
          return;
        }
        handler = attachCodexACPShim(socket, openMsg, codexExe, args, childEnv);
        return;
      }

      const exePath = resolveExecutable(openMsg.command, childEnv.PATH);
      if (!exePath) {
        writeJSON(socket, { type: 'error', message: `未找到可执行文件 ${openMsg.command}（PATH=${childEnv.PATH}）` });
        socket.end();
        return;
      }
      handler = attachNativeACP(socket, openMsg, exePath, args, childEnv);
      return;
    }

    if (handler) {
      handler.onClientLine(line);
    }
  });

  socket.on('close', () => { if (handler) handler.onSocketClose(); });
  socket.on('error', () => { if (handler) handler.onSocketClose(); });
});

server.listen(PORT, '0.0.0.0', () => {
  process.stdout.write(`READY:${PORT}\n`);
});
"""#
}
