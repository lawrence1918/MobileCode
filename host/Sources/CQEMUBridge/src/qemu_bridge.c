#include "qemu_bridge.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif

/* ---------------------------------------------------------------------------------------------
 * QEMU entry points. QEMU 10: void qemu_init(int, char **); int qemu_main_loop(void);
 * void qemu_cleanup(int). UTM's launcher passes envp as a third argument; extra arguments are
 * harmless under the arm64 calling convention, so we do the same.
 * ------------------------------------------------------------------------------------------- */
typedef void (*mc_qemu_init_fn)(int argc, char **argv, char **envp);
typedef int (*mc_qemu_main_loop_fn)(void);
typedef void (*mc_qemu_cleanup_fn)(int status);

#ifdef MOBILECODE_HAS_LIBQEMU
extern void qemu_init(int argc, char **argv);
extern int qemu_main_loop(void);
extern void qemu_cleanup(int status);
#endif

static struct {
    pthread_once_t once;
    bool available;
    void *handle;
    mc_qemu_init_fn init;
    mc_qemu_main_loop_fn main_loop;
    mc_qemu_cleanup_fn cleanup;
    bool used;            /* QEMU keeps global state: it can only be initialised once per process */
    pthread_t thread;     /* QEMU main-loop thread (for the exit() trap) */
    bool thread_valid;
    mc_qemu_instance_t *running;
    char error[512];
} g_qemu = { .once = PTHREAD_ONCE_INIT };

static void set_error(const char *fmt, const char *arg) {
    snprintf(g_qemu.error, sizeof(g_qemu.error), fmt, arg ? arg : "");
}

static void mark_instance_failed(mc_qemu_instance_t *inst);

static void qemu_exit_trap(void) {
    /* QEMU calls exit() on fatal errors. Like UTM, terminate only the QEMU thread instead of the app. */
    if (g_qemu.thread_valid && pthread_equal(pthread_self(), g_qemu.thread)) {
        if (g_qemu.error[0] == '\0') set_error("QEMU exited during startup (see qemu.log)%s", "");
        mark_instance_failed(g_qemu.running);
        g_qemu.thread_valid = false;
        pthread_exit(NULL);
    }
}

static void load_qemu_once(void) {
#ifdef MOBILECODE_HAS_LIBQEMU
    g_qemu.init = (mc_qemu_init_fn)qemu_init;
    g_qemu.main_loop = qemu_main_loop;
    g_qemu.cleanup = qemu_cleanup;
    g_qemu.available = true;
#else
    char path[PATH_MAX] = {0};
    const char *override = getenv("MC_QEMU_DYLIB");
    if (override && override[0]) {
        strncpy(path, override, sizeof(path) - 1);
    } else {
#ifdef __APPLE__
        char exe[PATH_MAX];
        uint32_t size = sizeof(exe);
        if (_NSGetExecutablePath(exe, &size) != 0) {
            set_error("cannot resolve executable path%s", "");
            return;
        }
        char exe_copy[PATH_MAX];
        strncpy(exe_copy, exe, sizeof(exe_copy) - 1);
        snprintf(path, sizeof(path), "%s/Frameworks/qemu-aarch64-softmmu.framework/qemu-aarch64-softmmu",
                 dirname(exe_copy));
#endif
    }
    if (access(path, R_OK) != 0) {
        set_error("QEMU framework not bundled (%s)", path);
        return;
    }
    void *h = dlopen(path, RTLD_LOCAL | RTLD_NOW);
    if (!h) {
        set_error("dlopen failed: %s", dlerror());
        return;
    }
    g_qemu.handle = h;
    g_qemu.init = (mc_qemu_init_fn)dlsym(h, "qemu_init");
    g_qemu.main_loop = (mc_qemu_main_loop_fn)dlsym(h, "qemu_main_loop");
    g_qemu.cleanup = (mc_qemu_cleanup_fn)dlsym(h, "qemu_cleanup");
    if (!g_qemu.init || !g_qemu.main_loop || !g_qemu.cleanup) {
        set_error("QEMU entry points missing: %s", dlerror());
        return;
    }
    g_qemu.available = true;
#endif
    atexit(qemu_exit_trap);
}

