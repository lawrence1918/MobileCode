import Foundation

/// Live storage snapshot for the dedicated `/dev/vdb` (`/data`) sparse disk holding Agent CLIs,
/// credentials, and package/build caches independently from the `/dev/vda` Debian system layer.
public struct DataDiskStatus: Equatable, Sendable {
    public var mounted: Bool
    public var guestTotalMB: Int
    public var guestUsedMB: Int
    public var guestAvailMB: Int
    public var hostLogicalMB: Int
    public var hostAllocatedMB: Int
    public var cliUsedMB: Int
    public var cacheUsedMB: Int

    public var virtualCapacityGB: Int {
        max(1, Int((Double(max(hostLogicalMB, guestTotalMB)) / 1024.0).rounded()))
    }

    public init(
        mounted: Bool = false,
        guestTotalMB: Int = 0,
        guestUsedMB: Int = 0,
        guestAvailMB: Int = 0,
        hostLogicalMB: Int = 0,
        hostAllocatedMB: Int = 0,
        cliUsedMB: Int = 0,
        cacheUsedMB: Int = 0
    ) {
        self.mounted = mounted
        self.guestTotalMB = guestTotalMB
        self.guestUsedMB = guestUsedMB
        self.guestAvailMB = guestAvailMB
        self.hostLogicalMB = hostLogicalMB
        self.hostAllocatedMB = hostAllocatedMB
        self.cliUsedMB = cliUsedMB
        self.cacheUsedMB = cacheUsedMB
    }
}

public enum DataDiskError: Error, Equatable, Sendable, LocalizedError {
    case notConfigured
    case shrinkUnsupported(currentGB: Int, requestedGB: Int)
    case hostFileOperationFailed(String)
    case guestOperationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "未配置独立数据盘 (/dev/vdb)"
        case .shrinkUnsupported(let cur, let req):
            return "ext4 数据盘仅支持扩容，不能从 \(cur) GB 缩小至 \(req) GB（如需释放空间请清理缓存并执行 fstrim）"
        case .hostFileOperationFailed(let msg):
            return "宿主机数据盘操作失败：\(msg)"
        case .guestOperationFailed(let msg):
            return "客体数据盘操作失败：\(msg)"
        }
    }
}

/// Host + Guest helpers for the sparse `/dev/vdb` (`/data`) data disk.
public enum GuestDataDisk {
    /// Creates a sparse raw file if missing, or expands it via `ftruncate` if smaller than `sizeGB`.
    /// On APFS, sparse `ftruncate` allocates 0 physical bytes until the guest writes blocks.
    public static func ensureSparseDisk(at url: URL, sizeGB: Int) throws {
        let clampedGB = min(max(sizeGB, VMConfiguration.minDataDiskSizeGB), VMConfiguration.maxDataDiskSizeGB)
        let targetBytes = off_t(UInt64(clampedGB) * 1024 * 1024 * 1024)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fd = open(url.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else {
            throw DataDiskError.hostFileOperationFailed("open(\(url.lastPathComponent)) errno=\(errno)")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw DataDiskError.hostFileOperationFailed("fstat errno=\(errno)")
        }
        if st.st_size < targetBytes {
            guard ftruncate(fd, targetBytes) == 0 else {
                throw DataDiskError.hostFileOperationFailed("ftruncate(\(clampedGB) GB) errno=\(errno)")
            }
        }
    }

    /// Returns `(logicalBytes, allocatedBytes)` for the sparse disk on the host filesystem.
    public static func hostUsage(at url: URL) -> (logicalBytes: UInt64, allocatedBytes: UInt64)? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        let logical = UInt64(max(0, st.st_size))
        let allocated = UInt64(max(0, st.st_blocks)) * 512
        return (logical, allocated)
    }

    /// Guest bash script executed once per VM boot:
    /// 1. Formats `/dev/vdb` as ext4 (with full journal) on first use.
    /// 2. Mounts `/dev/vdb` at `/data` and runs `resize2fs` if the virtual disk grew.
    /// 3. Smoothly migrates existing `/root/{.local,.claude,.codex,.config,...}` from `vda` into `/data/root/`
    ///    and bind-mounts them back onto `/root/...`, preserving all previously installed CLIs & logins.
    public static let bootstrapScript: String = #"""
    set -u
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    if [ ! -b /dev/vdb ]; then
      echo "mounted=0"
      exit 0
    fi

