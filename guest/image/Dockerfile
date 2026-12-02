# syntax=docker/dockerfile:1.7
# Layer 1: Pre-baked Debian Bookworm Slim (ARM64, native glibc) for MobileCode Sandbox
# Target compressed QCOW2 size: < 150MB

FROM --platform=linux/arm64 golang:1.22-bookworm AS pid1-builder
WORKDIR /src
COPY guest/pid1/go.mod ./
COPY guest/pid1/ ./
RUN CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
    go build -trimpath -ldflags="-s -w" -o /out/mobilecode-init ./cmd/mobilecode-init && \
    CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
    go build -trimpath -ldflags="-s -w" -o /out/mobilecode-hook ./cmd/mobilecode-hook

FROM --platform=linux/arm64 debian:bookworm-slim AS rootfs
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    NODE_ENV=production

# 1. Install minimal glibc dev toolchain (no systemd, no recommended bloat)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      git \
      iproute2 \
      kmod \
      openssh-client \
      procps \
      python3 \
      python3-minimal \
      ripgrep \
      util-linux \
      xz-utils && \
    # Install Node.js 22 LTS (official ARM64 glibc binary)
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && \
    apt-get install -y --no-install-recommends nodejs && \
    # Install uv (fast Python package/env manager)
    curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh && \
    # Agent CLIs (claude, codex, agy, dsh, opencode) are NOT baked in: the app installs them on
    # demand into the persistent overlay (Settings → Harness), which keeps the base image small.
    # Aggressively strip caches, docs, locales, and systemd artifacts
    npm cache clean --force && \
    apt-get purge -y --auto-remove xz-utils && \
    rm -rf /var/lib/apt/lists/* \
           /var/cache/apt/* \
           /usr/share/doc/* \
           /usr/share/man/* \
           /usr/share/info/* \
           /usr/share/locale/* \
           /usr/lib/systemd \
           /lib/systemd \
           /tmp/* /var/tmp/*

# 2. Install lightweight Go PID 1 daemon & Host Approval Hook binary
COPY --from=pid1-builder /out/mobilecode-init /sbin/mobilecode-init
COPY --from=pid1-builder /out/mobilecode-hook /usr/local/bin/mobilecode-hook
RUN chmod 0755 /sbin/mobilecode-init /usr/local/bin/mobilecode-hook && \
    ln -sf /sbin/mobilecode-init /init && \
    mkdir -p /workspace /root/.claude /root/.codex /root/.config/opencode /root/.local/bin /run

# 3. Default shell & git configuration for clean worktree workflows
RUN git config --system --add safe.directory '*' && \
    git config --system init.defaultBranch main && \
    printf 'export PATH=/root/.local/bin:/usr/local/bin:/usr/bin:/bin\nexport HOME=/root\nexport BROWSER=/usr/local/bin/mobilecode-open\nexport TERM=xterm-256color\n' > /etc/profile.d/mobilecode.sh

ENTRYPOINT ["/sbin/mobilecode-init"]