static bool qemu_available(void) {
    pthread_once(&g_qemu.once, load_qemu_once);
    return g_qemu.available;
}

/* Tee the process' stderr (where QEMU's error_report() writes) into <log_dir>/qemu.log. */
static int g_stderr_log_fd = -1;
static int g_stderr_orig_fd = -1;

static void *stderr_pump(void *arg) {
    int rfd = (int)(intptr_t)arg;
    char buf[4096];
    for (;;) {
        ssize_t n = read(rfd, buf, sizeof(buf));
        if (n <= 0) break;
        if (g_stderr_log_fd >= 0) (void)write(g_stderr_log_fd, buf, (size_t)n);
        if (g_stderr_orig_fd >= 0) (void)write(g_stderr_orig_fd, buf, (size_t)n);
    }
    return NULL;
}

static void install_stderr_tee(const char *log_dir) {
    if (!log_dir || !log_dir[0] || g_stderr_log_fd >= 0) return;
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/qemu.log", log_dir);
    g_stderr_log_fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (g_stderr_log_fd < 0) return;
    int p[2];
    if (pipe(p) != 0) return;
    g_stderr_orig_fd = dup(STDERR_FILENO);
    dup2(p[1], STDERR_FILENO);
    close(p[1]);
    setvbuf(stderr, NULL, _IONBF, 0);
    pthread_t t;
    if (pthread_create(&t, NULL, stderr_pump, (void *)(intptr_t)p[0]) == 0) pthread_detach(t);
}

struct mc_qemu_instance {
    mc_qemu_config_t config;
    char *kernel_path;
    char *initrd_path;
    char *overlay_qcow2_path;
    char *workspace_host_path;
    char *qmp_socket_path;
    char *log_dir_path;
    char *data_disk_path;

    pthread_mutex_t mu;
    pthread_t thread;
    bool thread_started;
    bool leaked;          /* QEMU thread did not exit on stop: keep the instance alive for it */
    mc_qemu_state_t state;

    int ch0_fds[2]; /* [0] = host end, [1] = guest/qemu end */
    int ch1_fds[2]; /* [0] = host end, [1] = guest/qemu end */
};

static char *dup_str(const char *s) {
    if (!s) return NULL;
    size_t len = strlen(s);
    char *copy = (char *)malloc(len + 1);
    if (copy) memcpy(copy, s, len + 1);
    return copy;
}

static uint32_t clamp_memory_mb(uint32_t mb) {
    if (mb < 384) return 384;
    if (mb > 4096) return 4096;
    return mb;
}

mc_qemu_instance_t *mc_qemu_create(const mc_qemu_config_t *config) {
    if (!config) return NULL;
    mc_qemu_instance_t *inst = (mc_qemu_instance_t *)calloc(1, sizeof(mc_qemu_instance_t));
    if (!inst) return NULL;

    pthread_mutex_init(&inst->mu, NULL);
    inst->config = *config;
    inst->config.memory_mb = clamp_memory_mb(config->memory_mb);
    if (inst->config.vcpu_count == 0) inst->config.vcpu_count = 2;
    if (inst->config.tcg_tb_size_mb == 0) inst->config.tcg_tb_size_mb = 64;

    inst->kernel_path = dup_str(config->kernel_path);
    inst->initrd_path = dup_str(config->initrd_path);
    inst->overlay_qcow2_path = dup_str(config->overlay_qcow2_path);
    inst->workspace_host_path = dup_str(config->workspace_host_path);
    inst->qmp_socket_path = dup_str(config->qmp_socket_path);
    inst->log_dir_path = dup_str(config->log_dir_path);
    inst->data_disk_path = dup_str(config->data_disk_path);

    inst->config.kernel_path = inst->kernel_path;
    inst->config.initrd_path = inst->initrd_path;
    inst->config.overlay_qcow2_path = inst->overlay_qcow2_path;
    inst->config.workspace_host_path = inst->workspace_host_path;
    inst->config.qmp_socket_path = inst->qmp_socket_path;
    inst->config.log_dir_path = inst->log_dir_path;
    inst->config.data_disk_path = inst->data_disk_path;

    inst->ch0_fds[0] = inst->ch0_fds[1] = -1;
    inst->ch1_fds[0] = inst->ch1_fds[1] = -1;
    inst->state = MC_QEMU_STATE_STOPPED;
    return inst;
}

