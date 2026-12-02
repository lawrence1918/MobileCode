# MobileCode 宿主机-虚拟机通信协议规范 (Protocol Spec v1.0.0)

本规范定义 Layer 2（iOS 宿主 QEMU / `VirtioSerialBus`）与 Layer 1（Debian ARM64 Guest `/sbin/mobilecode-init`）之间基于 **Virtio-Serial 双通道** 的线缆级通信协议，以及 Guest 内部审批 Hook 的 Unix Socket 协议。

---

## 1. 物理/虚拟通道拓扑

QEMU 通过 `virtio-serial-pci,id=vserial0` 暴露两个独立虚拟串口端口：

| 通道 | Guest 设备路径 | QEMU Port Name | 传输格式 | 职责 |
| --- | --- | --- | --- | --- |
| **Channel 0** | `/dev/vport0p1` | `org.mobilecode.pty` | 原始无帧字节流（Raw PTY Bytes） | 传输当前聚焦会话的交互式 PTY 输入/输出字节流，直连前端终端渲染器与 `OAuthInterceptor`。 |
| **Channel 1** | `/dev/vport0p2` | `org.mobilecode.acp` | 4-Byte Big-Endian 长度前缀 + UTF-8 JSON-RPC 2.0 | 承载 ACP 控制指令、进程生命周期（Spawn/SIGSTOP/SIGCONT/Kill/Resize/Switch）、轻量化单次执行（`exec.run`）、高危审批请求、内存遥测与监听端口同步。 |

---

## 2. Channel 1 帧封装格式（Framing）

由于 Virtio-Serial 为面向字节流（Stream-oriented）的字符设备，Channel 1 所有消息均采用确定性长度前缀封帧，防止拆包/粘包问题：

```text
+-----------------------------------+------------------------------------------+
| Length (4 bytes, uint32 BigEndian)| Payload (Length bytes, UTF-8 JSON-RPC)   |
+-----------------------------------+------------------------------------------+
```

- **最大单帧长度**：`4,194,304` 字节（4 MiB）。
- **非法长度**：`Length == 0` 或 `Length > 4 MiB` 视为帧同步异常。
- **JSON-RPC 版本**：固定 `"jsonrpc": "2.0"`。
- **请求 ID 命名空间**：
  - Host -> Guest 请求 ID 前缀：`h-<monotonic_uint64>`（如 `"h-1"`）
  - Guest -> Host 请求 ID 前缀：`g-<monotonic_uint64>`（如 `"g-1"`）
  - 通知（Notification）：省略 `"id"` 字段。

---

## 3. 错误码规范

| 错误码 | 名称 | 说明 |
| --- | --- | --- |
| `-32700` | `ParseError` | JSON 解析失败 |
| `-32600` | `InvalidRequest` | 非法 JSON-RPC 结构 |
| `-32601` | `MethodNotFound` | 未知方法名 |
| `-32602` | `InvalidParams` | 参数反序列化失败或缺失必填字段 |
| `-32603` | `InternalError` | 内部错误 |
| `-32001` | `ProcessNotFound` | 目标 `session_id` 无活跃/冻结进程 |
| `-32002` | `SpawnFailed` | PTY 分配或命令启动失败 |
| `-32003` | `ApprovalDenied` | 高危操作被 iOS 宿主审批网关拒绝 |
| `-32004` | `ApprovalTimeout` | 审批等待超时 |
| `-32005` | `ExecTimeout` | `exec.run` 命令执行超时 |
| `-32006` | `ResourceLimit` | 超出资源或并发限制 |

---

## 4. Guest -> Host 通知（Notifications）

### 4.1 `guest.ready`
PID 1 完成 `/proc`、zram（50% RAM）、Virtio-9P `/workspace` 与 Slirp 网络初始化后立即发送一次。
```json
{
  "jsonrpc": "2.0",
  "method": "guest.ready",
  "params": {
    "boot_duration_ms": 840,
    "kernel_release": "6.6.52-arm64",
    "mem_total_kb": 524288,
    "zram_size_kb": 262144,
    "workspace_path": "/workspace",
    "workspace_ready": true,
    "protocol_version": "1.0.0"
  }
}
```