    mkdir -p /data
    if ! mountpoint -q /data; then
      if ! mount -t ext4 -o rw,noatime /dev/vdb /data 2>/dev/null; then
        mkfs.ext4 -F -q -L mobilecode-data -m 1 /dev/vdb
        mount -t ext4 -o rw,noatime /dev/vdb /data
      fi
    fi

    # Expand ext4 online if the user grew the sparse disk before boot.
    resize2fs /dev/vdb >/dev/null 2>&1 || true

    mkdir -p /data/root

    # Offload CLIs, credentials, configs, and caches from vda onto journaled /data (/dev/vdb).
    for d in .local .claude .codex .config .gemini .antigravity .dsh .cargo go .cache .npm; do
      src="/root/$d"
      dst="/data/root/$d"
      marker="/data/.migrated-$d"
      mkdir -p "$dst" "$src"
      if ! mountpoint -q "$src"; then
        if [ ! -f "$marker" ]; then
          if [ "$d" = ".cache" ] || [ "$d" = ".npm" ]; then
            # Disposable caches: do not waste time copying stale caches from vda; clear old copy.
            find "$src" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
            touch "$marker"
          elif [ -n "$(ls -A "$src" 2>/dev/null)" ]; then
            if cp -a "$src/." "$dst/" 2>/dev/null; then
              sync
              touch "$marker"
              find "$src" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
            else
              # Partial copy fallback (e.g. legacy vda ext4 warning): still keep what copied & bind-mount.
              sync
              touch "$marker"
            fi
          else
            touch "$marker"
          fi
        fi
        mount --bind "$dst" "$src"
      fi
    done

    mkdir -p /root/.cache/mc-tmp /root/.local/bin
    sync
    """# + "\n" + inspectMetricsSnippet

    public static let inspectScript: String = #"""
    set -u
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    """# + "\n" + inspectMetricsSnippet

    public static let resizeGuestScript: String = #"""
    set -u
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    if [ ! -b /dev/vdb ] || ! mountpoint -q /data; then
      echo "mounted=0"
      exit 1
    fi
    resize2fs /dev/vdb
    sync
    """# + "\n" + inspectMetricsSnippet

    public static let cleanCachesAndTrimScript: String = #"""
    set -u
    export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
    if [ -d /data/root/.cache ]; then
      find /data/root/.cache -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
      mkdir -p /data/root/.cache/mc-tmp
    fi
    if [ -d /data/root/.npm/_cacache ]; then
      rm -rf /data/root/.npm/_cacache 2>/dev/null || true
    fi
    find /tmp -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    sync
    if mountpoint -q /data; then
      fstrim /data >/dev/null 2>&1 || true
    fi
    sync
    """# + "\n" + inspectMetricsSnippet

    private static let inspectMetricsSnippet: String = #"""
    if mountpoint -q /data; then
      read -r _ total used avail _ <<EOF
    $(df -Pm /data | tail -n 1)
    EOF
      cli_mb=$(du -sm /data/root/.local 2>/dev/null | awk '{print $1}')
      cache_mb=$(du -sm /data/root/.cache /data/root/.npm 2>/dev/null | awk '{s+=$1} END{print s+0}')
      echo "mounted=1"
      echo "total_mb=${total:-0}"
      echo "used_mb=${used:-0}"
      echo "avail_mb=${avail:-0}"
      echo "cli_mb=${cli_mb:-0}"
      echo "cache_mb=${cache_mb:-0}"
    else
      echo "mounted=0"
    fi
    """#

    public static func parseStatus(stdout: String, hostDiskURL: URL?) -> DataDiskStatus {
        var map: [String: Int] = [:]
        for line in stdout.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let v = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) {
                map[String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)] = v
            }
        }
        let host = hostDiskURL.flatMap(hostUsage(at:))
        return DataDiskStatus(
            mounted: (map["mounted"] ?? 0) == 1,
            guestTotalMB: map["total_mb"] ?? 0,
            guestUsedMB: map["used_mb"] ?? 0,
            guestAvailMB: map["avail_mb"] ?? 0,
            hostLogicalMB: Int((host?.logicalBytes ?? 0) / 1_048_576),
            hostAllocatedMB: Int((host?.allocatedBytes ?? 0) / 1_048_576),
            cliUsedMB: map["cli_mb"] ?? 0,
            cacheUsedMB: map["cache_mb"] ?? 0
        )
    }
}
