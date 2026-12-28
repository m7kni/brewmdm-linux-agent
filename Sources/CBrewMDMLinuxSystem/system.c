#ifdef __linux__
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "CBrewMDMLinuxSystem.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/landlock.h>
#include <linux/magic.h>
#include <linux/seccomp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/vfs.h>
#include <time.h>
#include <unistd.h>

#ifndef SO_PASSPIDFD
#define SO_PASSPIDFD 76
#endif

#ifndef SO_PEERPIDFD
#define SO_PEERPIDFD 77
#endif

#ifndef SCM_PIDFD
#define SCM_PIDFD 0x04
#endif

#if defined(__x86_64__)
#define BREWMDM_AUDIT_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define BREWMDM_AUDIT_ARCH AUDIT_ARCH_AARCH64
#else
#error "unsupported architecture"
#endif

static int path_address(const char *path, struct sockaddr_un *address) {
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    if (path[0] != '/' || strlen(path) >= sizeof(address->sun_path)) {
        errno = EINVAL;
        return -1;
    }
    strcpy(address->sun_path, path);
    return 0;
}

int brewmdm_listen(const char *path) {
    struct sockaddr_un address;
    if (path_address(path, &address) != 0) return -1;
    int descriptor = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    if (descriptor < 0) return -1;
    if (bind(descriptor, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(descriptor, 16) != 0) {
        close(descriptor);
        return -1;
    }
    return descriptor;
}

int brewmdm_connect(const char *path) {
    struct sockaddr_un address;
    if (path_address(path, &address) != 0) return -1;
    int descriptor = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    if (descriptor < 0) return -1;
    if (connect(descriptor, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(descriptor);
        return -1;
    }
    return descriptor;
}

int brewmdm_connect_with_sender_credentials(const char *path) {
    struct sockaddr_un address;
    if (path_address(path, &address) != 0) return -1;
    int descriptor = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    if (descriptor < 0) return -1;
    int enable = 1;
    if (setsockopt(descriptor, SOL_SOCKET, SO_PASSCRED, &enable, sizeof(enable)) != 0
        || setsockopt(descriptor, SOL_SOCKET, SO_PASSPIDFD, &enable, sizeof(enable)) != 0
        || connect(descriptor, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(descriptor);
        return -1;
    }
    return descriptor;
}

int brewmdm_accept(int listener) {
    return accept4(listener, NULL, NULL, SOCK_CLOEXEC);
}

int brewmdm_peer(int connection, uint32_t *user, int32_t *process, int *pidfd) {
    struct ucred credentials;
    socklen_t length = sizeof(credentials);
    if (getsockopt(connection, SOL_SOCKET, SO_PEERCRED, &credentials, &length) != 0) return -1;
    int descriptor = -1;
    length = sizeof(descriptor);
    if (getsockopt(connection, SOL_SOCKET, SO_PEERPIDFD, &descriptor, &length) != 0) return -1;
    *user = credentials.uid;
    *process = credentials.pid;
    *pidfd = descriptor;
    return 0;
}

int brewmdm_has_exited(int pidfd) {
    struct pollfd entry = {.fd = pidfd, .events = POLLIN};
    int count;
    do count = poll(&entry, 1, 0); while (count < 0 && errno == EINTR);
    if (count < 0) return -1;
    return count == 0 ? 0 : 1;
}

ssize_t brewmdm_receive(int connection, void *buffer, size_t capacity, int timeout_milliseconds) {
    struct pollfd entry = {.fd = connection, .events = POLLIN};
    int count;
    do count = poll(&entry, 1, timeout_milliseconds); while (count < 0 && errno == EINTR);
    if (count <= 0) return -1;
    return recv(connection, buffer, capacity, MSG_DONTWAIT | MSG_TRUNC);
}

ssize_t brewmdm_receive_with_sender(
    int connection, void *buffer, size_t capacity, int timeout_milliseconds,
    uint32_t *user, int32_t *process, int *pidfd
) {
    struct pollfd entry = {.fd = connection, .events = POLLIN};
    int count;
    do count = poll(&entry, 1, timeout_milliseconds); while (count < 0 && errno == EINTR);
    if (count <= 0) return -1;

    struct iovec iov = {.iov_base = buffer, .iov_len = capacity};
    union {
        char bytes[CMSG_SPACE(sizeof(struct ucred)) + CMSG_SPACE(sizeof(int)) + 64];
        struct cmsghdr align;
    } control;
    memset(&control, 0, sizeof(control));

    struct msghdr message;
    memset(&message, 0, sizeof(message));
    message.msg_iov = &iov;
    message.msg_iovlen = 1;
    message.msg_control = control.bytes;
    message.msg_controllen = sizeof(control.bytes);

    ssize_t received = recvmsg(connection, &message, MSG_DONTWAIT | MSG_TRUNC | MSG_CMSG_CLOEXEC);
    int has_cred = 0;
    struct ucred cred;
    memset(&cred, 0, sizeof(cred));
    int received_pidfd = -1;

    if (received > 0) {
        for (struct cmsghdr *header = CMSG_FIRSTHDR(&message); header != NULL; header = CMSG_NXTHDR(&message, header)) {
            if (header->cmsg_level != SOL_SOCKET) continue;
            if (header->cmsg_type == SCM_CREDENTIALS && header->cmsg_len == CMSG_LEN(sizeof(struct ucred))) {
                memcpy(&cred, CMSG_DATA(header), sizeof(cred));
                has_cred = 1;
            } else if (header->cmsg_type == SCM_PIDFD && header->cmsg_len == CMSG_LEN(sizeof(int))) {
                if (received_pidfd >= 0) close(received_pidfd);
                memcpy(&received_pidfd, CMSG_DATA(header), sizeof(received_pidfd));
            } else if (header->cmsg_type == SCM_RIGHTS) {
                size_t data_length = header->cmsg_len > CMSG_LEN(0) ? header->cmsg_len - CMSG_LEN(0) : 0;
                size_t fd_count = data_length / sizeof(int);
                for (size_t index = 0; index < fd_count; index++) {
                    int extra = -1;
                    memcpy(&extra, CMSG_DATA(header) + index * sizeof(int), sizeof(extra));
                    if (extra >= 0) close(extra);
                }
            }
        }
    }

    if (received <= 0 || (message.msg_flags & MSG_CTRUNC) != 0 || !has_cred || received_pidfd < 0) {
        if (received_pidfd >= 0) close(received_pidfd);
        return -1;
    }
    *user = cred.uid;
    *process = cred.pid;
    *pidfd = received_pidfd;
    return received;
}

int brewmdm_send(int connection, const void *bytes, size_t count) {
    return send(connection, bytes, count, MSG_NOSIGNAL | MSG_DONTWAIT) == (ssize_t)count ? 0 : -1;
}

int brewmdm_rename_without_replacing(int directory, const char *from, const char *to) {
    return renameat2(directory, from, directory, to, RENAME_NOREPLACE);
}

int brewmdm_is_procfs(const char *path) {
    struct statfs information;
    return statfs(path, &information) == 0 && (unsigned long)information.f_type == 0x9fa0UL;
}

int brewmdm_has_securityfs(void) {
    struct statfs information;
    return statfs("/sys/kernel/security", &information) == 0 && information.f_type == SECURITYFS_MAGIC;
}

int brewmdm_is_persistent_filesystem(int descriptor) {
    struct statfs information;
    if (fstatfs(descriptor, &information) != 0) return 0;
    switch ((unsigned long)information.f_type & 0xffffffffUL) {
    case 0xef53UL:     // ext4
    case 0x58465342UL: // XFS
    case 0x9123683eUL: // btrfs
        return 1;
    default:
        return 0;
    }
}

uint64_t brewmdm_boot_ticks(void) {
    struct timespec now;
    long rate = sysconf(_SC_CLK_TCK);
    if (rate <= 0 || clock_gettime(CLOCK_BOOTTIME, &now) != 0) return 0;
    return (uint64_t)now.tv_sec * (uint64_t)rate + (uint64_t)now.tv_nsec * (uint64_t)rate / 1000000000ULL;
}

int brewmdm_notify_ready(void) {
    static const char message[] = "READY=1";
    const char *path = getenv("NOTIFY_SOCKET");
    if (path == NULL || (path[0] != '/' && path[0] != '@')) return -1;
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    size_t length = strlen(path);
    if (length >= sizeof(address.sun_path)) return -1;
    memcpy(address.sun_path, path, length);
    // A leading '@' names an abstract address, whose first byte is zero.
    if (path[0] == '@') address.sun_path[0] = '\0';
    int descriptor = socket(AF_UNIX, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (descriptor < 0) return -1;
    socklen_t size = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + length);
    ssize_t sent = sendto(descriptor, message, sizeof(message) - 1, MSG_NOSIGNAL, (struct sockaddr *)&address, size);
    close(descriptor);
    return sent == (ssize_t)(sizeof(message) - 1) ? 0 : -1;
}

int brewmdm_protect_memory(void) {
    if (prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) return -1;
    return prctl(PR_GET_DUMPABLE, 0, 0, 0, 0) == 0 ? 0 : -1;
}

static int allow_beneath(int ruleset, const char *path, uint64_t access) {
    struct landlock_path_beneath_attr rule = {.allowed_access = access};
    rule.parent_fd = open(path, O_PATH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (rule.parent_fd < 0) return -1;
    long result = syscall(SYS_landlock_add_rule, ruleset, LANDLOCK_RULE_PATH_BENEATH, &rule, 0);
    close(rule.parent_fd);
    return result == 0 ? 0 : -1;
}

int brewmdm_restrict_files(const char *state_directory, const char *runtime_directory) {
    // Every right of the first Landlock version. What no rule below allows is refused.
    const uint64_t read_only = LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR;
    const uint64_t handled = read_only | LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE
        | LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REMOVE_FILE | LANDLOCK_ACCESS_FS_MAKE_CHAR
        | LANDLOCK_ACCESS_FS_MAKE_DIR | LANDLOCK_ACCESS_FS_MAKE_REG | LANDLOCK_ACCESS_FS_MAKE_SOCK
        | LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_MAKE_BLOCK | LANDLOCK_ACCESS_FS_MAKE_SYM;
    struct landlock_ruleset_attr attributes;
    memset(&attributes, 0, sizeof(attributes));
    attributes.handled_access_fs = handled;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return -1;
    int ruleset = (int)syscall(SYS_landlock_create_ruleset, &attributes, sizeof(attributes), 0);
    if (ruleset < 0) return -1;
    int result = -1;
    if (allow_beneath(ruleset, "/proc", read_only) == 0
        && allow_beneath(ruleset, state_directory,
                         read_only | LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_MAKE_REG
                             | LANDLOCK_ACCESS_FS_REMOVE_FILE) == 0
        && allow_beneath(ruleset, runtime_directory,
                         LANDLOCK_ACCESS_FS_READ_DIR | LANDLOCK_ACCESS_FS_MAKE_SOCK
                             | LANDLOCK_ACCESS_FS_REMOVE_FILE) == 0
        && syscall(SYS_landlock_restrict_self, ruleset, 0) == 0) {
        result = 0;
    }
    close(ruleset);
    return result;
}

#define LOAD(field) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, (field))
#define REFUSE BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM)
#define ALLOW BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW)
#define REFUSE_CALL(name) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_##name, 0, 1), REFUSE

// The low and high halves of the destination address of sendto, on a little-endian machine.
#define DESTINATION offsetof(struct seccomp_data, args[4])

#define FILTER_HEAD                                                                  \
    LOAD(offsetof(struct seccomp_data, arch)),                                       \
    BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, BREWMDM_AUDIT_ARCH, 1, 0),                    \
    BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),                              \
    LOAD(offsetof(struct seccomp_data, nr)),                                         \
    /* The x32 calls of x86_64 have their own numbers. */                            \
    BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1), REFUSE

static int install(struct sock_filter *instructions, size_t count) {
    struct sock_fprog program = {.len = (unsigned short)count, .filter = instructions};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return -1;
    return syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &program) == 0 ? 0 : -1;
}