### 4.2 `guest.telemetry`
每 2 秒周期上报一次 Guest RAM、zram 压缩比、系统负载与所有托管进程 RSS。
```json
{
  "jsonrpc": "2.0",
  "method": "guest.telemetry",
  "params": {
    "timestamp_unix": 1733118000,
    "mem_total_kb": 524288,
    "mem_avail_kb": 240000,
    "mem_used_kb": 284288,
    "zram_total_kb": 262144,
    "zram_used_kb": 65536,
    "zram_comp_kb": 18432,
    "load_1": 0.42,
    "processes": [
      {
        "session_id": "sess-a1b2c3d4",
        "harness": "claude-code",
        "pid": 142,
        "state": "running",
        "rss_kb": 168960,
        "cwd": "/workspace/.worktrees/app-sess-a1b2c3d4",
        "started_at": 1733117900
      }
    ]
  }
}
```

### 4.3 `process.exited`
当托管的 PTY 进程退出或被信号终止时上报。
```json
{
  "jsonrpc": "2.0",
  "method": "process.exited",
  "params": {
    "session_id": "sess-a1b2c3d4",
    "pid": 142,
    "exit_code": 0,
    "signal": ""
  }
}
```

### 4.4 `network.ports_changed`
PID 1 周期解析 `/proc/net/tcp` 与 `/proc/net/tcp6`（状态 `0A` = `TCP_LISTEN`），当监听端口集合变化时上报，触发宿主 `SlirpPortForwarder` 自动增删映射规则。
```json
{
  "jsonrpc": "2.0",
  "method": "network.ports_changed",
  "params": {
    "ports": [
      { "port": 3000, "address": "127.0.0.1", "protocol": "tcp" },
      { "port": 5173, "address": "0.0.0.0", "protocol": "tcp" }
    ]
  }
}
```

### 4.5 `guest.open_url`
客体内程序请求打开浏览器时上报（`$BROWSER` / `xdg-open` 等指向 PID 1 安装的 `/usr/local/bin/mobilecode-open`，
它把 `"<session_id>\t<url>"` 追加到 `/run/mobilecode/open-url`，PID 1 每 500 ms 读取一次）。宿主用系统认证浏览器打开，
登录由用户本人完成；OAuth 回调经 Slirp `hostfwd` + PID 1 的回环中继（loopfwd）回到客体 CLI。
```json
{
  "jsonrpc": "2.0",
  "method": "guest.open_url",
  "params": { "session_id": "mc-login-codex", "url": "https://auth.openai.com/oauth/authorize?..." }
}
```

---

## 5. Guest -> Host 请求（Requests）

### 5.1 `approval.request`
当 Guest 内的 Agent（通过 `mobilecode-hook` 或 ACP 插件）试图执行 Shell 命令、写入/删除文件或推送 Git 时发起，阻塞直至 iOS 宿主端 `ApprovalGateway` 返回裁决结果。

**Request**:
```json
{
  "jsonrpc": "2.0",
  "id": "g-1",
  "method": "approval.request",
  "params": {
    "request_id": "g-1",
    "session_id": "sess-a1b2c3d4",
    "action_type": "shell_exec",
    "command": "rm -rf ./dist",
    "file_path": "",
    "cwd": "/workspace/.worktrees/app-sess-a1b2c3d4"
  }
}
```

**Response**:
```json
{
  "jsonrpc": "2.0",
  "id": "g-1",
  "result": {
    "request_id": "g-1",
    "approved": true,
    "reason": "Approved by user"
  }
}
```

---

## 6. Host -> Guest 请求（Requests）

