/*
 * Native Linux FUSE device shim for the leanin-fuse-device package.
 *
 * The shim is a thin syscall and helper-process layer: it creates no threads and never enters Lean
 * from another thread. It owns only the pieces LeanIn's IoSource and the pure Fuse library do not:
 *
 *   - read-only and writable mounts through fusermount3's socketpair / `_FUSE_COMMFD` /
 *     `SCM_RIGHTS` handshake;
 *   - the matching `fusermount3 --unmount --quiet --lazy --` helper, with a direct `umount2`
 *     fallback only when the helper is unavailable, and idempotent reporting when the path is not a
 *     mount point;
 *   - the stop descriptor (a nonblocking close-on-exec eventfd) and optional SIGINT/SIGTERM handlers
 *     that write to it from an async-signal-safe handler;
 *   - the raw fuse descriptor accessor helpers and a generic ioctl wrapper with typed errno;
 *   - header-derived kernel FUSE ABI facts.
 *
 * Every result that carries helper detail is allocated as a small `lf_shim_result` and freed by the
 * Lean wrapper after it has read the fields. No state is shared between calls except the process's
 * installed signal dispositions.
 */

#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/fuse.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <lean/lean.h>

extern char **environ;

enum {
    LF_KIND_OK = 0,
    LF_KIND_INVALID_ARGUMENT = 1,
    LF_KIND_SYSTEM = 2,
    LF_KIND_HELPER_UNAVAILABLE = 3,
    LF_KIND_HELPER_FAILED = 4,
    LF_KIND_PROTOCOL = 5,
};

typedef struct lf_shim_result {
    int32_t kind;
    int32_t fd;
    int32_t fd2;
    int32_t err_no;
    int32_t helper_exit;
    int32_t helper_signal;
    char message[256];
} lf_shim_result;

static lf_shim_result *result_new(void) {
    lf_shim_result *r = (lf_shim_result *)calloc(1, sizeof(lf_shim_result));
    if (r == NULL)
        return NULL;
    r->kind = LF_KIND_OK;
    r->fd = -1;
    r->fd2 = -1;
    r->err_no = 0;
    r->helper_exit = -1;
    r->helper_signal = 0;
    return r;
}

static lf_shim_result *result_of(uint64_t ptr) {
    return (lf_shim_result *)(uintptr_t)ptr;
}

static void set_message(lf_shim_result *r, const char *message) {
    snprintf(r->message, sizeof(r->message), "%s", message == NULL ? "" : message);
}

static void errno_text(char *buf, size_t cap, const char *what, int err) {
    char eb[128];
    const char *text = strerror_r(err, eb, sizeof(eb));
    snprintf(buf, cap, "%s: %s (errno %d)", what, text, err);
}

static void set_system(lf_shim_result *r, int err, const char *what) {
    r->kind = LF_KIND_SYSTEM;
    r->err_no = err;
    errno_text(r->message, sizeof(r->message), what, err);
}

static void set_helper_unavailable(lf_shim_result *r, int err, const char *what) {
    r->kind = LF_KIND_HELPER_UNAVAILABLE;
    r->err_no = err;
    errno_text(r->message, sizeof(r->message), what, err);
}

static void set_protocol(lf_shim_result *r, const char *message) {
    r->kind = LF_KIND_PROTOCOL;
    set_message(r, message);
}

static void set_invalid(lf_shim_result *r, const char *message) {
    r->kind = LF_KIND_INVALID_ARGUMENT;
    set_message(r, message);
}

/* Reject empty strings and embedded NUL bytes before using a Lean string as a C string. */
static int checked_string(lean_object *obj, const char **out, const char *name, lf_shim_result *r) {
    size_t size = lean_string_size(obj);
    const char *cstr = lean_string_cstr(obj);
    if (size <= 1 || cstr[0] == '\0') {
        char msg[128];
        snprintf(msg, sizeof(msg), "%s must not be empty", name);
        set_invalid(r, msg);
        return 0;
    }
    if (memchr(cstr, '\0', size - 1) != NULL) {
        char msg[128];
        snprintf(msg, sizeof(msg), "%s must not contain an embedded NUL", name);
        set_invalid(r, msg);
        return 0;
    }
    *out = cstr;
    return 1;
}

static void trim_right(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t'))
        s[--n] = '\0';
}

/* Copy at most cap-1 bytes from fd, draining the descriptor even after the buffer is full so the
 * child never blocks on its output pipe. */
static void read_all_text(int fd, char *out, size_t cap, size_t *out_len) {
    char buf[256];
    size_t len = 0;
    if (cap > 0)
        out[0] = '\0';
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (n == 0)
            break;
        for (ssize_t i = 0; i < n; i++) {
            if (len + 1 < cap)
                out[len++] = buf[i];
        }
    }
    if (cap > 0)
        out[len < cap ? len : cap - 1] = '\0';
    if (out_len != NULL)
        *out_len = len;
}