void mc_qemu_destroy(mc_qemu_instance_t *inst) {
    if (!inst) return;
    mc_qemu_stop(inst);
    if (inst->leaked) return; /* the still-running QEMU thread references it */
    pthread_mutex_destroy(&inst->mu);
    free(inst->kernel_path);
    free(inst->initrd_path);
    free(inst->overlay_qcow2_path);
    free(inst->workspace_host_path);
    free(inst->qmp_socket_path);
    free(inst->log_dir_path);
    free(inst->data_disk_path);
    free(inst);
}

static void push_arg(char **argv, size_t *argc, size_t max_argv, const char *val) {
    if (*argc < max_argv && val) {
        argv[(*argc)++] = dup_str(val);
    }
}

size_t mc_qemu_build_argv(const mc_qemu_config_t *config,
                          const char *ch0_chardev_spec,
                          const char *ch1_chardev_spec,
                          char **out_argv,
                          size_t max_argv) {
    if (!config || !out_argv || max_argv == 0) return 0;

    size_t argc = 0;
    char buf[1024];

    uint32_t mem_mb = clamp_memory_mb(config->memory_mb);
    push_arg(out_argv, &argc, max_argv, "qemu-system-aarch64");
    push_arg(out_argv, &argc, max_argv, "-M");
    /* QEMU mach-virt caps RAM at 3072 MB when highmem=off; enable highmem only above 3 GiB. */
    push_arg(out_argv, &argc, max_argv, mem_mb > 3072 ? "virt" : "virt,highmem=off");

    /* Homogeneous ARM64->ARM64 TCG JIT acceleration */
    push_arg(out_argv, &argc, max_argv, "-accel");
    snprintf(buf, sizeof(buf), "tcg,thread=%s,tb-size=%u,split-wx=on",
             config->enable_tcg_multi_thread ? "multi" : "single",
             config->tcg_tb_size_mb ? config->tcg_tb_size_mb : 64);
    push_arg(out_argv, &argc, max_argv, buf);

    push_arg(out_argv, &argc, max_argv, "-cpu");
    push_arg(out_argv, &argc, max_argv, "max");

    push_arg(out_argv, &argc, max_argv, "-smp");
    snprintf(buf, sizeof(buf), "%u", config->vcpu_count ? config->vcpu_count : 2);
    push_arg(out_argv, &argc, max_argv, buf);

    push_arg(out_argv, &argc, max_argv, "-m");
    snprintf(buf, sizeof(buf), "%u", mem_mb);
    push_arg(out_argv, &argc, max_argv, buf);

    push_arg(out_argv, &argc, max_argv, "-display");
    push_arg(out_argv, &argc, max_argv, "none");
    push_arg(out_argv, &argc, max_argv, "-nodefaults");

    /* Guest kernel console on the virt PL011 UART, captured to <log_dir>/console.log. */
    bool has_console_log = config->log_dir_path && config->log_dir_path[0] != '\0';
    if (has_console_log) {
        push_arg(out_argv, &argc, max_argv, "-chardev");
        snprintf(buf, sizeof(buf), "file,id=con0,path=%s/console.log", config->log_dir_path);
        push_arg(out_argv, &argc, max_argv, buf);
        push_arg(out_argv, &argc, max_argv, "-serial");
        push_arg(out_argv, &argc, max_argv, "chardev:con0");
    }

    if (config->kernel_path && config->kernel_path[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-kernel");
        push_arg(out_argv, &argc, max_argv, config->kernel_path);
        push_arg(out_argv, &argc, max_argv, "-append");
        push_arg(out_argv, &argc, max_argv,
                 has_console_log
                     ? "root=/dev/vda rw rootfstype=ext4 init=/sbin/mobilecode-init console=ttyAMA0 earlycon loglevel=6 panic=-1"
                     : "root=/dev/vda rw rootfstype=ext4 init=/sbin/mobilecode-init quiet panic=-1");
    }

    if (config->initrd_path && config->initrd_path[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-initrd");
        push_arg(out_argv, &argc, max_argv, config->initrd_path);
    }

    /* CoW QCOW2 root filesystem (user-overlay.qcow2 backed by base-debian-arm64.qcow2 -> /dev/vda) */
    if (config->overlay_qcow2_path && config->overlay_qcow2_path[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-drive");
        snprintf(buf, sizeof(buf), "file=%s,format=qcow2,if=virtio,cache=writeback,discard=unmap",
                 config->overlay_qcow2_path);
        push_arg(out_argv, &argc, max_argv, buf);
    }

    /* Optional sparse raw data disk (user-data.img -> /dev/vdb mounted at /data for CLIs & caches) */
    if (config->data_disk_path && config->data_disk_path[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-drive");
        snprintf(buf, sizeof(buf), "id=datadisk,file=%s,format=raw,if=virtio,cache=writeback,discard=unmap",
                 config->data_disk_path);
        push_arg(out_argv, &argc, max_argv, buf);
    }

    /* Zero-copy Virtio-9P host Documents/Workspaces mount */
    if (config->enable_virtio_9p && config->workspace_host_path && config->workspace_host_path[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-fsdev");
        snprintf(buf, sizeof(buf), "local,id=ws0,path=%s,security_model=mapped-xattr",
                 config->workspace_host_path);
        push_arg(out_argv, &argc, max_argv, buf);

        push_arg(out_argv, &argc, max_argv, "-device");
        push_arg(out_argv, &argc, max_argv, "virtio-9p-pci,fsdev=ws0,mount_tag=workspace");
    }

    /* Dual-channel Virtio-Serial bus:
     *   vport0p1 -> Channel 0 (raw PTY stream)
     *   vport0p2 -> Channel 1 (structured JSON-RPC / ACP control plane) */
    push_arg(out_argv, &argc, max_argv, "-device");
    push_arg(out_argv, &argc, max_argv, "virtio-serial-pci,id=vserial0");

    if (ch0_chardev_spec && ch0_chardev_spec[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-chardev");
        push_arg(out_argv, &argc, max_argv, ch0_chardev_spec);
        push_arg(out_argv, &argc, max_argv, "-device");
        push_arg(out_argv, &argc, max_argv, "virtserialport,bus=vserial0.0,nr=1,chardev=ch0,name=org.mobilecode.pty");
    }

    if (ch1_chardev_spec && ch1_chardev_spec[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-chardev");
        push_arg(out_argv, &argc, max_argv, ch1_chardev_spec);
        push_arg(out_argv, &argc, max_argv, "-device");
        push_arg(out_argv, &argc, max_argv, "virtserialport,bus=vserial0.0,nr=2,chardev=ch1,name=org.mobilecode.acp");
    }

    /* User-mode Slirp networking */
    push_arg(out_argv, &argc, max_argv, "-netdev");
    push_arg(out_argv, &argc, max_argv, "user,id=net0");
    push_arg(out_argv, &argc, max_argv, "-device");
    push_arg(out_argv, &argc, max_argv, "virtio-net-pci,netdev=net0,romfile=");

    /* Optional QMP Unix control socket for dynamic Slirp hostfwd_add / hostfwd_remove */
    if (config->qmp_socket_path && config->qmp_socket_path[0] != '\0') {
        push_arg(out_argv, &argc, max_argv, "-qmp");
        snprintf(buf, sizeof(buf), "unix:%s,server=on,wait=off", config->qmp_socket_path);
        push_arg(out_argv, &argc, max_argv, buf);
    }

    return argc;
}

void mc_qemu_free_argv(char **argv, size_t argc) {
    if (!argv) return;
    for (size_t i = 0; i < argc; ++i) {
        free(argv[i]);
    }
}

static int send_qmp_command(const char *qmp_path, const char *json_cmd);

static void *qemu_thread_entry(void *arg) {
    mc_qemu_instance_t *inst = (mc_qemu_instance_t *)arg;
    g_qemu.thread = pthread_self();
    g_qemu.running = inst;
    g_qemu.thread_valid = true;

    char ch0_spec[64];
    char ch1_spec[64];
    snprintf(ch0_spec, sizeof(ch0_spec), "socket,id=ch0,fd=%d", inst->ch0_fds[1]);
    snprintf(ch1_spec, sizeof(ch1_spec), "socket,id=ch1,fd=%d", inst->ch1_fds[1]);

    char *argv[72] = {0};
    size_t argc = mc_qemu_build_argv(&inst->config, ch0_spec, ch1_spec, argv, 71);
    for (size_t i = 0; i < argc; ++i) fprintf(stderr, "%s%s", i ? " " : "[mobilecode] qemu: ", argv[i]);
    fprintf(stderr, "\n");

    pthread_mutex_lock(&inst->mu);
    inst->state = MC_QEMU_STATE_RUNNING;
    pthread_mutex_unlock(&inst->mu);

    /* If QEMU calls exit(), qemu_exit_trap() ends this thread via pthread_exit (skipping below). */
    char *envp[] = { NULL };
    g_qemu.init((int)argc, argv, envp);
    int status = g_qemu.main_loop();
    g_qemu.cleanup(status);
    fprintf(stderr, "[mobilecode] qemu main loop exited with status %d\n", status);

    mc_qemu_free_argv(argv, argc);

    pthread_mutex_lock(&inst->mu);
    inst->state = MC_QEMU_STATE_STOPPED;
    pthread_mutex_unlock(&inst->mu);
    g_qemu.thread_valid = false;
    return NULL;
}

static void mark_instance_failed(mc_qemu_instance_t *inst) {
    if (!inst) return;
    pthread_mutex_lock(&inst->mu);
    inst->state = MC_QEMU_STATE_ERROR;
    pthread_mutex_unlock(&inst->mu);
}

static void close_fd_if_open(int *fd) {
    if (fd && *fd >= 0) {
        close(*fd);
        *fd = -1;
    }
}

int mc_qemu_start(mc_qemu_instance_t *inst, mc_qemu_channels_t *out_channels) {
    if (!inst || !out_channels) return -EINVAL;

    pthread_mutex_lock(&inst->mu);
    if (inst->state == MC_QEMU_STATE_RUNNING || inst->state == MC_QEMU_STATE_STARTING) {
        pthread_mutex_unlock(&inst->mu);
        return -EBUSY;
    }
    inst->state = MC_QEMU_STATE_STARTING;

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, inst->ch0_fds) != 0) {
        int err = -errno;
        inst->state = MC_QEMU_STATE_ERROR;
        pthread_mutex_unlock(&inst->mu);
        return err;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, inst->ch1_fds) != 0) {
        int err = -errno;
        close_fd_if_open(&inst->ch0_fds[0]);
        close_fd_if_open(&inst->ch0_fds[1]);
        inst->state = MC_QEMU_STATE_ERROR;
        pthread_mutex_unlock(&inst->mu);
        return err;
    }

    out_channels->ch0_host_fd = inst->ch0_fds[0];
    out_channels->ch1_host_fd = inst->ch1_fds[0];

    if (qemu_available()) {
    if (g_qemu.used) {
        set_error("QEMU already ran in this process; relaunch the app to boot again%s", "");
        close_fd_if_open(&inst->ch0_fds[0]);
        close_fd_if_open(&inst->ch0_fds[1]);
        close_fd_if_open(&inst->ch1_fds[0]);
        close_fd_if_open(&inst->ch1_fds[1]);
        inst->state = MC_QEMU_STATE_ERROR;
        pthread_mutex_unlock(&inst->mu);
        return -EALREADY;
    }
    g_qemu.used = true;
    install_stderr_tee(inst->log_dir_path);
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_attr_setstacksize(&attr, 8u * 1024u * 1024u);
    int prc = pthread_create(&inst->thread, &attr, qemu_thread_entry, inst);
    pthread_attr_destroy(&attr);
    if (prc != 0) {
        int err = -errno;
        close_fd_if_open(&inst->ch0_fds[0]);
        close_fd_if_open(&inst->ch0_fds[1]);
        close_fd_if_open(&inst->ch1_fds[0]);
        close_fd_if_open(&inst->ch1_fds[1]);
        inst->state = MC_QEMU_STATE_ERROR;
        pthread_mutex_unlock(&inst->mu);
        return err;
    }
    inst->thread_started = true;
    } else {
    /* Embedded loopback mode (macOS tests / simulator without libqemu.a):
     * Socketpairs remain open so tests or an in-process Go/Swift guest simulator can bind to
     * mc_qemu_get_test_guest_ch0_fd() and mc_qemu_get_test_guest_ch1_fd(). */
    inst->state = MC_QEMU_STATE_RUNNING;
    }

    pthread_mutex_unlock(&inst->mu);
    return 0;
}

int mc_qemu_stop(mc_qemu_instance_t *inst) {
    if (!inst) return -EINVAL;

    pthread_mutex_lock(&inst->mu);
    if (inst->state == MC_QEMU_STATE_STOPPED) {
        pthread_mutex_unlock(&inst->mu);
        return 0;
    }
    inst->state = MC_QEMU_STATE_STOPPING;
    bool join_needed = inst->thread_started;
    inst->thread_started = false;
    pthread_mutex_unlock(&inst->mu);

    if (join_needed) {
        /* qemu_system_shutdown_request is not exported by the framework: ask QEMU to quit over QMP. */
        /* qemu_system_shutdown_request is not exported by the framework: ask QEMU to quit over QMP,
         * then wait at most 5 s. A vCPU stuck on unprepared JIT pages may never get there; never block
         * the caller on it. */
        bool exited = false;
        if (send_qmp_command(inst->qmp_socket_path, "{\"execute\":\"quit\"}") == 0) {
            for (int i = 0; i < 100; ++i) {
                mc_qemu_state_t st = mc_qemu_get_state(inst);
                if (st == MC_QEMU_STATE_STOPPED || st == MC_QEMU_STATE_ERROR || !g_qemu.thread_valid) {
                    exited = true;
                    break;
                }
                usleep(50 * 1000);
            }
        }
        if (exited) {
            pthread_join(inst->thread, NULL);
        } else {
            pthread_detach(inst->thread);
            inst->leaked = true;
        }
    }

    pthread_mutex_lock(&inst->mu);
    close_fd_if_open(&inst->ch0_fds[0]);
    close_fd_if_open(&inst->ch0_fds[1]);
    close_fd_if_open(&inst->ch1_fds[0]);
    close_fd_if_open(&inst->ch1_fds[1]);
    inst->state = MC_QEMU_STATE_STOPPED;
    pthread_mutex_unlock(&inst->mu);
    return 0;
}

mc_qemu_state_t mc_qemu_get_state(const mc_qemu_instance_t *inst) {
    if (!inst) return MC_QEMU_STATE_STOPPED;
    return __atomic_load_n(&inst->state, __ATOMIC_ACQUIRE);
}

static int send_qmp_command(const char *qmp_path, const char *json_cmd) {
    if (!qmp_path || qmp_path[0] == '\0') {
        /* No QMP socket configured (e.g. test mode): treat as accepted no-op */
        return 0;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -errno;
    struct timeval tv = { .tv_sec = 3, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(qmp_path) >= sizeof(addr.sun_path)) {
        close(fd);
        return -ENAMETOOLONG;
    }
    strncpy(addr.sun_path, qmp_path, sizeof(addr.sun_path) - 1);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int err = -errno;
        close(fd);
        return err;
    }

    char buf[2048];
    /* Read QMP greeting */
    (void)read(fd, buf, sizeof(buf) - 1);

    const char *caps = "{\"execute\":\"qmp_capabilities\"}\n";
    if (write(fd, caps, strlen(caps)) < 0) {
        int err = -errno;
        close(fd);
        return err;
    }
    (void)read(fd, buf, sizeof(buf) - 1);

    size_t n = strlen(json_cmd);
    if (write(fd, json_cmd, n) < 0 || write(fd, "\n", 1) < 0) {
        int err = -errno;
        close(fd);
        return err;
    }
    ssize_t r = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (r <= 0) return -EIO;
    buf[r] = '\0';
    if (strstr(buf, "\"error\"") != NULL) {
        return -EIO;
    }
    return 0;
}

static int send_qmp_human_monitor_command(const char *qmp_path, const char *hmp_cmd) {
    char buf[1024];
    snprintf(buf, sizeof(buf),
             "{\"execute\":\"human-monitor-command\",\"arguments\":{\"command-line\":\"%s\"}}",
             hmp_cmd);
    return send_qmp_command(qmp_path, buf);
}

int mc_qemu_slirp_add_hostfwd(mc_qemu_instance_t *inst,
                              const char *bind_addr,
                              uint16_t host_port,
                              uint16_t guest_port) {
    if (!inst) return -EINVAL;
    const char *addr = (bind_addr && bind_addr[0]) ? bind_addr : "127.0.0.1";
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "hostfwd_add net0 tcp:%s:%u-:%u", addr, host_port, guest_port);
    return send_qmp_human_monitor_command(inst->qmp_socket_path, cmd);
}

int mc_qemu_slirp_remove_hostfwd(mc_qemu_instance_t *inst,
                                 const char *bind_addr,
                                 uint16_t host_port) {
    if (!inst) return -EINVAL;
    const char *addr = (bind_addr && bind_addr[0]) ? bind_addr : "127.0.0.1";
    char cmd[256];
    snprintf(cmd, sizeof(cmd), "hostfwd_remove net0 tcp:%s:%u", addr, host_port);
    return send_qmp_human_monitor_command(inst->qmp_socket_path, cmd);
}

int mc_qemu_block_resize(mc_qemu_instance_t *inst,
                         const char *device_id,
                         uint64_t new_size_bytes) {
    if (!inst || !device_id || !device_id[0] || new_size_bytes == 0) return -EINVAL;
    char cmd[512];
    snprintf(cmd, sizeof(cmd),
             "{\"execute\":\"block_resize\",\"arguments\":{\"device\":\"%s\",\"size\":%llu}}",
             device_id,
             (unsigned long long)new_size_bytes);
    return send_qmp_command(inst->qmp_socket_path, cmd);
}

bool mc_qemu_has_native_libqemu(void) {
    return qemu_available();
}

const char *mc_qemu_last_error(void) {
    return g_qemu.error;
}

int mc_qemu_get_test_guest_ch0_fd(const mc_qemu_instance_t *inst) {
    if (!inst) return -1;
    return inst->ch0_fds[1];
}

int mc_qemu_get_test_guest_ch1_fd(const mc_qemu_instance_t *inst) {
    if (!inst) return -1;
    return inst->ch1_fds[1];
}