| Method | Request `params` | Response `result` | 作用 |
| --- | --- | --- | --- |
| `guest.ping` | `null` | `{"pong":true,"timestamp_unix":...,"protocol_version":"1.0.0"}` | 心跳保活探测 |
| `guest.shutdown` | `null` | `{"shutting_down":true}` | 同步文件系统并安全关机 (`LINUX_REBOOT_CMD_POWER_OFF`) |
| `process.spawn` | `{"session_id","harness","command","args":[],"cwd","env":{},"rows":32,"cols":100,"attach_pty":true}` | `{"session_id","pid":142,"state":"running"}` | 分配独立 PTY 与进程组并启动官方 CLI / Shell |
| `process.freeze` | `{"session_id"}` | `{"session_id","state":"frozen"}` | 向进程组 `-pgid` 发送 `SIGSTOP` 冻结 CPU 与子进程 |
| `process.resume` | `{"session_id"}` | `{"session_id","state":"running"}` | 向进程组 `-pgid` 发送 `SIGCONT` 恢复运行 |
| `process.kill` | `{"session_id","signal":"SIGTERM\|SIGKILL\|SIGINT"}` | `{"session_id","killed":true}` | 优雅终止或强杀进程组（若处于冻结态先发 `SIGCONT` 再 `SIGTERM`） |
| `process.list` | `null` | `{"processes":[...]}` | 查询全部未退出托管进程 |
| `process.resize_pty` | `{"session_id","rows":40,"cols":120}` | `{"resized":true}` | 对 PTY Master 执行 `TIOCSWINSZ` |
| `process.switch_pty` | `{"session_id"}` | `{"active_session_id"}` | 将 Channel 0 路由切换至目标会话并回放最近 64KB 滚屏缓冲 |

> 宿主端 PTY 尺寸约定（`VirtioSerialBus`）：宿主根据 `process.spawn`（`attach_pty` 非 false）、`process.switch_pty`
> 和 `process.exited` 跟踪当前连接 Channel 0 的会话；终端模拟器尺寸变化时对其发 `process.resize_pty`，新 spawn 的进程
> 的 `rows`/`cols` 会被改写为当前终端尺寸。`mc-login-*`（harness 登录）例外，固定 200 列，避免授权 URL 被硬折行。
| `exec.run` | `{"exec_id","command","args":[],"shell":true,"cwd","/workspace","env":{},"timeout_ms":60000}` | `{"exec_id","exit_code":0,"stdout":"...","stderr":"...","duration_ms":42,"timed_out":false}` | 零容器开销单次命令执行（供 Layer 4 Native Swift API 引擎调用，无需 Node.js） |
| `exec.cancel` | `{"exec_id"}` | `{"exec_id","cancelled":true}` | 取消运行中的 `exec.run` |
| `telemetry.get` | `null` | `TelemetrySnapshot` | 主动拉取最新内存/zram/进程快照 |
| `network.get_ports` | `null` | `{"ports":[...]}` | 主动拉取监听端口列表 |

---

## 7. Guest 内部审批 Hook 协议（`/run/mobilecode-approval.sock`）

PID 1 在启动每个 Harness 进程时自动注入环境变量：
- `MOBILECODE_SESSION_ID=<session_id>`
- `MOBILECODE_APPROVAL_SOCK=/run/mobilecode-approval.sock`

容器内预装的 `/usr/local/bin/mobilecode-hook` 可直接作为 Claude Code `PreToolUse` Hook 或 Codex Shell 拦截器调用：

```bash
mobilecode-hook --action shell_exec --command "npm run build" --cwd "/workspace/app"
# 退出码 0  -> 宿主端放行
# 退出码 2  -> 宿主端拒绝（stderr 输出拒绝原因）
```

该二进制通过 Unix Domain Socket 向 PID 1 发送单行 JSON（与 `ApprovalRequestParams` 同结构），PID 1 透明中继至 Virtio-Serial Channel 1 的 `approval.request`，等待 iOS 宿主决策返回后以单行 JSON（`ApprovalDecisionResult`）回复并关闭连接。