typedef struct helper_status {
    int exit_code;
    int term_signal;
} helper_status;

static void status_from_wait(int status, helper_status *st) {
    st->exit_code = -1;
    st->term_signal = 0;
    if (WIFEXITED(status))
        st->exit_code = WEXITSTATUS(status);
    else if (WIFSIGNALED(status))
        st->term_signal = WTERMSIG(status);
}

static int wait_child(pid_t pid, helper_status *st) {
    int status = 0;
    for (;;) {
        pid_t got = waitpid(pid, &status, 0);
        if (got == pid) {
            status_from_wait(status, st);
            return 0;
        }
        if (got < 0) {
            if (errno == EINTR)
                continue;
            return errno;
        }
    }
}

/* Spawn a helper through the caller's PATH, capturing stdout and stderr into one bounded buffer.
 * Returns 0 when the child was started and reaped (its exit status is in *st), or -1 with the
 * spawn errno in *spawn_errno when posix_spawnp itself refused. */
static int spawn_capture(char *const argv[], char *const envp[], char *out, size_t cap,
                         helper_status *st, int *spawn_errno) {
    int p[2];
    if (pipe2(p, O_CLOEXEC) != 0) {
        *spawn_errno = errno;
        return -1;
    }
    posix_spawn_file_actions_t fa;
    if (posix_spawn_file_actions_init(&fa) != 0) {
        *spawn_errno = ENOMEM;
        close(p[0]);
        close(p[1]);
        return -1;
    }
    posix_spawn_file_actions_adddup2(&fa, p[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, p[1], STDERR_FILENO);
    if (p[0] != STDOUT_FILENO && p[0] != STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fa, p[0]);
    if (p[1] != STDOUT_FILENO && p[1] != STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fa, p[1]);

    pid_t pid = -1;
    int rc = posix_spawnp(&pid, argv[0], &fa, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    close(p[1]);
    if (rc != 0) {
        close(p[0]);
        *spawn_errno = rc;
        return -1;
    }
    read_all_text(p[0], out, cap, NULL);
    close(p[0]);
    trim_right(out);
    int werr = wait_child(pid, st);
    if (werr != 0) {
        *spawn_errno = werr;
        return -1;
    }
    return 0;
}

/* Build a copy of the process environment with `_FUSE_COMMFD=<fd>`, replacing any existing entry. */
static char **build_commfd_env(int fd) {
    char entry[64];
    snprintf(entry, sizeof(entry), "_FUSE_COMMFD=%d", fd);
    size_t count = 0;
    while (environ != NULL && environ[count] != NULL)
        count++;
    char **envp = (char **)calloc(count + 2, sizeof(char *));
    char *entry_copy = strdup(entry);
    if (envp == NULL || entry_copy == NULL) {
        free(envp);
        free(entry_copy);
        return NULL;
    }
    const char *key = "_FUSE_COMMFD=";
    size_t keylen = strlen(key);
    size_t j = 0;
    for (size_t i = 0; i < count; i++) {
        if (strncmp(environ[i], key, keylen) == 0)
            continue;
        envp[j++] = environ[i];
    }
    envp[j++] = entry_copy;
    envp[j] = NULL;
    return envp;
}

static void free_envp(char **envp) {
    if (envp == NULL)
        return;
    for (size_t i = 0; envp[i] != NULL; i++) {
        if (strncmp(envp[i], "_FUSE_COMMFD=", 13) == 0)
            free(envp[i]);
    }
    free(envp);
}

/* Receive the exactly-one-byte plus SCM_RIGHTS descriptor message fusermount3 sends.
 * Returns 1 on a descriptor, 0 when the peer closed without sending, -1 on a system error
 * (*out_errno set), or -2 on a malformed message (message buffer set). */
static int recv_scm_rights(int sock, int *out_fd, int *out_errno, char *message, size_t cap) {
    char byte = 0;
    struct iovec iov;
    iov.iov_base = &byte;
    iov.iov_len = 1;
    char control[CMSG_SPACE(sizeof(int))];
    memset(control, 0, sizeof(control));
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control;
    msg.msg_controllen = sizeof(control);

    ssize_t n;
    do {
        n = recvmsg(sock, &msg, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        *out_errno = errno;
        return -1;
    }
    if (n == 0)
        return 0;
    if (msg.msg_flags & MSG_CTRUNC) {
        snprintf(message, cap, "fusermount3 control message was truncated");
        return -2;
    }
    int received = -1;
    for (struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg); cmsg != NULL;
         cmsg = CMSG_NXTHDR(&msg, cmsg)) {
        if (cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS)
            continue;
        if (cmsg->cmsg_len < CMSG_LEN(sizeof(int)))
            continue;
        size_t payload = (size_t)cmsg->cmsg_len - CMSG_LEN(0);
        size_t count = payload / sizeof(int);
        int *fds = (int *)CMSG_DATA(cmsg);
        for (size_t i = 0; i < count; i++) {
            if (received < 0)
                received = fds[i];
            else
                close(fds[i]);
        }
    }
    if (received < 0) {
        snprintf(message, cap, "fusermount3 sent no SCM_RIGHTS descriptor");
        return -2;
    }
    if (n != 1 || byte != 0) {
        close(received);
        snprintf(message, cap, "fusermount3 sent a malformed descriptor handshake");
        return -2;
    }
    *out_fd = received;
    return 1;
}

/* Mount a directory through fusermount3's SCM_RIGHTS handshake using `mode_option` ("ro" or "rw")
 * as the access option. The returned result owns the received fuse descriptor on success. */
static uint64_t mount_impl(lean_object *mountpoint_obj, lean_object *fsname_obj,
                           const char *mode_option) {
    lf_shim_result *res = result_new();
    if (res == NULL)
        return 0;

    const char *mountpoint = NULL;
    const char *fsname = NULL;
    if (!checked_string(mountpoint_obj, &mountpoint, "mountpoint", res))
        return (uint64_t)(uintptr_t)res;
    if (!checked_string(fsname_obj, &fsname, "fsname", res))
        return (uint64_t)(uintptr_t)res;
    if (strpbrk(fsname, ",\n") != NULL) {
        set_invalid(res, "fsname must not contain ',' or a newline");
        return (uint64_t)(uintptr_t)res;
    }
    if (strpbrk(mountpoint, "\n") != NULL) {
        set_invalid(res, "mountpoint must not contain a newline");
        return (uint64_t)(uintptr_t)res;
    }

    size_t prefixlen = strlen(mode_option) + strlen(",nosuid,nodev,fsname=");
    size_t optlen = prefixlen + strlen(fsname) + 1;
    char *opts = (char *)malloc(optlen);
    if (opts == NULL) {
        set_system(res, ENOMEM, "allocating mount options");
        return (uint64_t)(uintptr_t)res;
    }
    snprintf(opts, optlen, "%s,nosuid,nodev,fsname=%s", mode_option, fsname);

    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        set_system(res, errno, "creating fusermount3 communication socketpair");
        free(opts);
        return (uint64_t)(uintptr_t)res;
    }

    int outpipe[2];
    if (pipe2(outpipe, O_CLOEXEC) != 0) {
        set_system(res, errno, "creating fusermount3 output pipe");
        close(sv[0]);
        close(sv[1]);
        free(opts);
        return (uint64_t)(uintptr_t)res;
    }

    char **envp = build_commfd_env(sv[0]);
    if (envp == NULL) {
        set_system(res, ENOMEM, "building fusermount3 environment");
        close(outpipe[0]);
        close(outpipe[1]);
        close(sv[0]);
        close(sv[1]);
        free(opts);
        return (uint64_t)(uintptr_t)res;
    }

    posix_spawn_file_actions_t fa;
    if (posix_spawn_file_actions_init(&fa) != 0) {
        set_system(res, ENOMEM, "initialising fusermount3 file actions");
        free_envp(envp);
        close(outpipe[0]);
        close(outpipe[1]);
        close(sv[0]);
        close(sv[1]);
        free(opts);
        return (uint64_t)(uintptr_t)res;
    }
    posix_spawn_file_actions_adddup2(&fa, outpipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&fa, outpipe[1], STDERR_FILENO);
    if (outpipe[0] != STDOUT_FILENO && outpipe[0] != STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fa, outpipe[0]);
    if (outpipe[1] != STDOUT_FILENO && outpipe[1] != STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fa, outpipe[1]);
    posix_spawn_file_actions_addclose(&fa, sv[1]);

    char *argv[] = {"fusermount3", "-o", opts, "--", (char *)mountpoint, NULL};
    pid_t pid = -1;
    int spawn_err = posix_spawnp(&pid, argv[0], &fa, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    free_envp(envp);
    close(outpipe[1]);
    close(sv[0]);

    if (spawn_err != 0) {
        close(outpipe[0]);
        close(sv[1]);
        free(opts);
        set_helper_unavailable(res, spawn_err, "spawning fusermount3");
        return (uint64_t)(uintptr_t)res;
    }

    int fuse_fd = -1;
    int recv_errno = 0;
    char recv_message[160] = {0};
    int recv_status = recv_scm_rights(sv[1], &fuse_fd, &recv_errno, recv_message,
                                      sizeof(recv_message));
    close(sv[1]);

    char output[256] = {0};
    read_all_text(outpipe[0], output, sizeof(output), NULL);
    close(outpipe[0]);
    trim_right(output);

    helper_status st;
    int wait_err = wait_child(pid, &st);
    free(opts);

    res->helper_exit = st.exit_code;
    res->helper_signal = st.term_signal;
    if (wait_err != 0) {
        if (fuse_fd >= 0)
            close(fuse_fd);
        set_system(res, wait_err, "waiting for fusermount3");
        return (uint64_t)(uintptr_t)res;
    }

    if (recv_status == 1) {
        if (st.exit_code != 0 || st.term_signal != 0) {
            close(fuse_fd);
            res->kind = LF_KIND_HELPER_FAILED;
            if (output[0] != '\0')
                set_message(res, output);
            else
                set_message(res, "fusermount3 failed after sending a fuse descriptor");
            return (uint64_t)(uintptr_t)res;
        }
        int flags = fcntl(fuse_fd, F_GETFD);
        if (flags < 0 || fcntl(fuse_fd, F_SETFD, flags | FD_CLOEXEC) < 0) {
            int err = errno;
            close(fuse_fd);
            set_system(res, err, "marking fuse descriptor close-on-exec");
            return (uint64_t)(uintptr_t)res;
        }
        res->kind = LF_KIND_OK;
        res->fd = fuse_fd;
        return (uint64_t)(uintptr_t)res;
    }

    if (st.exit_code == 0 && st.term_signal == 0) {
        if (recv_status < 0 && recv_errno != 0)
            set_system(res, recv_errno, "receiving fuse descriptor from fusermount3");
        else if (recv_status == -2)
            set_protocol(res, recv_message);
        else
            set_protocol(res, "fusermount3 exited without sending a fuse descriptor");
        return (uint64_t)(uintptr_t)res;
    }

    res->kind = LF_KIND_HELPER_FAILED;
    if (output[0] != '\0')
        set_message(res, output);
    else if (recv_status == -2)
        set_message(res, recv_message);
    else if (st.term_signal != 0)
        set_message(res, "fusermount3 was terminated by a signal");
    else
        set_message(res, "fusermount3 failed without diagnostic output");
    return (uint64_t)(uintptr_t)res;
}

/* Mount a directory read-only through fusermount3's SCM_RIGHTS handshake. The returned result owns
 * the received fuse descriptor on success. */
LEAN_EXPORT uint64_t lf_shim_mount(lean_object *mountpoint_obj, lean_object *fsname_obj) {
    return mount_impl(mountpoint_obj, fsname_obj, "ro");
}

/* Mount a directory read-write through fusermount3's SCM_RIGHTS handshake. The returned result
 * owns the received fuse descriptor on success. */
LEAN_EXPORT uint64_t lf_shim_mount_writable(lean_object *mountpoint_obj, lean_object *fsname_obj) {
    return mount_impl(mountpoint_obj, fsname_obj, "rw");
}

/* Decode a mountinfo field's octal escapes and compare it with the mountpoint path. */
static int mountinfo_field_equals(const char *encoded, const char *path) {
    size_t i = 0;
    size_t j = 0;
    while (encoded[i] != '\0') {
        unsigned char c;
        if (encoded[i] == '\\' && encoded[i + 1] >= '0' && encoded[i + 1] <= '7' &&
            encoded[i + 2] >= '0' && encoded[i + 2] <= '7' && encoded[i + 3] >= '0' &&
            encoded[i + 3] <= '7') {
            c = (unsigned char)((encoded[i + 1] - '0') * 64 + (encoded[i + 2] - '0') * 8 +
                                (encoded[i + 3] - '0'));
            i += 4;
        } else {
            c = (unsigned char)encoded[i];
            i++;
        }
        if (path[j] == '\0' || (unsigned char)path[j] != c)
            return 0;
        j++;
    }
    return path[j] == '\0';
}

/* 1 when mountpoint appears in /proc/self/mountinfo, 0 when it does not, -1 with errno set when
 * mountinfo itself cannot be read. */
static int path_is_mounted(const char *mountpoint, int *out_errno) {
    FILE *file = fopen("/proc/self/mountinfo", "re");
    if (file == NULL) {
        *out_errno = errno;
        return -1;
    }
    /* The kernel records the resolved path, so match the resolved path when it exists. */
    char resolved[PATH_MAX];
    const char *target = realpath(mountpoint, resolved) != NULL ? resolved : mountpoint;
    char *line = NULL;
    size_t cap = 0;
    int found = 0;
    while (getline(&line, &cap, file) >= 0) {
        char *p = line;
        for (int field = 0; field < 4 && p != NULL; field++) {
            p = strchr(p, ' ');
            if (p != NULL)
                p++;
        }
        if (p == NULL)
            continue;
        char *end = strchr(p, ' ');
        if (end != NULL)
            *end = '\0';
        if (mountinfo_field_equals(p, target)) {
            found = 1;
            break;
        }
    }
    free(line);
    fclose(file);
    return found;
}

/* Close the fuse descriptor if still provided, then lazy-unmount through fusermount3. A path that is
 * not in the mount table succeeds idempotently. When fusermount3 itself is unavailable, fall back
 * to a direct `umount2(..., MNT_DETACH)`. */
LEAN_EXPORT uint64_t lf_shim_unmount(int32_t fuse_fd, lean_object *mountpoint_obj) {
    lf_shim_result *res = result_new();
    if (res == NULL)
        return 0;

    const char *mountpoint = NULL;
    if (!checked_string(mountpoint_obj, &mountpoint, "mountpoint", res))
        return (uint64_t)(uintptr_t)res;
    if (strpbrk(mountpoint, "\n") != NULL) {
        set_invalid(res, "mountpoint must not contain a newline");
        return (uint64_t)(uintptr_t)res;
    }

    if (fuse_fd >= 0) {
        if (close(fuse_fd) != 0) {
            int err = errno;
            if (err != EBADF && err != EINTR) {
                set_system(res, err, "closing fuse descriptor before unmount");
                return (uint64_t)(uintptr_t)res;
            }
        }
    }

    int mount_errno = 0;
    int mounted = path_is_mounted(mountpoint, &mount_errno);
    if (mounted == 0) {
        res->kind = LF_KIND_OK;
        set_message(res, "mountpoint is not mounted");
        return (uint64_t)(uintptr_t)res;
    }

    char output[256] = {0};
    helper_status st;
    int spawn_errno = 0;
    char *argv[] = {"fusermount3", "--unmount", "--quiet", "--lazy", "--", (char *)mountpoint, NULL};
    if (spawn_capture(argv, environ, output, sizeof(output), &st, &spawn_errno) != 0) {
        if (spawn_errno == ENOENT) {
            if (umount2(mountpoint, MNT_DETACH) == 0) {
                res->kind = LF_KIND_OK;
                set_message(res, "unmounted directly after fusermount3 was unavailable");
                return (uint64_t)(uintptr_t)res;
            }
            set_system(res, errno, "umount2 fallback after fusermount3 was unavailable");
            return (uint64_t)(uintptr_t)res;
        }
        set_helper_unavailable(res, spawn_errno, "spawning fusermount3 unmount helper");
        return (uint64_t)(uintptr_t)res;
    }

    res->helper_exit = st.exit_code;
    res->helper_signal = st.term_signal;
    if (st.exit_code == 0 && st.term_signal == 0) {
        res->kind = LF_KIND_OK;
        return (uint64_t)(uintptr_t)res;
    }
    res->kind = LF_KIND_HELPER_FAILED;
    if (output[0] != '\0')
        set_message(res, output);
    else if (st.term_signal != 0)
        set_message(res, "fusermount3 unmount helper was terminated by a signal");
    else
        set_message(res, "fusermount3 unmount helper failed");
    return (uint64_t)(uintptr_t)res;
}

/* Retrieve the fusermount3 version string from `fusermount3 --version`. */
LEAN_EXPORT lean_object *lf_shim_mount_tool_version(void) {
    char output[256] = {0};
    helper_status st;
    int spawn_errno = 0;
    char *argv[] = {"fusermount3", "--version", NULL};
    if (spawn_capture(argv, environ, output, sizeof(output), &st, &spawn_errno) != 0) {
        char msg[256];
        if (spawn_errno == ENOENT)
            snprintf(msg, sizeof(msg), "fusermount3 was not found on PATH");
        else
            errno_text(msg, sizeof(msg), "spawning fusermount3 --version", spawn_errno);
        return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
    }
    if (st.exit_code != 0 || st.term_signal != 0) {
        char msg[256];
        if (st.term_signal != 0)
            snprintf(msg, sizeof(msg), "fusermount3 --version was terminated by signal %d",
                     st.term_signal);
        else
            snprintf(msg, sizeof(msg), "fusermount3 --version exited with status %d: %s",
                     st.exit_code, output);
        return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
    }
    const char *marker = strstr(output, "version:");
    const char *start = marker != NULL ? marker + strlen("version:") : output;
    while (*start == ' ' || *start == '\t')
        start++;
    char version[128];
    size_t n = 0;
    while (*start != '\0' && *start != '\n' && *start != '\r' && n + 1 < sizeof(version))
        version[n++] = *start++;
    while (n > 0 && (version[n - 1] == ' ' || version[n - 1] == '\t'))
        n--;
    version[n] = '\0';
    if (n == 0) {
        char msg[256];
        snprintf(msg, sizeof(msg), "could not parse a version from fusermount3 --version output: %s",
                 output);
        return lean_io_result_mk_error(lean_mk_io_user_error(lean_mk_string(msg)));
    }
    return lean_io_result_mk_ok(lean_mk_string(version));
}

/* Stop descriptor: a nonblocking, close-on-exec eventfd. */
LEAN_EXPORT int32_t lf_shim_stop_create(void) {
    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    if (fd < 0)
        return -errno;
    return fd;
}

LEAN_EXPORT int32_t lf_shim_stop_signal(int32_t fd) {
    if (fd < 0)
        return -EINVAL;
    uint64_t one = 1;
    for (;;) {
        ssize_t n = write((int)fd, &one, sizeof(one));
        if (n == (ssize_t)sizeof(one))
            return 0;
        if (n < 0) {
            int err = errno;
            if (err == EINTR)
                continue;
            /* A saturated eventfd counter already means "signaled"; stop is a level, not a count. */
            if (err == EAGAIN)
                return 0;
            return -err;
        }
        return -EIO;
    }
}

/* Nonblocking read of the stop eventfd's counter: returns the counter (>0 when signaled), or a
 * negated errno such as -EAGAIN when no signal is pending. */
LEAN_EXPORT int64_t lf_shim_stop_read(int32_t fd) {
    if (fd < 0)
        return -EINVAL;
    uint64_t value = 0;
    for (;;) {
        ssize_t n = read((int)fd, &value, sizeof(value));
        if (n == (ssize_t)sizeof(value)) {
            if (value > (uint64_t)INT64_MAX)
                return -EOVERFLOW;
            return (int64_t)value;
        }
        if (n < 0) {
            int err = errno;
            if (err == EINTR)
                continue;
            return -(int64_t)err;
        }
        return -EIO;
    }
}

static volatile sig_atomic_t g_stop_signal_fd = -1;
static struct sigaction g_old_int;
static struct sigaction g_old_term;
static int g_signals_installed = 0;

/* Async-signal-safe: only a nonblocking write(2) to the stop eventfd. */
static void stop_signal_handler(int signum) {
    (void)signum;
    int fd = (int)g_stop_signal_fd;
    if (fd >= 0) {
        uint64_t one = 1;
        ssize_t n = write(fd, &one, sizeof(one));
        (void)n;
    }
}

LEAN_EXPORT int32_t lf_shim_stop_install_signals(int32_t fd) {
    if (fd < 0)
        return -EINVAL;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = stop_signal_handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    if (!g_signals_installed) {
        if (sigaction(SIGINT, &sa, &g_old_int) != 0)
            return -errno;
        if (sigaction(SIGTERM, &sa, &g_old_term) != 0) {
            int err = errno;
            sigaction(SIGINT, &g_old_int, NULL);
            return -err;
        }
        g_signals_installed = 1;
    }
    g_stop_signal_fd = fd;
    return 0;
}

LEAN_EXPORT int32_t lf_shim_stop_uninstall_signals(void) {
    int result = 0;
    if (g_signals_installed) {
        g_stop_signal_fd = -1;
        if (sigaction(SIGINT, &g_old_int, NULL) != 0)
            result = -errno;
        if (sigaction(SIGTERM, &g_old_term, NULL) != 0 && result == 0)
            result = -errno;
        g_signals_installed = 0;
    } else {
        g_stop_signal_fd = -1;
    }
    return result;
}

LEAN_EXPORT int32_t lf_shim_fd_close(int32_t fd) {
    if (fd < 0)
        return -EINVAL;
    /* Never leave a signal handler pointing at a descriptor number that may be reused. */
    if ((int)g_stop_signal_fd == fd)
        g_stop_signal_fd = -1;
    if (close((int)fd) != 0) {
        int err = errno;
        if (err == EINTR)
            return 0;
        return -err;
    }
    return 0;
}

/* Duplicate a descriptor with FD_CLOEXEC. Returns the new descriptor (>= 0) or -errno. The
 * duplicate shares the open file description, so a FUSE device source can give reads/readiness
 * and writes separate IoSource registrations while naming the same device. */
LEAN_EXPORT int32_t lf_shim_dup_cloexec(int32_t fd) {
    if (fd < 0)
        return -EBADF;
    int newfd;
    do {
        newfd = fcntl((int)fd, F_DUPFD_CLOEXEC, 0);
    } while (newfd < 0 && errno == EINTR);
    if (newfd < 0)
        return -errno;
    return newfd;
}

LEAN_EXPORT int32_t lf_shim_fd_is_cloexec(int32_t fd) {
    if (fd < 0)
        return -EINVAL;
    int flags = fcntl((int)fd, F_GETFD);
    if (flags < 0)
        return -errno;
    return (flags & FD_CLOEXEC) != 0 ? 1 : 0;
}

LEAN_EXPORT int32_t lf_shim_fd_is_nonblocking(int32_t fd) {
    if (fd < 0)
        return -EINVAL;
    int flags = fcntl((int)fd, F_GETFL);
    if (flags < 0)
        return -errno;
    return (flags & O_NONBLOCK) != 0 ? 1 : 0;
}

/* Generic ioctl: a nonnegative return is ioctl's result; a negative return is -errno. */
/* Create a pipe pair (both ends nonblocking and close-on-exec) with no threads. */
LEAN_EXPORT uint64_t lf_shim_pipe_pair(void) {
    lf_shim_result *res = result_new();
    if (res == NULL)
        return 0;
    int fds[2];
    if (pipe2(fds, O_NONBLOCK | O_CLOEXEC) != 0) {
        set_system(res, errno, "creating pipe pair");
        return (uint64_t)(uintptr_t)res;
    }
    res->fd = fds[0];
    res->fd2 = fds[1];
    return (uint64_t)(uintptr_t)res;
}

/* Create a connected AF_UNIX stream socketpair (both ends nonblocking and close-on-exec). */
LEAN_EXPORT uint64_t lf_shim_socket_pair(void) {
    lf_shim_result *res = result_new();
    if (res == NULL)
        return 0;
    int fds[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0, fds) != 0) {
        set_system(res, errno, "creating socketpair");
        return (uint64_t)(uintptr_t)res;
    }
    res->fd = fds[0];
    res->fd2 = fds[1];
    return (uint64_t)(uintptr_t)res;
}

LEAN_EXPORT int64_t lf_shim_ioctl(int32_t fd, uint64_t request, uint64_t arg) {
    if (fd < 0)
        return -EBADF;
    int rc;
    do {
        rc = ioctl((int)fd, (unsigned long)request, (void *)(uintptr_t)arg);
    } while (rc < 0 && errno == EINTR);
    if (rc < 0) {
        int err = errno;
        return -(int64_t)(err != 0 ? err : EIO);
    }
    return (int64_t)rc;
}

/* Result accessors and release. */
LEAN_EXPORT int32_t lf_shim_result_kind(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return r == NULL ? LF_KIND_PROTOCOL : r->kind;
}

LEAN_EXPORT int32_t lf_shim_result_fd(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return r == NULL ? -1 : r->fd;
}

LEAN_EXPORT int32_t lf_shim_result_fd2(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return r == NULL ? -1 : r->fd2;
}

LEAN_EXPORT int32_t lf_shim_result_errno(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return r == NULL ? 0 : r->err_no;
}

LEAN_EXPORT int32_t lf_shim_result_helper_exit(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return r == NULL ? -1 : r->helper_exit;
}

LEAN_EXPORT int32_t lf_shim_result_helper_signal(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return r == NULL ? 0 : r->helper_signal;
}

LEAN_EXPORT lean_object *lf_shim_result_message(uint64_t ptr) {
    lf_shim_result *r = result_of(ptr);
    return lean_mk_string(r == NULL ? "" : r->message);
}

LEAN_EXPORT lean_object *lf_shim_result_free(uint64_t ptr) {
    free(result_of(ptr));
    return lean_box(0);
}

/* Header-derived kernel FUSE ABI facts, compiled from the active <linux/fuse.h>. */
LEAN_EXPORT uint32_t lf_shim_abi_kernel_version(void) {
    return (uint32_t)FUSE_KERNEL_VERSION;
}

LEAN_EXPORT uint32_t lf_shim_abi_kernel_minor_version(void) {
    return (uint32_t)FUSE_KERNEL_MINOR_VERSION;
}

LEAN_EXPORT uint32_t lf_shim_abi_min_read_buffer(void) {
    return (uint32_t)FUSE_MIN_READ_BUFFER;
}

LEAN_EXPORT uint32_t lf_shim_abi_fuse_dev_ioc_magic(void) {
    return (uint32_t)FUSE_DEV_IOC_MAGIC;
}

LEAN_EXPORT uint64_t lf_shim_abi_ioc_clone(void) {
    return (uint64_t)FUSE_DEV_IOC_CLONE;
}

LEAN_EXPORT uint64_t lf_shim_abi_ioc_backing_open(void) {
    return (uint64_t)FUSE_DEV_IOC_BACKING_OPEN;
}

LEAN_EXPORT uint64_t lf_shim_abi_ioc_backing_close(void) {
    return (uint64_t)FUSE_DEV_IOC_BACKING_CLOSE;
}

LEAN_EXPORT uint64_t lf_shim_abi_ioc_sync_init(void) {
    return (uint64_t)FUSE_DEV_IOC_SYNC_INIT;
}

LEAN_EXPORT uint64_t lf_shim_abi_fuse_backing_map_size(void) {
    return (uint64_t)sizeof(struct fuse_backing_map);
}

LEAN_EXPORT uint64_t lf_shim_abi_fuse_in_header_size(void) {
    return (uint64_t)sizeof(struct fuse_in_header);
}

LEAN_EXPORT uint64_t lf_shim_abi_fuse_out_header_size(void) {
    return (uint64_t)sizeof(struct fuse_out_header);
}

LEAN_EXPORT uint64_t lf_shim_abi_fuse_init_in_size(void) {
    return (uint64_t)sizeof(struct fuse_init_in);
}

LEAN_EXPORT uint64_t lf_shim_abi_fuse_init_out_size(void) {
    return (uint64_t)sizeof(struct fuse_init_out);
}

LEAN_EXPORT uint32_t lf_shim_abi_fuse_init_ext(void) {
    return (uint32_t)FUSE_INIT_EXT;
}

LEAN_EXPORT uint32_t lf_shim_abi_fopen_passthrough(void) {
    return (uint32_t)FOPEN_PASSTHROUGH;
}

LEAN_EXPORT uint32_t lf_shim_abi_fopen_direct_io(void) {
    return (uint32_t)FOPEN_DIRECT_IO;
}

/* FUSE_PASSTHROUGH is a 64-bit bit in the kernel init flags; bits 32..63 are carried in the
 * 32-bit flags2 word, so shift down by 32 to expose the header-derived flags2 bit. */
LEAN_EXPORT uint32_t lf_shim_abi_fuse_passthrough_flags2(void) {
    return (uint32_t)(FUSE_PASSTHROUGH >> 32);
}

LEAN_EXPORT uint32_t lf_shim_abi_fuse_writeback_cache(void) {
    return (uint32_t)FUSE_WRITEBACK_CACHE;
}

/* Allocate and initialise a `struct fuse_backing_map` argument for FUSE_DEV_IOC_BACKING_OPEN.
 * Returns NULL on allocation failure; the caller frees it with lf_shim_backing_map_free. */
LEAN_EXPORT uint64_t lf_shim_backing_map_new(int32_t fd, uint32_t flags, uint64_t padding) {
    struct fuse_backing_map *map = (struct fuse_backing_map *)calloc(1, sizeof(*map));
    if (map == NULL)
        return 0;
    map->fd = fd;
    map->flags = flags;
    map->padding = padding;
    return (uint64_t)(uintptr_t)map;
}

LEAN_EXPORT int32_t lf_shim_backing_map_fd(uint64_t ptr) {
    const struct fuse_backing_map *map = (const struct fuse_backing_map *)(uintptr_t)ptr;
    return map == NULL ? -1 : map->fd;
}

LEAN_EXPORT uint32_t lf_shim_backing_map_flags(uint64_t ptr) {
    const struct fuse_backing_map *map = (const struct fuse_backing_map *)(uintptr_t)ptr;
    return map == NULL ? 0 : map->flags;
}

LEAN_EXPORT uint64_t lf_shim_backing_map_padding(uint64_t ptr) {
    const struct fuse_backing_map *map = (const struct fuse_backing_map *)(uintptr_t)ptr;
    return map == NULL ? 0 : map->padding;
}

LEAN_EXPORT lean_object *lf_shim_backing_map_free(uint64_t ptr) {
    free((void *)(uintptr_t)ptr);
    return lean_box(0);
}

/* Allocate a `uint32_t` argument buffer for FUSE_DEV_IOC_BACKING_CLOSE. Returns NULL on
 * allocation failure; the caller frees it with lf_shim_u32_free. */
LEAN_EXPORT uint64_t lf_shim_u32_new(uint32_t value) {
    uint32_t *p = (uint32_t *)calloc(1, sizeof(uint32_t));
    if (p == NULL)
        return 0;
    *p = value;
    return (uint64_t)(uintptr_t)p;
}

LEAN_EXPORT uint32_t lf_shim_u32_get(uint64_t ptr) {
    const uint32_t *p = (const uint32_t *)(uintptr_t)ptr;
    return p == NULL ? 0 : *p;
}

LEAN_EXPORT lean_object *lf_shim_u32_free(uint64_t ptr) {
    free((void *)(uintptr_t)ptr);
    return lean_box(0);
}

/* Open a path with `flags` plus FD_CLOEXEC and return the raw descriptor, or -errno on failure. */
static int32_t open_impl(lean_object *path_obj, int flags) {
    size_t size = lean_string_size(path_obj);
    const char *path = lean_string_cstr(path_obj);
    if (size <= 1 || path[0] == '\0')
        return -EINVAL;
    if (memchr(path, '\0', size - 1) != NULL)
        return -EINVAL;
    int fd;
    do {
        fd = open(path, flags | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0)
        return -errno;
    return (int32_t)fd;
}

/* Open a path read-only with FD_CLOEXEC and return the raw descriptor, or -errno on failure. */
LEAN_EXPORT int32_t lf_shim_open_read_only(lean_object *path_obj) {
    return open_impl(path_obj, O_RDONLY);
}

/* Open a path read-write with FD_CLOEXEC and return the raw descriptor, or -errno on failure. */
LEAN_EXPORT int32_t lf_shim_open_writable(lean_object *path_obj) {
    return open_impl(path_obj, O_RDWR);
}