#define REFUSE_PROGRAMS                                                              \
    REFUSE_CALL(execve), REFUSE_CALL(execveat), REFUSE_CALL(ptrace),                 \
    REFUSE_CALL(process_vm_readv), REFUSE_CALL(process_vm_writev),                   \
    REFUSE_CALL(pidfd_getfd), REFUSE_CALL(io_uring_setup)

int brewmdm_started_protected(void) {
    // 1 means that a process of this account could have attached before this line ran.
    int dumpable = prctl(PR_GET_DUMPABLE, 0, 0, 0, 0);
    return dumpable == 0 || dumpable == 2 ? 1 : 0;
}

int brewmdm_refuse_programs(void) {
    struct sock_filter filter[] = {FILTER_HEAD, REFUSE_PROGRAMS, ALLOW};
    return install(filter, sizeof(filter) / sizeof(filter[0]));
}

int brewmdm_restrict_calls(int serving) {
    if (!serving) {
        struct sock_filter filter[] = {
            FILTER_HEAD,
            REFUSE_PROGRAMS,
            REFUSE_CALL(connect),
            ALLOW,
        };
        return install(filter, sizeof(filter) / sizeof(filter[0]));
    }
    struct sock_filter filter[] = {
        FILTER_HEAD,
        REFUSE_CALL(socket),
        REFUSE_CALL(socketpair),
        REFUSE_CALL(bind),
        REFUSE_CALL(sendmsg),
        REFUSE_CALL(sendmmsg),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_sendto, 1, 0),
        ALLOW,
        LOAD(DESTINATION),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, 0),
        REFUSE,
        LOAD(DESTINATION + 4),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, 0),
        REFUSE,
        ALLOW,
    };
    return install(filter, sizeof(filter) / sizeof(filter[0]));
}
#endif
